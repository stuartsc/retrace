import Foundation
import Shared
import SQLCipher
import XCTest
@testable import Database

final class LocalWordingApprovalTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000.003)
    private let path = "audio/2027/01/15/batch_1800000000003_microphone_approval.m4a"
    private let savedText = "Keep the original café invoice wording."
    private let alternative = "Approve the revised receipt wording."
    private var directory: URL!
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var connection: OpaquePointer!

    private var databasePath: String { directory.appendingPathComponent("fixture.sqlite").path }
    private var checkedFlags: String {
        [AudioPreparationMetadata.reviewedWindowedExcerpt, AudioPreparationMetadata.wordReview,
         AudioPreparationMetadata.contextRequested].joined(separator: ",")
    }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databasePath, &handle), SQLITE_OK)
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

    func testConfirmationPublishesUntimedLatestPassAndUndoRestoresExactOriginalAfterReopen() async throws {
        let (original, manifest) = try await seedOriginal(contextChecked: true)
        let earlySearch = try await queries.searchTranscriptions(query: "receipt")
        let rawAnchor = try await queries.localWordingAnchor(original, manifest: manifest)
        XCTAssertTrue(earlySearch.isEmpty)
        XCTAssertEqual(rawAnchor?.samples, 0..<240_000)
        XCTAssertEqual(rawAnchor?.recognisedRanges, [])
        let result = try await confirm(original, with: manifest)
        let confirmed = try XCTUnwrap(result)
        XCTAssertEqual(confirmed.text, alternative)
        XCTAssertEqual(confirmed.source, original.source)
        XCTAssertEqual(confirmed.startTime, original.startTime)
        XCTAssertEqual(confirmed.endTime, original.endTime)
        XCTAssertEqual(confirmed.audioPath, path)
        XCTAssertEqual(confirmed.batchAudioPath, path)
        XCTAssertEqual(confirmed.transcriptionPass, 3)
        XCTAssertEqual(confirmed.transcriptStatus, "transcribed")
        XCTAssertNil(confirmed.confidence)
        XCTAssertTrue(AudioPreparationMetadata.isLocalConfirmedWording(confirmed.qualityFlags))
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures ORDER BY id"),
            [original.id, confirmed.id])
        let storedBounds = try PipelineSQL.query(connection,
            "SELECT start_time,end_time FROM audio_captures ORDER BY id") {
                [sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)]
            }
        XCTAssertEqual(storedBounds.first, storedBounds.last)

        try await database.close()
        try await open()
        let hiddenOriginal = try await queries.getContextEntry(id: original.id)
        let latest = try await queries.getContextEntry(id: confirmed.id)
        let retained = try await queries.originalForLocalWording(confirmed, manifest: manifest)
        let approvedAnchor = try await queries.localWordingAnchor(confirmed, manifest: manifest)
        let replacedSearch = try await queries.searchTranscriptions(query: "invoice")
        let approvedSearch = try await queries.searchTranscriptions(query: "receipt")
        let queuedRecording = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        XCTAssertNil(hiddenOriginal)
        XCTAssertEqual(latest, confirmed)
        XCTAssertEqual(retained, original)
        XCTAssertEqual(approvedAnchor, rawAnchor)
        XCTAssertFalse(confirmed.isConversationOverlapRecording)
        XCTAssertTrue(replacedSearch.isEmpty)
        XCTAssertEqual(approvedSearch.map(\.id), [confirmed.id])
        XCTAssertNil(queuedRecording)

        let undone = try await undo(confirmed, with: manifest)
        let repeatedUndo = try await undo(confirmed, with: manifest)
        let restored = try await queries.getContextEntry(id: original.id)
        let restoredSearch = try await queries.searchTranscriptions(query: "invoice")
        let undoneSearch = try await queries.searchTranscriptions(query: "receipt")
        XCTAssertTrue(undone)
        XCTAssertFalse(repeatedUndo)
        XCTAssertEqual(restored, original)
        XCTAssertEqual(restoredSearch.map(\.id), [original.id])
        XCTAssertTrue(undoneSearch.isEmpty)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [original.id])
    }

    func testListenerChoiceCannotPromptAnotherRecordingOrBeConfusedWithARealPass() async throws {
        let (raw, manifest) = try await seedOriginal()
        let next = "audio/2027/01/15/batch_1800000010003_microphone_next.m4a"
        let id = try await queries.insertRawBatch(startTime: start.addingTimeInterval(10),
            endTime: start.addingTimeInterval(25), source: .microphone, audioPath: next, audioSize: 48_000)
        try await queries.updateBatchOutcome(id: id, text: "It was a quiet morning by the bay.",
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw", qualityFlags: checkedFlags)
        let target = try await queries.recordingForRefinement(batchAudioPath: next, inputPass: 1)
        let recording = try XCTUnwrap(target)
        let approval = try await confirm(raw, with: manifest)
        let confirmed = try XCTUnwrap(approval)
        let prompt = try await queries.refinementContext(forBatchPath: next, recording: recording)
        XCTAssertNil(prompt)
        let reverted = try await undo(confirmed, with: manifest)
        XCTAssertTrue(reverted)
        _ = try await queries.insertTranscription(sessionID: nil, text: alternative,
            startTime: raw.startTime, endTime: raw.endTime, source: raw.source, confidence: nil, words: [],
            audioPath: path, transcriptionPass: 2, batchAudioPath: path)
        let neighbour = try await queries.refinementContext(forBatchPath: next, recording: recording)
        XCTAssertEqual(neighbour?.text, alternative)
    }

    func testMalformedPassNumberCannotImpersonateAnOriginalOrApproval() async throws {
        let (raw, manifest) = try await seedOriginal()
        try PipelineSQL.execute(connection, "UPDATE audio_captures SET transcription_pass=4294967297 WHERE id=?",
                                [.integer(raw.id)])
        let refused = try await confirm(raw, with: manifest)
        XCTAssertNil(refused)
        try PipelineSQL.execute(connection, "UPDATE audio_captures SET transcription_pass=1 WHERE id=?", [.integer(raw.id)])
        let saved = try await confirm(raw, with: manifest)
        let confirmed = try XCTUnwrap(saved)
        try PipelineSQL.execute(connection, "UPDATE audio_captures SET transcription_pass=4294967299 WHERE id=?",
                                [.integer(confirmed.id)])
        let rejected = try await undo(confirmed, with: manifest)
        XCTAssertFalse(rejected)
    }

    func testConfirmationRefusesWithoutCurrentConsentAndExactWording() async throws {
        let (original, manifest) = try await seedOriginal()
        let revoked = NativeMutationFence()
        revoked.closeAdmission()
        let revokedResult = try await confirm(original, with: manifest, fence: revoked)
        let changedMedia = try await confirm(original, with: manifest, mediaIsCurrent: { false })
        let wrongSource = try await makeManifest(source: .system)
        let wrongTrackResult = try await confirm(original, with: wrongSource)
        XCTAssertNil(revokedResult)
        XCTAssertNil(changedMedia)
        XCTAssertNil(wrongTrackResult)

        let decomposed = savedText.decomposedStringWithCanonicalMapping
        XCTAssertEqual(decomposed, savedText)
        XCTAssertFalse(decomposed.utf8.elementsEqual(savedText.utf8))
        try PipelineSQL.execute(connection, "UPDATE audio_captures SET text=? WHERE id=?",
                                [.text(decomposed), .integer(original.id)])
        let staleResult = try await confirm(original, with: manifest)
        XCTAssertNil(staleResult)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [original.id])
    }

    func testOtherPassAndGenericWriterDoNotApproveOrUndoWording() async throws {
        let (original, manifest) = try await seedOriginal()
        do {
            _ = try await queries.insertTranscription(sessionID: nil, text: alternative,
                startTime: original.startTime, endTime: original.endTime, source: original.source,
                confidence: nil, words: [], audioPath: path, transcriptionPass: 3, batchAudioPath: path,
                qualityFlags: AudioPreparationMetadata.localConfirmedWording)
            XCTFail("A generic insertion must not publish this receipt")
        } catch DatabaseError.queryExecutionFailed {}
        let id = try await queries.insertTranscription(sessionID: nil, text: alternative,
            startTime: original.startTime, endTime: original.endTime, source: original.source,
            confidence: nil, words: [], audioPath: path, transcriptionPass: 2, batchAudioPath: path)
        let sibling = try await queries.getContextEntry(id: id)
        let other = try XCTUnwrap(sibling)
        let result = try await confirm(original, with: manifest)
        let undone = try await undo(other, with: manifest)
        XCTAssertNil(result)
        XCTAssertFalse(undone)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures ORDER BY id"), [original.id, id])
    }

    func testUndoRejectsChangedMediaMissingOriginalAndAnEditedOriginal() async throws {
        let (original, manifest) = try await seedOriginal()
        let result = try await confirm(original, with: manifest)
        let confirmed = try XCTUnwrap(result)
        let unavailable = try await undo(confirmed, with: manifest, mediaIsCurrent: { false })
        let otherManifest = try await makeManifest()
        let rebound = try await undo(confirmed, with: otherManifest)
        let modifiedClock = AudioMediaManifest(id: manifest.id, nativeStoreID: manifest.nativeStoreID,
            source: manifest.source, relativePath: manifest.relativePath, sha256: manifest.sha256,
            frameCount: manifest.frameCount, sourceRanges: otherManifest.sourceRanges)
        let wrongClock = try await queries.localWordingAnchor(confirmed, manifest: modifiedClock)
        XCTAssertNil(wrongClock)
        try PipelineSQL.execute(connection, "UPDATE audio_captures SET text='changed' WHERE id=?", [.integer(original.id)])
        let edited = try await undo(confirmed, with: manifest)
        try PipelineSQL.execute(connection, "DELETE FROM audio_captures WHERE id=?", [.integer(original.id)])
        let missing = try await undo(confirmed, with: manifest)
        XCTAssertFalse(unavailable)
        XCTAssertFalse(rebound)
        XCTAssertFalse(edited)
        XCTAssertFalse(missing)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [confirmed.id])
    }

    func testPrivacyHoldFencesApprovalAndUndoOnTheWriter() async throws {
        let (original, manifest) = try await seedOriginal()
        let hold = UUID()
        let click = original.endTime.addingTimeInterval(1)
        _ = try await database.holdFiveMinutesOfAudio(id: hold, clickedAt: click)
        let hidden = try await confirm(original, with: manifest)
        XCTAssertNil(hidden)
        _ = try await database.cancelAudioPrivacyHold(id: hold)

        let result = try await confirm(original, with: manifest)
        let confirmed = try XCTUnwrap(result)
        let nextHold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: nextHold, clickedAt: click)
        let retained = try await queries.originalForLocalWording(confirmed, manifest: manifest)
        let undoWhileHidden = try await undo(confirmed, with: manifest)
        XCTAssertNil(retained)
        XCTAssertFalse(undoWhileHidden)
        _ = try await database.cancelAudioPrivacyHold(id: nextHold)
        let restored = try await queries.getContextEntry(id: confirmed.id)
        XCTAssertEqual(restored, confirmed)
    }

    func testEditorRevocationDuringCommitKeepsTheCurrentPass() async throws {
        let (original, manifest) = try await seedOriginal()
        let editor = NativeMutationFence()
        let aborted = try await queries.confirmLocalWording(original, proposed: alternative, manifest: manifest,
            privacyFence: NativeMutationFence(), editorFence: editor, mediaIsCurrent: {
                editor.closeAdmission()
                return true
            })
        XCTAssertNil(aborted)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT id FROM audio_captures"), [original.id])

        let sharedFence = NativeMutationFence()
        let result = try await queries.confirmLocalWording(original, proposed: alternative, manifest: manifest,
            privacyFence: sharedFence, editorFence: sharedFence, mediaIsCurrent: { true })
        let confirmed = try XCTUnwrap(result)
        let undoEditor = NativeMutationFence()
        let undone = try await queries.undoLocalWording(confirmed, manifest: manifest, privacyFence: NativeMutationFence(),
            editorFence: undoEditor, mediaIsCurrent: {
                undoEditor.closeAdmission()
                return true
            })
        XCTAssertFalse(undone)
        let latest = try await queries.getContextEntry(id: confirmed.id)
        XCTAssertEqual(latest, confirmed)
    }

    func testRoutineReviewAndPipelineResetKeepTheApprovedPass() async throws {
        let (original, manifest) = try await seedOriginal()
        let result = try await confirm(original, with: manifest)
        let confirmed = try XCTUnwrap(result)
        let marked = try await queries.markBatchRefinementAttempted(batchAudioPath: path, transcriptionPass: 3,
            transcriptStatus: "needs_review", qualityFlag: "retry")
        try await queries.updateTranscriptionText(id: confirmed.id, text: "Routine automated replacement")
        try PipelineSQL.execute(connection, "UPDATE audio_captures SET pipeline_version=1 WHERE id=?", [.integer(confirmed.id)])
        let reset = try await queries.resetStalePipelineRecords()
        let latest = try await queries.getContextEntry(id: confirmed.id)
        XCTAssertEqual(marked, 0)
        XCTAssertEqual(reset.resetCount, 0)
        XCTAssertEqual(latest, confirmed)
    }

    private func open() async throws {
        database = DatabaseManager(testingUnencryptedDatabasePath: databasePath)
        try await database.initialize()
        let handle = await database.getConnection()
        connection = try XCTUnwrap(handle)
        queries = AudioTranscriptionQueries(db: connection)
    }

    private func seedOriginal(contextChecked: Bool = false) async throws -> (AudioTranscription, AudioMediaManifest) {
        let id = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(15),
            source: .microphone, audioPath: path, audioSize: 48_000)
        let flags = contextChecked ? checkedFlags + "," + AudioPreparationMetadata.contextReview : checkedFlags
        try await queries.updateBatchOutcome(id: id, text: savedText, transcriptStatus: "needs_review",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags)
        let row = try await queries.getContextEntry(id: id)
        return (try XCTUnwrap(row), try await makeManifest())
    }

    private func makeManifest(source: AudioSource = .microphone) async throws -> AudioMediaManifest {
        let sampleIdentity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: start)
        return AudioMediaManifest(nativeStoreID: try await database.activityStoreID(),
            source: source, relativePath: path, sha256: String(repeating: "a", count: 64),
            frameCount: sampleIdentity.sampleCount, sourceRanges: [.init(source: sampleIdentity, batchStartSample: 0)])
    }

    private func confirm(_ row: AudioTranscription, with manifest: AudioMediaManifest,
                         fence: NativeMutationFence = NativeMutationFence(),
                         mediaIsCurrent: @escaping @Sendable () -> Bool = { true }) async throws -> AudioTranscription? {
        try await queries.confirmLocalWording(row, proposed: alternative, manifest: manifest, privacyFence: fence,
                                             mediaIsCurrent: mediaIsCurrent)
    }

    private func undo(_ row: AudioTranscription, with manifest: AudioMediaManifest,
                      mediaIsCurrent: @escaping @Sendable () -> Bool = { true }) async throws -> Bool {
        try await queries.undoLocalWording(row, manifest: manifest, privacyFence: NativeMutationFence(),
                                         mediaIsCurrent: mediaIsCurrent)
    }
}
