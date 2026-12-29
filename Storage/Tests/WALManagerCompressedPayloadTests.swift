import Foundation
import XCTest
import Shared
import Database
@testable import Storage

/// Covers the compressed WAL payload format (LZ4, lossless):
/// - a stored frame is compressed on disk and round-trips byte-for-byte, stride included
/// - pre-existing raw BGRA records (legacy layout, identical header) read unchanged
/// - a non-raw-sized record without the compressed signature is rejected
/// - a record carrying the signature that fails to decompress is rejected
/// - invalid header dimensions/stride are rejected
/// - an incompressible frame is stored raw (fallback)
/// - crash recovery reads compressed, raw and mixed sessions, and keeps what it cannot read
final class WALManagerCompressedPayloadTests: XCTestCase {
    private var walRoot: URL!

    override func setUp() {
        super.setUp()
        walRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wal-compressed-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let walRoot {
            try? FileManager.default.removeItem(at: walRoot)
        }
        super.tearDown()
    }

    // MARK: - Lossless round-trip

    func testStoredFrameIsCompressedAndRoundTripsExactly() async throws {
        let wal = WALManager(walRoot: walRoot)
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 1))
        // Padded stride on purpose: lossless storage must preserve it exactly.
        let frame = Self.makeScreenLikeFrame(width: 64, height: 64, bytesPerRow: 64 * 4 + 16, seed: 30)

        try await wal.appendFrame(frame, to: &session)

        let framesSize = try Data(contentsOf: session.framesURL).count
        XCTAssertGreaterThan(framesSize, 0)
        XCTAssertLessThan(framesSize, frame.imageData.count, "frames.bin should hold a compressed payload, not raw BGRA")

        let read = try await wal.readFrame(videoID: session.videoID, frameIndex: 0)
        XCTAssertEqual(read.imageData, frame.imageData, "lossless: pixels must round-trip byte-for-byte")
        XCTAssertEqual(read.width, frame.width)
        XCTAssertEqual(read.height, frame.height)
        XCTAssertEqual(read.bytesPerRow, frame.bytesPerRow, "original stride must be preserved")
        XCTAssertEqual(read.metadata.appBundleID, frame.metadata.appBundleID)
        XCTAssertEqual(read.metadata.windowName, frame.metadata.windowName)
    }

    func testEveryReaderFindsTheRightFrameAmongCompressedAndRawRecords() async throws {
        let wal = WALManager(walRoot: walRoot)
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 7))
        let frames = [Self.makeScreenLikeFrame(seed: 10), Self.makeNoiseFrame(), Self.makeScreenLikeFrame(seed: 90)]
        for (index, frame) in frames.enumerated() {
            try await wal.appendFrame(frame, to: &session)
            try await wal.registerFrameID(videoID: session.videoID, frameID: Int64(500 + index), frameIndex: index)
        }

        let all = try await wal.readFrames(from: session)
        XCTAssertEqual(all.map(\.imageData), frames.map(\.imageData))
        for (index, frame) in frames.enumerated() {
            let mapped = try await wal.readFrame(videoID: session.videoID, frameID: Int64(500 + index), fallbackFrameIndex: 0)
            XCTAssertEqual(mapped.imageData, frame.imageData, "frame \(index)")
            let exact = try await wal.readExactFrame(videoID: session.videoID, frameID: Int64(500 + index),
                expectedTimestamp: frame.timestamp, expectedWidth: 64, expectedHeight: 64, expectedDisplayID: 1)
            XCTAssertEqual(exact.imageData, frame.imageData, "exact frame \(index)")
        }
    }

    // MARK: - Backward compatibility

    func testLegacyRawRecordStillReadsUnchanged() async throws {
        let wal = WALManager(walRoot: walRoot)
        let session = try await wal.createSession(videoID: VideoSegmentID(value: 2))
        let width = 8, height = 4, bytesPerRow = 40
        let raw = Data((0..<(bytesPerRow * height)).map { UInt8($0 % 251) })
        try Self.appendRecord(to: session.framesURL, payload: raw, width: width, height: height, bytesPerRow: bytesPerRow)

        let read = try await wal.readFrame(videoID: session.videoID, frameIndex: 0)
        XCTAssertEqual(read.imageData, raw, "raw payload must be returned byte-for-byte")
        XCTAssertEqual(read.bytesPerRow, bytesPerRow, "raw path must preserve the original bytesPerRow")
    }

    /// Raw pixels may begin with any bytes, including the signature.
    func testRawSizedRecordIsNeverTakenForACompressedOne() async throws {
        let wal = WALManager(walRoot: walRoot)
        let session = try await wal.createSession(videoID: VideoSegmentID(value: 8))
        let raw = Data("RWZ4".utf8) + Data(repeating: 7, count: 8 * 4 * 8 - 4)
        try Self.appendRecord(to: session.framesURL, payload: raw, width: 8, height: 8, bytesPerRow: 32)
        let read = try await wal.readFrame(videoID: session.videoID, frameIndex: 0)
        XCTAssertEqual(read.imageData, raw)
        let recovered = try await WALRecoveryReader(session: session).readRecord(at: 0, index: 0, loadPixels: true)
        XCTAssertEqual(recovered?.frame.imageData, raw)
    }

    // MARK: - Malformed records

    func testNonRawSizedPayloadWithoutSignatureIsRejected() async throws {
        // Not raw-sized (64*4*64 = 16384) and no RWZ4 prefix: must not be treated as raw.
        try await assertRefused(payload: Data(repeating: 0x5A, count: 100),
                                "a short payload without the signature must be rejected")
    }

    func testCorruptCompressedRecordIsRejected() async throws {
        try await assertRefused(payload: Data("RWZ4".utf8) + Data(repeating: 0xA7, count: 200),
                                "a signed payload that does not decompress to the raw size must be rejected")
    }

    func testInvalidHeaderStrideIsRejected() async throws {
        // bytesPerRow smaller than width*4 can never describe a BGRA frame.
        try await assertRefused(payload: Data(repeating: 0x11, count: 8 * 4), width: 8, height: 4, bytesPerRow: 8, "an impossible stride must be rejected")
    }

    func testPayloadThatUnpacksToAnotherSizeIsRejected() async throws {
        let packed = try (Self.makeScreenLikeFrame(seed: 1).imageData as NSData).compressed(using: .lz4) as Data
        for height in [63, 65] {
            try await assertRefused(payload: Data("RWZ4".utf8) + packed, height: height,
                                    "a 64-row payload must not pass for \(height) rows")
        }
    }

    func testDeclaredSizeIsCheckedBeforeAnythingIsUnpacked() async throws {
        // 512 MiB once unpacked, twice the recovery limit, from a payload of a few bytes.
        try await assertRefused(payload: Data("RWZ4".utf8) + Data(repeating: 0, count: 16),
                                width: 16_384, height: 8_192, bytesPerRow: 65_536,
                                "an oversized frame must be refused from its header")
        // Longer than the raw pixels, so never written by a compressor that has to save space.
        try await assertRefused(payload: Data("RWZ4".utf8) + Data(repeating: 0, count: 400),
                                width: 8, height: 8, bytesPerRow: 32,
                                "a compressed payload larger than the raw frame must be refused")
    }

    // MARK: - Fallback

    func testIncompressibleFrameIsStoredRaw() async throws {
        let wal = WALManager(walRoot: walRoot)
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 6))
        // Random bytes cannot shrink under LZ4 (and the prefix adds 4 bytes), so raw wins.
        let frame = Self.makeNoiseFrame()

        try await wal.appendFrame(frame, to: &session)

        XCTAssertTrue(try Data(contentsOf: session.framesURL).suffix(frame.imageData.count) == frame.imageData)
        let read = try await wal.readFrame(videoID: session.videoID, frameIndex: 0)
        XCTAssertEqual(read.imageData, frame.imageData, "raw fallback must be byte-for-byte")
        XCTAssertEqual(read.bytesPerRow, frame.bytesPerRow)
    }

    func testAFailedAppendIsCutOffSoTheNextFrameStillReads() async throws {
        let wal = WALManager(walRoot: walRoot)
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 9))
        let first = Self.makeScreenLikeFrame(seed: 10), second = Self.makeScreenLikeFrame(seed: 90)
        try await wal.appendFrame(first, to: &session)
        let before = try Data(contentsOf: session.framesURL)

        // The pixels reach frames.bin, then the append fails.
        let metadataURL = session.sessionDir.appendingPathComponent("metadata.json")
        let metadata = try Data(contentsOf: metadataURL)
        try FileManager.default.removeItem(at: metadataURL)
        try FileManager.default.createDirectory(at: metadataURL, withIntermediateDirectories: false)
        do {
            try await wal.appendFrame(second, to: &session)
            XCTFail("the append must report its failure")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: session.framesURL), before, "no part of the failed record may stay")
        XCTAssertEqual(session.metadata.frameCount, 1)

        try FileManager.default.removeItem(at: metadataURL)
        try metadata.write(to: metadataURL)
        try await wal.appendFrame(second, to: &session)
        let read = try await wal.readFrame(videoID: session.videoID, frameIndex: 1)
        XCTAssertEqual(read.imageData, second.imageData)
    }

    func testAHalfRecordThatCannotBeCutOffTakesTheFileOutOfUseAndTheRestIsRecovered() async throws {
        let rig = try await makeRecoveryRig()
        let wal = WALManager(walRoot: rig.root.appendingPathComponent("wal"), cutBack: { _, _ in throw CocoaError(.fileWriteUnknown) })
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 11))
        for seed in [UInt8(10), 30] { try await wal.appendFrame(Self.makeScreenLikeFrame(seed: seed), to: &session) }
        let good = try Data(contentsOf: session.framesURL).count
        // As when the disk fills up 60 bytes into the record.
        try limitFileSize(to: UInt64(good + 60))
        defer { try? limitFileSize(to: nil) }
        do {
            try await wal.appendFrame(Self.makeScreenLikeFrame(seed: 50), to: &session)
            XCTFail("the append must report its failure")
        } catch StorageError.fileWriteFailed {
        } catch {
            XCTFail("only fileWriteFailed takes this file out of use, not \(error)")
        }
        try limitFileSize(to: nil)
        XCTAssertEqual(session.metadata.frameCount, 2)
        XCTAssertGreaterThan(try Data(contentsOf: session.framesURL).count, good, "the test must really leave half a record")

        let result = try await rig.recover()
        XCTAssertEqual(result.framesRecovered, 2)
        XCTAssertEqual(result.sessionsRecovered, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.framesURL.path), "the damaged tail stays on disk")
        try await rig.database.close()
    }

    func testARecordTheDiskHadNoRoomForIsCutOffAndTheNextOneReads() async throws {
        let wal = WALManager(walRoot: walRoot)
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 15))
        try await wal.appendFrame(Self.makeScreenLikeFrame(seed: 10), to: &session)
        let before = try Data(contentsOf: session.framesURL)
        try limitFileSize(to: UInt64(before.count + 60))
        defer { try? limitFileSize(to: nil) }
        do {
            try await wal.appendFrame(Self.makeScreenLikeFrame(seed: 50), to: &session)
            XCTFail("the append must report its failure")
        } catch StorageError.fileWriteFailed {
            XCTFail("this file is whole again and stays in use")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: session.framesURL), before)
        try limitFileSize(to: nil)
        let next = Self.makeScreenLikeFrame(seed: 90)
        try await wal.appendFrame(next, to: &session)
        let read = try await wal.readFrame(videoID: session.videoID, frameIndex: 1)
        XCTAssertEqual(read.imageData, next.imageData)
    }

    /// No file of this process may be written past `bytes`. nil lifts it.
    private func limitFileSize(to bytes: UInt64?) throws {
        signal(SIGXFSZ, SIG_IGN)
        var limit = rlimit()
        guard getrlimit(RLIMIT_FSIZE, &limit) == 0 else { throw CocoaError(.featureUnsupported) }
        limit.rlim_cur = bytes ?? limit.rlim_max
        guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { throw CocoaError(.featureUnsupported) }
    }

    // MARK: - Session metadata

    /// Rewritten in place, a full disk leaves it empty and no session at all is recovered.
    func testMetadataIsReplacedNeverRewrittenInPlace() async throws {
        let wal = WALManager(walRoot: walRoot)
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 12))
        let metadataURL = session.sessionDir.appendingPathComponent("metadata.json")
        let before = try Data(contentsOf: metadataURL)
        let earlier = try FileHandle(forReadingFrom: metadataURL)
        defer { try? earlier.close() }
        try await wal.appendFrame(Self.makeScreenLikeFrame(seed: 10), to: &session)
        XCTAssertEqual(try earlier.readToEnd(), before, "the earlier file must stay whole until the new one is ready")
        XCTAssertNotEqual(try Data(contentsOf: metadataURL), before)
    }

    func testAFolderWhoseMetadataWasNeverWrittenDoesNotBlockTheOthers() async throws {
        let wal = WALManager(walRoot: walRoot)
        _ = try await wal.createSession(videoID: VideoSegmentID(value: 13))
        try FileManager.default.createDirectory(at: walRoot.appendingPathComponent("active_segment_14/metadata.json"),
                                                withIntermediateDirectories: true)
        do {
            _ = try await wal.createSession(videoID: VideoSegmentID(value: 14))
            XCTFail("a session needs its metadata")
        } catch {}
        let sessions = try await wal.listActiveSessions()
        XCTAssertEqual(sessions.map(\.videoID.value), [13])
    }

    // MARK: - Crash recovery

    func testRecoveryPublishesCompressedRawAndMixedSessions() async throws {
        let screen = Self.makeScreenLikeFrame(seed: 40), noise = Self.makeNoiseFrame()
        for (id, frames) in [(201, [screen, screen]), (202, [noise, noise]), (203, [screen, noise, screen])] {
            let rig = try await makeRecoveryRig()
            var session = try await rig.capture.createSession(videoID: VideoSegmentID(value: Int64(id)))
            for frame in frames { try await rig.capture.appendFrame(frame, to: &session) }
            // A record exactly as an earlier version wrote it, in the same file.
            try Self.appendRecord(to: session.framesURL, payload: screen.imageData, width: 64, height: 64, bytesPerRow: 256)
            let expected = frames.map(\.imageData) + [screen.imageData]

            let reader = try WALRecoveryReader(session: session)
            let scan = try await reader.scan()
            XCTAssertEqual(scan.frameCount, expected.count, "session \(id)")
            XCTAssertNil(scan.tailError, "session \(id)")
            var offset: UInt64 = 0
            for (index, pixels) in expected.enumerated() {
                let loaded = try await reader.readRecord(at: offset, index: index, loadPixels: true)
                let record = try XCTUnwrap(loaded)
                XCTAssertTrue(record.frame.imageData == pixels, "session \(id) frame \(index)")
                offset = record.nextOffset
            }

            let result = try await rig.recover()
            XCTAssertEqual(result.sessionsRecovered, 1, "session \(id)")
            XCTAssertEqual(result.framesRecovered, expected.count, "session \(id)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: session.framesURL.path))
            try await rig.database.close()
        }
    }

    func testTruncatedCompressedTailKeepsItsSessionAndPublishesTheCompleteFrames() async throws {
        let rig = try await makeRecoveryRig()
        var session = try await rig.capture.createSession(videoID: VideoSegmentID(value: 204))
        try await rig.capture.appendFrame(Self.makeScreenLikeFrame(seed: 40), to: &session)
        let complete = try Data(contentsOf: session.framesURL).count
        try await rig.capture.appendFrame(Self.makeScreenLikeFrame(seed: 80), to: &session)
        let cut = try Data(contentsOf: session.framesURL).dropLast(9)
        try cut.write(to: session.framesURL)

        let scan = try await WALRecoveryReader(session: session).scan()
        XCTAssertEqual(scan.frameCount, 1)
        XCTAssertEqual(scan.completeBytes, UInt64(complete))
        XCTAssertNotNil(scan.tailError)
        let result = try await rig.recover()
        XCTAssertEqual(result.sessionsRecovered, 0)
        XCTAssertEqual(result.framesRecovered, 1)
        XCTAssertEqual(try Data(contentsOf: session.framesURL), Data(cut), "the damaged tail stays on disk")
        try await rig.database.close()
    }

    func testDamagedCompressedPayloadIsRefusedAndItsSessionKept() async throws {
        let rig = try await makeRecoveryRig()
        var session = try await rig.capture.createSession(videoID: VideoSegmentID(value: 205))
        try await rig.capture.appendFrame(Self.makeScreenLikeFrame(seed: 40), to: &session)
        var bytes = try Data(contentsOf: session.framesURL)
        let signature = try XCTUnwrap(bytes.range(of: Data("RWZ4".utf8)))
        bytes.replaceSubrange(signature.upperBound..<(signature.upperBound + 12), with: Data(repeating: 0xFF, count: 12))
        try bytes.write(to: session.framesURL)

        do {
            _ = try await WALRecoveryReader(session: session).readRecord(at: 0, index: 0, loadPixels: true)
            XCTFail("damaged pixels must be refused")
        } catch {}
        do {
            _ = try await rig.capture.readFrame(videoID: session.videoID, frameIndex: 0)
            XCTFail("damaged pixels must be refused")
        } catch {
            // The text queue waits and retries for ever on an "incomplete" frame. This one never completes.
            XCTAssertFalse(String(describing: error).lowercased().contains("incomplete"))
        }
        let result = try await rig.recover()
        XCTAssertEqual(result.sessionsRecovered, 0)
        XCTAssertEqual(result.framesRecovered, 0)
        XCTAssertEqual(try Data(contentsOf: session.framesURL), bytes, "what cannot be read is kept as it is")
        try await rig.database.close()
    }

    /// A power cut can leave the last record at its full length with bad bytes.
    func testPicturesBeforeADamagedCompressedRecordArePublishedOnceAndTheFolderIsKept() async throws {
        let rig = try await makeRecoveryRig()
        var session = try await rig.capture.createSession(videoID: VideoSegmentID(value: 207))
        for seed in [UInt8(40), 60, 80] { try await rig.capture.appendFrame(Self.makeScreenLikeFrame(seed: seed), to: &session) }
        try await rig.capture.appendFrame(Self.makeNoiseFrame(), to: &session)
        let good = try Data(contentsOf: session.framesURL).count
        try await rig.capture.appendFrame(Self.makeScreenLikeFrame(seed: 100), to: &session)
        var bytes = try Data(contentsOf: session.framesURL)
        let signature = try XCTUnwrap(bytes.range(of: Data("RWZ4".utf8), options: .backwards))
        XCTAssertGreaterThan(signature.lowerBound, good)
        bytes.replaceSubrange(signature.upperBound..<(signature.upperBound + 12), with: Data(repeating: 0xFF, count: 12))
        try bytes.write(to: session.framesURL)

        let scan = try await WALRecoveryReader(session: session).scan()
        XCTAssertEqual(scan.frameCount, 4)
        XCTAssertEqual(scan.completeBytes, UInt64(good))
        XCTAssertNotNil(scan.tailError)
        let first = try await rig.recover()
        XCTAssertEqual(first.framesRecovered, 4)
        XCTAssertEqual(first.videoSegmentsCreated, 1)
        XCTAssertEqual(first.sessionsRecovered, 0)
        XCTAssertEqual(try Data(contentsOf: session.framesURL), bytes, "what cannot be read is kept as it is")
        let second = try await rig.recover()
        XCTAssertEqual(second.framesRecovered, 0, "the next launch must not publish them again")
        XCTAssertEqual(second.videoSegmentsCreated, 0)
        try await rig.database.close()
    }

    func testDamagedSignatureStopsTheHeaderScanAndKeepsTheSession() async throws {
        let rig = try await makeRecoveryRig()
        var session = try await rig.capture.createSession(videoID: VideoSegmentID(value: 206))
        try await rig.capture.appendFrame(Self.makeScreenLikeFrame(seed: 40), to: &session)
        var bytes = try Data(contentsOf: session.framesURL)
        let signature = try XCTUnwrap(bytes.range(of: Data("RWZ4".utf8)))
        bytes[signature.lowerBound] = 0
        try bytes.write(to: session.framesURL)

        let scan = try await WALRecoveryReader(session: session).scan()
        XCTAssertEqual(scan.frameCount, 0)
        XCTAssertNotNil(scan.tailError)
        let result = try await rig.recover()
        XCTAssertEqual(result.sessionsRecovered, 0)
        XCTAssertEqual(try Data(contentsOf: session.framesURL), bytes)
        try await rig.database.close()
    }

    /// Prints the time and size for a main-screen frame, for the change log. Nothing is asserted about time.
    func testProcessorTimePerFrame() async throws {
        let wal = WALManager(walRoot: walRoot)
        var session = try await wal.createSession(videoID: VideoSegmentID(value: 10))
        let frame = Self.makeScreenLikeFrame(width: 3_840, height: 2_160, seed: 40)
        let clock = ContinuousClock()
        let write = try await clock.measure { try await wal.appendFrame(frame, to: &session) }
        let stored = try Data(contentsOf: session.framesURL).count
        let read = try await clock.measure {
            let loaded = try await wal.readFrame(videoID: session.videoID, frameIndex: 0)
            XCTAssertTrue(loaded.imageData == frame.imageData)
        }
        print("WAL 3840x2160: raw \(frame.imageData.count) bytes, stored \(stored), write \(write), read \(read)")
    }

    // MARK: - Helpers

    private struct RecoveryRig {
        let root: URL
        let storage: StorageManager
        let database: DatabaseManager
        let capture: WALManager

        /// A new manager, as after a restart: the capturing one still owns its session.
        func recover() async throws -> RecoveryResult {
            let recovery = RecoveryManager(walManager: WALManager(walRoot: root.appendingPathComponent("wal")),
                                           storage: storage, database: database)
            await recovery.setFrameEnqueueCallback { _ in }
            return try await recovery.recoverAll()
        }
    }

    private func makeRecoveryRig() async throws -> RecoveryRig {
        let root = walRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = StorageManager(storageRoot: root)
        try await storage.initialize(config: StorageConfig(storageRootPath: root.path))
        let database = DatabaseManager(databasePath: root.appendingPathComponent("test.db").path)
        try await database.initialize()
        return RecoveryRig(root: root, storage: storage, database: database, capture: await storage.getWALManager())
    }

    /// Every reader must refuse the record, and the recovery scan must stop at it.
    private func assertRefused(payload: Data, width: Int = 64, height: Int = 64, bytesPerRow: Int = 256,
                               _ message: String, line: UInt = #line) async throws {
        let wal = WALManager(walRoot: walRoot.appendingPathComponent(UUID().uuidString))
        let session = try await wal.createSession(videoID: VideoSegmentID(value: 3))
        try Self.appendRecord(to: session.framesURL, payload: payload, width: width, height: height, bytesPerRow: bytesPerRow)
        do {
            _ = try await wal.readFrame(videoID: session.videoID, frameIndex: 0)
            XCTFail(message, line: line)
        } catch {}
        do {
            _ = try await wal.readFrames(from: session)
            XCTFail("\(message) (whole session)", line: line)
        } catch {}
        let reader = try WALRecoveryReader(session: session)
        do {
            _ = try await reader.readRecord(at: 0, index: 0, loadPixels: true)
            XCTFail("\(message) (recovery)", line: line)
        } catch {}
        let scan = try await reader.scan()
        XCTAssertEqual(scan.frameCount, 0, message, line: line)
        XCTAssertNotNil(scan.tailError, message, line: line)
    }

    /// Screen-like BGRA content: a flat background with a solid "window" block and
    /// striped "text" lines inside it, i.e. long runs of identical pixels. That is
    /// what a lossless codec compresses (real captures shrink ~5-7x under LZ4); a
    /// smooth per-pixel gradient has no byte repeats and would be stored raw.
    private static func makeScreenLikeFrame(width: Int = 64, height: Int = 64, bytesPerRow: Int? = nil, seed: UInt8) -> CapturedFrame {
        let bytesPerRow = bytesPerRow ?? width * 4
        var data = Data(count: bytesPerRow * height)
        data.withUnsafeMutableBytes { buffer in
            let base = buffer.bindMemory(to: UInt8.self).baseAddress!
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * bytesPerRow + x * 4
                    let inWindow = x >= width / 4 && x < width * 3 / 4 && y >= height / 4 && y < height * 3 / 4
                    let onTextLine = inWindow && y % 4 == 0
                    let shade: UInt8 = onTextLine ? 20 : (inWindow ? 240 : 60)
                    base[offset] = shade                        // B
                    base[offset + 1] = shade                    // G
                    base[offset + 2] = inWindow ? shade : seed  // R (seed tints the background)
                    base[offset + 3] = 255                      // A
                }
            }
        }
        return makeFrame(data, width: width, height: height, bytesPerRow: bytesPerRow, name: "Window \(seed)")
    }

    private static func makeNoiseFrame() -> CapturedFrame {
        let raw = Data((0..<(64 * 64 * 4)).map { _ in UInt8.random(in: 0...255) })
        return makeFrame(raw, width: 64, height: 64, bytesPerRow: 256, name: "Noise")
    }

    private static func makeFrame(_ data: Data, width: Int, height: Int, bytesPerRow: Int, name: String) -> CapturedFrame {
        CapturedFrame(timestamp: Date(timeIntervalSince1970: 1_700_000_000), imageData: data,
                      width: width, height: height, bytesPerRow: bytesPerRow,
                      metadata: FrameMetadata(appBundleID: "com.example.app", appName: "Example",
                                              windowName: name, browserURL: nil, displayID: 1))
    }

    /// Adds one record in the on-disk layout: 36-byte header (native endianness,
    /// same field order as WALFrameHeader), no metadata strings, then the payload.
    private static func appendRecord(to framesURL: URL, payload: Data, width: Int, height: Int, bytesPerRow: Int) throws {
        var record = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { record.append(contentsOf: $0) } }
        append(Double(1_700_000_000))   // timestamp
        append(UInt32(width))
        append(UInt32(height))
        append(UInt32(bytesPerRow))
        append(UInt32(payload.count))   // dataSize
        append(UInt32(1))               // displayID
        append(UInt16(0)); append(UInt16(0)); append(UInt16(0)); append(UInt16(0))
        XCTAssertEqual(record.count, 36, "header must be 36 bytes")
        record.append(payload)
        let handle = try FileHandle(forWritingTo: framesURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: record)
    }
}
