import CryptoKit
import Darwin
import Foundation
import Shared

/// Only an interrupted native save can enter this queue. No media scan, copying
/// or background inference. The journal holds timing data until the committed
/// recording and its playback/clock identity are both available.
struct RecoveryRecordingStore {
    let root: URL
    static let directory = ".retrace-pcm-staging"
    private static let folderFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let maxMetadata = 1_048_576

    enum Failure: Error { case unsafe, unavailable }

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

    private func contents(_ name: String, in dir: Int32, limit: Int) throws -> Data {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var info = stat(), end = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= limit else { throw Failure.unsafe }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count == info.st_size,
              fstatat(dir, name, &end, AT_SYMLINK_NOFOLLOW) == 0,
              end.st_dev == info.st_dev, end.st_ino == info.st_ino,
              end.st_nlink == 1, end.st_size == info.st_size else { throw Failure.unsafe }
        return bytes
    }

    private func load(_ id: UUID, in dir: Int32) throws -> RecoveryRecording {
        let data = try contents(id.uuidString, in: dir, limit: Self.maxMetadata)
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
        guard AudioRecoveryPath.isRecording(relativePath),
              let name = relativePath.split(separator: "/").last,
              let id = UUID(uuidString: String(name.split(separator: "_")[3])) else { return nil }
        return try withJournal(create: false) { dir -> RecoveryRecording? in
            var info = stat()
            if fstatat(dir, id.uuidString, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT { return nil }
            let value = try load(id, in: dir)
            guard value.relativePath == relativePath else { throw Failure.unsafe }
            return value
        } ?? nil
    }

    func begin(_ value: RecoveryRecording) throws {
        guard value.isValid else { throw Failure.unsafe }
        let data = try JSONEncoder().encode(Entry(recording: value, commitment: value.commitment))
        guard data.count <= Self.maxMetadata else { throw Failure.unsafe }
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

    /// A stop between verification and rename can leave the single copy under
    /// its private name. Finish that same exclusive rename, never a replacement.
    private func verifyOriginal(_ value: RecoveryRecording, permitRetired: Bool) throws {
        let components = value.relativePath.split(separator: "/").dropFirst()
        var dir = try openAudio(ifMissing: false)
        defer { close(dir) }
        for component in components.dropLast() {
            let next = openat(dir, String(component), Self.folderFlags)
            guard next >= 0 else { throw Failure.unsafe }
            close(dir)
            dir = next
        }
        guard let last = components.last else { throw Failure.unsafe }
        let name = String(last)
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
        let bytes = try contents(published ? name : temporary, in: dir, limit: RecordingPCM.maximumFileBytes)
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
                    guard let id = UUID(uuidString: name), name == id.uuidString else { throw Failure.unsafe }
                    let value = try load(id, in: dir)
                    try verifyOriginal(value, permitRetired: forErasure)
                    page.ready.append(value)
                } catch {
                    page.incomplete = true
                }
            }
            return page
        } ?? Page()
    }
}
