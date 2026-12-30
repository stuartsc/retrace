import Foundation
import Shared
import SQLCipher
import XCTest
@testable import Database

final class RecoveryReviewReconciliationTests: XCTestCase {
    private let click = Date(timeIntervalSince1970: 1_800_000_000)
    private let clickNanos: UInt64 = 600_000_000_000
    private let boot = UUID()
    private var directory: URL!
    private var database: DatabaseManager!
    private var connection: OpaquePointer!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let path = directory.appendingPathComponent("private.db").path
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        let seed = try XCTUnwrap(handle)
        try PipelineSQL.execute(seed, "CREATE TABLE seed(id INTEGER PRIMARY KEY AUTOINCREMENT)")
        try PipelineSQL.execute(seed, "INSERT INTO sqlite_sequence(name,seq) VALUES('frame',0)")
        XCTAssertEqual(sqlite3_close(seed), SQLITE_OK)
        database = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await database.initialize()
        let writer = await database.getConnection()
        connection = try XCTUnwrap(writer)
    }

    override func tearDown() async throws {
        try await database?.close()
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testExactPublishedSurvivorEntersIndexOnceWithoutChangingItsRawRow() async throws {
        let manifest = try await seedRetiredWaveReplacement()
        let page = try await database.recoveryReviewReconciliationPage(limit: 1)
        let candidate = try XCTUnwrap(page.candidates.first)
        let cursor = try XCTUnwrap(page.nextRawID)
        let end = try await database.recoveryReviewReconciliationPage(after: cursor, limit: 1)
        XCTAssertEqual(candidate.path, manifest.relativePath)
        XCTAssertTrue(end.candidates.isEmpty)
        XCTAssertNil(end.nextRawID)

        let ordinary = AudioMediaManifest(id: manifest.id, nativeStoreID: manifest.nativeStoreID,
            relativePath: manifest.relativePath, sha256: manifest.sha256, frameCount: manifest.frameCount,
            sourceRanges: manifest.sourceRanges, privacySampleMap: manifest.privacySampleMap)
        let acceptedOrdinary = try await database.reconcileRecoveryReviewSource(candidate, manifest: ordinary,
            originalManifest: nil, privacyFence: .init())
        XCTAssertFalse(acceptedOrdinary)

        let closed = NativeMutationFence()
        closed.closeAdmission()
        do {
            _ = try await database.reconcileRecoveryReviewSource(candidate, manifest: manifest,
                originalManifest: nil, privacyFence: closed)
            XCTFail("A revoked privacy permit cannot reconcile a source")
        } catch is CancellationError { }
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_recovery_review_sources"), [0])

        let committed = try await database.reconcileRecoveryReviewSource(candidate, manifest: manifest,
            originalManifest: nil, privacyFence: .init())
        let repeated = try await database.reconcileRecoveryReviewSource(candidate, manifest: manifest,
            originalManifest: nil, privacyFence: .init())
        XCTAssertTrue(committed)
        XCTAssertFalse(repeated)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT raw_id FROM retrace_recovery_review_sources"), [cursor])
        let rows = try PipelineSQL.query(connection, "SELECT id,text,transcript_status FROM audio_captures") { row in
            "\(sqlite3_column_int64(row, 0))|\(String(cString: sqlite3_column_text(row, 1)))|\(String(cString: sqlite3_column_text(row, 2)))"
        }
        XCTAssertEqual(rows, ["\(cursor)||pending"])
    }

    func testMissingClockAdvancesPageAndRetainedLedgerCannotResurrectDeletedRaw() async throws {
        let manifest = try await seedRetiredWaveReplacement()
        try PipelineSQL.execute(connection, "DELETE FROM retrace_registered_audio_clock WHERE path=?", [.text(manifest.relativePath)])
        let missingClock = try await database.recoveryReviewReconciliationPage(limit: 1)
        XCTAssertTrue(missingClock.candidates.isEmpty)
        let cursor = try XCTUnwrap(missingClock.nextRawID)

        try await database.registerAudioPrivacyClock(manifest)
        let restored = try await database.recoveryReviewReconciliationPage(limit: 1)
        let candidate = try XCTUnwrap(restored.candidates.first)
        try PipelineSQL.execute(connection, "DELETE FROM audio_captures WHERE id=?", [.integer(cursor)])
        let stale = try await database.reconcileRecoveryReviewSource(candidate, manifest: manifest,
            originalManifest: nil, privacyFence: .init())
        XCTAssertFalse(stale)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT row_id FROM retrace_audio_erasure_playback"), [cursor])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_recovery_review_sources"), [0])
    }

    private func seedRetiredWaveReplacement() async throws -> AudioMediaManifest {
        let id = UUID(), interval = UUID()
        let start = click.addingTimeInterval(-302)
        let frames: Int64 = 64_000, retainedFrames: Int64 = 32_000
        let folder = "audio/2027/01/15/"
        let path = folder + "batch_\(Schema.dateToTimestamp(start))_microphone_\(id.uuidString.lowercased())_recovery.wav"
        let identity = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: id, startSample: 0,
            sampleCount: frames, sampleRate: 16_000, approximateOrigin: start)
        let map = AudioPrivacySampleMap(boot: boot, packets: [.init(frame: 0, count: frames,
            nanos: clickNanos - 302_000_000_000, uncertainty: 0)])
        let store = try await database.activityStoreID()
        let original = AudioMediaManifest(id: id, nativeStoreID: store, relativePath: path,
            sha256: String(repeating: "a", count: 64), frameCount: frames,
            sourceRanges: [.init(source: identity, batchStartSample: 0)], privacySampleMap: map)
        let recording = RecoveryRecording(id: id, relativePath: path, bytes: 2 * frames + 52, start: start,
            end: start.addingTimeInterval(4), source: original.source, frameCount: frames, sha256: original.sha256,
            sourceRanges: original.sourceRanges, sourceMappingIncomplete: false, privacySampleMap: map, deferForLowEnergy: false)
        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: click,
            clock: .init(boot: boot, nanos: clickNanos, date: click))
        _ = try await database.prepareAudioPrivacyMedia(id: interval)
        _ = try await database.confirmAudioErasure(id: interval, peer: nil)
        let work = try await database.reserveStagedRecoveryErasure(interval, recording: recording,
            original: original, originalMissing: false)
        let retained = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: id, startSample: 0,
            sampleCount: retainedFrames, sampleRate: 16_000, approximateOrigin: start)
        let survivor = AudioMediaManifest(id: work.newID, nativeStoreID: store,
            relativePath: folder + work.newID.uuidString.lowercased() + ".m4a", sha256: String(repeating: "b", count: 64),
            frameCount: retainedFrames, sourceRanges: [.init(source: retained, batchStartSample: 0)],
            privacySampleMap: map.retaining([0..<retainedFrames]), recoveryPCMSuccessor: true)
        try await database.publishPrivacyMapping(interval, work: work, original: original, replacement: survivor)
        try await database.registerAudioPrivacyClock(survivor)
        try await database.retirePrivacyMedia(interval, work: work, original: original, remove: {})
        // Recreate an earlier database, before the privacy writer inserted this review index row.
        try PipelineSQL.execute(connection, "DELETE FROM retrace_recovery_review_sources WHERE path=?", [.text(survivor.relativePath)])
        return survivor
    }
}
