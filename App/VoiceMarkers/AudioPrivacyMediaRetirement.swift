import Darwin
import Database
import Foundation
import Shared
import Storage

extension MarkerAudioMediaService {
    /// Exclusive source-owner path for a durable, confirmed erasure. Only verified surviving samples are registered.
    func reconcilePrivacyFile(_ work: AudioPrivacyMediaWork, interval: UUID, click: AudioPrivacyInstant,
                              database: DatabaseManager) async throws {
        guard click.nanos >= 300_000_000_000, let original = try await markers.audioManifest(relativePath: work.original),
              original.nativeStoreID == (try await nativeStoreID()), let timing = original.privacySampleMap,
              let cut = timing.frames(in: (click.nanos - 300_000_000_000)..<click.nanos, boot: click.boot,
                                      frameCount: original.frameCount), !cut.isEmpty else { throw MarkerAudioMediaError.incompleteCoverage }
        let root = self.root
        let folder = (work.original as NSString).deletingLastPathComponent
        let relative = folder + "/" + work.newID.uuidString.lowercased() + ".m4a"
        let full = cut.lowerBound == 0 && cut.upperBound == original.frameCount
        if work.stage == "reserved" {
            let bytes = try Self.readBytes(relativePath: original.relativePath, root: root)
            guard Self.hash(bytes) == original.sha256 else { throw MarkerAudioMediaError.invalidMedia }
            var replacement: AudioMediaManifest?
            if full {
                _ = try ExactAudioDecoder.decode(aac: bytes, expectedFrames: original.frameCount)
            } else {
                let staged = try AudioMediaReplacementWriter.stage(original: bytes, manifest: original, removing: cut,
                    newMediaID: work.newID, directory: root.appendingPathComponent(folder), recoverVerifiedPublication: true)
                replacement = AudioMediaManifest(id: staged.newMediaID, nativeStoreID: staged.nativeStoreID, source: staged.source,
                    relativePath: relative, sha256: staged.sha256, frameCount: staged.frameCount, sourceRanges: staged.sourceRanges,
                    privacySampleMap: timing.retaining(staged.retained.map(\.original)))
                if let replacement { _ = try await markers.registerAudioManifest(replacement) }
            }
            try await database.publishPrivacyMapping(interval, work: work, original: original, replacement: replacement)
        }
        if !full {
            guard let replacement = try await markers.audioManifest(relativePath: relative), replacement.id == work.newID,
                  replacement.frameCount == original.frameCount - Int64(cut.count), replacement.source == original.source,
                  try Self.digest(relativePath: relative, root: root) == replacement.sha256 else { throw MarkerAudioMediaError.invalidMedia }
        }
        try await database.retirePrivacyMedia(interval, work: work, original: original) {
            guard !RetracePlaybackGate.shared.isSuppressed else { throw MarkerAudioMediaError.unavailable }
            try Self.unlinkPrivateOriginal(original, root: root)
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
