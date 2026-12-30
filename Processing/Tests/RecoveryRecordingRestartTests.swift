#if DEBUG
import AudioToolbox
import CryptoKit
import Foundation
import Shared
import SQLCipher
import XCTest
@testable import Database
@testable import Processing
@testable import Storage

final class RecoveryRecordingRestartTests: XCTestCase {
    private var root: URL!
    private var database: DatabaseManager!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Skip the native owner’s one-time Rewind offset lookup for this private fixture.
        try withConnection(flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) { connection in
            try PipelineSQL.execute(connection, "CREATE TABLE seed(id INTEGER PRIMARY KEY AUTOINCREMENT)")
            try PipelineSQL.execute(connection, "INSERT INTO sqlite_sequence(name,seq) VALUES('frame',0)")
        }
        try await reopenDatabase()
    }

    override func tearDown() async throws {
        if let database { try await database.close() }
        if let root { try FileManager.default.removeItem(at: root) }
    }

    func testRestartRetriesBlockedCommitAndFailedRegistrationWithoutDuplicateAudio() async throws {
        let writer = AudioSegmentWriter(storageRoot: root)
        let (recording, originalPCM) = try await saveNativeFallback(with: writer)
        let storeID = try await database.activityStoreID()
        let registration = RecoveryRegistrationProbe(recordings: [recording], databasePath: databasePath,
            storeID: storeID, originalPCM: originalPCM)

        let blockedManager = try await makeManager(registration)
        try await holdWriterThroughAttempt(blockedManager)
        let blocked = await blockedManager.recoveryRegistrationPending
        XCTAssertTrue(blocked)
        let blockedCalls = await registration.calls
        XCTAssertTrue(blockedCalls.isEmpty)
        try await assertJournal(writer, recording: recording, retained: true)
        XCTAssertEqual(try ids(in: "audio_captures", column: "id"), [])

        // No live input is needed to commit the original raw row. The first
        // registration deliberately fails after seeing the committed row and clock.
        try await reopenDatabase()
        let failedManager = try await makeManager(registration)
        await runEmptyStream(failedManager)
        let failed = await failedManager.recoveryRegistrationPending
        XCTAssertTrue(failed)
        let firstCalls = await registration.calls
        let first = try XCTUnwrap(firstCalls.first)
        XCTAssertEqual(firstCalls.count, 1)
        XCTAssertEqual(try ids(in: "audio_captures", column: "id"), [first.rawBatchID])
        XCTAssertEqual(try ids(in: "retrace_recovery_recording", column: "raw_id"), [first.rawBatchID])
        try await assertJournal(writer, recording: recording, retained: true)

        try await reopenDatabase()
        let recoveredManager = try await makeManager(registration)
        await runEmptyStream(recoveredManager)
        let stillPending = await recoveredManager.recoveryRegistrationPending
        XCTAssertFalse(stillPending)
        let retriedCalls = await registration.calls
        XCTAssertEqual(retriedCalls.map(\.rawBatchID), [first.rawBatchID, first.rawBatchID])
        try await assertJournal(writer, recording: recording, retained: false)
        XCTAssertEqual(try ids(in: "audio_captures", column: "id"), [first.rawBatchID])

        try await reopenDatabase()
        let cleanManager = try await makeManager(registration)
        await runEmptyStream(cleanManager)
        let finalCalls = await registration.calls
        XCTAssertEqual(finalCalls.count, 2)
        XCTAssertEqual(try ids(in: "audio_captures", column: "id"), [first.rawBatchID])
        XCTAssertEqual(try ids(in: "retrace_recovery_recording", column: "raw_id"), [first.rawBatchID])
        let reopenedQueries = try await queries()
        let committed = try await reopenedQueries.getOldestUntranscribedBatch()
        XCTAssertEqual(committed?.audioPath, recording.relativePath)
        XCTAssertEqual(committed?.id, first.rawBatchID)
        let pcm = try AudioFileDecoder.decodeToPCM(fileURL: first.fileURL)
        XCTAssertEqual(pcm.data, originalPCM)
    }

    func testFailedRegistrationLetsAnotherRecordingProgressAndRetriesOriginalRow() async throws {
        let writer = AudioSegmentWriter(storageRoot: root)
        let (one, pcm) = try await saveNativeFallback(with: writer)
        let (two, _) = try await saveNativeFallback(with: writer)
        let storeID = try await database.activityStoreID()
        let registration = RecoveryRegistrationProbe(recordings: [one, two], databasePath: databasePath,
            storeID: storeID, originalPCM: pcm)

        let manager = try await makeManager(registration)
        await runEmptyStream(manager)
        let registrationPending = await manager.recoveryRegistrationPending
        XCTAssertTrue(registrationPending)
        let attempts = await registration.calls
        XCTAssertEqual(attempts.count, 2)
        let failed = try XCTUnwrap(attempts.first)
        let completed = try XCTUnwrap(attempts.dropFirst().first)
        XCTAssertEqual(Set(attempts.map(\.relativePath)), Set([one.relativePath, two.relativePath]))
        let retained = try XCTUnwrap([one, two].first { $0.relativePath == failed.relativePath })
        try await assertJournal(writer, recording: retained, retained: true)
        let rowIDs = [failed.rawBatchID, completed.rawBatchID].sorted()
        XCTAssertEqual(try ids(in: "audio_captures", column: "id"), rowIDs)
        XCTAssertEqual(try ids(in: "retrace_recovery_recording", column: "raw_id"), rowIDs)
        XCTAssertEqual(try rawIDs(withStatus: "awaiting_media"), [failed.rawBatchID])
        XCTAssertEqual(try rawIDs(withStatus: "pending"), [completed.rawBatchID])

        try await reopenDatabase()
        let restarted = try await makeManager(registration)
        await runEmptyStream(restarted)
        let stillPending = await restarted.recoveryRegistrationPending
        XCTAssertFalse(stillPending)
        let replayed = await registration.calls
        XCTAssertEqual(replayed.map(\.relativePath), [failed.relativePath, completed.relativePath, failed.relativePath])
        XCTAssertEqual(replayed.map(\.rawBatchID), [failed.rawBatchID, completed.rawBatchID, failed.rawBatchID])
        try await assertJournal(writer, recording: retained, retained: false)
        XCTAssertEqual(try ids(in: "audio_captures", column: "id"), rowIDs)
        XCTAssertEqual(try ids(in: "retrace_recovery_recording", column: "raw_id"), rowIDs)
        XCTAssertEqual(try rawIDs(withStatus: "awaiting_media"), [])
        XCTAssertEqual(try rawIDs(withStatus: "pending"), rowIDs)
    }

    private var databasePath: String { root.appendingPathComponent("recovery.sqlite").path }

    private func reopenDatabase() async throws {
        if let database { try await database.close() }
        database = DatabaseManager(testingUnencryptedDatabasePath: databasePath)
        try await database.initialize()
    }

    private func queries() async throws -> AudioTranscriptionQueries {
        let handle = await database.getConnection()
        return AudioTranscriptionQueries(db: try XCTUnwrap(handle))
    }

    private func makeManager(_ probe: RecoveryRegistrationProbe) async throws -> AudioProcessingManager {
        let manager = AudioProcessingManager(transcriptionService: MockTranscriptionService(),
            transcriptionQueries: try await queries(), audioWriter: AudioSegmentWriter(storageRoot: root),
            governor: RecoveryNoInferenceGovernor(), config: .init(maxBufferDuration: 1))
        let installed = await manager.setPersistedBatchRegistration { receipt in try await probe.register(receipt) }
        XCTAssertTrue(installed)
        return manager
    }

    private func holdWriterThroughAttempt(_ manager: AudioProcessingManager) async throws {
        let connection = await database.getConnection()
        XCTAssertEqual(sqlite3_busy_timeout(try XCTUnwrap(connection), 0), SQLITE_OK)
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(databasePath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        defer { if let handle { XCTAssertEqual(sqlite3_close(handle), SQLITE_OK) } }
        XCTAssertEqual(status, SQLITE_OK)
        let blocker = try XCTUnwrap(handle)
        try PipelineSQL.execute(blocker, "BEGIN IMMEDIATE")
        defer { XCTAssertNoThrow(try PipelineSQL.execute(blocker, "ROLLBACK")) }
        let began = ContinuousClock.now
        await runEmptyStream(manager)
        XCTAssertGreaterThanOrEqual(began.duration(to: ContinuousClock.now), .seconds(1))
        XCTAssertEqual(try PipelineSQL.integers(blocker, "SELECT count(*) FROM audio_captures"), [0])
    }

    private func runEmptyStream(_ manager: AudioProcessingManager) async {
        let (stream, continuation) = AsyncStream<CapturedAudio>.makeStream()
        continuation.finish()
        await manager.startProcessing(audioStream: stream)
    }

    private func assertJournal(_ writer: AudioSegmentWriter, recording: RecoveryRecording,
                               retained: Bool) async throws {
        let page = try await writer.pendingRecoveryRecordings()
        XCTAssertEqual(page.ready, retained ? [recording] : [])
        XCTAssertFalse(page.incomplete)
    }

    private func withConnection<T>(flags: Int32, _ read: (OpaquePointer) throws -> T) throws -> T {
        try withRecoveryFixtureConnection(path: databasePath, flags: flags, read)
    }

    private func ids(in table: String, column: String) throws -> [Int64] {
        try withConnection(flags: SQLITE_OPEN_READONLY) {
            try PipelineSQL.integers($0, "SELECT \(column) FROM \(table) ORDER BY \(column)")
        }
    }

    private func rawIDs(withStatus status: String) throws -> [Int64] {
        try withConnection(flags: SQLITE_OPEN_READONLY) {
            try PipelineSQL.integers($0, """
                SELECT id FROM audio_captures WHERE transcript_status=? AND audio_variant='raw' ORDER BY id
                """, [.text(status)])
        }
    }

    private func saveNativeFallback(with writer: AudioSegmentWriter) async throws -> (RecoveryRecording, Data) {
        let day = "2027/01/15"
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let samples = (0..<16_000).map { Int16(sin(Double($0) * 0.08) * 2_000).littleEndian }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let boot = UUID()
        let origin = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: UUID(), startSample: 16_000,
            sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: start.addingTimeInterval(-1))
        let sampleClock = AudioPrivacySampleMap(boot: boot, packets: [
            .init(frame: 0, count: 8_000, nanos: 600_000_000_000, uncertainty: 5_000),
            .init(frame: 8_000, count: 8_000, nanos: 600_500_000_000, uncertainty: 5_000)
        ])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("audio/" + day), withIntermediateDirectories: true)
        let rejected = NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioConverterErr_FormatNotSupported))
        let saved = try await writer.recoverUnsupportedAAC(rejected, pcm: pcm, sampleRate: 16_000, channels: 1,
            source: .microphone, timestampMs: Int(start.timeIntervalSince1970 * 1_000), day: day) { id, path, bytes, digest in
            RecoveryRecording(id: id, relativePath: path, bytes: bytes, start: start,
                end: start.addingTimeInterval(1), source: .microphone, frameCount: 16_000, sha256: digest,
                sourceRanges: [.init(source: origin, batchStartSample: 0)], sourceMappingIncomplete: false,
                privacySampleMap: sampleClock, deferForLowEnergy: false)
        }
        return (try XCTUnwrap(saved.recovery), pcm)
    }
}

private actor RecoveryRegistrationProbe {
    private enum Failure: Error { case registrationUnavailable }

    let recordings: [String: RecoveryRecording]
    let databasePath: String
    let storeID: UUID
    let originalPCM: Data
    private(set) var calls: [PersistedAudioBatchReceipt] = []

    init(recordings: [RecoveryRecording], databasePath: String, storeID: UUID, originalPCM: Data) {
        self.recordings = Dictionary(uniqueKeysWithValues: recordings.map { ($0.relativePath, $0) })
        self.databasePath = databasePath
        self.storeID = storeID
        self.originalPCM = originalPCM
    }

    func register(_ receipt: PersistedAudioBatchReceipt) throws -> AudioMediaManifest {
        let recording = try XCTUnwrap(recordings[receipt.relativePath])
        let map = try XCTUnwrap(recording.privacySampleMap)
        XCTAssertEqual(receipt.relativePath, recording.relativePath)
        XCTAssertEqual(receipt.startTimestamp, recording.start)
        XCTAssertEqual(receipt.endTimestamp, recording.end)
        XCTAssertEqual(receipt.frameCount, recording.frameCount)
        XCTAssertEqual(receipt.fileSize, recording.bytes)
        XCTAssertEqual(receipt.sourceRanges, recording.sourceRanges)
        XCTAssertEqual(receipt.privacySampleMap, map)
        XCTAssertFalse(receipt.sourceMappingIncomplete)
        try withRecoveryFixtureConnection(path: databasePath, flags: SQLITE_OPEN_READONLY) { reader in
            let rows = try PipelineSQL.integers(reader, """
                SELECT id FROM audio_captures WHERE audio_path=? AND text='' AND source='microphone'
                    AND audio_variant='raw' AND transcript_status='awaiting_media' AND start_time=? AND end_time=?
                """, [.text(receipt.relativePath), .integer(Schema.dateToTimestamp(recording.start)),
                      .integer(Schema.dateToTimestamp(recording.end))])
            XCTAssertEqual(rows, [receipt.rawBatchID], "An independent SQLite reader sees the committed raw row before registration")
            let envelope = try PipelineSQL.query(reader, """
                SELECT lo,hi FROM retrace_registered_audio_clock WHERE path=? AND boot=? AND sha=?
                """, [.text(receipt.relativePath), .text(map.boot.uuidString), .text(recording.sha256)]) {
                [sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)]
            }
            XCTAssertEqual(envelope, [[599_999_995_000, 601_000_005_000]])
        }
        let bytes = try Data(contentsOf: receipt.fileURL)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, recording.sha256)
        XCTAssertEqual(try AudioFileDecoder.decodeVerified(bytes, expectedFrames: receipt.frameCount).data, originalPCM)
        calls.append(receipt)
        if calls.count == 1 { throw Failure.registrationUnavailable }
        return AudioMediaManifest(id: recording.id, nativeStoreID: storeID, source: recording.source,
            relativePath: receipt.relativePath, sha256: digest, frameCount: receipt.frameCount,
            sourceRanges: receipt.sourceRanges, privacySampleMap: receipt.privacySampleMap)
    }
}

private struct RecoveryNoInferenceGovernor: BackgroundProcessingProtocol {
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        XCTFail("Replaying an interrupted save with no model must not request inference")
        throw CancellationError()
    }

    func release(_ permit: BackgroundProcessingPermit) async {}
}

private func withRecoveryFixtureConnection<T>(path: String, flags: Int32,
                                               _ operation: (OpaquePointer) throws -> T) throws -> T {
    var handle: OpaquePointer?
    let opened = sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil)
    defer { if let handle { XCTAssertEqual(sqlite3_close(handle), SQLITE_OK) } }
    XCTAssertEqual(opened, SQLITE_OK)
    return try operation(XCTUnwrap(handle))
}
#endif
