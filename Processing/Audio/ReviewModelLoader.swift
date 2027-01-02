import CryptoKit
import CWhisper
import Darwin
import Foundation
import Shared

/// Verifies the bytes supplied to this CPU context during its one native model load.
enum ReviewModelLoader {
    private static let turboSize = 1_624_555_275
    private static let turboSHA256 = "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"

    static func load(path: String, params: whisper_context_params) -> (context: OpaquePointer?, verified: Bool) {
        func isCancelled() -> Bool {
            Task.isCancelled || BackgroundProcessingContext.permit?.cancellation.isCancelled == true
        }

        guard !params.use_gpu, !isCancelled(),
              let reader = Reader(path: path, expectedSize: turboSize, isCancelled: isCancelled) else {
            return (nil, false)
        }
        guard let context = reader.withNativeLoader({ whisper_init_with_params($0, params) }) else {
            return (nil, false)
        }
        guard !reader.readFailed, !reader.cancelled, !isCancelled() else {
            whisper_free(context)
            return (nil, false)
        }
        return (context, reader.verified(sha256: turboSHA256))
    }

    /// Accessed synchronously by whisper_init_with_params on its calling thread.
    final class Reader {
        private static let chunkSize = 1_048_576
        private let path: String
        private let size: Int
        private let initial: stat
        private let isCancelled: () -> Bool
        private var descriptor: Int32?
        private var digest = SHA256()
        private var bytesRead = 0
        private var reachedEOF = false
        private var finishedWithStableFile = false
        private(set) var readFailed = false
        private(set) var cancelled = false

        init?(path: String, expectedSize: Int, isCancelled: @escaping () -> Bool = { false }) {
            var entry = stat()
            guard expectedSize > 0, lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
                  entry.st_size == off_t(expectedSize) else { return nil }

            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            var opened = stat()
            guard fstat(descriptor, &opened) == 0, Self.sameFile(entry, opened) else {
                Darwin.close(descriptor)
                return nil
            }
            self.path = path
            self.size = expectedSize
            self.initial = opened
            self.isCancelled = isCancelled
            self.descriptor = descriptor
        }

        deinit { finish() }

        func withNativeLoader<Result>(_ body: (UnsafeMutablePointer<whisper_model_loader>) -> Result) -> Result {
            var loader = whisper_model_loader(
                context: Unmanaged.passUnretained(self).toOpaque(),
                read: { context, output, count in
                    guard let context, let output, count > 0 else { return 0 }
                    return Unmanaged<Reader>.fromOpaque(context).takeUnretainedValue().read(output, count: count)
                },
                eof: { context in
                    guard let context else { return true }
                    let reader = Unmanaged<Reader>.fromOpaque(context).takeUnretainedValue()
                    return reader.reachedEOF || reader.readFailed
                },
                close: { context in
                    guard let context else { return }
                    Unmanaged<Reader>.fromOpaque(context).takeUnretainedValue().finish()
                }
            )
            return withExtendedLifetime(self) {
                withUnsafeMutablePointer(to: &loader, body)
            }
        }

        func verified(sha256: String) -> Bool {
            guard finishedWithStableFile, !cancelled, !isCancelled() else { return false }
            return digest.finalize().map { String(format: "%02x", $0) }.joined() == sha256
        }

        private func read(_ output: UnsafeMutableRawPointer, count: Int) -> Int {
            var copied = 0
            if let descriptor, !reachedEOF, !readFailed {
                while copied < count, bytesRead < size {
                    let destination = output.advanced(by: copied)
                    let requested = min(count - copied, size - bytesRead, Self.chunkSize)
                    let received = Self.readFromFile(descriptor, destination, count: requested)
                    guard received > 0 else {
                        readFailed = true
                        break
                    }
                    // The native parser ignores short counts in its headers. Keep giving
                    // it the normal input on cancellation, then discard its context.
                    cancelled = cancelled || isCancelled()
                    if !cancelled {
                        digest.update(bufferPointer: UnsafeRawBufferPointer(start: destination, count: received))
                    }
                    bytesRead += received
                    copied += received
                }
                if copied < count, !readFailed {
                    // Whisper reads three Int32 fields before checking EOF. A zero-byte
                    // probe at the expected end is normal. A partly read field or tensor fails.
                    var extra: UInt8 = 0
                    let end = Self.readFromFile(descriptor, &extra, count: 1)
                    reachedEOF = end == 0 && copied == 0 && count == MemoryLayout<Int32>.size
                    readFailed = !reachedEOF
                }
            }
            if copied < count {
                memset(output.advanced(by: copied), 0, count - copied)
            }
            return copied
        }

        private func finish() {
            guard let descriptor else { return }
            self.descriptor = nil
            defer { Darwin.close(descriptor) }
            guard reachedEOF, !readFailed, !cancelled, bytesRead == size else { return }
            var opened = stat()
            var entry = stat()
            finishedWithStableFile = fstat(descriptor, &opened) == 0 && Self.sameFile(initial, opened)
                && lstat(path, &entry) == 0 && Self.sameFile(initial, entry)
        }

        private static func sameFile(_ first: stat, _ second: stat) -> Bool {
            first.st_dev == second.st_dev && first.st_ino == second.st_ino
                && first.st_mode == second.st_mode && first.st_size == second.st_size
                && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec
                && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
                && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec
                && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
        }

        private static func readFromFile(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, count: Int) -> Int {
            var result: Int
            repeat {
                result = Darwin.read(descriptor, buffer, count)
            } while result < 0 && errno == EINTR
            return result
        }
    }
}
