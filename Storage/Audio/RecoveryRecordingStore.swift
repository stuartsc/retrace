import CryptoKit
import Darwin
import Foundation
import Shared

/// Journal native saves until both their raw recording and its playback identity
/// are committed. Replay follows only journal entries and moves the single original.
struct RecoveryRecordingStore {
    let root: URL
    static let directory = ".retrace-pcm-staging"
    private static let folderFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let maxMetadata = 1_048_576
    static let stagedAACFilename = "original.m4a"
    #if DEBUG
    @TaskLocal static var failAACSyncForTesting = false
    #endif

    enum Failure: Error { case unsafe, unavailable }

    struct AACFormatRejection: Error {
        let original: Error
    }

    struct Entry: Codable {
        let recording: RecoveryRecording
        let commitment: String
    }

    private func withJournal<T>(create: Bool, _ body: (Int32) throws -> T) throws -> T? {
        let audio = try openAudio(ifMissing: !create)
        guard audio >= 0 else { return nil }
        defer { close(audio) }
        if create {
            if mkdirat(audio, Self.directory, 0o700) == 0 {
                guard fsync(audio) == 0 else { throw Failure.unavailable }
            } else if errno != EEXIST { throw Failure.unavailable }
        }
        let dir = openat(audio, Self.directory, Self.folderFlags)
        if dir < 0, !create, errno == ENOENT { return nil }
        guard dir >= 0 else { throw Failure.unsafe }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw Failure.unsafe }
        return try body(dir)
    }

    private func openAudio(ifMissing allowMissing: Bool) throws -> Int32 {
        let base = open(root.resolvingSymlinksInPath().path, Self.folderFlags)
        guard base >= 0 else { throw Failure.unavailable }
        defer { close(base) }
        let audio = openat(base, "audio", Self.folderFlags)
        if audio < 0, allowMissing, errno == ENOENT { return -1 }
        guard audio >= 0 else { throw Failure.unsafe }
        return audio
    }

    private func contents(_ name: String, in dir: Int32, limit: Int, synchronize: Bool = false,
                          validate: (Data) throws -> Void = { _ in }) throws -> (bytes: Data, version: stat) {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= limit else { throw Failure.unsafe }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try file.read(upToCount: Int(info.st_size) + 1), bytes.count == info.st_size else {
            throw Failure.unsafe
        }
        try validate(bytes)
        guard matches(info, name: name, in: dir) else { throw Failure.unsafe }
        if synchronize { try file.synchronize() }
        return (bytes, info)
    }

    private func matches(_ version: stat, name: String, in dir: Int32, afterRename: Bool = false) -> Bool {
        var current = stat()
        return fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            current.st_dev == version.st_dev && current.st_ino == version.st_ino &&
            current.st_mode == version.st_mode && current.st_nlink == 1 && current.st_size == version.st_size &&
            current.st_mtimespec.tv_sec == version.st_mtimespec.tv_sec &&
            current.st_mtimespec.tv_nsec == version.st_mtimespec.tv_nsec &&
            (afterRename || (current.st_ctimespec.tv_sec == version.st_ctimespec.tv_sec &&
                             current.st_ctimespec.tv_nsec == version.st_ctimespec.tv_nsec))
    }

    private func load(_ id: UUID, in dir: Int32, synchronize: Bool = false) throws -> RecoveryRecording {
        let data = try contents(id.uuidString, in: dir, limit: Self.maxMetadata, synchronize: synchronize).bytes
        let entry = try JSONDecoder().decode(Entry.self, from: data)
        guard entry.recording.id == id, entry.recording.isValid, entry.commitment.utf8.count == 64,
              entry.recording.commitment == entry.commitment else { throw Failure.unsafe }
        return entry.recording
    }

    func contains(_ relativePath: String) throws -> Bool {
        try stagedRecording(relativePath) != nil
    }

    /// Resolve only the named journal entry. Registration must check its
    /// original track and clock before publishing an immutable manifest.
    func stagedRecording(_ relativePath: String) throws -> RecoveryRecording? {
        let id: UUID
        if let aacID = RegisteredAACPath.journalID(relativePath) {
            id = aacID
        } else {
            guard AudioRecoveryPath.isRecording(relativePath),
                  let name = relativePath.split(separator: "/").last,
                  let wavID = UUID(uuidString: String(name.split(separator: "_")[3])) else { return nil }
            id = wavID
        }
        return try withJournal(create: false) { dir -> RecoveryRecording? in
            var info = stat()
            if fstatat(dir, id.uuidString, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return nil }
            let value = try load(id, in: dir)
            guard value.relativePath == relativePath else { throw Failure.unsafe }
            return value
        } ?? nil
    }

    private func entryData(_ value: RecoveryRecording) throws -> Data {
        guard value.isValid else { throw Failure.unsafe }
        let data = try JSONEncoder().encode(Entry(recording: value, commitment: value.commitment))
        guard data.count <= Self.maxMetadata else { throw Failure.unsafe }
        return data
    }

    func begin(_ value: RecoveryRecording) throws {
        let data = try entryData(value)
        _ = try withJournal(create: true) { dir in
            let name = value.id.uuidString
            let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.unavailable }
            defer { close(fd) }
            do {
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                try file.write(contentsOf: data)
                try file.synchronize()
                guard fsync(dir) == 0, try load(value.id, in: dir) == value else { throw Failure.unsafe }
            } catch {
                unlinkat(dir, name, 0)
                throw error
            }
        }
    }

    /// Called on a joined capture owner after durable registration, or after a
    /// conclusive local I/O failure before the first public link was created.
    func finish(_ value: RecoveryRecording) throws {
        _ = try withJournal(create: false) { dir in
            guard try load(value.id, in: dir) == value else { throw Failure.unsafe }
            guard unlinkat(dir, value.id.uuidString, 0) == 0, fsync(dir) == 0 else { throw Failure.unavailable }
        }
    }

    static func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func withRecordingDirectory<T>(_ relativePath: String, _ body: (Int32, String) throws -> T) throws -> T {
        let components = relativePath.split(separator: "/").dropFirst()
        var dir = try openAudio(ifMissing: false)
        defer { close(dir) }
        for component in components.dropLast() {
            let next = openat(dir, String(component), Self.folderFlags)
            guard next >= 0 else { throw Failure.unsafe }
            close(dir)
            dir = next
        }
        guard let last = components.last else { throw Failure.unsafe }
        return try body(dir, String(last))
    }

    private func openAACStage(_ name: String, in dir: Int32) throws -> Int32 {
        let stage = openat(dir, name, Self.folderFlags)
        if stage < 0, errno == ENOENT { return -1 }
        guard stage >= 0 else { throw Failure.unsafe }
        var info = stat()
        guard fstat(stage, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(stage)
            throw Failure.unsafe
        }
        return stage
    }

    static let stagedReceipt = "identity.json"
    static func stageName(_ id: UUID) -> String { ".aac-" + id.uuidString }

    private func writeExclusive(_ bytes: Data, name: String, directory: Int32) throws -> stat {
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try file.write(contentsOf: bytes)
        #if DEBUG
        if name == Self.stagedAACFilename, Self.failAACSyncForTesting {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        #endif
        try file.synchronize()
        var version = stat()
        guard fstat(fd, &version) == 0, version.st_size == bytes.count,
              matches(version, name: name, in: directory) else { throw Failure.unsafe }
        return version
    }

    /// The only recording written to disk is the encoded original. Before
    /// writing any bytes we already know its size, digest and sample mapping.
    /// Keep an exclusive stage lock until the original has its public name.
    func writeRegisteredAAC(id: UUID, relativePath: String, start: Date, frameCount: Int64, compact: Bool,
                            makeIntent: AudioSegmentWriter.RecoveryBuilder, verifyZero: () -> Bool,
                            encode: () throws -> Data) throws -> RecoveryRecording {
        guard RegisteredAACPath.journalID(relativePath) == id else { throw Failure.unsafe }
        guard let recording = try withJournal(create: true, { journal in
            let original = try encode()
            let bytes = compact ? AACContainerCompactor.compact(original) ?? original : original
            let digest = Self.hash(bytes)
            let intent = makeIntent(id, relativePath, Int64(bytes.count), digest)
            guard intent.id == id, intent.relativePath == relativePath, intent.bytes == bytes.count,
                  intent.start == start, intent.frameCount == frameCount, intent.sha256 == digest,
                  intent.originalZeroCoverage == nil || verifyZero() else { throw Failure.unsafe }
            let metadata = try entryData(intent)
            let temporary = Self.stageName(id)
            guard mkdirat(journal, temporary, 0o700) == 0 else { throw Failure.unavailable }
            let stage = try openAACStage(temporary, in: journal)
            guard stage >= 0 else { throw Failure.unavailable }
            defer { close(stage) }
            guard flock(stage, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
            let receipt = try writeExclusive(metadata, name: Self.stagedReceipt, directory: stage)
            guard fsync(stage) == 0, fsync(journal) == 0 else { throw Failure.unavailable }
            let encoded: stat
            do {
                encoded = try writeExclusive(bytes, name: Self.stagedAACFilename, directory: stage)
            } catch {
                // Even a failed write or sync can leave all the bytes. A
                // restart can authenticate them from the private receipt.
                // Only a proven absence or short write rules out replay.
                var media = stat()
                let present = fstatat(stage, Self.stagedAACFilename, &media, AT_SYMLINK_NOFOLLOW) == 0
                if present ? media.st_size >= intent.bytes : errno != ENOENT {
                    throw InterruptedRecordingWrite(recording: intent)
                }
                throw error
            }
            do {
                guard fsync(stage) == 0, matches(receipt, name: Self.stagedReceipt, in: stage) else {
                    throw Failure.unsafe
                }
                try sealReceipt(intent, stage: stage, journal: journal)
                try withRecordingDirectory(relativePath) { dir, name in
                    try publishAAC(intent, version: encoded, from: stage, journal: journal, to: dir, name: name)
                }
            } catch {
                // No rowless fallback. Restart can finish either side of each rename.
                throw InterruptedRecordingWrite(recording: intent)
            }
            return intent
        }) else { throw Failure.unavailable }
        return recording
    }

    private func sealReceipt(_ value: RecoveryRecording, stage: Int32, journal: Int32) throws {
        guard renameatx_np(stage, Self.stagedReceipt, journal, value.id.uuidString, UInt32(RENAME_EXCL)) == 0,
              fsync(journal) == 0, fsync(stage) == 0, try load(value.id, in: journal) == value else {
            throw Failure.unavailable
        }
    }

    private func publishAAC(_ value: RecoveryRecording, version: stat, from stage: Int32,
                            journal: Int32, to dir: Int32, name: String) throws {
        guard matches(version, name: Self.stagedAACFilename, in: stage),
              renameatx_np(stage, Self.stagedAACFilename, dir, name, UInt32(RENAME_EXCL)) == 0,
              matches(version, name: name, in: dir, afterRename: true),
              fsync(dir) == 0, fsync(stage) == 0,
              unlinkat(journal, Self.stageName(value.id), AT_REMOVEDIR) == 0, fsync(journal) == 0 else {
            throw Failure.unavailable
        }
    }

    /// A crash before the receipt rename leaves a private directory. Nothing
    /// goes to SQLite or the public path until the receipt has been sealed.
    /// A genuinely empty preparation never owned a recording.
    private func resumePreparation(_ id: UUID, journal: Int32) throws -> RecoveryRecording? {
        let temporary = Self.stageName(id)
        let stage = try openAACStage(temporary, in: journal)
        guard stage >= 0 else { return nil }
        defer { close(stage) }
        guard flock(stage, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
        var info = stat()
        if fstatat(journal, id.uuidString, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            // The canonical entry is independently visited by the bounded walk.
            return nil
        }
        guard errno == ENOENT else { throw Failure.unsafe }
        let present = fstatat(stage, Self.stagedAACFilename, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard present || errno == ENOENT else { throw Failure.unsafe }
        if !present || info.st_size == 0 {
            if present {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      info.st_nlink == 1, info.st_mode & 0o077 == 0,
                      unlinkat(stage, Self.stagedAACFilename, 0) == 0 else { throw Failure.unsafe }
            }
            // No audio bytes were written. Only an owned, single-link metadata
            // file may be retired. Any ambiguous file keeps the page pending.
            if fstatat(stage, Self.stagedReceipt, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      info.st_nlink == 1, info.st_mode & 0o077 == 0,
                      info.st_size <= Self.maxMetadata,
                      unlinkat(stage, Self.stagedReceipt, 0) == 0 else { throw Failure.unsafe }
            } else if errno != ENOENT { throw Failure.unsafe }
            guard unlinkat(journal, temporary, AT_REMOVEDIR) == 0, fsync(journal) == 0 else {
                throw Failure.unavailable
            }
            return nil
        }
        let metadata = try contents(Self.stagedReceipt, in: stage, limit: Self.maxMetadata, synchronize: true)
        let entry = try JSONDecoder().decode(Entry.self, from: metadata.bytes)
        let value = entry.recording
        guard value.id == id, value.isRegisteredAAC, value.isValid, entry.commitment.utf8.count == 64,
              value.commitment == entry.commitment, info.st_size == value.bytes,
              matches(metadata.version, name: Self.stagedReceipt, in: stage) else { throw Failure.unsafe }
        try sealReceipt(value, stage: stage, journal: journal)
        // verifyOriginal reopens the media and checks the full digest and
        // native packet count before releasing the public name.
        return value
    }

    private func verifyOriginal(_ value: RecoveryRecording, journal: Int32, permitRetired: Bool) throws {
        try withRecordingDirectory(value.relativePath) { dir, name in
            if value.isRegisteredAAC {
                try verifyAAC(value, in: dir, name: name, journal: journal, permitRetired: permitRetired)
            } else {
                try verifyWAV(value, in: dir, name: name, permitRetired: permitRetired)
            }
        }
    }

    private func verifyAAC(_ value: RecoveryRecording, in dir: Int32, name: String,
                           journal: Int32, permitRetired: Bool) throws {
        var info = stat()
        let published = fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard published || errno == ENOENT else { throw Failure.unsafe }
        let temporary = Self.stageName(value.id)
        let stage = try openAACStage(temporary, in: journal)
        defer { if stage >= 0 { close(stage) } }
        if stage >= 0 {
            guard flock(stage, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
        }
        if stage >= 0, published {
            guard fstatat(stage, Self.stagedAACFilename, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT,
                  unlinkat(journal, temporary, AT_REMOVEDIR) == 0, fsync(journal) == 0 else { throw Failure.unsafe }
        }
        if !published, stage < 0, permitRetired { return }
        let sourceDir = published ? dir : stage
        let sourceName = published ? name : Self.stagedAACFilename
        guard sourceDir >= 0 else { throw Failure.unavailable }
        let encoded = try contents(sourceName, in: sourceDir, limit: RecoveryRecording.registeredAACMaximumBytes,
                                   synchronize: !published) { bytes in
            guard bytes.count == value.bytes, Self.hash(bytes) == value.sha256 else { throw Failure.unsafe }
            _ = try AudioFileDecoder.decodeOriginalAAC(bytes, expectedFrames: value.frameCount)
        }
        if !published {
            guard try load(value.id, in: journal, synchronize: true) == value, fsync(journal) == 0 else {
                throw Failure.unavailable
            }
            try publishAAC(value, version: encoded.version, from: stage, journal: journal, to: dir, name: name)
        } else if fsync(dir) != 0 { throw Failure.unavailable }
    }

    private func verifyWAV(_ value: RecoveryRecording, in dir: Int32, name: String, permitRetired: Bool) throws {
        var info = stat()
        let published = fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard published || errno == ENOENT else { throw Failure.unsafe }
        let temporary = "." + name
        if !published, permitRetired, fstatat(dir, temporary, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
            // Only the erasure owner can accept a previously retired file. It
            // must independently check the committed identity and retirement.
            return
        }
        if published {
            guard fstatat(dir, temporary, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw Failure.unsafe }
        }
        let bytes = try contents(published ? name : temporary, in: dir, limit: RecordingPCM.maximumFileBytes).bytes
        guard bytes.count == value.bytes, Self.hash(bytes) == value.sha256 else { throw Failure.unsafe }
        _ = try RecordingPCM.decode(bytes, expectedFrames: value.frameCount)
        if !published, renameatx_np(dir, temporary, dir, name, UInt32(RENAME_EXCL)) != 0 {
            throw Failure.unavailable
        }
        // A previous owner can have completed rename but failed this sync.
        guard fsync(dir) == 0 else { throw Failure.unavailable }
    }

    struct Page: Sendable {
        var ready: [RecoveryRecording] = []
        var incomplete = false
    }

    /// One actor owns a bounded walk. Advance even past invalid jobs so a
    /// persistent failure cannot monopolise the first page after a restart.
    final class Cursor {
        var stream: UnsafeMutablePointer<DIR>?

        func reset() {
            if let stream { closedir(stream) }
            stream = nil
        }

        deinit { reset() }

        func open(_ dir: Int32) throws -> UnsafeMutablePointer<DIR> {
            if let stream {
                var old = stat(), current = stat()
                if fstat(dirfd(stream), &old) == 0, fstat(dir, &current) == 0,
                   old.st_dev == current.st_dev, old.st_ino == current.st_ino { return stream }
                reset()
            }
            let duplicate = fcntl(dir, F_DUPFD_CLOEXEC, 0)
            guard duplicate >= 0 else { throw Failure.unavailable }
            guard let fresh = fdopendir(duplicate) else {
                close(duplicate)
                throw Failure.unavailable
            }
            stream = fresh
            return fresh
        }
    }

    /// Bounded work before accepting live frames. Never infer an ID from the
    /// contents of the public audio tree. A malformed record cannot hide the
    /// next valid save or produce transcript text.
    func pending(limit: Int, forErasure: Bool = false, cursor: Cursor? = nil) throws -> Page {
        try withJournal(create: false) { dir -> Page in
            let walk = cursor ?? Cursor()
            // Verify from the start after a paged walk. Jobs can have been
            // removed or retried while the directory descriptor remained open.
            var page = Page(incomplete: walk.stream != nil), visited = 0
            let stream = try walk.open(dir)
            defer { if cursor == nil { walk.reset() } }
            while true {
                if cursor != nil, visited >= 64 || page.ready.count >= limit {
                    page.incomplete = true
                    break
                }
                errno = 0
                guard let entry = readdir(stream) else {
                    let status = errno
                    walk.reset()
                    guard status == 0 else { throw Failure.unavailable }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                if name == "." || name == ".." { continue }
                visited += 1
                if visited > 64 || page.ready.count >= limit {
                    page.incomplete = true
                    break
                }
                do {
                    let value: RecoveryRecording
                    if name.hasPrefix(".aac-") {
                        guard let id = UUID(uuidString: String(name.dropFirst(5))),
                              name == Self.stageName(id) else { throw Failure.unsafe }
                        guard let prepared = try resumePreparation(id, journal: dir) else { continue }
                        value = prepared
                    } else {
                        guard let id = UUID(uuidString: name), name == id.uuidString else { throw Failure.unsafe }
                        if page.ready.contains(where: { $0.id == id }) { continue }
                        value = try load(id, in: dir)
                    }
                    try verifyOriginal(value, journal: dir, permitRetired: forErasure)
                    page.ready.append(value)
                } catch {
                    page.incomplete = true
                }
            }
            return page
        } ?? Page()
    }
}
