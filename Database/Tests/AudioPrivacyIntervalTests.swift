import Foundation
import SQLCipher
import Shared
import XCTest
@testable import Database

final class AudioPrivacyIntervalTests: XCTestCase {
    func testHalfOpenCutoffAndMarkerSizedObservationsDoNotHideIndependentNeighbours() async throws {
        let database = DatabaseManager(databasePath: "file:private_audio_boundaries_\(UUID().uuidString)?mode=memory&cache=shared")
        try await database.initialize()
        let opened = await database.getConnection(), db = try XCTUnwrap(opened)
        let audio = AudioTranscriptionQueries(db: db)
        let click = Date(timeIntervalSince1970: 1_800_000_000)
        func save(_ start: Double, _ end: Double, _ text: String) async throws -> Int64 {
            try await audio.insertTranscription(sessionID: "boundaries", text: text,
                startTime: click.addingTimeInterval(start), endTime: click.addingTimeInterval(end),
                source: .microphone, confidence: nil, words: [])
        }
        _ = try await save(-301, -300, "ends at start")
        _ = try await save(-300, -300, "point at start")
        _ = try await save(-0.001, 0, "last millisecond")
        _ = try await save(0, 0, "point at end")
        let id = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: id, clickedAt: click)
        _ = try await database.prepareAudioPrivacyMedia(id: id)
        let visible = try await audio.getTranscriptions(forSession: "boundaries")
        XCTAssertEqual(visible.map(\.text), ["ends at start", "point at end"])
        let words = try await audio.getRecentSavedWordCandidates(from: click.addingTimeInterval(-400), to: click.addingTimeInterval(1))
        XCTAssertEqual(words.map(\.text), ["point at end", "ends at start"])
        _ = try await database.cancelAudioPrivacyHold(id: id)
        let restored = try await audio.getTranscriptions(forSession: "boundaries")
        XCTAssertEqual(restored.count, 4)
        try await database.close()
    }

    func testFreezeSurvivesRestartCancelRestoresBothTracksAndConfirmationRejectsLateWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("fixture.db").path
        var setup: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &setup), SQLITE_OK)
        let seed = try XCTUnwrap(setup)
        XCTAssertEqual(sqlite3_exec(seed, "CREATE TABLE seed(id INTEGER PRIMARY KEY AUTOINCREMENT); INSERT INTO sqlite_sequence(name,seq) VALUES('frame',0)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(seed), SQLITE_OK)

        let click = Date(timeIntervalSinceReferenceDate: 824_000_000.00045)
        func data(_ manager: DatabaseManager) async throws -> (AudioTranscriptionQueries, OpaquePointer) {
            let value = await manager.getConnection()
            let db = try XCTUnwrap(value)
            return (AudioTranscriptionQueries(db: db), db)
        }
        var manager = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await manager.initialize()
        let (add, writer) = try await data(manager)
        func insert(_ start: Double, _ end: Double, _ source: AudioSource, _ name: String, _ batch: String?) async throws -> Int64 {
            try await add.insertTranscription(sessionID: "test", text: name, startTime: click.addingTimeInterval(start),
                endTime: click.addingTimeInterval(end), source: source, confidence: nil, words: [], audioPath: batch, batchAudioPath: batch)
        }
        let keep = try await insert(-322, -314, .microphone, "unchangedtoken", "audio/keep.m4a")
        let oldSibling = try await insert(-311, -306, .microphone, "sharedtoken", "audio/straddle.m4a")
        _ = try await insert(-304, -297, .microphone, "secretphone", "audio/straddle.m4a")
        let system = try await insert(-12, -2, .system, "secretheadphones", "audio/system.m4a")
        let raw = try await add.insertRawBatch(startTime: click.addingTimeInterval(-12), endTime: click.addingTimeInterval(3),
            source: .system, audioPath: "audio/batch_pending.m4a", audioSize: 100)
        let before = try await add.getContextEntry(id: system)
        XCTAssertEqual(before?.text, "secretheadphones")
        let oldReader = try SQLiteConnection(readOnlyDatabasePath: path)
        let r = try XCTUnwrap(oldReader.getConnection())
        let previouslyPrepared = try NativeAudioPrivacyRead.prepare(r, sql: "SELECT text FROM audio_captures WHERE id=\(system)")
        defer { sqlite3_finalize(previouslyPrepared) }

        let pinned = try SQLiteConnection(readOnlyDatabasePath: path)
        let pinnedDB = try XCTUnwrap(pinned.getConnection())
        XCTAssertEqual(sqlite3_exec(pinnedDB, "BEGIN; SELECT id FROM audio_captures LIMIT 1", nil, nil, nil), SQLITE_OK)
        let implicit = try SQLiteConnection(readOnlyDatabasePath: path)
        let implicitDB = try XCTUnwrap(implicit.getConnection())
        let oldStatement = try XCTUnwrap(implicit.prepare(sql: "SELECT id FROM audio_captures"))
        XCTAssertEqual(sqlite3_step(oldStatement), SQLITE_ROW)
        XCTAssertNotEqual(sqlite3_get_autocommit(implicitDB), 0)
        let holdID = UUID()
        let initial = try await manager.holdFiveMinutesOfAudio(id: holdID, clickedAt: click)
        XCTAssertFalse(initial.mediaCoverageReady)
        let conservative = try await AudioTranscriptionQueries(db: r).getContextEntry(id: keep)
        XCTAssertNil(conservative, "Until every shared file is known, no native audio can escape")
        XCTAssertEqual(sqlite3_exec(writer, "CREATE TEMP TRIGGER refused BEFORE INSERT ON main.retrace_audio_privacy_media BEGIN SELECT RAISE(ABORT,'private failure'); END", nil, nil, nil), SQLITE_OK)
        do { _ = try await manager.prepareAudioPrivacyMedia(id: holdID); XCTFail("The inventory must roll back") } catch {}
        let stillPending = try await manager.pendingAudioPrivacyMedia()
        XCTAssertEqual(stillPending, initial)
        XCTAssertEqual(try PipelineSQL.integers(writer, "SELECT count(*) FROM retrace_audio_privacy_media"), [0])
        XCTAssertEqual(sqlite3_exec(writer, "DROP TRIGGER temp.refused", nil, nil, nil), SQLITE_OK)
        let held = try await manager.prepareAudioPrivacyMedia(id: holdID)
        XCTAssertTrue(held.mediaCoverageReady)
        XCTAssertEqual(held.state, .held)
        XCTAssertEqual(held.clickedAt, click)
        XCTAssertEqual(held.start, click.addingTimeInterval(-300))
        // A legacy statement prepared against the pre-provisioned schema cannot
        // auto-recompile its unfiltered SQL after the hold commits.
        XCTAssertNotEqual(sqlite3_step(previouslyPrepared), SQLITE_ROW)
        sqlite3_reset(previouslyPrepared)
        let same = try await manager.holdFiveMinutesOfAudio(id: holdID, clickedAt: click)
        XCTAssertEqual(same, held)
        do { _ = try await manager.holdFiveMinutesOfAudio(id: UUID(), clickedAt: click.addingTimeInterval(15)); XCTFail("Only one open confirmation") } catch {}
        do {
            _ = try await AudioTranscriptionQueries(db: pinnedDB).getContextEntry(id: system)
            XCTFail("A pinned WAL snapshot must not disclose pre-hold audio")
        } catch {}
        do {
            _ = try await AudioTranscriptionQueries(db: implicitDB).getContextEntry(id: system)
            XCTFail("An old stepped statement also pins an implicit read snapshot")
        } catch {}
        implicit.finalize(oldStatement)
        XCTAssertEqual(sqlite3_exec(pinnedDB, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        let reader = AudioTranscriptionQueries(db: r)
        let history = try await reader.getTranscriptions(forSession: "test")
        XCTAssertEqual(history.map(\.id), [keep])
        let search = try await reader.searchTranscriptions(query: "secretheadphones")
        XCTAssertTrue(search.isEmpty)
        let stable = try await reader.getRetainedFirstPassEntry(id: oldSibling)
        XCTAssertNil(stable)
        let pending = try await reader.getUntranscribedBatches(limit: 50)
        XCTAssertFalse(pending.contains { $0.id == raw })
        // Freezing never deletes source rows or rewrites the originals.
        XCTAssertEqual(try PipelineSQL.integers(writer, "SELECT count(*) FROM audio_captures"), [5])
        try await manager.close()

        manager = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await manager.initialize()
        let restarted = try await manager.heldAudioPrivacyInterval()
        XCTAssertEqual(restarted, held)
        let cancelled = try await manager.cancelAudioPrivacyHold(id: holdID)
        XCTAssertEqual(cancelled.state, .cancelled)
        let restored = try await reader.getContextEntry(id: oldSibling)
        XCTAssertEqual(restored?.text, "sharedtoken")
        let retry = try await manager.holdFiveMinutesOfAudio(id: holdID, clickedAt: click)
        XCTAssertEqual(retry, cancelled)
        let nextID = UUID()
        _ = try await manager.holdFiveMinutesOfAudio(id: nextID, clickedAt: click)
        let tombstone = try await manager.confirmAudioPrivacyHold(id: nextID)
        XCTAssertEqual(tombstone.state, .deletedInterval)
        let pendingAfterConfirmation = try await manager.pendingAudioPrivacyMedia()
        XCTAssertEqual(pendingAfterConfirmation, tombstone)
        let repeatConfirmation = try await manager.confirmAudioPrivacyHold(id: nextID)
        XCTAssertEqual(repeatConfirmation, tombstone)
        do { _ = try await manager.cancelAudioPrivacyHold(id: nextID); XCTFail("A confirmed interval cannot be cancelled") } catch {}
        try await manager.close()
        manager = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await manager.initialize()
        let resumed = try await manager.pendingAudioPrivacyMedia()
        XCTAssertEqual(resumed, tombstone)
        let ready = try await manager.prepareAudioPrivacyMedia(id: nextID)
        XCTAssertEqual(ready.state, .deletedInterval)
        XCTAssertTrue(ready.mediaCoverageReady)
        let (late, db) = try await data(manager)
        do {
            _ = try await late.insertRawBatch(startTime: click.addingTimeInterval(-1), endTime: click.addingTimeInterval(2),
                source: .microphone, audioPath: "audio/batch_late.m4a", audioSize: 7)
            XCTFail("A late recording intersects the tombstone")
        } catch {}
        do {
            _ = try await late.insertTranscription(sessionID: nil, text: "late echo", startTime: click.addingTimeInterval(100),
                endTime: click.addingTimeInterval(101), source: .system, confidence: nil, words: [], batchAudioPath: "audio/system.m4a")
            XCTFail("A revised timestamp cannot revive a known media file")
        } catch {}
        XCTAssertNotEqual(sqlite3_exec(db, "UPDATE audio_captures SET text='late worker',start_time=1,end_time=2 WHERE id=\(system)", nil, nil, nil), SQLITE_OK)
        XCTAssertNotEqual(sqlite3_exec(db, "INSERT OR REPLACE INTO audio_captures(id,start_time,end_time,text,source) VALUES(\(system),1,2,'replaced','system')", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try PipelineSQL.integers(db, "SELECT count(*) FROM audio_captures"), [5])
        let visible = try await reader.getContextEntry(id: keep)
        XCTAssertEqual(visible?.text, "unchangedtoken")
        try await manager.close()
    }
}
