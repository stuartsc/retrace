import XCTest
import Shared
import SQLCipher
@testable import Database

final class RecoveryRecordingCommitTests: XCTestCase {
    private let click = Date(timeIntervalSince1970: 1_800_000_000)
    private let boot = UUID()
    private let cutoffClock: UInt64 = 600_000_000_000
    private var directory: URL!
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var connection: OpaquePointer!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var handle: OpaquePointer?
        let opened = sqlite3_open(databasePath, &handle)
        XCTAssertEqual(opened, SQLITE_OK)
        let seed = try XCTUnwrap(handle)
        try PipelineSQL.execute(seed, "CREATE TABLE seed(id INTEGER PRIMARY KEY AUTOINCREMENT)")
        try PipelineSQL.execute(seed, "INSERT INTO sqlite_sequence(name,seq) VALUES('frame',0)")
        XCTAssertEqual(sqlite3_close(seed), SQLITE_OK)
        try await open()
    }

    override func tearDown() async throws {
        if let database { try await database.close() }
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testRepeatConflictingReceiptAndCompletionAcrossReopen() async throws {
        let recording = makeRecording(lowEnergy: true)
        let first = try await queries.commitRecoveryRecording(recording)
        let rawID = try XCTUnwrap(first)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [rawID])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_registered_audio_clock"), [1])
        let flags = try PipelineSQL.query(connection, "SELECT quality_flags FROM audio_captures") {
            String(cString: sqlite3_column_text($0, 0))
        }
        XCTAssertEqual(flags, [AudioPreparationMetadata.lowEnergyPending])
        let receipt = try PipelineSQL.query(connection, "SELECT commitment FROM retrace_recovery_recording") {
            String(cString: sqlite3_column_text($0, 0))
        }
        XCTAssertEqual(receipt, [recording.commitment])

        try await reopen()
        let repeated = try await queries.commitRecoveryRecording(recording)
        XCTAssertEqual(repeated, rawID)
        let changed = makeRecording(id: recording.id, lowEnergy: false)
        do {
            _ = try await queries.commitRecoveryRecording(changed)
            XCTFail("The same job cannot authorize different capture metadata")
        } catch DatabaseError.queryExecutionFailed {}
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [rawID])

        let selected = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(selected)
        XCTAssertEqual(batch.id, rawID)
        let row: AudioTranscriptionQueries.TranscriptionBatchRecord = (
            nil, "Recovered audio fixture", batch.startTime, batch.endTime, batch.source, nil,
            [], batch.audioPath, 1, batch.audioPath, "transcribed", nil, "raw", nil
        )
        let completed = try await queries.completePendingRawBatch(batch, with: [row])
        XCTAssertTrue(completed)
        try await reopen()
        let replay = try await queries.commitRecoveryRecording(recording)
        XCTAssertNil(replay)
        let retained = try PipelineSQL.integers(connection, "SELECT id FROM audio_captures")
        XCTAssertEqual(retained.count, 1)
        XCTAssertNotEqual(retained.first, rawID)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT raw_id FROM retrace_recovery_recording"), [rawID])
    }

    func testDeletionKeepsReceiptAndNeverRecreatesAudio() async throws {
        let recording = makeRecording()
        let first = try await queries.commitRecoveryRecording(recording)
        let rawID = try XCTUnwrap(first)
        let deleted = try await queries.deleteTranscription(id: rawID)
        XCTAssertTrue(deleted)
        try await reopen()
        let replay = try await queries.commitRecoveryRecording(recording)
        XCTAssertNil(replay)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT raw_id FROM retrace_recovery_recording"), [rawID])
    }

    func testAwaitingManifestSurvivesRestartAndNeedsExactPrivacyCheckedAcknowledgement() async throws {
        let recording = makeRecording(lowEnergy: true)
        let first = try await queries.commitRecoveryRecording(recording, awaitingManifest: true)
        let rawID = try XCTUnwrap(first)
        let initial = try await queries.getUntranscribedBatches()
        XCTAssertTrue(initial.isEmpty)
        try await reopen()

        let retry = try await queries.commitRecoveryRecording(recording)
        XCTAssertEqual(retry, rawID)
        let reserved = try await queries.selectPendingAudio(.reservedFirstPass(id: rawID, excluding: []))
        XCTAssertNil(reserved)
        let pending = try await queries.getOldestUntranscribedBatch()
        XCTAssertNil(pending)
        let changed = makeRecording(id: recording.id)
        do {
            try await queries.acknowledgeRecoveryManifest(changed, rawID: rawID)
            XCTFail("A differently committed recording cannot release this row")
        } catch DatabaseError.queryExecutionFailed {}
        do {
            try await queries.acknowledgeRecoveryManifest(recording, rawID: rawID + 1)
            XCTFail("A mismatched row ID cannot release the recording")
        } catch DatabaseError.queryExecutionFailed {}

        let interval = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: click)
        do {
            try await queries.acknowledgeRecoveryManifest(recording, rawID: rawID)
            XCTFail("Manifest acknowledgement must recheck the current privacy fence")
        } catch AudioPrivacyIntervalError.conflict {}
        _ = try await database.cancelAudioPrivacyHold(id: interval)
        let stillHeld = try await queries.getOldestUntranscribedBatch()
        XCTAssertNil(stillHeld)

        try await queries.acknowledgeRecoveryManifest(recording, rawID: rawID)
        let released = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(released?.id, rawID)
        let flags = try PipelineSQL.query(connection, "SELECT quality_flags FROM audio_captures") {
            String(cString: sqlite3_column_text($0, 0))
        }
        XCTAssertEqual(flags, [AudioPreparationMetadata.lowEnergyPending])
        try await reopen()
        try await queries.acknowledgeRecoveryManifest(recording, rawID: rawID)
        let afterAcknowledgement = try await queries.getUntranscribedBatches()
        XCTAssertEqual(afterAcknowledgement.map(\.id), [rawID])
        let deleted = try await queries.deleteTranscription(id: rawID)
        XCTAssertTrue(deleted)
        try await queries.acknowledgeRecoveryManifest(recording, rawID: rawID)
        let retired = try await queries.commitRecoveryRecording(recording, awaitingManifest: true)
        XCTAssertNil(retired)
    }

    func testFirstRecoveryCommitPreservesPreparedPrivacyRead() async throws {
        let retainedID = try await queries.insertRawBatch(startTime: click.addingTimeInterval(-2), endTime: click,
            source: .microphone, audioPath: "audio/batch_prior.m4a", audioSize: 100)
        let reader = try await database.makeRecallReadConnection()
        let readDB = try XCTUnwrap(reader.getConnection())
        let statement = try NativeAudioPrivacyRead.prepare(readDB, sql: "SELECT id FROM audio_captures WHERE id=?")
        defer { reader.finalize(statement) }
        XCTAssertEqual(sqlite3_bind_int64(statement, 1, retainedID), SQLITE_OK)

        let rawID = try await queries.commitRecoveryRecording(makeRecording())
        XCTAssertNotNil(rawID)

        // The first step is intentionally ordered after the independent writer's
        // first recovery commit. Legacy preparation must still fail on an actual
        // privacy schema change, as covered in AudioPrivacyIntervalTests.
        let result = sqlite3_step(statement)
        XCTAssertEqual(result, SQLITE_ROW, "Recovery registration must preserve a prepared audio read")
        if result == SQLITE_ROW {
            XCTAssertEqual(sqlite3_column_int64(statement, 0), retainedID)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
        }
    }

    func testHeldWriterReleasesBeforeRecoveryCommit() async throws {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        XCTAssertEqual(opened, SQLITE_OK)
        let writer = try XCTUnwrap(handle)
        defer { XCTAssertEqual(sqlite3_close(writer), SQLITE_OK) }
        XCTAssertEqual(sqlite3_busy_timeout(connection, 0), SQLITE_OK)
        try PipelineSQL.execute(writer, "BEGIN IMMEDIATE")
        let recording = makeRecording()
        let queries = try XCTUnwrap(self.queries)
        let attempt = Task { try await queries.commitRecoveryRecording(recording) }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(try PipelineSQL.integers(writer, "SELECT COUNT(*) FROM audio_captures"), [0])
        XCTAssertEqual(try PipelineSQL.integers(writer, "SELECT COUNT(*) FROM retrace_recovery_recording"), [0])
        try PipelineSQL.execute(writer, "ROLLBACK")
        let committed = try await attempt.value
        let rawID = try XCTUnwrap(committed)
        try await reopen()
        let replay = try await self.queries.commitRecoveryRecording(recording)
        XCTAssertEqual(replay, rawID)
    }

    func testCommitFailureRollsBackReceiptRowAndPrivacyClock() async throws {
        try PipelineSQL.execute(connection, "PRAGMA foreign_keys=ON")
        try PipelineSQL.execute(connection, "CREATE TABLE recovery_parent(id INTEGER PRIMARY KEY)")
        try PipelineSQL.execute(connection, """
            CREATE TABLE recovery_child(parent_id INTEGER REFERENCES recovery_parent(id) DEFERRABLE INITIALLY DEFERRED)
            """)
        try PipelineSQL.execute(connection, """
            CREATE TEMP TRIGGER recovery_veto AFTER INSERT ON audio_captures
            BEGIN INSERT INTO recovery_child(parent_id) VALUES(100); END
            """)
        let recording = makeRecording()
        do {
            _ = try await queries.commitRecoveryRecording(recording)
            XCTFail("A failure at COMMIT must roll back every change in the attempt")
        } catch DatabaseError.queryExecutionFailed {}
        XCTAssertEqual(sqlite3_get_autocommit(connection), 1)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_recovery_recording"), [0])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_registered_audio_clock"), [0])
        try PipelineSQL.execute(connection, "DROP TRIGGER recovery_veto")
        let retry = try await queries.commitRecoveryRecording(recording)
        let rawID = try XCTUnwrap(retry)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT raw_id FROM retrace_recovery_recording"), [rawID])
    }

    func testHoldAndConfirmedTombstoneFenceWallSourceAndMonotonicClocksAcrossReopen() async throws {
        let prior = makeRecording(offset: -15, nanos: cutoffClock - 15_000_000_000)
        let priorCommit = try await queries.commitRecoveryRecording(prior, awaitingManifest: true)
        let rawID = try XCTUnwrap(priorCommit)
        let interval = UUID()
        let clock = AudioPrivacyInstant(boot: boot, nanos: cutoffClock, date: click)
        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: click, clock: clock)
        _ = try await database.prepareAudioPrivacyMedia(id: interval)

        let outside = makeRecording()
        try await assertPrivacyConflict(outside)
        try await assertPrivacyConflict(prior)
        _ = try await database.confirmAudioErasure(id: interval, peer: nil)
        try await reopen()

        // An independently stepped wall clock, an independently mapped source clock,
        // and an absent trusted clock must each be caught before any row is written.
        try await assertPrivacyConflict(makeRecording(offset: -8))
        try await assertPrivacyConflict(makeRecording(nanos: cutoffClock - 500_000_000))
        try await assertPrivacyConflict(makeRecording(nanos: cutoffClock + 50_000, uncertainty: 100_000))
        try await assertPrivacyConflict(makeRecording(mappedOffset: -8))
        try await assertPrivacyConflict(makeRecording(withoutClock: true))
        try await assertPrivacyConflict(prior)
        let pathOnly = makeRecording()
        try PipelineSQL.execute(connection, "INSERT INTO retrace_audio_privacy_media(path,interval_id) VALUES(?,?)",
                                [.text(pathOnly.relativePath), .text(interval.uuidString)])
        try await assertPrivacyConflict(pathOnly)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [rawID])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT raw_id FROM retrace_recovery_recording"), [rawID])

        let store = try await database.activityStoreID()
        let manifest = AudioMediaManifest(id: prior.id, nativeStoreID: store, source: prior.source,
            relativePath: prior.relativePath, sha256: prior.sha256, frameCount: prior.frameCount,
            sourceRanges: prior.sourceRanges, privacySampleMap: prior.privacySampleMap)
        let work = try await database.reserveStagedRecoveryErasure(interval, recording: prior, original: manifest, originalMissing: false)
        try await database.publishPrivacyMapping(interval, work: work, original: manifest, replacement: nil)
        // There is no media file in this database-only fixture. The real retire
        // transaction still verifies the privacy proof and removes the raw row.
        try await database.retirePrivacyMedia(interval, work: work, original: manifest, remove: {})
        try await reopen()
        let erasedReplay = try await queries.commitRecoveryRecording(prior)
        XCTAssertNil(erasedReplay)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [])
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT raw_id FROM retrace_recovery_recording"), [rawID])

        let otherBoot = makeRecording(boot: UUID())
        let committed = try await queries.commitRecoveryRecording(otherBoot)
        XCTAssertNotNil(committed)
    }

    func testConfirmedIntervalWithoutTrustedClockRejectsUnregisteredReplay() async throws {
        let interval = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: click)
        _ = try await database.prepareAudioPrivacyMedia(id: interval)
        _ = try await database.confirmAudioErasure(id: interval, peer: nil)
        try await assertPrivacyConflict(makeRecording())
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [])
    }

    private var databasePath: String { directory.appendingPathComponent("fixture.sqlite").path }

    private func open() async throws {
        database = DatabaseManager(testingUnencryptedDatabasePath: databasePath)
        try await database.initialize()
        let handle = await database.getConnection()
        connection = try XCTUnwrap(handle)
        queries = AudioTranscriptionQueries(db: connection)
    }

    private func reopen() async throws {
        try await database.close()
        try await open()
    }

    private func assertPrivacyConflict(_ recording: RecoveryRecording) async throws {
        XCTAssertTrue(recording.isValid)
        do {
            _ = try await queries.commitRecoveryRecording(recording)
            XCTFail("Recovery publication must obey the audio privacy fence")
        } catch AudioPrivacyIntervalError.conflict {}
    }

    private func makeRecording(id: UUID = UUID(), offset: Double = 20, nanos: UInt64? = nil, uncertainty: UInt64 = 0,
                               boot: UUID? = nil, withoutClock: Bool = false, mappedOffset: Double? = nil,
                               lowEnergy: Bool = false) -> RecoveryRecording {
        let start = click.addingTimeInterval(offset)
        let frameCount: Int64 = 16_000
        let path = "audio/2027/01/15/batch_\(Schema.dateToTimestamp(start))_microphone_\(id.uuidString.lowercased())_recovery.wav"
        let identity = LiveAudioSampleIdentity(recordingGeneration: boot ?? self.boot, continuityID: id,
            startSample: 0, sampleCount: frameCount, sampleRate: 16_000,
            approximateOrigin: click.addingTimeInterval(mappedOffset ?? offset))
        let clock = AudioPrivacySampleMap(boot: boot ?? self.boot,
            packets: [.init(frame: 0, count: frameCount, nanos: nanos ?? cutoffClock + 20_000_000_000, uncertainty: uncertainty)])
        return RecoveryRecording(id: id, relativePath: path, bytes: frameCount * 2 + 52,
            start: start, end: start.addingTimeInterval(1), source: .microphone, frameCount: frameCount,
            sha256: String(repeating: "a", count: 64), sourceRanges: [.init(source: identity, batchStartSample: 0)],
            sourceMappingIncomplete: false, privacySampleMap: withoutClock ? nil : clock, deferForLowEnergy: lowEnergy)
    }
}
