import Darwin
import Database
import Foundation
import Shared
import Storage

private enum StagedPrivacyOriginal: Sendable {
    case blank(StagedBlankErasure)
    case recovery(RecoveryRecording, originalMissing: Bool, read: @Sendable () throws -> Data)

    func read() throws -> Data {
        switch self {
        case .blank(let staging): try staging.verifiedOriginal()
        case .recovery(_, _, let read): try read()
        }
    }
}

private final class PrivacyOriginalLease: @unchecked Sendable {
    private let directory: Int32
    private let file: Int32
    private let name: String
    private let original: stat

    init(directory: Int32, file: Int32, name: String, original: stat) {
        self.directory = directory
        self.file = file
        self.name = name
        self.original = original
    }

    var hasOriginal: Bool { file >= 0 }

    deinit {
        if hasOriginal { Darwin.close(file) }
        Darwin.close(directory)
    }

    func remove() throws {
        var named = stat()
        let found = fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW)
        if hasOriginal {
            guard found == 0, named.st_dev == original.st_dev, named.st_ino == original.st_ino,
                  named.st_size == original.st_size, named.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  named.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec,
                  unlinkat(directory, name, 0) == 0 else { throw MarkerAudioMediaError.invalidMedia }
        } else {
            guard found != 0, errno == ENOENT else { throw MarkerAudioMediaError.invalidMedia }
        }
        guard fsync(directory) == 0 else { throw MarkerAudioMediaError.unavailable }
    }
}

extension MarkerAudioMediaService {
    /// Exclusive source-owner path for a durable, confirmed erasure. Only verified surviving samples are registered.
    func reconcilePrivacyFile(_ work: AudioPrivacyMediaWork, interval: UUID, click: AudioPrivacyInstant,
                              database: DatabaseManager) async throws {
        if AudioRecoveryPath.isRecording(work.original) || RegisteredAACPath.journalID(work.original) != nil,
           try await AudioSegmentWriter(storageRoot: root).hasStagedRecoveryRecording(relativePath: work.original) {
            throw MarkerAudioMediaError.incompleteCoverage
        }
        guard try await !database.isPrivateStagedErasure(work.original),
              let original = try await markers.audioManifest(relativePath: work.original) else { throw MarkerAudioMediaError.incompleteCoverage }
        try await reconcilePrivacyFile(work, interval: interval, click: click, original: original, staging: nil, joint: nil, database: database)
    }

    /// Adopts the proven private capture directly into the confirmed erasure. The private AAC never needs a public link.
    func reconcileStagedBlank(_ staging: StagedBlankErasure, interval: UUID, click: AudioPrivacyInstant, database: DatabaseManager) async throws {
        let capture = staging.recording, proof = capture.proof, store = try await nativeStoreID()
        let original = AudioMediaManifest(id: Self.manifestID(storeID: store, path: capture.relativePath, hash: capture.sha256),
            nativeStoreID: store, source: proof.track, relativePath: capture.relativePath, sha256: capture.sha256,
            frameCount: proof.samples.sampleCount, sourceRanges: [.init(source: proof.samples, batchStartSample: 0)],
            originalZeroCoverage: proof, privacySampleMap: capture.privacySampleMap)
        if let existing = try await markers.audioManifest(relativePath: capture.relativePath) {
            guard existing.id == original.id, existing.nativeStoreID == store, existing.sha256 == original.sha256,
                  existing.source == original.source, existing.sourceRanges == original.sourceRanges, existing.frameCount == original.frameCount,
                  existing.originalZeroCoverage == proof, existing.privacySampleMap == nil || existing.privacySampleMap == original.privacySampleMap else {
                throw MarkerAudioMediaError.invalidMedia
            }
        }
        let requested = try await database.reserveStagedBlankErasure(interval, captureID: capture.id, original: original)
        let cuts = try await database.stagedBlankPrivacyCuts(for: interval, original: original)
        guard let leader = cuts.members.first, cuts.members.contains(where: { $0.id == interval && $0.click == click }),
              cuts.members.contains(where: { $0.id == staging.journalInterval }) else { throw MarkerAudioMediaError.incompleteCoverage }
        var works: [AudioPrivacyMediaWork] = []
        for member in cuts.members {
            if member.id == interval { works.append(requested) }
            else { works.append(try await database.reserveStagedBlankErasure(member.id, captureID: capture.id, original: original)) }
        }
        let source = StagedPrivacyOriginal.blank(staging)
        if try await database.hasEarlierPublishedStagedCut(cuts, works: works) {
            try await reconcileLaterStagedCut(cuts, works: works, original: original, staging: source, database: database)
            return
        }
        guard let work = works.first else { throw MarkerAudioMediaError.incompleteCoverage }
        try await reconcilePrivacyFile(work, interval: leader.id, click: leader.click, original: original, staging: source, joint: (cuts, works), database: database)
    }

    /// Apply erasure directly to journalled AAC or WAV after interrupted registration.
    /// The metadata journal owns the original until the same confirmed cut retires it.
    func reconcileStagedRecovery(_ recording: RecoveryRecording, interval: UUID, click: AudioPrivacyInstant,
                                 database: DatabaseManager) async throws -> Bool {
        guard recording.isValid, click == (try await database.privacyMediaClock(interval)),
              click.nanos >= 300_000_000_000, let timing = recording.privacySampleMap else {
            throw MarkerAudioMediaError.incompleteCoverage
        }
        let root = self.root
        var info = stat()
        let exists = lstat(root.appendingPathComponent(recording.relativePath).path, &info) == 0
        guard exists ? (info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1)
                     : errno == ENOENT else { throw MarkerAudioMediaError.invalidMedia }
        let read: @Sendable () throws -> Data = {
            let bytes = try Self.readBytes(relativePath: recording.relativePath, root: root, expectedSize: recording.bytes)
            let decoded = try recording.isRegisteredAAC
                ? AudioFileDecoder.decodeOriginalAAC(bytes, expectedFrames: recording.frameCount)
                : AudioFileDecoder.decodeRecoveryPCM(bytes)
            guard Self.hash(bytes) == recording.sha256, Int64(decoded.data.count) == recording.frameCount * 2 else {
                throw MarkerAudioMediaError.invalidMedia
            }
            return bytes
        }
        if exists { _ = try read() }
        if timing.boot != click.boot {
            guard exists, Self.isDisjointRecovery(recording, click: click) else { throw MarkerAudioMediaError.incompleteCoverage }
            return false
        }
        guard let cut = timing.frames(in: (click.nanos - 300_000_000_000)..<click.nanos,
                                      boot: click.boot, frameCount: recording.frameCount) else {
            throw MarkerAudioMediaError.incompleteCoverage
        }
        if cut.isEmpty {
            guard exists else { throw MarkerAudioMediaError.incompleteCoverage }
            return false
        }
        let store = try await nativeStoreID()
        let original = AudioMediaManifest(id: Self.manifestID(storeID: store, path: recording.relativePath, hash: recording.sha256),
            nativeStoreID: store, source: recording.source, relativePath: recording.relativePath, sha256: recording.sha256,
            frameCount: recording.frameCount, sourceRanges: recording.sourceRanges,
            originalZeroCoverage: recording.originalZeroCoverage, privacySampleMap: timing)
        if let existing = try await markers.audioManifest(relativePath: recording.relativePath) {
            guard existing.id == original.id, existing.nativeStoreID == store, existing.sha256 == original.sha256,
                  existing.source == original.source, existing.sampleRate == original.sampleRate, existing.sourceRanges == original.sourceRanges,
                  existing.frameCount == original.frameCount, existing.originalZeroCoverage == recording.originalZeroCoverage,
                  existing.privacySampleMap == nil || existing.privacySampleMap == timing else { throw MarkerAudioMediaError.invalidMedia }
        }
        let cuts = try await database.stagedBlankPrivacyCuts(for: interval, original: original)
        guard let leader = cuts.members.first else { throw MarkerAudioMediaError.incompleteCoverage }
        var works: [AudioPrivacyMediaWork] = []
        for member in cuts.members {
            works.append(try await database.reserveStagedRecoveryErasure(member.id, recording: recording, original: original,
                                                                       originalMissing: !exists))
        }
        guard let work = works.first else { throw MarkerAudioMediaError.incompleteCoverage }
        let source = StagedPrivacyOriginal.recovery(recording, originalMissing: !exists, read: read)
        if try await database.hasEarlierPublishedStagedCut(cuts, works: works) {
            try await reconcileLaterStagedCut(cuts, works: works, original: original, staging: source, database: database)
        } else {
            try await reconcilePrivacyFile(work, interval: leader.id, click: leader.click, original: original,
                                           staging: source, joint: (cuts, works), database: database)
        }
        return true
    }

    private static func isDisjointRecovery(_ recording: RecoveryRecording, click: AudioPrivacyInstant) -> Bool {
        let before = ((click.date.timeIntervalSince1970 - 300) * 1_000).rounded(.down)
        let after = (click.date.timeIntervalSince1970 * 1_000).rounded(.up)
        var lower = recording.start.timeIntervalSince1970
        var upper = recording.end.timeIntervalSince1970
        guard !recording.sourceMappingIncomplete, lower < upper else { return false }
        var next: Int64 = 0
        for mapping in recording.sourceRanges {
            let sample = mapping.source
            let origin = sample.approximateOrigin.timeIntervalSince1970
            let start = origin + Double(sample.startSample) / 16_000
            let end = origin + Double(sample.startSample + sample.sampleCount) / 16_000
            guard sample.sampleRate == 16_000, mapping.batchStartSample == next,
                  start.isFinite, end.isFinite, start < end else { return false }
            lower = min(lower, start)
            upper = max(upper, end)
            next += sample.sampleCount
        }
        return next == recording.frameCount && ((upper * 1_000).rounded(.up) <= before || (lower * 1_000).rounded(.down) >= after)
    }

    private func reconcilePrivacyFile(_ work: AudioPrivacyMediaWork, interval: UUID, click: AudioPrivacyInstant,
                                      original: AudioMediaManifest, staging: StagedPrivacyOriginal?, joint: (StagedBlankPrivacyCuts, [AudioPrivacyMediaWork])?,
                                      database: DatabaseManager) async throws {
        guard click == (try await database.privacyMediaClock(interval)), click.nanos >= 300_000_000_000, original.nativeStoreID == (try await nativeStoreID()), let timing = original.privacySampleMap,
              let cut = timing.frames(in: (click.nanos - 300_000_000_000)..<click.nanos, boot: click.boot,
                                      frameCount: original.frameCount), !cut.isEmpty else { throw MarkerAudioMediaError.incompleteCoverage }
        let root = self.root
        let folder = (work.original as NSString).deletingLastPathComponent
        let relative = folder + "/" + work.newID.uuidString.lowercased() + ".m4a"
        let cuts = joint?.0.removed ?? [cut]
        let erased = joint?.0.removedFrames ?? Int64(cut.count)
        let full = erased == original.frameCount
        if let joint {
            // An abandoned candidate from a different cut can contain one of the newly hidden
            // intervals. Only the verified union generation may remain when we acknowledge retirement.
            for unused in joint.1.dropFirst(full ? 0 : 1) {
                var info = stat()
                let url = root.appendingPathComponent(folder).appendingPathComponent(unused.newID.uuidString.lowercased() + ".m4a")
                guard lstat(url.path, &info) != 0, errno == ENOENT else { throw MarkerAudioMediaError.invalidMedia }
            }
        }
        if work.stage == "reserved" {
            let bytes = try staging?.read() ?? Self.readBytes(relativePath: original.relativePath, root: root)
            guard Self.hash(bytes) == original.sha256 else { throw MarkerAudioMediaError.invalidMedia }
            var replacement: AudioMediaManifest?
            if full {
                _ = try ExactAudioDecoder.decode(aac: bytes, expectedFrames: original.frameCount)
            } else {
                let staged = try AudioMediaReplacementWriter.stage(original: bytes, manifest: original, removing: cuts,
                    newMediaID: work.newID, directory: root.appendingPathComponent(folder), recoverVerifiedPublication: true)
                var zero: OriginalZeroAudioCoverage?
                if !original.hasRecoveryPCMOrigin, let proof = original.originalZeroCoverage,
                   staged.sourceRanges.count == 1, let remaining = staged.sourceRanges.first,
                   proof.covers(track: original.source, frames: original.frameCount, ranges: original.sourceRanges),
                   remaining.batchStartSample == 0, remaining.source.sampleCount == staged.frameCount {
                    zero = .init(track: original.source, samples: remaining.source, originalFormat: proof.originalFormat)
                }
                replacement = AudioMediaManifest(id: staged.newMediaID, nativeStoreID: staged.nativeStoreID, source: staged.source,
                    relativePath: relative, sha256: staged.sha256, frameCount: staged.frameCount, sourceRanges: staged.sourceRanges, originalZeroCoverage: zero,
                    privacySampleMap: timing.retaining(staged.retained.map(\.original)),
                    recoveryPCMSuccessor: original.hasRecoveryPCMOrigin)
                if let replacement { _ = try await markers.registerAudioManifest(replacement) }
            }
            if let joint { try await database.publishStagedPrivacyCuts(joint.0, works: joint.1, original: original, replacement: replacement) }
            else { try await database.publishPrivacyMapping(interval, work: work, original: original, replacement: replacement) }
        }
        if joint != nil, original.hasRecoveryPCMOrigin || RegisteredAACPath.journalID(original.relativePath) != nil {
            let saved = try await database.publishedPrivacySuccessor(interval, work: work, originalSHA: original.sha256)
            if let replacement = try await stagedSuccessor(saved, original: original, removing: cuts) {
                guard try Self.digest(relativePath: replacement.relativePath, root: root) == replacement.sha256 else {
                    throw MarkerAudioMediaError.invalidMedia
                }
                try await database.registerAudioPrivacyClock(replacement)
            }
        } else if !full {
            guard let replacement = try await markers.audioManifest(relativePath: relative), replacement.id == work.newID,
                  replacement.frameCount == original.frameCount - erased, replacement.source == original.source,
                  replacement.hasRecoveryPCMOrigin == original.hasRecoveryPCMOrigin,
                  try Self.digest(relativePath: relative, root: root) == replacement.sha256 else { throw MarkerAudioMediaError.invalidMedia }
            try await database.registerAudioPrivacyClock(replacement)
        }
        if let joint, let staging {
            try await retireStagedOriginal(staging, original: original) { prepare, remove in
                try await database.retireStagedPrivacyCuts(joint.0, works: joint.1, original: original, prepareRecovery: prepare, remove: remove)
            }
        } else {
            try await database.retirePrivacyMedia(interval, work: work, original: original) {
                guard !RetracePlaybackGate.shared.isSuppressed else { throw MarkerAudioMediaError.unavailable }
                try Self.leaseOriginal(original, root: root, allowMissing: true).remove()
            }
        }
    }

    /// The first replacement was independently published and can have readers of its own.
    /// Let the later tombstone retire it as an ordinary recording before releasing the original.
    private func reconcileLaterStagedCut(_ cuts: StagedBlankPrivacyCuts, works: [AudioPrivacyMediaWork], original: AudioMediaManifest,
                                         staging: StagedPrivacyOriginal, database: DatabaseManager) async throws {
        let first = cuts.members[0], later = cuts.members[1]
        let earlier = try await database.publishedPrivacySuccessor(first.id, work: works[0], originalSHA: original.sha256)
        let intermediate = try await stagedSuccessor(earlier, original: original, removing: [first.frames])
        let folder = (original.relativePath as NSString).deletingLastPathComponent
        let unused = root.appendingPathComponent(folder).appendingPathComponent(works[1].newID.uuidString.lowercased() + ".m4a")
        var info = stat()
        guard lstat(unused.path, &info) != 0, errno == ENOENT else { throw MarkerAudioMediaError.invalidMedia }

        var followup: AudioPrivacyMediaWork?
        var final = earlier
        if let intermediate {
            guard let remaining = intermediate.privacySampleMap?.frames(in: (later.click.nanos - 300_000_000_000)..<later.click.nanos,
                    boot: later.click.boot, frameCount: intermediate.frameCount) else { throw MarkerAudioMediaError.incompleteCoverage }
            if !remaining.isEmpty {
                let work = try await database.reservePublishedPrivacySuccessor(intermediate.relativePath, interval: later.id)
                try await reconcilePrivacyFile(work, interval: later.id, click: later.click, database: database)
                final = try await database.publishedPrivacySuccessor(later.id, work: work, originalSHA: intermediate.sha256, requireRetired: true)
                followup = work
            }
        }
        if let surviving = try await stagedSuccessor(final, original: original, removing: cuts.removed) {
            guard try Self.digest(relativePath: surviving.relativePath, root: root) == surviving.sha256 else { throw MarkerAudioMediaError.invalidMedia }
        }
        try await retireStagedOriginal(staging, original: original) { [followup, final] prepare, remove in
            try await database.finishLaterStagedCut(cuts, works: works, original: original, earlier: earlier, followup: followup,
                                                    survivor: final, prepareRecovery: prepare, remove: remove)
        }
    }

    private func retireStagedOriginal(_ staging: StagedPrivacyOriginal, original: AudioMediaManifest,
        apply: @Sendable (RecoveryRecording?, @Sendable () throws -> Void) async throws -> Void) async throws {
        switch staging {
        case .blank(let staging):
            try await apply(nil) {
                guard !RetracePlaybackGate.shared.isSuppressed else { throw MarkerAudioMediaError.unavailable }
                try staging.retireOriginalAliases()
            }
        case .recovery(let recording, let originalMissing, _):
            guard !RetracePlaybackGate.shared.isSuppressed else { throw MarkerAudioMediaError.unavailable }
            let lease = try Self.leaseOriginal(original, root: root, allowMissing: originalMissing)
            if lease.hasOriginal {
                try await apply(recording) {}
            }
            try await apply(nil) {
                guard !RetracePlaybackGate.shared.isSuppressed else { throw MarkerAudioMediaError.unavailable }
                try lease.remove()
            }
        }
    }

    /// Independently match the survivor to the source sample clock, including its original playback anchors.
    /// The intermediate manifest can remain as an immutable receipt after its authenticated file was retired.
    private func stagedSuccessor(_ saved: PublishedPrivacySuccessor?, original: AudioMediaManifest,
                                 removing cuts: [Range<Int64>]) async throws -> AudioMediaManifest? {
        guard let originalTiming = original.privacySampleMap,
              original.hasRecoveryPCMOrigin || RegisteredAACPath.journalID(original.relativePath) != nil || original.originalZeroCoverage?.covers(
                  track: original.source, frames: original.frameCount, ranges: original.sourceRanges) == true else {
            throw MarkerAudioMediaError.invalidMedia
        }
        var kept: [Range<Int64>] = [], cursor: Int64 = 0
        for cut in cuts {
            guard cursor <= cut.lowerBound, !cut.isEmpty, cut.upperBound <= original.frameCount else { throw MarkerAudioMediaError.invalidMedia }
            if cursor < cut.lowerBound { kept.append(cursor..<cut.lowerBound) }
            cursor = cut.upperBound
        }
        if cursor < original.frameCount { kept.append(cursor..<original.frameCount) }
        guard let saved else {
            guard kept.isEmpty else { throw MarkerAudioMediaError.incompleteCoverage }
            return nil
        }
        var ranges: [AudioBatchSourceRange] = [], next: Int64 = 0
        for span in kept {
            for mapping in original.sourceRanges {
                let clock = mapping.source, offset = mapping.batchStartSample
                let lower = max(span.lowerBound, offset), upper = min(span.upperBound, offset + clock.sampleCount)
                guard lower < upper else { continue }
                let count = upper - lower
                ranges.append(.init(source: .init(recordingGeneration: clock.recordingGeneration, continuityID: clock.continuityID,
                    startSample: clock.startSample + lower - offset, sampleCount: count, sampleRate: clock.sampleRate,
                    approximateOrigin: clock.approximateOrigin), batchStartSample: next))
                next += count
            }
        }
        guard let manifest = try await markers.audioManifest(relativePath: saved.path), manifest.id == saved.generation,
              manifest.sha256 == saved.sha, manifest.frameCount == saved.frames, manifest.frameCount == next,
              manifest.nativeStoreID == original.nativeStoreID, manifest.source == original.source,
              manifest.hasRecoveryPCMOrigin == original.hasRecoveryPCMOrigin,
              !original.hasRecoveryPCMOrigin || manifest.originalZeroCoverage == nil,
              manifest.sourceRanges == ranges, let timing = originalTiming.retaining(kept), manifest.privacySampleMap == timing else {
            throw MarkerAudioMediaError.invalidMedia
        }
        return manifest
    }

    /// Capture the verified named inode and keep readers drained through the claim and the unlink.
    private static func leaseOriginal(_ manifest: AudioMediaManifest, root: URL, allowMissing: Bool) throws -> PrivacyOriginalLease {
        let parts = manifest.relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (2...8).contains(parts.count), parts.first == "audio", let name = parts.last,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { throw MarkerAudioMediaError.invalidMedia }
        var folder = open(root.resolvingSymlinksInPath().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw MarkerAudioMediaError.unavailable }
        var transferred = false
        defer { if !transferred { Darwin.close(folder) } }
        for part in parts.dropLast() {
            let next = openat(folder, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw MarkerAudioMediaError.invalidMedia }
            Darwin.close(folder); folder = next
        }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        var before = stat()
        if fd < 0, errno == ENOENT, allowMissing {
            transferred = true
            return PrivacyOriginalLease(directory: folder, file: fd, name: name, original: before)
        }
        guard fd >= 0 else { throw MarkerAudioMediaError.invalidMedia }
        defer { if !transferred { Darwin.close(fd) } }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd,&before) == 0, before.st_uid == geteuid(),
              before.st_nlink == 1, (before.st_mode & S_IFMT) == S_IFREG, (1...16 * 1_024 * 1_024).contains(before.st_size),
              try hash(readBytes(file: fd, before: before)) == manifest.sha256 else { throw MarkerAudioMediaError.invalidMedia }
        var named = stat()
        guard fstatat(folder, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == before.st_dev, named.st_ino == before.st_ino, named.st_size == before.st_size,
              named.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec, named.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else {
            throw MarkerAudioMediaError.invalidMedia
        }
        transferred = true
        return PrivacyOriginalLease(directory: folder, file: fd, name: name, original: before)
    }
}
