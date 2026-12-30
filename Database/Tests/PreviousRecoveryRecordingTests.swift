import Foundation
import Shared
import SQLCipher
import XCTest
@testable import Database

final class PreviousRecoveryRecordingTests: XCTestCase {
    func testOlderWaveClockRequiresMatchingProofOnSelectionAndMutation() async throws {
        let fixture = try await makeOlderWAVE()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let oldSelection = try await fixture.queries.getOldestUntranscribedBatch()
        let old = try XCTUnwrap(oldSelection)
        XCTAssertFalse(old.requiresVerifiedRecoveryPCM)
        let manifest = makeManifest(for: old, store: fixture.store)
        try await fixture.database.registerAudioPrivacyClock(manifest)

        let newSelection = try await fixture.queries.getOldestUntranscribedBatch()
        let current = try XCTUnwrap(newSelection)
        XCTAssertEqual(current.id, old.id)
        XCTAssertTrue(current.requiresVerifiedRecoveryPCM)
        let wrong = makeManifest(for: old, store: fixture.store, digest: String(repeating: "b", count: 64))
        let matches = try await fixture.queries.pendingRecoveryMediaMatches(old, manifest: manifest)
        let mismatches = try await fixture.queries.pendingRecoveryMediaMatches(old, manifest: wrong)
        let reviewedOld = try await fixture.queries.recoveryReviewMediaMatches(manifest)
        let reviewedWrong = try await fixture.queries.recoveryReviewMediaMatches(wrong)
        XCTAssertTrue(matches)
        XCTAssertFalse(mismatches)
        XCTAssertTrue(reviewedOld)
        XCTAssertFalse(reviewedWrong)

        let without = try await fixture.queries.completePendingRawBatch(old, with: [record(old)])
        let wrongProof = try await fixture.queries.completePendingRawBatch(old, with: [record(old)],
            verifiedExcerptMedia: proof(for: old, manifest: wrong))
        XCTAssertFalse(without, "An older selection cannot bypass registration added before commit")
        XCTAssertFalse(wrongProof)
        let completed = try await fixture.queries.completePendingRawBatch(old, with: [record(old)],
            verifiedExcerptMedia: proof(for: old, manifest: manifest))
        XCTAssertTrue(completed)
        try await fixture.database.close()
    }

    func testClocklessOlderWaveChecksSuppliedManifestAgainstRawGeometry() async throws {
        let fixture = try await makeOlderWAVE()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let selection = try await fixture.queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(selection)
        XCTAssertFalse(batch.requiresVerifiedRecoveryPCM)
        let registered = makeManifest(for: batch, store: fixture.store, clock: false)
        let wrong = makeManifest(for: batch, store: fixture.store, frames: 15_999, clock: false)
        let matches = try await fixture.queries.pendingRecoveryMediaMatches(batch, manifest: registered)
        let mismatches = try await fixture.queries.pendingRecoveryMediaMatches(batch, manifest: wrong)
        XCTAssertTrue(matches)
        XCTAssertFalse(mismatches)
        let wrongProof = try await fixture.queries.completePendingRawBatch(batch, with: [record(batch)],
            verifiedExcerptMedia: proof(for: batch, manifest: wrong))
        XCTAssertFalse(wrongProof)
        let completed = try await fixture.queries.completePendingRawBatch(batch, with: [record(batch)],
            verifiedExcerptMedia: proof(for: batch, manifest: registered))
        XCTAssertTrue(completed)
        try await fixture.database.close()
    }

    private func makeOlderWAVE() async throws
        -> (root: URL, database: DatabaseManager, queries: AudioTranscriptionQueries, store: UUID) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("private.db").path
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        let seed = try XCTUnwrap(handle)
        try PipelineSQL.execute(seed, "CREATE TABLE seed(id INTEGER PRIMARY KEY AUTOINCREMENT)")
        try PipelineSQL.execute(seed, "INSERT INTO sqlite_sequence(name,seq) VALUES('frame',0)")
        XCTAssertEqual(sqlite3_close(seed), SQLITE_OK)
        let database = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await database.initialize()
        let handleAfterOpen = await database.getConnection()
        let db = try XCTUnwrap(handleAfterOpen)
        try PipelineSQL.execute(db, "DROP TRIGGER IF EXISTS main.retrace_recovery_review_after_delete")
        try PipelineSQL.execute(db, "DROP TABLE IF EXISTS main.retrace_recovery_review_sources")
        try PipelineSQL.execute(db, "DROP TABLE IF EXISTS main.retrace_registered_audio_clock")
        let queries = AudioTranscriptionQueries(db: db)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let recovery = "audio/2027/01/15/batch_1800000000000_microphone_\(UUID().uuidString.lowercased())_recovery.wav"
        _ = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(1), source: .microphone,
            audioPath: recovery, audioSize: 32_052)
        return (root, database, queries, try await database.activityStoreID())
    }

    private func makeManifest(for batch: UntranscribedBatch, store: UUID, digest: String = String(repeating: "a", count: 64),
                              frames: Int64 = 16_000, clock: Bool = true) -> AudioMediaManifest {
        let boot = UUID()
        let map = AudioPrivacySampleMap(boot: boot,
            packets: [.init(frame: 0, count: frames, nanos: 600_000_000_000, uncertainty: 0)])
        let source = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: UUID(), startSample: 0,
            sampleCount: frames, sampleRate: 16_000, approximateOrigin: batch.startTime)
        return .init(nativeStoreID: store, source: batch.source, relativePath: batch.audioPath, sha256: digest,
            frameCount: frames, sourceRanges: [.init(source: source, batchStartSample: 0)], privacySampleMap: clock ? map : nil)
    }

    private func proof(for batch: UntranscribedBatch, manifest: AudioMediaManifest) -> UntranscribedBatch.VerifiedMedia {
        .init(rowID: batch.id, manifest: manifest, privacyFence: .init(), isCurrent: { true })
    }

    private func record(_ batch: UntranscribedBatch) -> AudioTranscriptionQueries.TranscriptionBatchRecord {
        (nil, "Previously registered recording", batch.startTime, batch.endTime, batch.source, nil,
         [], batch.audioPath, 1, batch.audioPath, "transcribed", nil, "raw", nil)
    }
}
