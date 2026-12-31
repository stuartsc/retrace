import CWhisper
import Darwin
import Foundation
@testable import Processing
import XCTest

final class ReviewModelLoaderTests: XCTestCase {
    private let abcDigest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

    func testVerifiesOnlyAfterNativeReadsAllBytesAndFindsEOF() throws {
        try withFile("abc") { url in
            let reader = try XCTUnwrap(ReviewModelLoader.Reader(path: url.path, expectedSize: 3))
            reader.withNativeLoader { loader in
                XCTAssertEqual(read(loader, count: 1).bytes, [97])
                XCTAssertEqual(read(loader, count: 2).bytes, [98, 99])
                XCTAssertFalse(loader.pointee.eof(loader.pointee.context))
                XCTAssertFalse(reader.verified(sha256: abcDigest))
                XCTAssertEqual(read(loader, count: 4).count, 0)
                XCTAssertTrue(loader.pointee.eof(loader.pointee.context))
                loader.pointee.close(loader.pointee.context)
            }
            XCTAssertTrue(reader.verified(sha256: abcDigest))
        }
    }

    func testRejectsSameSizeCorruption() throws {
        try withFile("abd") { url in
            let reader = try XCTUnwrap(ReviewModelLoader.Reader(path: url.path, expectedSize: 3))
            finish(reader)
            XCTAssertFalse(reader.verified(sha256: abcDigest))
        }
    }

    func testRejectsShortReadAndAbortedLoad() throws {
        try withFile("abc") { url in
            let reader = try XCTUnwrap(ReviewModelLoader.Reader(path: url.path, expectedSize: 3))
            let writer = try FileHandle(forWritingTo: url)
            defer { try? writer.close() }
            try writer.truncate(atOffset: 2)
            reader.withNativeLoader { loader in
                let result = read(loader, count: 3)
                XCTAssertEqual(result.count, 2)
                XCTAssertEqual(result.bytes, [97, 98, 0])
                XCTAssertTrue(loader.pointee.eof(loader.pointee.context))
                loader.pointee.close(loader.pointee.context)
            }
            XCTAssertTrue(reader.readFailed)
            XCTAssertFalse(reader.verified(sha256: abcDigest))
        }

        try withFile("abc") { url in
            let reader = try XCTUnwrap(ReviewModelLoader.Reader(path: url.path, expectedSize: 3))
            reader.withNativeLoader { loader in
                XCTAssertEqual(read(loader, count: 3).count, 3)
                loader.pointee.close(loader.pointee.context)
            }
            XCTAssertFalse(reader.verified(sha256: abcDigest))
        }
    }

    func testDoesNotVerifyWhenCancelledDuringNativeLoad() throws {
        try withFile("abc") { url in
            var cancelled = false
            let reader = try XCTUnwrap(ReviewModelLoader.Reader(path: url.path, expectedSize: 3,
                isCancelled: { cancelled }))
            reader.withNativeLoader { loader in
                XCTAssertEqual(read(loader, count: 1).bytes, [97])
                cancelled = true
                XCTAssertEqual(read(loader, count: 2).bytes, [98, 99])
                XCTAssertEqual(read(loader, count: 4).count, 0)
                loader.pointee.close(loader.pointee.context)
            }
            XCTAssertTrue(reader.cancelled)
            XCTAssertFalse(reader.verified(sha256: abcDigest))
        }
    }

    func testRejectsAPathReplacedDuringReadEvenWithIdenticalBytes() throws {
        try withFile("abc") { url in
            let reader = try XCTUnwrap(ReviewModelLoader.Reader(path: url.path, expectedSize: 3))
            let replacement = url.deletingLastPathComponent().appendingPathComponent("replacement")
            try Data("abc".utf8).write(to: replacement)
            XCTAssertEqual(rename(replacement.path, url.path), 0)
            finish(reader)
            XCTAssertFalse(reader.verified(sha256: abcDigest))
        }
    }

    func testRejectsNonregularInputAndUnexpectedSize() throws {
        try withFile("abc") { url in
            let directory = url.deletingLastPathComponent()
            let symlink = directory.appendingPathComponent("link")
            let fifo = directory.appendingPathComponent("fifo")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
            XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
            for input in [symlink, fifo, directory, directory.appendingPathComponent("missing")] {
                XCTAssertNil(ReviewModelLoader.Reader(path: input.path, expectedSize: 3))
            }
            XCTAssertNil(ReviewModelLoader.Reader(path: url.path, expectedSize: 4))
        }
    }

    private func read(_ loader: UnsafeMutablePointer<whisper_model_loader>, count: Int)
        -> (count: Int, bytes: [UInt8]) {
        var bytes = [UInt8](repeating: 255, count: count)
        let copied = bytes.withUnsafeMutableBytes {
            loader.pointee.read(loader.pointee.context, $0.baseAddress, count)
        }
        return (copied, bytes)
    }

    private func finish(_ reader: ReviewModelLoader.Reader) {
        reader.withNativeLoader { loader in
            XCTAssertEqual(read(loader, count: 3).count, 3)
            XCTAssertEqual(read(loader, count: 4).count, 0)
            loader.pointee.close(loader.pointee.context)
        }
    }

    private func withFile(_ text: String, _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("weights.bin")
        try Data(text.utf8).write(to: file)
        try body(file)
    }
}
