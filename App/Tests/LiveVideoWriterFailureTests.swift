import AVFoundation
import Foundation
import XCTest
import SQLCipher
import Shared
import Processing
import Database
@testable import Storage
@testable import App

/// One failed write must never cost pictures that were already safe. Runs the real pipeline
/// with a real database, encoder and recovery files; only the pictures are handed in.
final class LiveVideoWriterFailureTests: XCTestCase {
    private var services: ServiceContainer!
    private var coordinator: AppCoordinator!
    private var database: DatabaseManager!
    private var root: URL!
    private var lockedFolder: URL?

    override func setUp() async throws {
        services = ServiceContainer(inMemory: true)
        database = await services.database
        try await database.initialize()
        root = await services.storage.getStorageDirectory()
        try await services.storage.initialize(config: StorageConfig(storageRootPath: root.path))
        // Its workers are never started, so nothing else reads or marks these frames.
        let services = try XCTUnwrap(services), database = try XCTUnwrap(database)
        await services.installWriterTestQueue(FrameProcessingQueue(database: database, storage: await services.storage,
            processing: await services.processing, search: await services.search))
        coordinator = AppCoordinator(services: services)
    }

    override func tearDown() async throws {
        try limitFileSize(to: nil)
        try allowVideos()
        try await database?.close()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testADatabaseFailureAfterAPictureWasAddedKeepsTheVideoAndItsRecoveryFolder() async throws {
        let failures = [
            // The picture is in the video, but gets no row.
            (trigger: "BEFORE INSERT ON frame", rows: [0, 1, 3, 4]),
            // The row is there, but was not marked readable. Rows left like that are never shown.
            (trigger: "BEFORE UPDATE OF processingStatus ON frame", rows: [0, 1, 2, 3, 4])
        ]
        for failure in failures {
            let earlier = Set(try await database.frameRows().map(\.video))
            try await capture(pictures: 5) { [database, self] next in
                if next == 2 { try await database!.runSQL("CREATE TRIGGER fail_once \(failure.trigger) BEGIN SELECT RAISE(ABORT, 'injected'); END") }
                if next == 3 { try await database!.runSQL("DROP TRIGGER fail_once") }
                if next == 5 {
                    let sessions = try self.recoveryFolders()
                    XCTAssertEqual(sessions.count, 1, failure.trigger)
                    let kept = try await self.services.storage.getWALManager().listActiveSessions().map(\.metadata.frameCount)
                    XCTAssertEqual(kept, [5], failure.trigger)
                }
            }
            let rows = try await database.frameRows().filter { !earlier.contains($0.video) }
            XCTAssertEqual(rows.map(\.index), failure.rows, failure.trigger)
            XCTAssertEqual(Set(rows.map(\.video)).count, 1, "the next picture goes into the same video")
            XCTAssertFalse(rows.contains { $0.status == 4 }, "no picture may stay hidden")
            let video = try await database.getVideoSegment(id: VideoSegmentID(value: try XCTUnwrap(rows.first).video))
            XCTAssertEqual(video?.frameCount, 5, failure.trigger)
            XCTAssertEqual(try recoveryFolders(), [], "a closed video needs no recovery folder")
        }
    }

    func testAVideoThatCannotCloseKeepsItsRecoveryFolderAndCaptureCarriesOn() async throws {
        let full = VideoSegmentSizingPolicy.maxFramesPerSegment(width: 64, height: 64)
        try await capture(pictures: full + 2) { [self] next in
            // The large first video cannot be finished; the small files of a new one still fit.
            if next == full {
                let size = try self.root.appendingPathComponent(try await self.onlyVideo()).resourceValues(forKeys: [.fileSizeKey]).fileSize
                try self.limitFileSize(to: UInt64(try XCTUnwrap(size)))
            }
            if next == full + 1 { try self.limitFileSize(to: nil) }
            if next == full + 2 {
                let counts = try await self.services.storage.getWALManager().listActiveSessions().map(\.metadata.frameCount)
                XCTAssertEqual(counts.sorted(), [2, full])
            }
        }
        let rows = try await database.frameRows()
        XCTAssertEqual(rows.map(\.index), Array(0..<full) + [0, 1], "the picture that met the failure is in the new video")
        XCTAssertEqual(Set(rows.map(\.video)).count, 2)
        XCTAssertEqual(try recoveryFolders().count, 1)
        try await assertRecovered(pictures: full, rows: full + 2)
    }

    func testAClosedVideoWhoseDatabaseUpdateFailsIsLeftForTheOrphanSweep() async throws {
        let full = VideoSegmentSizingPolicy.maxFramesPerSegment(width: 64, height: 64)
        try await capture(pictures: full + 1) { [database, self] next in
            // A picture whose place in the recovery file could not be noted waits for the video.
            let map = try self.recoveryFolders().first.map { self.walRoot.appendingPathComponent($0).appendingPathComponent("frame_id_map.bin") }
            if next == full - 1, let map {
                try FileManager.default.moveItem(at: map, to: map.appendingPathExtension("aside"))
                try FileManager.default.createDirectory(at: map, withIntermediateDirectories: false)
            }
            if next == full, let map {
                try FileManager.default.removeItem(at: map)
                try FileManager.default.moveItem(at: map.appendingPathExtension("aside"), to: map)
                try await database!.runSQL("CREATE TRIGGER fail_once BEFORE UPDATE OF processingState ON video BEGIN SELECT RAISE(ABORT, 'injected'); END")
            }
            if next == full + 1 { try await database!.runSQL("DROP TRIGGER fail_once") }
        }
        let rows = try await database.frameRows()
        XCTAssertEqual(rows.map(\.index), Array(0..<full) + [0])
        XCTAssertFalse(rows.contains { $0.status == 4 }, "the video did close, so its pictures can be read")
        XCTAssertEqual(try recoveryFolders(), [])
        let wal = await services.storage.getWALManager()
        let swept = try await coordinator.finalizeOrphanedVideoSnapshot { try await wal.listActiveSessions() }
        XCTAssertEqual(swept, 1, "its path must have been released")
    }

    /// A record that cannot be written or cut off again ends in the same `fileWriteFailed`.
    func testAWriterThatCannotStoreAPictureIsSetAsideAndRecoveredInFull() async throws {
        let wal = await services.storage.getWALManager()
        let fault = MissingRecoveryFile()
        try await capture(pictures: 5) { next in
            if next == 2 {
                let sessions = try await wal.listActiveSessions()
                guard sessions.count == 1, let session = sessions.first, session.metadata.frameCount == 2 else {
                    return XCTFail("The first two pictures must be in one recovery file before moving it aside")
                }
                try await fault.moveAside(session.framesURL)
            }
            if next == 3 { try await fault.restore() }
        }
        let rows = try await database.frameRows()
        XCTAssertEqual(rows.map(\.index), [0, 1, 0, 1])
        XCTAssertEqual(try recoveryFolders().count, 1)
        let unfinished = try await database.getAllUnfinalisedVideos()
        XCTAssertEqual(unfinished.map(\.id), [rows.first?.video], "a video that needs recovery is not finished")
        try await assertRecovered(pictures: 2, rows: 4)
    }

    func testRestoringTheMissingRecoveryFileKeepsOtherFilesIntact() async throws {
        let wal = await services.storage.getWALManager()
        let original = try await wal.createSession(videoID: VideoSegmentID(value: 1)).framesURL
        let originalBytes = Data([1])
        try originalBytes.write(to: original)
        let fault = MissingRecoveryFile()
        try await fault.moveAside(original)

        let decoy = try await wal.createSession(videoID: VideoSegmentID(value: 2)).framesURL
        let decoyBytes = Data([2])
        try decoyBytes.write(to: decoy)
        let recreatedBytes = Data([3])
        try recreatedBytes.write(to: original)

        do {
            try await fault.restore()
            XCTFail("Restoring must fail while a recreated file occupies the original path")
        } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        XCTAssertEqual(try Data(contentsOf: original), recreatedBytes)

        try FileManager.default.removeItem(at: original)
        try await fault.restore()
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        XCTAssertEqual(try Data(contentsOf: decoy), decoyBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.appendingPathExtension("aside").path))
    }

    func testAPictureTheEncoderRefusesIsRecoveredAndTheNextOneStartsANewVideo() async throws {
        try await capture(pictures: 5) { [self] next in
            if next == 2 { try self.refuseVideos(in: self.root.appendingPathComponent(try await self.onlyVideo()).deletingLastPathComponent()) }
            if next == 3 { try self.allowVideos() }
            if next == 5 {
                let counts = try await self.services.storage.getWALManager().listActiveSessions().map(\.metadata.frameCount)
                XCTAssertEqual(counts.sorted(), [2, 3], "the refused picture is in the first folder")
            }
        }
        let rows = try await database.frameRows()
        XCTAssertEqual(rows.map(\.index), [0, 1, 0, 1], "the next picture starts a new video")
        XCTAssertEqual(try recoveryFolders().count, 1)
        try await assertRecovered(pictures: 3, rows: 5)

        let after = try await database.frameRows()
        XCTAssertEqual(after.prefix(4).map(\.id), rows.map(\.id))
        let recovered = after.filter { $0.video == after.first?.video }
        XCTAssertEqual(recovered.map(\.index), [0, 1, 2])
        XCTAssertEqual(recovered.map(\.id), rows.prefix(2).map(\.id) + after.suffix(1).map(\.id), "only the refused picture gets a new row")
    }

    func testAFirstPictureTheEncoderRefusesIsKeptAndRecovered() async throws {
        let today = try await services.storage.createSegmentWriter().relativePath
        try await capture(pictures: 3) { [self] next in
            if next == 0 { try self.refuseVideos(in: self.root.appendingPathComponent(today).deletingLastPathComponent()) }
            if next == 1 { try self.allowVideos() }
        }
        let rows = try await database.frameRows()
        XCTAssertEqual(rows.map(\.index), [0, 1])
        XCTAssertEqual(try recoveryFolders().count, 1)
        try await assertRecovered(pictures: 1, rows: 3)
    }

    func testStoppingWhileAPictureIsBeingAddedStillClosesTheVideo() async throws {
        let busy = BusyEncoder()
        await services.storage.useLiveEncoder { HEVCEncoder(selection: .preferHardware, readyLimit: .seconds(60)) { busy.isReady($0) } }
        let recording = Task {
            defer { busy.finished() }
            try await capture(pictures: 5) { next in if next == 2 { busy.hold() } }
        }
        // If the encoder fails to start it never asks for another picture. Surface
        // that failure and let the remaining headless checks run.
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while busy.waitingForEncoder, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
        let reachedBusyEncoder = busy.isHeldUp
        recording.cancel()
        try await recording.value
        try Task.checkCancellation()
        guard reachedBusyEncoder else {
            return XCTFail("The live writer never reached the busy encoder during the stop test")
        }

        let rows = try await database.frameRows()
        XCTAssertEqual(rows.map(\.index), [0, 1])
        XCTAssertEqual(try recoveryFolders(), [], "a video that was closed needs no recovery folder")
        let unfinished = try await database.getAllUnfinalisedVideos()
        XCTAssertTrue(unfinished.isEmpty)
    }

    func testABrokenWriterKeepsAPictureTheEncoderNeverTook() async throws {
        let writer = try await services.storage.createSegmentWriter()
        let path = await writer.relativePath, now = Date()
        let id = try await coordinator.insertLiveVideoSegment(VideoSegment(id: VideoSegmentID(value: 0), startTime: now, endTime: now,
            frameCount: 0, fileSizeBytes: 0, relativePath: path, width: 64, height: 64))
        try refuseVideos(in: root.appendingPathComponent(path).deletingLastPathComponent())
        do { try await writer.appendFrame(Self.picture(0)); XCTFail("the encoder must refuse it") } catch is StorageModuleError {}
        try allowVideos()
        let frames = walRoot.appendingPathComponent(try XCTUnwrap(recoveryFolders().first)).appendingPathComponent("frames.bin")
        try FileManager.default.moveItem(at: frames, to: frames.appendingPathExtension("aside"))
        do { try await writer.appendFrame(Self.picture(1)); XCTFail("the recovery file must be missing") } catch StorageError.fileWriteFailed {}
        try FileManager.default.moveItem(at: frames.appendingPathExtension("aside"), to: frames)

        await coordinator.removeBrokenWriter(.init(writer: writer, videoDBID: id, frameCount: 0, isReadable: false,
            pendingFrames: [], width: 64, height: 64))
        XCTAssertEqual(try recoveryFolders().count, 1)
        try await assertRecovered(pictures: 1, rows: 1)
    }

    func testOnePendingPictureThatCannotBeUpdatedDoesNotHideTheNext() async throws {
        try await capture(pictures: 4) { [database, self] next in
            guard next == 2 || next == 4 else { return }
            // Pictures 2 and 3 have no noted place in the recovery file, so they wait for the video.
            let map = self.walRoot.appendingPathComponent(try XCTUnwrap(self.recoveryFolders().first)).appendingPathComponent("frame_id_map.bin")
            if next == 2 {
                try FileManager.default.moveItem(at: map, to: map.appendingPathExtension("aside"))
                try FileManager.default.createDirectory(at: map, withIntermediateDirectories: false)
            } else {
                let waiting = try await database!.frameRows().filter { $0.status == 4 }.map(\.index)
                XCTAssertEqual(waiting, [2, 3])
                try await database!.runSQL("CREATE TRIGGER fail_once BEFORE UPDATE OF processingStatus ON frame WHEN OLD.videoFrameIndex = 2 BEGIN SELECT RAISE(ABORT, 'injected'); END")
            }
        }
        let rows = try await database.frameRows()
        XCTAssertEqual(rows.filter { $0.status == 4 }.map(\.index), [2])
        XCTAssertEqual(rows.map(\.index), [0, 1, 2, 3])
    }

    func testABrokenWriterWithoutPicturesLeavesNothingBehind() async throws {
        let writer = try await services.storage.createSegmentWriter()
        let path = await writer.relativePath, now = Date()
        let id = try await coordinator.insertLiveVideoSegment(VideoSegment(id: VideoSegmentID(value: 0), startTime: now, endTime: now,
            frameCount: 0, fileSizeBytes: 0, relativePath: path, width: 64, height: 64))
        await coordinator.removeBrokenWriter(.init(writer: writer, videoDBID: id, frameCount: 0, isReadable: false,
            pendingFrames: [], width: 64, height: 64))
        XCTAssertEqual(try recoveryFolders(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
        let swept = try await coordinator.finalizeOrphanedVideoSnapshot { [] }
        XCTAssertEqual(swept, 1, "its path must have been released")
    }

    // MARK: - Helpers

    private var walRoot: URL { root.appendingPathComponent("wal") }

    private func recoveryFolders() throws -> [String] {
        guard FileManager.default.fileExists(atPath: walRoot.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: walRoot.path).filter { $0.hasPrefix("active_segment_") }
    }

    private func onlyVideo() async throws -> String {
        let videos = try await database.getAllUnfinalisedVideos()
        XCTAssertEqual(videos.count, 1)
        return try XCTUnwrap(videos.first).relativePath
    }

    /// As on a full disk: no file of this process may be written past `bytes`. nil lifts it.
    private func limitFileSize(to bytes: UInt64?) throws {
        signal(SIGXFSZ, SIG_IGN)
        var limit = rlimit()
        guard getrlimit(RLIMIT_FSIZE, &limit) == 0 else { throw CocoaError(.featureUnsupported) }
        limit.rlim_cur = bytes ?? limit.rlim_max
        guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { throw CocoaError(.featureUnsupported) }
    }

    /// The encoder cannot make its file again in a folder it may not write to, and refuses the picture.
    private func refuseVideos(in folder: URL) throws {
        for video in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: video)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        lockedFolder = folder
    }

    private func allowVideos() throws {
        guard let folder = lockedFolder else { return }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        lockedFolder = nil
    }

    /// `before` runs when the pipeline has finished with every earlier picture, and once after the last.
    private func capture(pictures count: Int, before: @escaping @Sendable (Int) async throws -> Void) async throws {
        let next = Counter()
        await coordinator.runPipeline(frames: AsyncStream {
            let index = await next.take()
            do { try await before(index) } catch { XCTFail("before picture \(index): \(error)") }
            guard index < count else { return nil }
            return Self.picture(index)
        })
    }

    private static func picture(_ index: Int) -> CapturedFrame {
        CapturedFrame(timestamp: Date(timeIntervalSince1970: 1_788_700_000 + Double(index) * 2),
            imageData: Data(repeating: UInt8(20 + index), count: 64 * 64 * 4), width: 64, height: 64, bytesPerRow: 256,
            metadata: FrameMetadata(appBundleID: "com.example.app", appName: "Example", windowName: "Window", displayID: 1))
    }

    /// Recovers as the next launch does: the manager that captured still owns its sessions.
    private func assertRecovered(pictures: Int, rows: Int, line: UInt = #line) async throws {
        let recovery = RecoveryManager(walManager: WALManager(walRoot: walRoot), storage: await services.storage, database: database)
        await recovery.setFrameEnqueueCallback { _ in }
        let result = try await recovery.recoverAll()
        XCTAssertEqual(result.sessionsRecovered, 1, line: line)
        XCTAssertEqual(result.framesRecovered, pictures, line: line)
        XCTAssertEqual(try recoveryFolders(), [], line: line)
        let after = try await database.frameRows()
        XCTAssertEqual(after.count, rows, "recovery uses the rows that are there", line: line)
        XCTAssertFalse(after.contains { $0.status == 4 }, line: line)
    }

    private actor Counter {
        private var next = 0
        func take() -> Int { defer { next += 1 }; return next }
    }

    private actor MissingRecoveryFile {
        private var original: URL?

        func moveAside(_ frames: URL) throws {
            try FileManager.default.moveItem(at: frames, to: frames.appendingPathExtension("aside"))
            original = frames
        }

        func restore() throws {
            guard let original else { return }
            try FileManager.default.moveItem(at: original.appendingPathExtension("aside"), to: original)
            self.original = nil
        }
    }

    /// Makes the encoder wait, as a busy one does, until the recording is stopped.
    private final class BusyEncoder: @unchecked Sendable {
        private let lock = NSLock()
        private var held = false, asked = false, ended = false
        var isHeldUp: Bool { lock.withLock { asked } }
        var waitingForEncoder: Bool { lock.withLock { !asked && !ended } }
        func finished() { lock.withLock { ended = true } }
        func hold() { lock.withLock { held = true } }
        func isReady(_ input: AVAssetWriterInput) -> Bool {
            lock.withLock {
                asked = held
                return !held && input.isReadyForMoreMediaData
            }
        }
    }
}

private extension DatabaseManager {
    func runSQL(_ sql: String) throws {
        let db = try XCTUnwrap(getConnection())
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    func frameRows() throws -> [(id: Int64, video: Int64, index: Int, status: Int)] {
        let db = try XCTUnwrap(getConnection())
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT id, videoId, videoFrameIndex, processingStatus FROM frame ORDER BY id", -1, &statement, nil), SQLITE_OK)
        var rows: [(id: Int64, video: Int64, index: Int, status: Int)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1),
                         Int(sqlite3_column_int(statement, 2)), Int(sqlite3_column_int(statement, 3))))
        }
        return rows
    }
}

private extension ServiceContainer {
    func installWriterTestQueue(_ queue: FrameProcessingQueue) { processingQueue = queue }
}

private extension StorageManager {
    func useLiveEncoder(_ make: @escaping @Sendable () -> HEVCEncoder) { makeLiveEncoder = make }
}
