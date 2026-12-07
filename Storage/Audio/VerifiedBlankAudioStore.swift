import CryptoKit
import Darwin
import Foundation
import Shared

/// Publication for new, proven-zero capture only. Public paths are append-only.
struct VerifiedBlankAudioStore {
    struct Anchor { let relativePath: String }
    struct Intent: Codable {
        var version = 1
        let id: UUID
        let relativePath: String
        let start: Date
        let end: Date
        let proof: OriginalZeroAudioCoverage
        var privacySampleMap: AudioPrivacySampleMap?
        var sha256: String?
        var sharedExtents = false
        var stagedAllocatedBytes: Int64 = 0
    }
    typealias Pending = ProspectiveBlankRecording
    let root: URL
    private var directory: URL { root.appendingPathComponent(".retrace-blank-staging", isDirectory: true) }
    private func job(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }
    func media(_ id: UUID) -> URL { job(id).appendingPathComponent("capture.m4a") }
    private static let maximumBytes = 16 * 1024 * 1024

    private static func realDirectory(_ url: URL) throws {
        var stat = Darwin.stat()
        guard lstat(url.path, &stat) == 0, stat.st_mode & S_IFMT == S_IFDIR,
              stat.st_uid == geteuid(), stat.st_mode & 0o077 == 0 else { throw BlankStorageError.unsafe }
    }
    private func prepareDirectory() throws {
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else { throw BlankStorageError.unsafe }
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw BlankStorageError.unavailable }
        try Self.realDirectory(directory)
    }
    private func safePublic(_ relative: String) throws -> URL {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        let asciiDigits: (Substring) -> Bool = { $0.utf8.allSatisfy { (48...57).contains($0) } }
        guard parts.count == 5, parts[0] == "audio", parts[1].count == 4, parts[2].count == 2, parts[3].count == 2,
              parts[1...3].allSatisfy(asciiDigits), parts[4].hasPrefix("batch_"), parts[4].hasSuffix(".m4a"),
              parts[4].utf8.count <= 170, parts[4].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0) }) else {
            throw BlankStorageError.unsafe
        }
        let url = root.appendingPathComponent(relative)
        guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path else {
            throw BlankStorageError.unsafe
        }
        return url
    }
    private static func bytes(_ url: URL, maximum: Int = maximumBytes) throws -> (Data, stat) {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw BlankStorageError.unavailable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_uid == geteuid(),
              before.st_size > 0, before.st_size <= maximum else { throw BlankStorageError.unsafe }
        let data = try file.readToEnd() ?? Data()
        guard fstat(descriptor, &after) == 0, before.st_size == data.count, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw BlankStorageError.unsafe }
        return (data, before)
    }
    private static func sync(_ url: URL, directory: Bool = false) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw BlankStorageError.unavailable }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw BlankStorageError.unavailable }
    }
    private func save(_ intent: Intent) throws {
        let dir = job(intent.id)
        let file = dir.appendingPathComponent("intent.json")
        try JSONEncoder().encode(intent).write(to: file, options: .atomic)
        try Self.sync(file); try Self.sync(dir, directory: true)
    }
    private func load(_ id: UUID) throws -> Intent {
        try Self.realDirectory(directory); try Self.realDirectory(job(id))
        let data = try Self.bytes(job(id).appendingPathComponent("intent.json"), maximum: 128 * 1024).0
        let intent = try JSONDecoder().decode(Intent.self, from: data)
        guard intent.version == 1, intent.id == id, intent.proof.samples.isValid, intent.proof.track.isNativeCaptureTrack,
              intent.proof.originalFormat.isValid, intent.start <= intent.end else { throw BlankStorageError.unsafe }
        _ = try safePublic(intent.relativePath)
        return intent
    }
    /// Call only before the raw recording has a row or a registered media path.
    func begin(relativePath: String, start: Date, end: Date, proof: OriginalZeroAudioCoverage, privacySampleMap: AudioPrivacySampleMap?) throws -> UUID {
        try prepareDirectory()
        let dest = try safePublic(relativePath), id = UUID()
        var info = stat()
        guard lstat(dest.path, &info) != 0 && errno == ENOENT else { throw BlankStorageError.unsafe }
        guard mkdir(job(id).path, 0o700) == 0 else { throw BlankStorageError.unavailable }
        try Self.sync(directory, directory: true)
        try save(.init(id: id, relativePath: relativePath, start: start, end: end, proof: proof, privacySampleMap: privacySampleMap))
        return id
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func provenanceKey(_ proof: OriginalZeroAudioCoverage, hash: String) -> String {
        let scope = proof.samples
        return "\(proof.track.rawValue):\(scope.recordingGeneration):\(scope.continuityID):\(proof.originalFormat.sampleRate):\(proof.originalFormat.channels):\(scope.sampleCount):\(hash)"
    }

    /// Prepare the bytes privately. A crash before the native commit must never create an unowned public pathname.
    func stage(_ id: UUID, anchors: [String: Anchor]) throws -> Pending {
        var intent = try load(id)
        let captured = media(id), (data, metadata) = try Self.bytes(captured)
        guard try ExactAudioDecoder.hasDigitalZeroPCM(data, expectedFrames: intent.proof.samples.sampleCount) else { throw BlankStorageError.containsSignal }
        let hash = Self.digest(data)
        if let expected = intent.sha256, expected != hash { throw BlankStorageError.unsafe }
        let key = provenanceKey(intent.proof, hash: hash)
        intent.sha256 = hash
        intent.stagedAllocatedBytes = Int64(metadata.st_blocks) * 512
        try Self.sync(captured)
        let cloned = job(id).appendingPathComponent("clone.m4a")
        func matchesClone() -> Bool {
            guard let copy = try? Self.bytes(cloned) else { return false }
            return copy.1.st_ino != metadata.st_ino && copy.0 == data
        }
        if !intent.sharedExtents, let anchor = anchors[key], let source = try? safePublic(anchor.relativePath) {
            let fd = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            if fd >= 0 {
                defer { close(fd) }
                let privateDir = open(job(id).path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if privateDir >= 0 {
                    defer { close(privateDir) }
                    var old = stat()
                    if fstat(fd, &old) == 0, old.st_mode & S_IFMT == S_IFREG, old.st_uid == geteuid(),
                       old.st_size == metadata.st_size, fclonefileat(fd, privateDir, "clone.m4a", 0) == 0, matchesClone() {
                        intent.sharedExtents = true
                    }
                }
            }
        }
        if intent.sharedExtents {
            guard matchesClone() else { throw BlankStorageError.unsafe }
            try Self.sync(cloned)
        }
        try save(intent)
        return .init(id: id, relativePath: intent.relativePath, bytes: Int64(data.count), start: intent.start, end: intent.end,
                     proof: intent.proof, sha256: hash, privacySampleMap: intent.privacySampleMap)
    }

    /// Native commit precedes this exclusive link. A resumed link must still name the exact originally published inode.
    func publishRegistered(_ value: Pending, anchors: inout [String: Anchor]) throws {
        let intent = try load(value.id)
        guard let hash = intent.sha256, hash == value.sha256, intent.proof == value.proof, intent.relativePath == value.relativePath else {
            throw BlankStorageError.unsafe
        }
        let target = try safePublic(intent.relativePath)
        let dir = open(target.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw BlankStorageError.unsafe }
        defer { close(dir) }
        let staged = intent.sharedExtents ? job(value.id).appendingPathComponent("clone.m4a") : media(value.id)
        var existing = stat()
        if fstatat(dir, target.lastPathComponent, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            let (already, info) = try Self.bytes(target)
            guard info.st_dev == existing.st_dev, info.st_ino == existing.st_ino, Self.digest(already) == hash else { throw BlankStorageError.unsafe }
            var privateFile = stat()
            if lstat(staged.path, &privateFile) == 0 {
                guard privateFile.st_dev == existing.st_dev, privateFile.st_ino == existing.st_ino else { throw BlankStorageError.unsafe }
            } else if errno != ENOENT { throw BlankStorageError.unsafe }
        } else {
            guard errno == ENOENT, Self.digest(try Self.bytes(staged).0) == hash,
                  linkat(AT_FDCWD, staged.path, dir, target.lastPathComponent, 0) == 0 else { throw BlankStorageError.unavailable }
        }
        guard fsync(dir) == 0 else { throw BlankStorageError.unavailable }
        let key = provenanceKey(intent.proof, hash: hash)
        if anchors.count >= 64, anchors[key] == nil { anchors.removeAll(keepingCapacity: true) }
        anchors[key] = .init(relativePath: intent.relativePath)
    }
    /// Emits only journalled captures with verified published bytes. Partially
    /// written or renamed files stay available for recovery inspection.
    func pending(anchors: [String: Anchor], limit: Int = 16) -> [Pending] {
        guard (1...32).contains(limit), (try? Self.realDirectory(directory)) != nil,
              let iterator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return [] }
        var output = [Pending]()
        var examined = 0
        for case let entry as URL in iterator {
            if output.count == limit || examined >= 64 { break }
            examined += 1
            guard let id = UUID(uuidString: entry.lastPathComponent), let intent = try? load(id), let dest = try? safePublic(intent.relativePath) else { continue }
            var known = stat()
            if lstat(dest.path, &known) != 0 && errno == ENOENT {
                // A crash may follow the encoder or verified journal fsync but precede the public link.
                if let recovered = try? stage(id, anchors: anchors) { output.append(recovered) }
                continue
            }
            guard let hash = intent.sha256,
                  let (data, _) = try? Self.bytes(dest), Self.digest(data) == hash,
                  (try? ExactAudioDecoder.hasDigitalZeroPCM(data, expectedFrames: intent.proof.samples.sampleCount)) == true else { continue }
            output.append(.init(id: id, relativePath: intent.relativePath, bytes: Int64(data.count), start: intent.start, end: intent.end, proof: intent.proof, sha256: hash, privacySampleMap: intent.privacySampleMap))
        }
        return output
    }
    /// Called only for a confirmed interval after capture is joined. An undecodable
    /// journal blocks the erasure receipt. Public links are handled by the privacy owner.
    func erasePending(from start: Date, to end: Date, clock: AudioPrivacyInstant?) throws {
        guard start < end else { throw BlankStorageError.unsafe }
        var state = stat()
        if lstat(directory.path, &state) != 0 {
            guard errno == ENOENT else { throw BlankStorageError.unsafe }
            return
        }
        try Self.realDirectory(directory)
        guard let items = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [], options: [.skipsSubdirectoryDescendants]) else {
            throw BlankStorageError.unavailable
        }
        var outstanding = false
        for case let entry as URL in items {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: entry.lastPathComponent) else { throw BlankStorageError.unsafe }
            guard let intent = try? load(id) else {
                // A crash after unlinking the final intent may leave a private empty directory.
                try Self.realDirectory(job(id))
                if rmdir(job(id).path) != 0 { outstanding = true }
                continue
            }
            let wallIntersects = intent.start < end && start < intent.end
            guard let clock, clock.date == end, clock.nanos >= 300_000_000_000, let timing = intent.privacySampleMap,
                  let cut = timing.frames(in: (clock.nanos - 300_000_000_000)..<clock.nanos, boot: clock.boot, frameCount: intent.proof.samples.sampleCount) else {
                if wallIntersects { outstanding = true }
                continue
            }
            guard !cut.isEmpty else { continue }
            // Nothing from an intersecting capture may be retired on timestamps or raw zero alone.
            // Straddlers and incomplete AAC survive for exact replacement and anchor publication.
            guard cut == 0..<intent.proof.samples.sampleCount, let digest = intent.sha256,
                  let captured = try? Self.bytes(media(id)).0, Self.digest(captured) == digest,
                  (try? ExactAudioDecoder.hasDigitalZeroPCM(captured, expectedFrames: intent.proof.samples.sampleCount)) == true else {
                outstanding = true
                continue
            }
            let dir = open(job(id).path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard dir >= 0 else { throw BlankStorageError.unavailable }
            defer { close(dir) }
            for name in ["clone.m4a", "capture.m4a", "intent.json"] {
                var item = stat()
                if fstatat(dir, name, &item, AT_SYMLINK_NOFOLLOW) != 0 {
                    guard errno == ENOENT else { throw BlankStorageError.unsafe }
                    continue
                }
                guard item.st_mode & S_IFMT == S_IFREG, item.st_uid == geteuid(), unlinkat(dir, name, 0) == 0 else {
                    throw BlankStorageError.unsafe
                }
            }
            guard fsync(dir) == 0, rmdir(job(id).path) == 0 else { throw BlankStorageError.unavailable }
        }
        try Self.sync(directory, directory: true)
        if outstanding { throw BlankStorageError.privacyPending }
    }

    private func available() -> Int64? {
        var fs = statfs()
        guard statfs(directory.path, &fs) == 0, let blocks = Int64(exactly: fs.f_bavail) else { return nil }
        let amount = blocks.multipliedReportingOverflow(by: Int64(fs.f_bsize))
        return amount.overflow ? nil : amount.partialValue
    }
    /// After the recording and its manifest commit, retire only private names.
    func finish(_ value: Pending) throws -> VerifiedBlankStorageReceipt {
        let intent = try load(value.id)
        let dest = try safePublic(intent.relativePath), final = try Self.bytes(dest)
        guard intent.relativePath == value.relativePath, intent.sha256 == Self.digest(final.0) else { throw BlankStorageError.unsafe }
        let privateDir = job(value.id), before = available()
        let dir = open(privateDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw BlankStorageError.unsafe }
        defer { close(dir) }
        var stagingRemoved = false
        for name in ["capture.m4a", "clone.m4a"] {
            var inode = stat()
            if fstatat(dir, name, &inode, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw BlankStorageError.unavailable }
                continue
            }
            guard inode.st_mode & S_IFMT == S_IFREG, inode.st_uid == geteuid(),
                  Self.digest(try Self.bytes(privateDir.appendingPathComponent(name)).0) == intent.sha256,
                  unlinkat(dir, name, 0) == 0 else { throw BlankStorageError.unsafe }
            if name == "capture.m4a" { stagingRemoved = true }
        }
        guard fsync(dir) == 0, unlinkat(dir, "intent.json", 0) == 0, fsync(dir) == 0,
              rmdir(privateDir.path) == 0 else { throw BlankStorageError.unavailable }
        try Self.sync(directory, directory: true)
        let after = available()
        return .init(sharedExtents: intent.sharedExtents, stagingAllocatedBytes: intent.sharedExtents && stagingRemoved ? intent.stagedAllocatedBytes : 0,
                     observedVolumeFreeChange: before.flatMap { old in after.map { $0 - old } })
    }

    enum BlankStorageError: Error { case unsafe, unavailable, containsSignal, privacyPending }
}
