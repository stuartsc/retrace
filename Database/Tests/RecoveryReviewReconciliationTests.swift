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
        let missingClock = try await database.recoveryReviewReconciliationPage(limit: 8, prioritizingRecent: true)
        XCTAssertTrue(missingClock.candidates.isEmpty)
        let history = try await database.recoveryReviewReconciliationPage(limit: 1)
        let cursor = try XCTUnwrap(history.nextRawID)

        try await database.registerAudioPrivacyClock(manifest)
        let restored = try await database.recoveryReviewReconciliationPage(after: cursor, prioritizingRecent: true)
        let candidate = try XCTUnwrap(restored.candidates.first)
        try PipelineSQL.execute(connection, "DELETE FROM audio_captures WHERE id=?", [.integer(cursor)])
        let stale = try await database.reconcileRecoveryReviewSource(candidate, manifest: manifest,
            originalManifest: nil, privacyFence: .init())
        XCTAssertFalse(stale)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT row_id FROM retrace_audio_erasure_playback"), [cursor])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_recovery_review_sources"), [0])
    }

    func testFirstManualPageFindsNewestSurvivorBeyondTwoIrrelevantHistoryPages() async throws {
        let indexed = try await seedRetiredWaveReplacement()
        let initial = try await database.recoveryReviewReconciliationPage()
        let checked = try XCTUnwrap(initial.candidates.first)
        let indexedSuccessfully = try await database.reconcileRecoveryReviewSource(checked, manifest: indexed,
            originalManifest: nil, privacyFence: .init())
        XCTAssertTrue(indexedSuccessfully)

        try seedIrrelevantPlaybackRows(count: 24, start: 0)
        let newest = try await seedRetiredWaveReplacement(clickOffset: 600)
        let firstHistory = try await database.recoveryReviewReconciliationPage(limit: 8)
        let secondHistory = try await database.recoveryReviewReconciliationPage(after: try XCTUnwrap(firstHistory.nextRawID), limit: 8)
        XCTAssertTrue(firstHistory.candidates.isEmpty)
        XCTAssertTrue(secondHistory.candidates.isEmpty)

        let manual = try await database.recoveryReviewReconciliationPage(prioritizingRecent: true)
        XCTAssertEqual(manual.candidates.map(\.path), [newest.relativePath])
        XCTAssertNotNil(manual.nextRawID, "Finding recent audio must still advance the history page")
        let candidate = try XCTUnwrap(manual.candidates.first)
        let committed = try await database.reconcileRecoveryReviewSource(candidate, manifest: newest,
            originalManifest: nil, privacyFence: .init())
        XCTAssertTrue(committed)
        let repeated = try await database.recoveryReviewReconciliationPage(prioritizingRecent: true)
        XCTAssertTrue(repeated.candidates.isEmpty)
    }

    func testManualProbePrefersRecordingTimeAndFallsBackToInsertionOrder() async throws {
        let newestTime = try await seedRetiredWaveReplacement(clickOffset: 600)
        let newestInsertion = try await seedRetiredWaveReplacement()
        let byTime = try await database.recoveryReviewReconciliationPage(prioritizingRecent: true)
        XCTAssertEqual(byTime.candidates.map(\.path), [newestTime.relativePath, newestInsertion.relativePath])

        try PipelineSQL.execute(connection, "DROP INDEX idx_audio_captures_time")
        let byInsertion = try await database.recoveryReviewReconciliationPage(prioritizingRecent: true)
        XCTAssertEqual(byInsertion.candidates.map(\.path), [newestInsertion.relativePath, newestTime.relativePath])
    }

    func testManualProbeRemainsBoundedAndLeavesOlderRecordingToHistory() async throws {
        let old = try await seedRetiredWaveReplacement()
        try seedIrrelevantPlaybackRows(count: 300, start: 1_900_000_000_000)
        let history = try await database.recoveryReviewReconciliationPage(limit: 1)
        let firstRawID = try XCTUnwrap(history.nextRawID)
        let afterOld = try await database.recoveryReviewReconciliationPage(after: firstRawID, prioritizingRecent: true)
        XCTAssertTrue(afterOld.candidates.isEmpty, "The recent probe is bounded even when the ledger is sparse")
        let fromStart = try await database.recoveryReviewReconciliationPage(prioritizingRecent: true)
        XCTAssertEqual(fromStart.candidates.map(\.path), [old.relativePath])
    }

    func testManualProbeDefersWithAnOpenReadTransactionAndRetries() async throws {
        let manifest = try await seedRetiredWaveReplacement()
        try PipelineSQL.execute(connection, "BEGIN DEFERRED")
        defer { try? PipelineSQL.execute(connection, "ROLLBACK") }
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM audio_captures"), [1])
        do {
            _ = try await database.recoveryReviewReconciliationPage(prioritizingRecent: true)
            XCTFail("A manual probe may not borrow the active transaction")
        } catch AudioContextReadError.connectionBusy {}
        XCTAssertEqual(sqlite3_get_autocommit(connection), 0)
        try PipelineSQL.execute(connection, "ROLLBACK")

        let retried = try await database.recoveryReviewReconciliationPage(prioritizingRecent: true)
        XCTAssertEqual(retried.candidates.map(\.path), [manifest.relativePath])
    }

    private func seedIrrelevantPlaybackRows(count: Int64, start: Int64) throws {
        try PipelineSQL.execute(connection, """
            WITH RECURSIVE rows(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM rows WHERE n<?1)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status)
            SELECT '',?2+n,?2+n+1,'microphone','fixture-unrelated-'||n,'pending' FROM rows
            """, [.integer(count), .integer(start)])
        try PipelineSQL.execute(connection, """
            INSERT INTO retrace_audio_erasure_playback
            SELECT a.id,i.id,'fixture-retired-'||a.id,a.audio_path,'unused',1
            FROM audio_captures a CROSS JOIN retrace_audio_privacy_interval i
            WHERE a.audio_path GLOB 'fixture-unrelated-*'
            """)
    }

    private func seedRetiredWaveReplacement(clickOffset: UInt64 = 0) async throws -> AudioMediaManifest {
        let id = UUID(), interval = UUID()
        let click = self.click.addingTimeInterval(Double(clickOffset))
        let clickNanos = self.clickNanos + clickOffset * 1_000_000_000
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
