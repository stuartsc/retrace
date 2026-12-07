import Darwin
import Database
import Foundation
import Shared
import Storage

extension MarkerAudioMediaService {
    /// Exclusive source-owner path for a durable, confirmed erasure. Only verified surviving samples are registered.
    func reconcilePrivacyFile(_ work: AudioPrivacyMediaWork, interval: UUID, click: AudioPrivacyInstant,
                              database: DatabaseManager) async throws {
        guard let original = try await markers.audioManifest(relativePath: work.original) else { throw MarkerAudioMediaError.incompleteCoverage }
        try await reconcilePrivacyFile(work, interval: interval, click: click, original: original, staging: nil, database: database)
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
        let work = try await database.reserveStagedBlankErasure(interval, captureID: capture.id, original: original)
        try await reconcilePrivacyFile(work, interval: interval, click: click, original: original, staging: staging, database: database)
    }

    private func reconcilePrivacyFile(_ work: AudioPrivacyMediaWork, interval: UUID, click: AudioPrivacyInstant,
                                      original: AudioMediaManifest, staging: StagedBlankErasure?, database: DatabaseManager) async throws {
        guard click == (try await database.privacyMediaClock(interval)), click.nanos >= 300_000_000_000, original.nativeStoreID == (try await nativeStoreID()), let timing = original.privacySampleMap,
              let cut = timing.frames(in: (click.nanos - 300_000_000_000)..<click.nanos, boot: click.boot,
                                      frameCount: original.frameCount), !cut.isEmpty else { throw MarkerAudioMediaError.incompleteCoverage }
        let root = self.root
        let folder = (work.original as NSString).deletingLastPathComponent
        let relative = folder + "/" + work.newID.uuidString.lowercased() + ".m4a"
        let full = cut.lowerBound == 0 && cut.upperBound == original.frameCount
        if work.stage == "reserved" {
            let bytes = try staging?.verifiedOriginal() ?? Self.readBytes(relativePath: original.relativePath, root: root)
            guard Self.hash(bytes) == original.sha256 else { throw MarkerAudioMediaError.invalidMedia }
            var replacement: AudioMediaManifest?
            if full {
                _ = try ExactAudioDecoder.decode(aac: bytes, expectedFrames: original.frameCount)
            } else {
                let staged = try AudioMediaReplacementWriter.stage(original: bytes, manifest: original, removing: cut,
                    newMediaID: work.newID, directory: root.appendingPathComponent(folder), recoverVerifiedPublication: true)
                var zero: OriginalZeroAudioCoverage?
                if let proof = original.originalZeroCoverage, staged.sourceRanges.count == 1, let remaining = staged.sourceRanges.first,
                   proof.covers(track: original.source, frames: original.frameCount, ranges: original.sourceRanges),
                   remaining.batchStartSample == 0, remaining.source.sampleCount == staged.frameCount {
                    zero = .init(track: original.source, samples: remaining.source, originalFormat: proof.originalFormat)
                }
                replacement = AudioMediaManifest(id: staged.newMediaID, nativeStoreID: staged.nativeStoreID, source: staged.source,
                    relativePath: relative, sha256: staged.sha256, frameCount: staged.frameCount, sourceRanges: staged.sourceRanges, originalZeroCoverage: zero,
                    privacySampleMap: timing.retaining(staged.retained.map(\.original)))
                if let replacement { _ = try await markers.registerAudioManifest(replacement) }
            }
            try await database.publishPrivacyMapping(interval, work: work, original: original, replacement: replacement)
        }
        if !full {
            guard let replacement = try await markers.audioManifest(relativePath: relative), replacement.id == work.newID,
                  replacement.frameCount == original.frameCount - Int64(cut.count), replacement.source == original.source,
                  try Self.digest(relativePath: relative, root: root) == replacement.sha256 else { throw MarkerAudioMediaError.invalidMedia }
            try await database.registerAudioPrivacyClock(replacement)
        }
        try await database.retirePrivacyMedia(interval, work: work, original: original) {
            guard !RetracePlaybackGate.shared.isSuppressed else { throw MarkerAudioMediaError.unavailable }
            if let staging { try staging.retireOriginalAliases() }
            else { try Self.unlinkPrivateOriginal(original, root: root) }
        }
    }

    private static func unlinkPrivateOriginal(_ manifest: AudioMediaManifest, root: URL) throws {
        let parts = manifest.relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (2...8).contains(parts.count), parts.first == "audio", let name = parts.last,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else { throw MarkerAudioMediaError.invalidMedia }
        var folder = open(root.resolvingSymlinksInPath().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw MarkerAudioMediaError.unavailable }
        defer { Darwin.close(folder) }
        for part in parts.dropLast() {
            let next = openat(folder, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw MarkerAudioMediaError.invalidMedia }
            Darwin.close(folder); folder = next
        }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            guard fsync(folder) == 0 else { throw MarkerAudioMediaError.unavailable }
            return // A published mapping can outlive unlink if the SQL transaction was interrupted.
        }
        guard fd >= 0 else { throw MarkerAudioMediaError.invalidMedia }
        defer { Darwin.close(fd) }
        var before = stat(), named = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd,&before) == 0, before.st_uid == geteuid(),
              before.st_nlink == 1, (before.st_mode & S_IFMT) == S_IFREG,
              try hash(readBytes(file: fd, before: before)) == manifest.sha256,
              fstatat(folder,name,&named,AT_SYMLINK_NOFOLLOW) == 0, named.st_dev == before.st_dev, named.st_ino == before.st_ino,
              named.st_size == before.st_size, named.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              named.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              unlinkat(folder,name,0) == 0, fsync(folder) == 0 else { throw MarkerAudioMediaError.invalidMedia }
    }
}
