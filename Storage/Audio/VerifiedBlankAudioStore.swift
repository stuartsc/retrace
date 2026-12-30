import CryptoKit
import Darwin
import Foundation
import Shared

/// Opaque capability for the confirmed-erasure owner. Original bytes are private to the native cutter.
public struct StagedBlankErasure: Sendable {
    public let recording: ProspectiveBlankRecording
    private let storage: VerifiedBlankAudioStore
    public let journalInterval: UUID
    fileprivate init(recording: ProspectiveBlankRecording, storage: VerifiedBlankAudioStore, interval: UUID) {
        self.recording = recording
        self.storage = storage
        self.journalInterval = interval
    }
    public func verifiedOriginal() throws -> Data {
        try storage.erasureBytes(recording, interval: journalInterval)
    }
    /// Called inside the native retirement transaction, after the surviving playback mapping commits.
    public func retireOriginalAliases() throws {
        try storage.removeErasureAliases(recording, interval: journalInterval)
    }
}

/// Prospective blank publication and confirmed-erasure recovery for private capture intents.
struct VerifiedBlankAudioStore: Sendable {
    struct Anchor { let relativePath: String }
    struct PublishedFile: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let createdSeconds: Int
        let createdNanos: Int
        init(_ file: stat) {
            device = file.st_dev
            inode = file.st_ino
            createdSeconds = file.st_birthtimespec.tv_sec
            createdNanos = file.st_birthtimespec.tv_nsec
        }
    }
    /// Process-local ownership of a newly created, unpublished journal.
    struct Begun: Sendable {
        let id: UUID
        let relativePath: String
        fileprivate let jobIdentity: PublishedFile
        fileprivate let journalIdentity: PublishedFile
    }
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
        var erasingInterval: UUID?
        var encodedSize: Int64?
        var publishedFile: PublishedFile?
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
    func begin(relativePath: String, start: Date, end: Date, proof: OriginalZeroAudioCoverage, privacySampleMap: AudioPrivacySampleMap?) throws -> Begun {
        try prepareDirectory()
        let dest = try safePublic(relativePath), id = UUID()
        var info = stat()
        guard lstat(dest.path, &info) != 0 && errno == ENOENT else { throw BlankStorageError.unsafe }
        guard mkdir(job(id).path, 0o700) == 0 else { throw BlankStorageError.unavailable }
        try Self.sync(directory, directory: true)
        try save(.init(id: id, relativePath: relativePath, start: start, end: end, proof: proof, privacySampleMap: privacySampleMap))
        var jobInfo = stat(), journalInfo = stat()
        let privateDir = job(id)
        guard lstat(privateDir.path, &jobInfo) == 0, jobInfo.st_mode & S_IFMT == S_IFDIR,
              lstat(privateDir.appendingPathComponent("intent.json").path, &journalInfo) == 0,
              Self.isOwnedSingleLinkFile(journalInfo) else { throw BlankStorageError.unsafe }
        return .init(id: id, relativePath: relativePath, jobIdentity: PublishedFile(jobInfo), journalIdentity: PublishedFile(journalInfo))
    }

    /// Retire only this process's private failed-encode attempt before falling back to ordinary capture.
    func discardFailedEncoding(_ begun: Begun) throws {
        try Self.realDirectory(directory)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(directory.path, flags)
        guard parent >= 0 else { throw BlankStorageError.unsafe }
        defer { close(parent) }
        let name = begun.id.uuidString
        let dir = openat(parent, name, flags)
        guard dir >= 0 else { throw BlankStorageError.unsafe }
        defer { close(dir) }

        let journal = "intent.json", capture = "capture.m4a"
        var dirInfo = stat(), journalInfo = stat(), captureInfo = stat(), publicInfo = stat()
        guard fstat(dir, &dirInfo) == 0, dirInfo.st_uid == geteuid(), dirInfo.st_mode & 0o077 == 0,
              PublishedFile(dirInfo) == begun.jobIdentity,
              fstatat(dir, journal, &journalInfo, AT_SYMLINK_NOFOLLOW) == 0,
              Self.isOwnedSingleLinkFile(journalInfo), PublishedFile(journalInfo) == begun.journalIdentity
        else { throw BlankStorageError.unsafe }
        let intent = try load(begun.id)
        guard intent.relativePath == begun.relativePath, intent.sha256 == nil, intent.encodedSize == nil,
              intent.publishedFile == nil, intent.erasingInterval == nil, !intent.sharedExtents,
              intent.stagedAllocatedBytes == 0 else { throw BlankStorageError.unsafe }
        let destination = try safePublic(begun.relativePath)
        guard lstat(destination.path, &publicInfo) != 0, errno == ENOENT else { throw BlankStorageError.unsafe }

        let hasCapture = fstatat(dir, capture, &captureInfo, AT_SYMLINK_NOFOLLOW) == 0
        guard hasCapture ? Self.isOwnedSingleLinkFile(captureInfo) : errno == ENOENT else { throw BlankStorageError.unsafe }
        let expectedNames: Set<String> = hasCapture ? [journal, capture] : [journal]
        guard Set(try FileManager.default.contentsOfDirectory(atPath: job(begun.id).path)) == expectedNames,
              Self.unchangedEntry(name, in: parent, original: dirInfo),
              Self.unchangedEntry(journal, in: dir, original: journalInfo),
              !hasCapture || Self.unchangedEntry(capture, in: dir, original: captureInfo)
        else { throw BlankStorageError.unsafe }

        if hasCapture, unlinkat(dir, capture, 0) != 0 { throw BlankStorageError.unavailable }
        // APFS counts entries in a directory's link count. Compare the same
        // pinned directory again after removing its two authorised entries.
        guard fsync(dir) == 0, unlinkat(dir, journal, 0) == 0, fsync(dir) == 0,
              fstat(dir, &dirInfo) == 0, PublishedFile(dirInfo) == begun.jobIdentity,
              Self.unchangedEntry(name, in: parent, original: dirInfo),
              unlinkat(parent, name, AT_REMOVEDIR) == 0, fsync(parent) == 0
        else { throw BlankStorageError.unavailable }
    }

    private static func isOwnedSingleLinkFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1
    }

    private static func unchangedEntry(_ name: String, in dir: Int32, original: stat) -> Bool {
        var info = stat()
        return fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
            info.st_mode == original.st_mode && info.st_uid == original.st_uid &&
            info.st_nlink == original.st_nlink && PublishedFile(info) == PublishedFile(original)
    }

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func provenanceKey(_ proof: OriginalZeroAudioCoverage, hash: String) -> String {
        let scope = proof.samples
        return "\(proof.track.rawValue):\(scope.recordingGeneration):\(scope.continuityID):\(proof.originalFormat.sampleRate):\(proof.originalFormat.channels):\(scope.sampleCount):\(hash)"
    }

    /// Prepare the bytes privately. A crash before the native commit must never create an unowned public pathname.
    func stage(_ id: UUID, anchors: [String: Anchor]) throws -> Pending {
        var intent = try load(id)
        guard intent.erasingInterval == nil else { throw BlankStorageError.privacyPending }
        let captured = media(id), (data, metadata) = try Self.bytes(captured)
        guard try ExactAudioDecoder.hasDigitalZeroPCM(data, expectedFrames: intent.proof.samples.sampleCount) else { throw BlankStorageError.containsSignal }
        let hash = Self.digest(data)
        if let expected = intent.sha256, expected != hash { throw BlankStorageError.unsafe }
        let key = provenanceKey(intent.proof, hash: hash)
        intent.sha256 = hash
        intent.encodedSize = Int64(data.count)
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
        var intent = try load(value.id)
        guard intent.erasingInterval == nil, let hash = intent.sha256, hash == value.sha256, intent.proof == value.proof, intent.relativePath == value.relativePath else {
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
            } else if errno != ENOENT || intent.publishedFile != PublishedFile(existing) { throw BlankStorageError.unsafe }
        } else {
            guard errno == ENOENT, Self.digest(try Self.bytes(staged).0) == hash,
                  linkat(AT_FDCWD, staged.path, dir, target.lastPathComponent, 0) == 0 else { throw BlankStorageError.unavailable }
        }
        var linked = stat(), privateSource = stat()
        guard fstatat(dir, target.lastPathComponent, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              intent.publishedFile.map({ $0 == PublishedFile(linked) }) ?? true else { throw BlankStorageError.unsafe }
        if intent.publishedFile == nil {
            guard lstat(staged.path, &privateSource) == 0, PublishedFile(privateSource) == PublishedFile(linked) else { throw BlankStorageError.unsafe }
        }
        guard fsync(dir) == 0 else { throw BlankStorageError.unavailable }
        if intent.publishedFile == nil {
            intent.publishedFile = PublishedFile(linked)
            try save(intent)
        }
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
            guard let id = UUID(uuidString: entry.lastPathComponent), let intent = try? load(id), intent.erasingInterval == nil, let dest = try? safePublic(intent.relativePath) else { continue }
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
    /// Recovery requires the native owner to publish the same protected media mapping as an ordinary recording.
    /// The private intent stays durable during an unlink and is retired only after the native commit returns.
    func erasePending(from start: Date, to end: Date, clock: AudioPrivacyInstant?, interval: UUID?,
                      reconcile: (@Sendable (StagedBlankErasure) async throws -> Void)?) async throws {
        guard start < end else { throw BlankStorageError.unsafe }
        var exists = stat()
        if lstat(directory.path, &exists) != 0 {
            guard errno == ENOENT else { throw BlankStorageError.unsafe }
            return
        }
        try Self.realDirectory(directory)
        guard let items = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [], options: [.skipsSubdirectoryDescendants]) else {
            throw BlankStorageError.unavailable
        }
        var outstanding = false
        while let entry = items.nextObject() as? URL {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: entry.lastPathComponent) else { throw BlankStorageError.unsafe }
            guard var intent = try? load(id) else {
                try Self.realDirectory(job(id))
                if rmdir(job(id).path) != 0 { outstanding = true }
                continue
            }
            guard let clock, clock.date == end, clock.nanos >= 300_000_000_000, let timing = intent.privacySampleMap,
                  let cut = timing.frames(in: (clock.nanos - 300_000_000_000)..<clock.nanos, boot: clock.boot, frameCount: intent.proof.samples.sampleCount) else {
                // Civil dates alone cannot rule out an intersection across a clock change.
                outstanding = true
                continue
            }
            guard !cut.isEmpty else { continue }
            do {
                guard let interval, let reconcile,
                      intent.proof.covers(track: intent.proof.track, frames: intent.proof.samples.sampleCount,
                                          ranges: [.init(source: intent.proof.samples, batchStartSample: 0)]) else {
                    throw BlankStorageError.privacyPending
                }
                if intent.erasingInterval == nil {
                    if intent.sha256 == nil || intent.encodedSize == nil {
                        // The encoder may have finished just before the digest was durably stored.
                        _ = try stage(id, anchors: [:])
                        intent = try load(id)
                    }
                    intent.erasingInterval = interval
                    try save(intent)
                }
                guard let digest = intent.sha256, let byteCount = intent.encodedSize, byteCount > 0 else { throw BlankStorageError.privacyPending }
                let value = Pending(id: id, relativePath: intent.relativePath, bytes: byteCount, start: intent.start, end: intent.end,
                                    proof: intent.proof, sha256: digest, privacySampleMap: timing)
                try await reconcile(.init(recording: value, storage: self, interval: intent.erasingInterval ?? interval))
                let names = try FileManager.default.contentsOfDirectory(atPath: job(id).path)
                guard names == ["intent.json"], unlink(job(id).appendingPathComponent("intent.json").path) == 0 else { throw BlankStorageError.unsafe }
                try Self.sync(job(id), directory: true)
                guard rmdir(job(id).path) == 0 else { throw BlankStorageError.unavailable }
            } catch is CancellationError { throw CancellationError() }
            catch { outstanding = true }
        }
        try Self.sync(directory, directory: true)
        if outstanding { throw BlankStorageError.privacyPending }
    }

    fileprivate func erasureBytes(_ recording: Pending, interval: UUID) throws -> Data {
        let intent = try load(recording.id)
        guard intent.erasingInterval == interval, intent.sha256 == recording.sha256, intent.proof == recording.proof else { throw BlankStorageError.unsafe }
        // The private capture can be gone after an interrupted retirement. Only the published native mapping can authorise finishing that case.
        let privateSource = media(recording.id)
        var sources = [privateSource]
        if intent.sharedExtents { sources.append(job(recording.id).appendingPathComponent("clone.m4a")) }
        let publicFile = try safePublic(intent.relativePath)
        if intent.publishedFile != nil { sources.append(publicFile) }
        for source in sources {
            var named = stat()
            if lstat(source.path, &named) != 0 {
                guard errno == ENOENT else { throw BlankStorageError.unsafe }
                continue
            }
            let (original, opened) = try Self.bytes(source)
            guard source != publicFile || intent.publishedFile == PublishedFile(opened),
                  original.count == recording.bytes, Self.digest(original) == recording.sha256,
                  try ExactAudioDecoder.hasDigitalZeroPCM(original, expectedFrames: recording.proof.samples.sampleCount) else {
                throw BlankStorageError.unsafe
            }
            return original
        }
        throw BlankStorageError.unavailable
    }

    fileprivate func removeErasureAliases(_ recording: Pending, interval: UUID) throws {
        let intent = try load(recording.id)
        guard intent.erasingInterval == interval, intent.sha256 == recording.sha256, intent.proof == recording.proof else { throw BlankStorageError.unsafe }
        let privateFolder = job(recording.id)
        let publicURL = try safePublic(intent.relativePath)
        let names = [media(recording.id), privateFolder.appendingPathComponent("clone.m4a"), publicURL]
        struct File {
            let url: URL
            let fd: Int32
            let info: stat
        }
        var files = [File]()
        defer { for file in files { close(file.fd) } }
        for name in names {
            let fd = open(name.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0 {
                guard errno == ENOENT else { throw BlankStorageError.unsafe }
                continue
            }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_size > 0, info.st_size <= Self.maximumBytes else {
                close(fd); throw BlankStorageError.unsafe
            }
            let sameInode = files.contains { $0.info.st_dev == info.st_dev && $0.info.st_ino == info.st_ino }
            guard sameInode || flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw BlankStorageError.unsafe }
            files.append(.init(url: name, fd: fd, info: info))
            let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(info.st_size) + 1) ?? Data()
            guard bytes.count == info.st_size, Self.digest(bytes) == recording.sha256 else { throw BlankStorageError.unsafe }
        }
        // Unknown hardlinks or readers retain all known references for the next reconciliation.
        for file in files {
            let count = files.filter { $0.info.st_dev == file.info.st_dev && $0.info.st_ino == file.info.st_ino }.count
            guard Int(file.info.st_nlink) == count else { throw BlankStorageError.unsafe }
        }
        func unlinkHeld(_ file: File) throws {
            var named = stat()
            guard lstat(file.url.path, &named) == 0, named.st_dev == file.info.st_dev, named.st_ino == file.info.st_ino,
                  named.st_size == file.info.st_size, unlink(file.url.path) == 0 else { throw BlankStorageError.unsafe }
        }
        if let published = files.first(where: { $0.url == publicURL }) {
            // Independent observations can have byte-identical silent AACs. Only the exclusive link
            // made by publishRegistered belongs to this intent, even if another inode hashes identically.
            let source = intent.sharedExtents ? privateFolder.appendingPathComponent("clone.m4a") : media(recording.id)
            let identity = PublishedFile(published.info)
            if let original = files.first(where: { $0.url == source }) {
                guard PublishedFile(original.info) == identity else { throw BlankStorageError.unsafe }
            } else {
                // A crash in ordinary post-registration cleanup may already have removed both private names.
                guard intent.publishedFile == identity else { throw BlankStorageError.unsafe }
            }
            try unlinkHeld(published)
        }
        // After a crash the public entry is either still provable against its private source, or durably absent.
        try Self.sync(publicURL.deletingLastPathComponent(), directory: true)
        for file in files where file.url != publicURL { try unlinkHeld(file) }
        try Self.sync(privateFolder, directory: true)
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
        guard intent.erasingInterval == nil else { throw BlankStorageError.privacyPending }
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
