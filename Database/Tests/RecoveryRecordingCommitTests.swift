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
        XCTAssertTrue(batch.requiresVerifiedRecoveryPCM)
        let unverified = try await queries.completePendingRawBatch(batch, with: [row])
        XCTAssertFalse(unverified)
        let media = try await proofForOriginal(recording, rawID: batch.id)
        let completed = try await queries.completePendingRawBatch(batch, with: [row], verifiedExcerptMedia: media)
        XCTAssertTrue(completed)
        try await reopen()
        let replay = try await queries.commitRecoveryRecording(recording)
        XCTAssertNil(replay)
        let retained = try PipelineSQL.integers(connection, "SELECT id FROM audio_captures")
        XCTAssertEqual(retained.count, 1)
        XCTAssertNotEqual(retained.first, rawID)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT raw_id FROM retrace_recovery_recording"), [rawID])
    }

    func testAutomaticReviewFindsCompletedRecoveryAfterRestartAndRawRetirement() async throws {
        let empty = try await queries.hasRecoveryRecordingsForReview()
        XCTAssertFalse(empty)
        try PipelineSQL.execute(connection, "DROP TABLE main.retrace_recovery_recording")
        let absent = try await queries.hasRecoveryRecordingsForReview()
        XCTAssertFalse(absent)

        let recording = makeRecording()
        let committed = try await queries.commitRecoveryRecording(recording)
        let rawID = try XCTUnwrap(committed)
        let waitingForWords = try await queries.hasRecoveryRecordingsForReview(now: click)
        XCTAssertFalse(waitingForWords)
        let pending = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(pending)
        let row: AudioTranscriptionQueries.TranscriptionBatchRecord = (
            nil, "Words from the recovered recording", batch.startTime, batch.endTime, batch.source, 0.55,
            [], batch.audioPath, 1, batch.audioPath, "transcribed", nil, "raw", nil
        )
        XCTAssertTrue(batch.requiresVerifiedRecoveryPCM)
        let unverified = try await queries.completePendingRawBatch(batch, with: [row])
        XCTAssertFalse(unverified)
        let media = try await proofForOriginal(recording, rawID: batch.id)
        let completed = try await queries.completePendingRawBatch(batch, with: [row], verifiedExcerptMedia: media)
        XCTAssertTrue(completed)
        try await reopen()

        let durable = try await queries.hasRecoveryRecordingsForReview(now: click)
        XCTAssertTrue(durable)
        let remainingRaw = try PipelineSQL.integers(connection, "SELECT id FROM audio_captures WHERE id=?", [.integer(rawID)])
        XCTAssertTrue(remainingRaw.isEmpty)
        let contextStart = recording.start.addingTimeInterval(-10)
        let contextPath = "audio/2027/01/15/batch_\(Schema.dateToTimestamp(contextStart))_context.m4a"
        _ = try await queries.insertTranscription(sessionID: nil, text: "An earlier sentence supplies separate context", startTime: contextStart,
            endTime: contextStart.addingTimeInterval(2), source: recording.source, confidence: 0.9, words: [],
            audioPath: contextPath, batchAudioPath: contextPath)

        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            let passTwo = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: click, before: nil, excluding: [])
            guard case .candidate(let first) = passTwo else { return XCTFail("Expected review of the completed WAVE recording") }
            XCTAssertEqual(first.path, recording.relativePath)
            let firstInput = try await queries.automaticRecordingForRefinement(batchAudioPath: first.path, inputPass: first.inputPass)
            XCTAssertEqual(firstInput?.startTime, recording.start)

            let revised: AudioTranscriptionQueries.TranscriptionBatchRecord = (
                nil, "Revised words from the recovered recording", batch.startTime, batch.endTime, batch.source, 0.55,
                [], batch.audioPath, 2, batch.audioPath, "needs_review", nil, "raw", nil
            )
            _ = try await queries.replacePass1RecordsForBatch(batchAudioPath: first.path, with: [revised],
                                                            expectedRecording: try XCTUnwrap(firstInput))
            let passThree = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: click,
                before: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
            guard case .candidate(let second) = passThree else { return XCTFail("Expected contextual review of the same WAVE recording") }
            XCTAssertEqual(second.path, recording.relativePath)
            XCTAssertEqual(second.inputPass, 2)
            let secondInput = try await queries.automaticRecordingForRefinement(batchAudioPath: second.path, inputPass: second.inputPass)
            XCTAssertEqual(secondInput?.startTime, recording.start)
            let contextPending = try await queries.hasRecoveryRecordingsForReview(now: click)
            XCTAssertTrue(contextPending)
            let final: AudioTranscriptionQueries.TranscriptionBatchRecord = (
                nil, "Final words from the recovered recording", batch.startTime, batch.endTime, batch.source, 0.85,
                [], batch.audioPath, 3, batch.audioPath, "transcribed", nil, "raw", nil
            )
            let saved = try await queries.replacePass2RecordsForBatch(batchAudioPath: second.path, with: [final],
                                                                     expectedRecording: try XCTUnwrap(secondInput))
            XCTAssertEqual(saved.count, 1)
            let exhausted = try await queries.hasRecoveryRecordingsForReview(now: click)
            XCTAssertFalse(exhausted)
        }
        try await reopen()
        let stillExhausted = try await queries.hasRecoveryRecordingsForReview(now: click)
        XCTAssertFalse(stillExhausted)
    }

    func testStagedRecoveryCutWithoutOriginalReceiptRetainsSuccessorReviewClock() async throws {
        let (start, original, successor) = try await publishStagedSuccessorForReview()
        let store = original.nativeStoreID
        let path = original.relativePath
        let successorPath = successor.relativePath
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_recovery_recording"), [0])

        let pending = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(pending)
        XCTAssertEqual(batch.audioPath, successorPath)
        XCTAssertTrue(batch.requiresVerifiedRecoveryMedia)
        XCTAssertEqual(batch.startTime, start)
        let row: AudioTranscriptionQueries.TranscriptionBatchRecord = (
            nil, "Retained speech after the privacy cut", batch.startTime.addingTimeInterval(0.5), batch.endTime,
            batch.source, 0.55, [], batch.audioPath, 1, batch.audioPath, "transcribed", nil, "raw", nil
        )
        let unverified = try await queries.completePendingRawBatch(batch, with: [row])
        XCTAssertFalse(unverified)
        let proof = UntranscribedBatch.VerifiedMedia(rowID: batch.id, manifest: successor,
                                                      privacyFence: NativeMutationFence(), isCurrent: { true })
        let completed = try await queries.completePendingRawBatch(batch, with: [row], verifiedExcerptMedia: proof)
        XCTAssertTrue(completed)
        try await reopen()

        let available = try await queries.hasRecoveryRecordingsForReview(now: click)
        XCTAssertTrue(available)
        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            let selection = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: start,
                before: nil, excluding: [])
            guard case .candidate(let candidate) = selection else { return XCTFail("Expected registered successor") }
            XCTAssertEqual(candidate.path, successorPath)
            let current = try await queries.automaticRecordingForRefinement(batchAudioPath: candidate.path, inputPass: 1)
            XCTAssertEqual(current?.startTime, start)
        }
        let readable = try await queries.recoveryReviewMediaMatches(successor)
        XCTAssertTrue(readable)
        let manual = try await queries.getDistinctBatchPathsForRefinement()
        XCTAssertEqual(manual, [successorPath])
        for changed in [AudioMediaManifest(nativeStoreID: store, relativePath: successorPath, sha256: original.sha256,
                                           frameCount: successor.frameCount, sourceRanges: [], recoveryPCMSuccessor: true),
                        AudioMediaManifest(nativeStoreID: store, relativePath: successorPath, sha256: successor.sha256,
                                           frameCount: successor.frameCount + 1, sourceRanges: [], recoveryPCMSuccessor: true),
                        AudioMediaManifest(nativeStoreID: store, source: .system, relativePath: successorPath, sha256: successor.sha256,
                                           frameCount: successor.frameCount, sourceRanges: [], recoveryPCMSuccessor: true)] {
            let acceptsChanged = try await queries.recoveryReviewMediaMatches(changed)
            XCTAssertFalse(acceptsChanged)
        }
        let visible = try PipelineSQL.integers(connection, "SELECT id FROM audio_captures WHERE batch_audio_path=?", [.text(successorPath)])
        let sentenceID = try XCTUnwrap(visible.first)
        let playback = try await database.privacyPlaybackSpan(rowID: sentenceID, path: successorPath)
        XCTAssertEqual(playback?.playbackFrames, 8_000..<32_000)
        XCTAssertEqual(playback?.digest, successor.sha256)
        let wrong = try await database.privacyPlaybackSpan(rowID: sentenceID, path: path)
        XCTAssertNil(wrong)
        _ = try await queries.deleteTranscription(id: sentenceID)
        let retired = try await database.privacyPlaybackSpan(rowID: sentenceID, path: successorPath)
        XCTAssertNil(retired)
        let reviewable = try await queries.recoveryReviewMediaMatches(successor)
        XCTAssertFalse(reviewable)
        // A publication retry cannot bring back an intentional deletion.
        try RecoveryReviewSources.record(connection, path: successorPath, rawID: batch.id,
            start: batch.startTimeMilliseconds, source: batch.source, digest: successor.sha256, isSuccessor: true)
        let deleted = try await queries.hasRecoveryRecordingsForReview(now: click)
        XCTAssertFalse(deleted)
        XCTAssertEqual(try PipelineSQL.integers(connection, "SELECT count(*) FROM retrace_recovery_review_sources"), [0])
    }

    func testPlaybackKeepsFractionalMillisecondTailWithoutExtendingInteriorWords() {
        XCTAssertEqual(AudioPrivacyPlaybackSpan.interval(origin: 1500, start: 1500, end: 3500, frames: 32_015), 0..<32_015)
        XCTAssertEqual(AudioPrivacyPlaybackSpan.interval(origin: 1500, start: 1510, end: 3500, frames: 32_015), 160..<32_000)
        XCTAssertNil(AudioPrivacyPlaybackSpan.interval(origin: 1500, start: 1499, end: 3500, frames: 32_015))
        XCTAssertNil(AudioPrivacyPlaybackSpan.interval(origin: 1500, start: 1500, end: 3502, frames: 32_015))
        XCTAssertNil(AudioPrivacyPlaybackSpan.interval(origin: .min, start: .max, end: .max, frames: 32_015))
    }

    func testRecoveredSuccessorRetainedRepairDraftGetsBothReviewPasses() async throws {
        let (start, _, successor) = try await publishStagedSuccessorForReview()
        let pending = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(pending)
        XCTAssertEqual(batch.audioSize, 0)
        let draft = "Reserve eleven places for the workshop."
        let fence = NativeMutationFence()
        let proof = UntranscribedBatch.VerifiedMedia(rowID: batch.id, manifest: successor, privacyFence: fence, isCurrent: { true })
        let queued = try await queries.updatePendingRawBatchOutcome(batch, text: draft, transcriptStatus: "needs_repair",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: AudioPreparationMetadata.firstPassRepairPending,
            verifiedExcerptMedia: proof)
        XCTAssertTrue(queued)
        let deferred = try await queries.getOldestRepairBatch()
        let repair = try XCTUnwrap(deferred)
        XCTAssertEqual(repair.id, batch.id)
        XCTAssertEqual(repair.retainedFirstPass?.text, draft)
        let premature = try await queries.getDistinctBatchPathsForRefinement()
        XCTAssertTrue(premature.isEmpty)
        let retained = try await queries.updatePendingRawBatchOutcome(repair, text: draft, transcriptStatus: "needs_review",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: AudioPreparationMetadata.retainedLocalDraft,
            verifiedExcerptMedia: proof)
        XCTAssertTrue(retained)
        try await reopen()

        let unrelated = "audio/2027/01/15/\(UUID().uuidString.lowercased()).m4a"
        _ = try await queries.insertTranscription(sessionID: nil, text: "An unrelated raw reading", startTime: start,
            endTime: start.addingTimeInterval(1), source: .microphone, confidence: nil, words: [], audioPath: unrelated,
            transcriptStatus: "needs_review", detectedLanguage: "en", qualityFlags: AudioPreparationMetadata.retainedLocalDraft)
        let manual = try await queries.getDistinctBatchPathsForRefinement()
        XCTAssertEqual(manual, [successor.relativePath])
        let unrelatedInput = try await queries.recordingForRefinement(batchAudioPath: unrelated, inputPass: 1)
        XCTAssertNil(unrelatedInput)
        let contextStart = start.addingTimeInterval(-10)
        let earlier = "audio/2027/01/15/batch_\(Schema.dateToTimestamp(contextStart))_microphone_context.m4a"
        _ = try await queries.insertTranscription(sessionID: nil, text: "The auditorium opens early for registered attendees.", startTime: contextStart,
            endTime: contextStart.addingTimeInterval(2), source: .microphone, confidence: 0.9, words: [], audioPath: earlier,
            batchAudioPath: earlier)

        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            let second = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: start, before: nil, excluding: [])
            guard case .candidate(let quality) = second else { return XCTFail("Expected the completed repair draft") }
            XCTAssertEqual(quality.path, successor.relativePath)
            let firstRead = try await queries.automaticRecordingForRefinement(batchAudioPath: quality.path, inputPass: 1)
            let original = try XCTUnwrap(firstRead)
            XCTAssertEqual(original.startTime, start)
            XCTAssertEqual(original.inputText, draft)
            let marked = try await queries.markWordingReviewed(batchAudioPath: quality.path, expected: original,
                needsContext: true, privacyFence: fence, mediaIsCurrent: { true })
            XCTAssertTrue(marked)
            let third = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
                before: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
            guard case .candidate(let contextual) = third else { return XCTFail("Expected context review of the same draft") }
            XCTAssertEqual(contextual.path, quality.path)
            XCTAssertEqual(contextual.inputPass, 1)
            let contextRead = try await queries.automaticRecordingForRefinement(batchAudioPath: contextual.path, inputPass: 1)
            let updated = try XCTUnwrap(contextRead)
            let nearby = try await queries.automaticRefinementContext(forBatchPath: contextual.path, recording: updated)
            let context = try XCTUnwrap(nearby)
            let corrected: AudioTranscriptionQueries.TranscriptionBatchRecord = (
                nil, "Reserve twelve places for the workshop.", start, batch.endTime, batch.source, 0.85,
                [], successor.relativePath, 3, successor.relativePath, "transcribed", "en", "raw", nil
            )
            let promoted = try await queries.replacePass2RecordsForBatch(batchAudioPath: contextual.path, with: [corrected],
                expectedRecording: updated, expectedContext: context.text, contextProof: context, privacyFence: fence, mediaIsCurrent: { true })
            XCTAssertEqual(promoted.count, 1)
        }
        let latest = try await queries.getContextEntry(id: batch.id)
        XCTAssertNil(latest)
        let original = try await queries.getRetainedFirstPassEntry(id: batch.id)
        XCTAssertEqual(original?.text, draft)
    }

    private func publishStagedSuccessorForReview() async throws -> (Date, AudioMediaManifest, AudioMediaManifest) {
        let id = UUID(), interval = UUID()
        let start = click.addingTimeInterval(-302)
        let frames: Int64 = 64_000
        let path = "audio/2027/01/15/batch_\(Schema.dateToTimestamp(start))_microphone_\(id.uuidString.lowercased())_recovery.wav"
        let identity = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: id, startSample: 0,
            sampleCount: frames, sampleRate: 16_000, approximateOrigin: start)
        let map = AudioPrivacySampleMap(boot: boot, packets: [.init(frame: 0, count: frames,
            nanos: cutoffClock - 302_000_000_000, uncertainty: 0)])
        let recording = RecoveryRecording(id: id, relativePath: path, bytes: 2 * frames + 52, start: start,
            end: start.addingTimeInterval(4), source: .microphone, frameCount: frames, sha256: String(repeating: "a", count: 64),
            sourceRanges: [.init(source: identity, batchStartSample: 0)], sourceMappingIncomplete: false,
            privacySampleMap: map, deferForLowEnergy: false)
        let store = try await database.activityStoreID()
        let original = AudioMediaManifest(id: id, nativeStoreID: store, source: .microphone, relativePath: path,
            sha256: recording.sha256, frameCount: frames, sourceRanges: recording.sourceRanges, privacySampleMap: map)

        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: click,
            clock: .init(boot: boot, nanos: cutoffClock, date: click))
        _ = try await database.prepareAudioPrivacyMedia(id: interval)
        _ = try await database.confirmAudioErasure(id: interval, peer: nil)
        let work = try await database.reserveStagedRecoveryErasure(interval, recording: recording, original: original, originalMissing: false)
        let successorPath = "audio/2027/01/15/\(work.newID.uuidString.lowercased()).m4a"
        let retained = LiveAudioSampleIdentity(recordingGeneration: boot, continuityID: id, startSample: 0,
            sampleCount: 32_000, sampleRate: 16_000, approximateOrigin: start)
        let successor = AudioMediaManifest(id: work.newID, nativeStoreID: store, source: .microphone, relativePath: successorPath,
            sha256: String(repeating: "b", count: 64), frameCount: 32_000, sourceRanges: [.init(source: retained, batchStartSample: 0)],
            privacySampleMap: map.retaining([0..<32_000]), recoveryPCMSuccessor: true)
        try await database.publishPrivacyMapping(interval, work: work, original: original, replacement: successor)
        try await database.retirePrivacyMedia(interval, work: work, original: original, remove: {})
        return (start, original, successor)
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

    private func proofForOriginal(_ recording: RecoveryRecording, rawID: Int64) async throws -> UntranscribedBatch.VerifiedMedia {
        let store = try await database.activityStoreID()
        let manifest = AudioMediaManifest(id: recording.id, nativeStoreID: store, source: recording.source,
            relativePath: recording.relativePath, sha256: recording.sha256, frameCount: recording.frameCount,
            sourceRanges: recording.sourceRanges, privacySampleMap: recording.privacySampleMap)
        return .init(rowID: rawID, manifest: manifest, privacyFence: .init(), isCurrent: { true })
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
