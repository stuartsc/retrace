import CoreFoundation
import CryptoKit
import Darwin
import Database
import Foundation
import Processing
import Shared
import Storage

public enum MarkerAudioMediaError: Error, Equatable, Sendable {
    case unavailable, staleMarker, invalidMedia, incompleteCoverage
}

public struct MarkerAudioSelection: Sendable {
    public let markerID: UUID
    public let markerRevision: UUID
    public let anchor: SpokenMarkerAnchor
    /// Int16 little-endian mono, exactly the anchor's original 16 kHz sample range.
    public let pcm: Data
}

/// Keeps the selected inode alive until Finder receives its native reference.
/// Swift URL converts file references to paths, so the hand-off uses NSURL.
public final class VerifiedAudioFileReference: @unchecked Sendable {
    private let pin: FileHandle
    private let reference: NSURL
    private let current: @Sendable (Int32) throws -> Bool

    fileprivate init(pin: FileHandle, reference: NSURL, current: @escaping @Sendable (Int32) throws -> Bool) {
        self.pin = pin
        self.reference = reference
        self.current = current
    }

    public func withCurrentReference<T>(_ select: (NSURL) throws -> T) throws -> T {
        try Task.checkCancellation()
        guard try current(pin.fileDescriptor) else { throw MarkerAudioMediaError.invalidMedia }
        return try select(reference)
    }
}

private struct RegisteredAudioFileVersion: Equatable, Sendable {
    let device: dev_t, inode: ino_t, size: off_t
    let changedSeconds, changedNanos, modifiedSeconds, modifiedNanos: Int

    init(_ info: stat) {
        device = info.st_dev; inode = info.st_ino; size = info.st_size
        changedSeconds = info.st_ctimespec.tv_sec; changedNanos = info.st_ctimespec.tv_nsec
        modifiedSeconds = info.st_mtimespec.tv_sec; modifiedNanos = info.st_mtimespec.tv_nsec
    }
}

/// Registers original media identities only after the recording writer commits.
/// Files remain owned by recording/retention; no audio is copied into this store.
public actor MarkerAudioMediaService {
    let root: URL
    let markers: TimelineMarkerService
    let nativeStoreID: @Sendable () async throws -> UUID
    private var privacy: @Sendable (AudioMediaManifest) async throws -> Void = { _ in }
    private var privacyOutput = AudioPrivacyOutput()
    private var registerClock: @Sendable (AudioMediaManifest) async throws -> Void = { _ in }

    init(storageRoot: URL, markers: TimelineMarkerService, nativeStoreID: @escaping @Sendable () async throws -> UUID,
         output: AudioPrivacyOutput, check: @escaping @Sendable (AudioMediaManifest) async throws -> Void,
         registerClock: @escaping @Sendable (AudioMediaManifest) async throws -> Void = { _ in }) {
        root = storageRoot; self.markers = markers; self.nativeStoreID = nativeStoreID
        privacyOutput = output; privacy = check; self.registerClock = registerClock
    }

    public init(storageRoot: URL, markers: TimelineMarkerService,
                nativeStoreID: @escaping @Sendable () async throws -> UUID) {
        self.root = storageRoot; self.markers = markers; self.nativeStoreID = nativeStoreID
    }
    @discardableResult public func register(_ receipt: PersistedAudioBatchReceipt, markerCoverage: [VoiceMarkerCaptureSpan] = []) async throws -> AudioMediaManifest {
        guard receipt.source.isNativeCaptureTrack, receipt.sampleRate == 16_000, receipt.channels == 1,
              receipt.frameCount > 0, receipt.frameCount <= 16_000 * 120,
              !receipt.sourceRanges.isEmpty else { throw VoiceRecognitionError.invalidInput }
        let hash = try Self.digest(relativePath: receipt.relativePath, root: root,
            expectedURL: receipt.fileURL, expectedSize: receipt.fileSize)
        if AudioRecoveryPath.isRecording(receipt.relativePath) || RegisteredAACPath.journalID(receipt.relativePath) != nil {
            // The media bytes do not identify their track, sample ranges or
            // privacy clock. Reject a conflicting receipt before either store
            // can publish it and prevent replay of the original handoff.
            guard let intent = try AudioSegmentWriter.stagedRecoveryRecording(storageRoot: root, relativePath: receipt.relativePath),
                  intent.sha256 == hash, intent.bytes == receipt.fileSize,
                  intent.source == receipt.source, intent.frameCount == receipt.frameCount,
                  intent.start == receipt.startTimestamp, intent.end == receipt.endTimestamp,
                  intent.sourceMappingIncomplete == receipt.sourceMappingIncomplete,
                  intent.sourceRanges == receipt.sourceRanges,
                  !intent.isRegisteredAAC || intent.originalZeroCoverage == receipt.originalZeroCoverage,
                  intent.privacySampleMap == receipt.privacySampleMap else { throw MarkerAudioMediaError.invalidMedia }
        }
        let storeID = try await nativeStoreID()
        let id = Self.manifestID(storeID: storeID, path: receipt.relativePath, hash: hash)
        let originalZeroCoverage = receipt.sourceMappingIncomplete || AudioRecoveryPath.isRecording(receipt.relativePath)
            ? nil : receipt.originalZeroCoverage
        func makeManifest(_ clock: AudioPrivacySampleMap?) -> AudioMediaManifest {
            AudioMediaManifest(id: id, nativeStoreID: storeID, source: receipt.source,
            relativePath: receipt.relativePath, sha256: hash, frameCount: receipt.frameCount,
            sourceRanges: receipt.sourceRanges, originalZeroCoverage: originalZeroCoverage,
            privacySampleMap: clock)
        }
        var manifest = makeManifest(receipt.sourceMappingIncomplete ? nil : receipt.privacySampleMap)
        if manifest.privacySampleMap != nil, (try? JSONEncoder().encode(manifest).count).map({ $0 > 65_536 }) ?? true {
            // A fragmented clock may exceed the existing catalogue limit. Keep the original media
            // and sample ranges searchable, leaving automatic boundary retirement pending.
            manifest = makeManifest(nil)
        }
        let permit = try privacyOutput.permit()
        try await privacy(manifest)
        try await registerClock(manifest)
        try permit.withAdmission {}
        return try await markers.registerAudioManifest(manifest, markerCoverage: receipt.sourceMappingIncomplete ? [] : markerCoverage)
    }

    static func manifestID(storeID: UUID, path: String, hash: String) -> UUID {
        let identityHash = SHA256.hash(data: Data((storeID.uuidString + "|" + path + "|" + hash).utf8))
        let bytes = Array(identityHash.prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public func resolve(markerID: UUID, expectedRevision: UUID) async throws -> MarkerAudioSelection {
        guard let marker = try await markers.marker(id: markerID), marker.revision == expectedRevision,
              let observation = marker.spokenObservation, observation.status != .withdrawn else {
            throw MarkerAudioMediaError.staleMarker
        }
        let anchor = observation.anchor
        guard anchor.nativeStoreID == (try await nativeStoreID()), anchor.source == .microphone,
              anchor.sampleRate == 16_000, anchor.endSample > anchor.startSample,
              anchor.endSample - anchor.startSample <= 960_000 else { throw MarkerAudioMediaError.invalidMedia }
        let pcm = try await resolvePCM(.init(nativeStoreID: anchor.nativeStoreID, source: anchor.source,
            identity: .init(recordingGeneration: anchor.recordingGeneration, continuityID: anchor.continuityID,
                startSample: anchor.startSample, sampleCount: anchor.endSample - anchor.startSample,
                sampleRate: anchor.sampleRate, approximateOrigin: anchor.approximateOrigin)))
        guard let current = try await markers.marker(id: markerID), current.revision == expectedRevision,
              current.spokenObservation == observation else { throw MarkerAudioMediaError.staleMarker }
        try Task.checkCancellation()
        return MarkerAudioSelection(markerID: markerID, markerRevision: expectedRevision, anchor: anchor, pcm: pcm)
    }

    /// App-only assembler: callers own source-policy and selected-reference revalidation.
    /// It never creates a marker or treats a sample coordinate as disclosure authority.
    func resolvePCM(_ range: NativeAudioSampleRange) async throws -> Data {
        let identity = range.identity
        guard range.nativeStoreID == (try await nativeStoreID()), range.source.isNativeCaptureTrack,
              identity.isValid else { throw MarkerAudioMediaError.invalidMedia }
        let endSample = identity.startSample + identity.sampleCount
        let registered = try await markers.audioManifests(intersecting: range, limit: 100)
        var manifests: [AudioMediaManifest] = []
        for manifest in registered {
            do { try await privacy(manifest); manifests.append(manifest) }
            catch AudioPrivacyIntervalError.conflict { continue }
        }
        struct Slice {
            let manifest: AudioMediaManifest
            let source: LiveAudioSampleIdentity
            let batchStart: Int64
            let start: Int64
            let end: Int64
        }
        let candidates = manifests.flatMap { manifest in manifest.sourceRanges.compactMap { mapping -> Slice? in
            let source = mapping.source
            guard manifest.nativeStoreID == range.nativeStoreID, manifest.source == range.source,
                  source.recordingGeneration == identity.recordingGeneration, source.continuityID == identity.continuityID,
                  CompanionWire.sameWireDate(source.approximateOrigin, identity.approximateOrigin), source.sampleRate == identity.sampleRate,
                  source.startSample < endSample, source.startSample + source.sampleCount > identity.startSample else { return nil }
            return Slice(manifest: manifest, source: source, batchStart: mapping.batchStartSample,
                start: max(source.startSample, identity.startSample), end: min(source.startSample + source.sampleCount, endSample))
        } }
        var decoded: [UUID: Data] = [:]
        var result = Data()
        var cursor = identity.startSample
        var slices = 0
        while cursor < endSample {
            try Task.checkCancellation()
            guard slices < 256,
                  let slice = candidates.filter({ $0.start <= cursor && $0.end > cursor }).max(by: {
                      $0.end == $1.end ? $0.manifest.id.uuidString > $1.manifest.id.uuidString : $0.end < $1.end
                  }) else { throw MarkerAudioMediaError.incompleteCoverage }
            let pcm: Data
            if let cached = decoded[slice.manifest.id] { pcm = cached }
            else {
                guard decoded.count < 32 else { throw MarkerAudioMediaError.incompleteCoverage }
                let bytes = try await verifiedBytes(for: slice.manifest)
                pcm = try ExactAudioDecoder.decode(aac: bytes, expectedFrames: slice.manifest.frameCount)
                decoded[slice.manifest.id] = pcm
            }
            let start = slice.batchStart + cursor - slice.source.startSample
            let count = slice.end - cursor
            guard start >= 0, start <= slice.manifest.frameCount, count <= slice.manifest.frameCount - start,
                  pcm.count == slice.manifest.frameCount * 2 else { throw MarkerAudioMediaError.invalidMedia }
            result.append(pcm.subdata(in: Int(start * 2)..<Int((start + count) * 2)))
            cursor = slice.end; slices += 1
        }
        guard result.count == identity.sampleCount * 2 else { throw MarkerAudioMediaError.invalidMedia }
        try Task.checkCancellation()
        return result
    }

    public func inspectBlank(_ manifest: AudioMediaManifest) async throws -> AudioBlankInspection {
        try await requireRegistration(manifest)
        guard !manifest.hasRecoveryPCMOrigin, let zero = manifest.originalZeroCoverage,
              zero.covers(track: manifest.source, frames: manifest.frameCount, ranges: manifest.sourceRanges) else {
            return .init(.noOriginalChannelProof, source: manifest.source)
        }
        let bytes = try await verifiedBytes(for: manifest)
        let blank = try await Task.detached(priority: .utility) {
            try ExactAudioDecoder.hasDigitalZeroPCM(bytes, expectedFrames: manifest.frameCount)
        }.value
        try Task.checkCancellation()
        try await requireRegistration(manifest)
        return .init(blank ? .captureAndDecodeVerified : .encodedSignalPresent, source: manifest.source,
                     framesChecked: manifest.frameCount, originalChannels: zero.originalFormat.channels)
    }

    /// Companion transport and playback share this registered, hash-checked read.
    /// Caller-supplied manifests never confer authority to an arbitrary file.
    public func verifiedBytes(for manifest: AudioMediaManifest, recordMetrics: Bool = true) async throws -> Data {
        let permit = try privacyOutput.permit()
        try await requireRegistration(manifest, recordMetrics: recordMetrics)
        let bytes = try Self.readBytes(relativePath: manifest.relativePath, root: root)
        guard Self.hash(bytes) == manifest.sha256 else { throw MarkerAudioMediaError.invalidMedia }
        if AudioRecoveryPath.isRecording(manifest.relativePath) {
            let audio = try AudioFileDecoder.decodeRecoveryPCM(bytes)
            guard Int64(audio.data.count) == manifest.frameCount * 2 else { throw MarkerAudioMediaError.invalidMedia }
        }
        try Task.checkCancellation()
        try await privacy(manifest)
        return try permit.withAdmission { bytes }
    }

    private func requireRegistration(_ manifest: AudioMediaManifest, recordMetrics: Bool = true) async throws {
        try await privacy(manifest)
        guard manifest.nativeStoreID == (try await nativeStoreID()),
              try await markers.audioManifest(relativePath: manifest.relativePath, recordMetrics: recordMetrics) == manifest else {
            throw MarkerAudioMediaError.invalidMedia
        }
    }

    /// Hash and pin the very same opened file. The final selection checks both the
    /// named registration and native file reference against this descriptor version.
    func verifiedFileReference(for manifest: AudioMediaManifest) async throws -> VerifiedAudioFileReference {
        let permit = try privacyOutput.permit()
        try await requireRegistration(manifest)
        let root = self.root, path = manifest.relativePath
        return try Self.withFile(relativePath: path, root: root) { fd, before in
            let bytes = try Self.readBytes(file: fd, before: before)
            guard Self.hash(bytes) == manifest.sha256 else { throw MarkerAudioMediaError.invalidMedia }
            let named = root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(path)
            guard let reference = CFURLCreateFileReferenceURL(nil, named as CFURL, nil)?.takeRetainedValue(),
                  CFURLIsFileReferenceURL(reference) else { throw MarkerAudioMediaError.invalidMedia }
            let version = RegisteredAudioFileVersion(before), retained = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard retained >= 0 else { throw MarkerAudioMediaError.unavailable }
            let native = reference as NSURL
            let selection = VerifiedAudioFileReference(pin: FileHandle(fileDescriptor: retained, closeOnDealloc: true), reference: native) { pin in
                try permit.withAdmission {}
                var pinned = stat(), resolved = stat()
                guard fstat(pin, &pinned) == 0, RegisteredAudioFileVersion(pinned) == version,
                      let actual = CFURLCreateFilePathURL(nil, native as CFURL, nil)?.takeRetainedValue() as URL?,
                      lstat(actual.path, &resolved) == 0, RegisteredAudioFileVersion(resolved) == version else { return false }
                return try Self.withFile(relativePath: path, root: root) { _, current in RegisteredAudioFileVersion(current) == version }
            }
            try selection.withCurrentReference { _ in }
            return selection
        }
    }

    /// A descriptor is opened under a directory chain with O_NOFOLLOW at every
    /// component. Canonical writer paths are still validated against traversals.
    static func digest(relativePath: String, root: URL, expectedURL: URL? = nil, expectedSize: Int64? = nil) throws -> String {
        hash(try readBytes(relativePath: relativePath, root: root, expectedURL: expectedURL, expectedSize: expectedSize))
    }

    static func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func readBytes(relativePath: String, root: URL, expectedURL: URL? = nil, expectedSize: Int64? = nil) throws -> Data {
        try withFile(relativePath: relativePath, root: root, expectedURL: expectedURL, expectedSize: expectedSize) {
            try readBytes(file: $0, before: $1)
        }
    }

    private static func withFile<T>(relativePath: String, root: URL, expectedURL: URL? = nil, expectedSize: Int64? = nil,
                                    _ body: (Int32, stat) throws -> T) throws -> T {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count >= 2, components.count <= 8, components.first == "audio",
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
              ["m4a", "aac"].contains(URL(fileURLWithPath: relativePath).pathExtension) ||
                AudioRecoveryPath.isRecording(relativePath) else {
            throw VoiceRecognitionError.invalidInput
        }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        if let expectedURL {
            guard expectedURL.standardizedFileURL.path == root.appendingPathComponent(relativePath).standardizedFileURL.path else {
                throw VoiceRecognitionError.invalidInput
            }
        }
        var directory = open(resolvedRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw VoiceRecognitionError.invalidInput }
        defer { Darwin.close(directory) }
        for component in components.dropLast() {
            let child = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw VoiceRecognitionError.invalidInput }
            Darwin.close(directory); directory = child
        }
        let file = openat(directory, components.last!, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw VoiceRecognitionError.invalidInput }
        defer { Darwin.close(file) }
        var before = stat()
        guard flock(file, LOCK_SH | LOCK_NB) == 0, fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size > 0, before.st_size <= 16 * 1_024 * 1_024,
              expectedSize == nil || before.st_size == expectedSize else { throw VoiceRecognitionError.invalidInput }
        return try body(file, before)
    }

    static func readBytes(file: Int32, before: stat) throws -> Data {
        var data = Data()
        data.reserveCapacity(Int(before.st_size))
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var count: Int64 = 0
        while true {
            try Task.checkCancellation()
            let size = Darwin.read(file, &buffer, buffer.count)
            if size == 0 { break }
            if size < 0 { if errno == EINTR { continue }; throw VoiceRecognitionError.invalidInput }
            count += Int64(size)
            guard count <= before.st_size else { throw VoiceRecognitionError.invalidInput }
            data.append(contentsOf: buffer.prefix(size))
        }
        var after = stat()
        guard count == before.st_size, fstat(file, &after) == 0,
              RegisteredAudioFileVersion(before) == RegisteredAudioFileVersion(after) else { throw VoiceRecognitionError.invalidInput }
        return data
    }
}
