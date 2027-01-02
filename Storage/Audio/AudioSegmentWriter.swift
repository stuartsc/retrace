import AVFoundation
import Darwin
import Foundation
import Shared

/// A complete intent owns the original. Recovery must verify and complete an
/// interrupted publication before a caller can use its public path.
public struct InterruptedRecordingWrite: Error {
    public let recording: RecoveryRecording
}

/// Writes sentence-level audio segments to disk as compressed M4A files
/// Owner: STORAGE agent
public actor AudioSegmentWriter {
    public nonisolated let storageRoot: URL
    private let compactContainerPadding: Bool
    private var blankAnchors: [String: VerifiedBlankAudioStore.Anchor] = [:]
    private let recoveryCursor = RecoveryRecordingStore.Cursor()

    #if DEBUG
    private var simulateUnsupportedAAC = false
    package func simulateUnsupportedAACForTesting() { simulateUnsupportedAAC = true }
    #endif

    public init(storageRoot: URL, compactContainerPadding: Bool = false) {
        self.storageRoot = storageRoot
        self.compactContainerPadding = compactContainerPadding
    }

    /// Extract audio segment from buffer and save to M4A file
    /// - Parameters:
    ///   - audioData: Full PCM buffer (e.g., 30s chunk)
    ///   - startTime: Sentence start time relative to buffer start (seconds)
    ///   - endTime: Sentence end time relative to buffer start (seconds)
    ///   - sampleRate: Audio sample rate (default 16000 Hz)
    ///   - channels: Number of audio channels (default 1 for mono)
    ///   - timestamp: Absolute timestamp for the sentence
    ///   - source: Audio source (microphone or system_audio)
    /// - Returns: Tuple of (relative file path, file size in bytes)
    public func writeAudioSegment(
        audioData: Data,
        startTime: Double,
        endTime: Double,
        sampleRate: Int = 16000,
        channels: Int = 1,
        timestamp: Date,
        source: AudioSource
    ) async throws -> (filePath: String, fileSize: Int64) {

        // Validation
        guard !audioData.isEmpty else {
            throw StorageError.fileWriteFailed(path: "audio segment", underlying: "Empty audio data")
        }
        guard startTime >= 0 && endTime > startTime else {
            throw StorageError.fileWriteFailed(path: "audio segment", underlying: "Invalid time range: \(startTime)-\(endTime)")
        }

        // Calculate byte offsets for the sentence. Whisper/fallback durations can
        // round a few samples past the captured PCM buffer, so clamp to real frames.
        let bytesPerFrame = MemoryLayout<Int16>.size * channels
        guard sampleRate > 0 && channels > 0 && bytesPerFrame > 0 else {
            throw StorageError.fileWriteFailed(path: "audio segment", underlying: "Invalid audio format: sampleRate=\(sampleRate), channels=\(channels)")
        }

        let totalFrames = audioData.count / bytesPerFrame
        let startSample = Int((startTime * Double(sampleRate)).rounded(.down))
        let requestedEndSample = Int((endTime * Double(sampleRate)).rounded(.up))
        let clampedEndSample = min(requestedEndSample, totalFrames)
        let startByte = startSample * bytesPerFrame
        let endByte = clampedEndSample * bytesPerFrame

        // Extract sentence audio data
        guard startSample >= 0 && startSample < totalFrames && startByte < endByte else {
            throw StorageError.fileWriteFailed(path: "audio segment", underlying: "Invalid byte range: \(startByte)-\(endByte) for buffer size \(audioData.count)")
        }
        let sentenceData = audioData.subdata(in: startByte..<endByte)

        guard !sentenceData.isEmpty else {
            throw StorageError.fileWriteFailed(path: "audio segment", underlying: "Extracted audio segment is empty")
        }

        // Create output directory structure: audio/2024/12/13/
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy/MM/dd"
        let datePath = dateFormatter.string(from: timestamp)
        let outputDir = storageRoot
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent(datePath, isDirectory: true)

        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // Generate unique filename: sentence_{timestamp}_{source}_{hash}_{uuid}.m4a
        // UUID suffix prevents overwriting in case of hash collision
        let timestampMs = Int(timestamp.timeIntervalSince1970 * 1000)
        let hash = String(sentenceData.hashValue.magnitude & 0xFFFF, radix: 16, uppercase: true)
        let uuid = UUID().uuidString.prefix(8)
        let filename = "sentence_\(timestampMs)_\(source.rawValue)_\(hash)_\(uuid).m4a"
        let outputURL = outputDir.appendingPathComponent(filename)

        // Check if file already exists (should never happen with UUID, but safety check)
        guard !FileManager.default.fileExists(atPath: outputURL.path) else {
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "File already exists")
        }

        // Convert PCM to M4A (AAC compression)
        try convertPCMToM4A(
            pcmData: sentenceData,
            outputURL: outputURL,
            sampleRate: sampleRate,
            channels: channels
        )

        if compactContainerPadding { try AACContainerCompactor.compactNewFile(at: outputURL) }

        // Get file size
        let attrs = try FileManager.default.attributesOfItem(atPath: outputURL.path)
        let fileSize = attrs[.size] as? Int64 ?? 0

        // Return relative path from storage root
        let relativePath = "audio/\(datePath)/\(filename)"

        return (relativePath, fileSize)
    }

    /// Convert raw PCM Int16 data to compressed M4A file using AVAudioFile
    private func convertPCMToM4A(
        pcmData: Data,
        outputURL: URL,
        sampleRate: Int,
        channels: Int,
        replaceExisting: Bool = true
    ) throws {
        if replaceExisting { try? FileManager.default.removeItem(at: outputURL) }

        // Create PCM format matching input data (Int16, interleaved)
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: true
        ) else {
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "Failed to create input audio format")
        }

        // Create float format for the intermediate buffer (AVAudioFile requires float for writing)
        guard let floatFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "Failed to create float audio format")
        }

        // AAC output settings (use quality-based encoding; explicit bitrate fails at 16kHz)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: channels,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]

        // Create output file with AAC compression
        let outputFile = try AVAudioFile(
            forWriting: outputURL,
            settings: outputSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        // Create PCM buffer from raw Int16 data
        let frameCount = pcmData.count / (MemoryLayout<Int16>.size * channels)
        guard let floatBuffer = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "Failed to create float buffer")
        }
        floatBuffer.frameLength = AVAudioFrameCount(frameCount)

        // Convert Int16 PCM data to Float32
        pcmData.withUnsafeBytes { (rawPtr: UnsafeRawBufferPointer) in
            guard let int16Ptr = rawPtr.bindMemory(to: Int16.self).baseAddress,
                  let floatChannelData = floatBuffer.floatChannelData else { return }

            let floatPtr = floatChannelData[0]
            for i in 0..<frameCount {
                floatPtr[i] = Float(int16Ptr[i]) / 32768.0
            }
        }

        // Write to file (AVAudioFile handles AAC encoding internally)
        try outputFile.write(from: floatBuffer)
    }

    /// Save a complete native batch as AAC, or verified PCM on encoder refusal.
    /// Called before transcription to ensure raw audio is never lost
    /// - Parameters:
    ///   - audioData: Full PCM buffer (e.g., 30s chunk)
    ///   - sampleRate: Audio sample rate (default 16000 Hz)
    ///   - channels: Number of audio channels (default 1 for mono)
    ///   - timestamp: Absolute timestamp for the batch start
    ///   - source: Audio source (microphone or system_audio)
    /// - Returns: Tuple of (relative file path, file size in bytes)
    public func writeFullBatch(
        audioData: Data,
        sampleRate: Int = 16000,
        channels: Int = 1,
        timestamp: Date,
        source: AudioSource
    ) async throws -> (filePath: String, fileSize: Int64) {
        let result = try await writeRecording(audioData: audioData, sampleRate: sampleRate,
            channels: channels, timestamp: timestamp, source: source, makeIntent: nil)
        return (result.filePath, result.fileSize)
    }

    public typealias RecoveryBuilder = @Sendable (UUID, String, Int64, String) -> RecoveryRecording

    /// A registered native AAC batch and a journalled PCM recovery both retain
    /// their exact capture identity until the owning store acknowledges it.
    public func writeRecording(
        audioData: Data, sampleRate: Int, channels: Int, timestamp: Date,
        source: AudioSource, requiresAACRegistration: Bool = false, makeIntent: RecoveryBuilder?
    ) async throws -> (filePath: String, fileSize: Int64, recovery: RecoveryRecording?) {

        guard !audioData.isEmpty else {
            throw StorageError.fileWriteFailed(path: "audio batch", underlying: "Empty audio data")
        }
        guard (0.001...253_402_300_799).contains(timestamp.timeIntervalSince1970) else {
            throw StorageError.fileWriteFailed(path: "audio batch", underlying: "Invalid recording date")
        }

        // The day belongs to the capture clock, using stable filename digits.
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy/MM/dd"
        let datePath = dateFormatter.string(from: timestamp)
        let outputDir = storageRoot
            .appendingPathComponent("audio", isDirectory: true)
            .appendingPathComponent(datePath, isDirectory: true)

        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let timestampMs = Int(timestamp.timeIntervalSince1970 * 1000)
        if requiresAACRegistration, let makeIntent {
            return try writeRegisteredAAC(audioData, sampleRate: sampleRate, channels: channels,
                timestamp: timestamp, timestampMs: timestampMs, day: datePath, source: source, makeIntent: makeIntent)
        }

        // Generate unique filename: batch_{timestamp}_{source}_{hash}_{uuid}.m4a
        let hash = String(audioData.hashValue.magnitude & 0xFFFF, radix: 16, uppercase: true)
        let uuid = UUID().uuidString.prefix(8)
        let suffix = requiresAACRegistration ? RegisteredAACPath.suffix : ".m4a"
        let filename = "batch_\(timestampMs)_\(source.rawValue)_\(hash)_\(uuid)\(suffix)"
        let outputURL = outputDir.appendingPathComponent(filename)

        guard !FileManager.default.fileExists(atPath: outputURL.path) else {
            throw StorageError.fileWriteFailed(path: outputURL.path, underlying: "File already exists")
        }

        do {
            try encodeBatchAAC(audioData, to: outputURL, sampleRate: sampleRate, channels: channels)
        } catch {
            // AVAudioFile can create the container before discovering that
            // the machine cannot encode it. No row or reader owns that file.
            defer {
                if unlink(outputURL.path) != 0, errno != ENOENT {
                    Log.warning("[Audio] An incomplete AAC container remains after encoder failure", category: .storage)
                }
            }
            return try recoverUnsupportedAAC(error, pcm: audioData, sampleRate: sampleRate, channels: channels,
                source: source, timestampMs: timestampMs, day: datePath, makeIntent: makeIntent)
        }

        if compactContainerPadding { try AACContainerCompactor.compactNewFile(at: outputURL) }

        // Get file size
        let attrs = try FileManager.default.attributesOfItem(atPath: outputURL.path)
        let fileSize = attrs[.size] as? Int64 ?? 0

        let relativePath = "audio/\(datePath)/\(filename)"
        return (relativePath, fileSize, nil)
    }

    private func encodeBatchAAC(_ pcm: Data, to url: URL, sampleRate: Int, channels: Int,
                                replaceExisting: Bool = true) throws {
        #if DEBUG
        if simulateUnsupportedAAC {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioConverterErr_FormatNotSupported))
        }
        #endif
        try convertPCMToM4A(pcmData: pcm, outputURL: url, sampleRate: sampleRate, channels: channels,
            replaceExisting: replaceExisting)
    }

    private func writeRegisteredAAC(_ pcm: Data, sampleRate: Int, channels: Int, timestamp: Date, timestampMs: Int,
                                    day: String, source: AudioSource, makeIntent: @escaping RecoveryBuilder) throws
        -> (filePath: String, fileSize: Int64, recovery: RecoveryRecording?) {
        let frames = Int64(pcm.count / 2)
        guard source.isNativeCaptureTrack, sampleRate == 16_000, channels == 1, pcm.count.isMultiple(of: 2),
              (1...RecoveryRecording.registeredAACMaximumFrames).contains(frames) else {
            throw StorageError.fileWriteFailed(path: "audio batch", underlying: "Invalid native AAC recording format")
        }
        let id = UUID()
        let path = "audio/\(day)/batch_\(timestampMs)_\(source.rawValue)_\(id.uuidString.lowercased())\(RegisteredAACPath.suffix)"
        let store = RecoveryRecordingStore(root: storageRoot)
        do {
            let intent = try store.writeRegisteredAAC(id: id, relativePath: path, start: timestamp, frameCount: frames,
                compact: compactContainerPadding, makeIntent: makeIntent, verifyZero: { pcm.allSatisfy { $0 == 0 } }) {
                do {
                    #if DEBUG
                    if simulateUnsupportedAAC {
                        throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioConverterErr_FormatNotSupported))
                    }
                    #endif
                    return try RegisteredAACEncoder.encode(pcm)
                } catch where Self.isUnsupportedAAC(error) {
                    throw RecoveryRecordingStore.AACFormatRejection(original: error)
                }
            }
            return (path, intent.bytes, intent)
        } catch let failure as RecoveryRecordingStore.AACFormatRejection {
            return try recoverUnsupportedAAC(failure.original, pcm: pcm, sampleRate: sampleRate, channels: channels,
                source: source, timestampMs: timestampMs, day: day, makeIntent: makeIntent)
        }
    }

    private static func isUnsupportedAAC(_ error: Error) -> Bool {
        let native = error as NSError
        return (native.domain == NSOSStatusErrorDomain || native.domain == "com.apple.coreaudio.avfaudio") &&
            native.code == Int(kAudioConverterErr_FormatNotSupported)
    }

    /// Only the missing AAC format has a lossless escape route. A failed
    /// filesystem write, failed authorisation or cancellation stays a failure.
    func recoverUnsupportedAAC(_ error: Error, pcm: Data, sampleRate: Int, channels: Int,
                               source: AudioSource, timestampMs: Int, day: String,
                               makeIntent: RecoveryBuilder? = nil) throws
        -> (filePath: String, fileSize: Int64, recovery: RecoveryRecording?) {
        guard Self.isUnsupportedAAC(error), source.isNativeCaptureTrack,
              sampleRate == 16_000, channels == 1 else { throw error }
        let id = UUID()
        let name = "batch_\(timestampMs)_\(source.rawValue)_\(id.uuidString.lowercased())_recovery.wav"
        let relative = "audio/\(day)/\(name)"
        guard AudioRecoveryPath.isRecording(relative) else { throw error }
        let encoded = try RecordingPCM.encode(pcm)
        let failure = StorageError.fileWriteFailed(path: relative, underlying: "Cannot verify original audio")
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var directory = open(storageRoot.resolvingSymlinksInPath().path, flags)
        guard directory >= 0 else { throw failure }
        defer { Darwin.close(directory) }
        for component in relative.split(separator: "/").dropLast() {
            let next = openat(directory, String(component), flags)
            guard next >= 0 else { throw failure }
            Darwin.close(directory)
            directory = next
        }
        let store = RecoveryRecordingStore(root: storageRoot)
        let digest = RecoveryRecordingStore.hash(encoded)
        let intent = makeIntent?(id, relative, Int64(encoded.count), digest)
        if let intent {
            guard intent.id == id, intent.relativePath == relative, intent.bytes == encoded.count,
                  intent.sha256 == digest else { throw failure }
            try store.begin(intent)
        }
        var published = false
        defer {
            if !published, let intent { try? store.finish(intent) }
        }
        let temporary = "." + name
        let fd = openat(directory, temporary, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw failure }
        defer { Darwin.close(fd); unlinkat(directory, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: encoded)
        try handle.synchronize()
        try handle.seek(toOffset: 0)
        guard let bytes = try handle.read(upToCount: encoded.count + 1),
              try RecordingPCM.decode(bytes, expectedFrames: Int64(pcm.count / 2)) == pcm,
              renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0 else {
            throw failure
        }
        published = true
        guard fsync(directory) == 0 else {
            if let intent { throw InterruptedRecordingWrite(recording: intent) }
            throw failure
        }
        return (relative, Int64(encoded.count), intent)
    }

    public func pendingRecoveryRecordings(limit: Int = 4) throws -> (ready: [RecoveryRecording], incomplete: Bool) {
        let page = try RecoveryRecordingStore(root: storageRoot).pending(limit: min(16, max(0, limit)))
        return (page.ready, page.incomplete)
    }

    public func nextRecoveryRecordings() throws -> (ready: [RecoveryRecording], incomplete: Bool) {
        let page = try RecoveryRecordingStore(root: storageRoot).pending(limit: 4, cursor: recoveryCursor)
        return (page.ready, page.incomplete)
    }

    public func finishRecoveryRecording(_ recording: RecoveryRecording) throws {
        try RecoveryRecordingStore(root: storageRoot).finish(recording)
    }

    package static func stagedRecoveryRecording(storageRoot: URL, relativePath: String) throws -> RecoveryRecording? {
        try RecoveryRecordingStore(root: storageRoot).stagedRecording(relativePath)
    }

    public func hasStagedRecoveryRecording(relativePath: String) throws -> Bool {
        try RecoveryRecordingStore(root: storageRoot).contains(relativePath)
    }

    /// Confirmed erasure needs a complete inventory. A page with gaps never
    /// proves that all local audio was accounted for.
    public func stagedRecoveryRecordingsForErasurePage() throws -> (ready: [RecoveryRecording], incomplete: Bool) {
        let page = try RecoveryRecordingStore(root: storageRoot).pending(limit: 64, forErasure: true)
        return (page.ready, page.incomplete)
    }

    #if DEBUG
    public func beginRecoveryRecordingForTesting(_ value: RecoveryRecording) throws {
        try RecoveryRecordingStore(root: storageRoot).begin(value)
    }
    #endif

    public func prepareProspectiveBlank(audio: Data, source: AudioSource, start: Date, end: Date,
                                        proof: OriginalZeroAudioCoverage, ranges: [AudioBatchSourceRange],
                                        enabledSince: Double, privacySampleMap: AudioPrivacySampleMap? = nil) async throws -> ProspectiveBlankRecording? {
        guard AudioBlankStoragePolicy.allows(start, enabledSince: enabledSince), start < end,
              audio.count.isMultiple(of: 2), proof.covers(track: source, frames: Int64(audio.count / 2), ranges: ranges),
              audio.allSatisfy({ $0 == 0 }) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/MM/dd"
        let day = "audio/" + formatter.string(from: start)
        try FileManager.default.createDirectory(at: storageRoot.appendingPathComponent(day), withIntermediateDirectories: true)
        let path = day + "/batch_\(Int64(start.timeIntervalSince1970 * 1000))_\(source.rawValue)_\(UUID().uuidString).m4a"
        let store = VerifiedBlankAudioStore(root: storageRoot)
        let begun = try store.begin(relativePath: path, start: start, end: end, proof: proof, privacySampleMap: privacySampleMap)
        let media = store.media(begun.id)
        do {
            try convertPCMToM4A(pcmData: audio, outputURL: media, sampleRate: 16_000, channels: 1)
        } catch {
            let native = error as NSError
            guard native.domain == NSOSStatusErrorDomain || native.domain == "com.apple.coreaudio.avfaudio",
                  native.code == Int(kAudioConverterErr_FormatNotSupported) else { throw error }
            try store.discardFailedEncoding(begun)
            return nil
        }
        if compactContainerPadding { try AACContainerCompactor.compactNewFile(at: media) }
        return try store.stage(begun.id, anchors: blankAnchors)
    }

    public func pendingBlankRecordings() -> [ProspectiveBlankRecording] {
        VerifiedBlankAudioStore(root: storageRoot).pending(anchors: blankAnchors)
    }

    public func erasePendingBlankIntervals(from start: Date, to end: Date, clock: AudioPrivacyInstant? = nil, interval: UUID? = nil,
          reconcile: (@Sendable (StagedBlankErasure) async throws -> Void)? = nil) async throws {
        blankAnchors.removeAll()
        try await VerifiedBlankAudioStore(root: storageRoot).erasePending(from: start, to: end, clock: clock, interval: interval, reconcile: reconcile)
    }

    public func publishRegisteredBlank(_ recording: ProspectiveBlankRecording) throws {
        try VerifiedBlankAudioStore(root: storageRoot).publishRegistered(recording, anchors: &blankAnchors)
    }

    public func finishProspectiveBlank(_ recording: ProspectiveBlankRecording) throws -> VerifiedBlankStorageReceipt {
        try VerifiedBlankAudioStore(root: storageRoot).finish(recording)
    }

    /// Delete an audio segment file
    public func deleteAudioSegment(relativePath: String) throws {
        let fileURL = storageRoot.appendingPathComponent(relativePath)
        try FileManager.default.removeItem(at: fileURL)
    }

    /// Get the full URL for an audio segment
    public func getAudioSegmentURL(relativePath: String) -> URL {
        return storageRoot.appendingPathComponent(relativePath)
    }
}
