import XCTest
import Database
import Shared
import SQLCipher

final class AudioRepairPolicyTests: XCTestCase {
    private var database: DatabaseManager!

    override func setUp() async throws {
        let path = "file:audio_repair_policy_tests_\(UUID().uuidString)?mode=memory&cache=shared"
        database = DatabaseManager(databasePath: path)
        try await database.initialize()
    }

    override func tearDown() async throws {
        try await database.close()
        database = nil
    }

    func testTranscriptionMetadataIsPersistedAndLoaded() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 10_000)

        _ = try await queries.insertTranscription(
            sessionID: nil,
            text: "短い日本語",
            startTime: start,
            endTime: start.addingTimeInterval(1),
            source: .microphone,
            confidence: 0.7,
            words: [],
            transcriptStatus: "needs_review",
            detectedLanguage: "ja",
            audioVariant: "normalized",
            qualityFlags: "short_text"
        )

        let rows = try await queries.getTranscriptions(
            from: start.addingTimeInterval(-1),
            to: start.addingTimeInterval(2)
        )

        XCTAssertEqual(rows.first?.transcriptStatus, "needs_review")
        XCTAssertEqual(rows.first?.detectedLanguage, "ja")
        XCTAssertEqual(rows.first?.audioVariant, "normalized")
        XCTAssertEqual(rows.first?.qualityFlags, "short_text")
    }

    func testWordTimingDoesNotCreateHiddenTranscriptRows() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 15_000)

        _ = try await queries.insertTranscription(
            sessionID: nil,
            text: "keep the complete sentence",
            startTime: start,
            endTime: start.addingTimeInterval(2),
            source: .microphone,
            confidence: 0.9,
            words: [
                TranscriptionWord(word: "keep", start: 0, end: 0.4, confidence: 0.9),
                TranscriptionWord(word: "sentence", start: 1, end: 1.8, confidence: 0.9)
            ],
            batchAudioPath: "audio/2026/08/26/batch_15000000_microphone_test.m4a"
        )

        let sentenceCount = try await countAudioRows(where: "source != 'word'")
        let hiddenWordCount = try await countAudioRows(where: "source = 'word'")

        XCTAssertEqual(sentenceCount, 1)
        XCTAssertEqual(hiddenWordCount, 0)
    }

    func testHistoricalPlaceholdersCanBeMarkedPendingForRepair() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 20_000)
        let batchID = try await queries.insertRawBatch(
            startTime: start,
            endTime: start.addingTimeInterval(30),
            source: .microphone,
            audioPath: "audio/batch_20000000_microphone_test.m4a",
            audioSize: 1024
        )
        try await queries.updateBatchOutcome(
            id: batchID,
            text: "[silence]",
            transcriptStatus: "probable_silence",
            detectedLanguage: nil,
            audioVariant: "raw",
            qualityFlags: "legacy_placeholder"
        )

        let marked = try await queries.markHistoricalPlaceholdersPendingForRepair(
            from: start.addingTimeInterval(-1),
            to: start.addingTimeInterval(31),
            limit: 10
        )
        let pending = try await queries.getUntranscribedBatches(limit: 10)

        XCTAssertEqual(marked, 1)
        XCTAssertEqual(pending.map(\.id), [batchID])
    }

    func testFreshRawBatchStartsPending() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 30_000)

        let batchID = try await queries.insertRawBatch(
            startTime: start,
            endTime: start.addingTimeInterval(30),
            source: .microphone,
            audioPath: "audio/batch_30000000_microphone_test.m4a",
            audioSize: 2048
        )

        let status = try await transcriptStatus(for: batchID)

        XCTAssertEqual(status, "pending")
    }

    func testClassifiedEmptyBatchIsNotAutoSelectedUntilMarkedForRepair() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 35_000)
        let batchID = try await queries.insertRawBatch(
            startTime: start,
            endTime: start.addingTimeInterval(30),
            source: .microphone,
            audioPath: "audio/batch_35000000_microphone_test.m4a",
            audioSize: 2048
        )
        try await queries.updateBatchOutcome(
            id: batchID,
            text: "",
            transcriptStatus: "needs_review",
            detectedLanguage: "nn",
            audioVariant: "raw",
            qualityFlags: "empty_text,speech_energy"
        )

        let automaticPending = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertTrue(automaticPending.isEmpty)

        let marked = try await queries.markHistoricalPlaceholdersPendingForRepair(
            from: start.addingTimeInterval(-1),
            to: start.addingTimeInterval(31),
            limit: 10
        )
        let repairPending = try await queries.getUntranscribedBatches(limit: 10)

        XCTAssertEqual(marked, 1)
        XCTAssertEqual(repairPending.map(\.id), [batchID])
    }

    func testPass2RefinementPreservesPass1RowsButRemovesBatchFromPass1Candidates() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 40_000)
        let batchPath = "audio/batch_40000000_microphone_test.m4a"

        _ = try await queries.insertTranscription(
            sessionID: nil,
            text: "old pass one",
            startTime: start,
            endTime: start.addingTimeInterval(1),
            source: .microphone,
            confidence: 0.6,
            words: [TranscriptionWord(word: "old", start: 0, end: 0.5, confidence: 0.6)],
            transcriptionPass: 1,
            batchAudioPath: batchPath
        )

        let insertedIDs = try await queries.replacePass1RecordsForBatch(
            batchAudioPath: batchPath,
            with: [makeTranscription(
                text: "new pass two",
                start: start,
                pass: 2,
                batchPath: batchPath,
                word: "new"
            )]
        )

        XCTAssertEqual(insertedIDs.count, 1)
        let oldSentenceCount = try await countAudioRows(where: "text = 'old pass one'")
        let oldWordCount = try await countAudioRows(where: "source = 'word' AND text = 'old'")
        let newSentenceCount = try await countAudioRows(where: "transcription_pass = 2 AND text = 'new pass two'")
        let newWordCount = try await countAudioRows(where: "source = 'word' AND batch_audio_path = '\(batchPath)' AND transcription_pass = 2 AND text = 'new'")
        let candidates = try await queries.getDistinctBatchPathsForRefinement(limit: 10)

        XCTAssertEqual(oldSentenceCount, 1)
        XCTAssertEqual(oldWordCount, 0)
        XCTAssertEqual(newSentenceCount, 1)
        XCTAssertEqual(newWordCount, 0)
        XCTAssertFalse(candidates.contains(batchPath))
    }

    func testPass3RefinementPreservesPass2RowsButRemovesBatchFromPass2Candidates() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 50_000)
        let batchPath = "audio/batch_50000000_microphone_test.m4a"

        _ = try await queries.insertTranscription(
            sessionID: nil,
            text: "old pass two",
            startTime: start,
            endTime: start.addingTimeInterval(1),
            source: .microphone,
            confidence: 0.6,
            words: [TranscriptionWord(word: "stale", start: 0, end: 0.5, confidence: 0.6)],
            transcriptionPass: 2,
            batchAudioPath: batchPath
        )

        let insertedIDs = try await queries.replacePass2RecordsForBatch(
            batchAudioPath: batchPath,
            with: [makeTranscription(
                text: "new pass three",
                start: start,
                pass: 3,
                batchPath: batchPath,
                word: "fresh"
            )]
        )

        XCTAssertEqual(insertedIDs.count, 1)
        let oldSentenceCount = try await countAudioRows(where: "text = 'old pass two'")
        let oldWordCount = try await countAudioRows(where: "source = 'word' AND text = 'stale'")
        let newSentenceCount = try await countAudioRows(where: "transcription_pass = 3 AND text = 'new pass three'")
        let newWordCount = try await countAudioRows(where: "source = 'word' AND batch_audio_path = '\(batchPath)' AND transcription_pass = 3 AND text = 'fresh'")
        let candidates = try await queries.getDistinctBatchPathsForContextualRefinement(limit: 10)

        XCTAssertEqual(oldSentenceCount, 1)
        XCTAssertEqual(oldWordCount, 0)
        XCTAssertEqual(newSentenceCount, 1)
        XCTAssertEqual(newWordCount, 0)
        XCTAssertFalse(candidates.contains(batchPath))
    }

    func testFailedPass1CandidateIsRetiredFromRefinementQuery() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 60_000)
        let batchPath = "audio/batch_60000000_microphone_test.m4a"

        _ = try await queries.insertTranscription(
            sessionID: nil,
            text: "candidate",
            startTime: start,
            endTime: start.addingTimeInterval(1),
            source: .microphone,
            confidence: 0.6,
            words: [],
            transcriptionPass: 1,
            batchAudioPath: batchPath
        )

        let candidatesBeforeMark = try await queries.getDistinctBatchPathsForRefinement(limit: 10)
        XCTAssertEqual(candidatesBeforeMark, [batchPath])

        try await queries.markBatchRefinementAttempted(
            batchAudioPath: batchPath,
            transcriptionPass: 1,
            transcriptStatus: "refinement_failed",
            qualityFlag: "missing_file"
        )

        let candidatesAfterMark = try await queries.getDistinctBatchPathsForRefinement(limit: 10)
        XCTAssertEqual(candidatesAfterMark, [])
    }

    func testSkippedPass2CandidateIsRetiredFromContextualQuery() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 70_000)
        let batchPath = "audio/batch_70000000_microphone_test.m4a"

        _ = try await queries.insertTranscription(sessionID: nil, text: "Original pass one.", startTime: start,
            endTime: start.addingTimeInterval(1), source: .microphone, confidence: nil, words: [], batchAudioPath: batchPath)

        _ = try await queries.insertTranscription(
            sessionID: nil,
            text: "candidate",
            startTime: start,
            endTime: start.addingTimeInterval(1),
            source: .microphone,
            confidence: 0.6,
            words: [],
            transcriptionPass: 2,
            batchAudioPath: batchPath
        )

        let candidatesBeforeMark = try await queries.getDistinctBatchPathsForContextualRefinement(limit: 10)
        XCTAssertEqual(candidatesBeforeMark, [batchPath])

        try await queries.markBatchRefinementAttempted(
            batchAudioPath: batchPath,
            transcriptionPass: 2,
            transcriptStatus: "refinement_skipped",
            qualityFlag: "no_context"
        )

        let candidatesAfterMark = try await queries.getDistinctBatchPathsForContextualRefinement(limit: 10)
        XCTAssertEqual(candidatesAfterMark, [])
    }

    func testMixedSpeechIsReviewableLocallyOnlyAfterRepairAndWithRegisteredMedia() async throws {
        let queries = try await makeQueries()
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_mixed.m4a"
        let flags = "speech_with_caption,variant:raw,language_hint:en,attempts:1,"
        let raw = try await seedRetainedDraft(queries, path: path, start: time,
            flag: flags + AudioPreparationMetadata.firstPassRepairPending, status: "needs_repair")
        try await executeAudioFixture("UPDATE audio_captures SET text='[I will bring the letter to Isabelle]' WHERE id=\(raw)")
        let premature = try await queries.getDistinctBatchPathsForRefinement()
        XCTAssertTrue(premature.isEmpty)
        try await executeAudioFixture("""
            UPDATE audio_captures SET transcript_status='needs_review',
                quality_flags='\(flags)\(AudioPreparationMetadata.retainedLocalDraft)' WHERE id=\(raw)
            """)
        let other = "audio/batch_1800000020000_microphone_linked.m4a"
        _ = try await queries.insertTranscription(sessionID: nil,
            text: "(door closes) I have the letter.", startTime: time.addingTimeInterval(20),
            endTime: time.addingTimeInterval(22), source: .microphone, confidence: 0.8, words: [],
            audioPath: other, batchAudioPath: other, transcriptStatus: "needs_review",
            detectedLanguage: "en", qualityFlags: "speech_with_caption,variant:raw,language_hint:en,attempts:2")
        let manual = try await queries.getDistinctBatchPathsForRefinement()
        XCTAssertEqual(Set(manual), [path, other])
        for target in [path, other] {
            let input = try await queries.automaticRecordingForRefinement(batchAudioPath: target, inputPass: 1)
            let recording = try XCTUnwrap(input)
            XCTAssertTrue(recording.requiresRegisteredMedia)
            do {
                _ = try await queries.getCompanionFirstPassEntries(batchAudioPath: target)
                XCTFail("An explicitly local reading must retire its companion candidate")
            } catch EvidenceUnavailableReason.notPermitted {}
            let written = try await queries.markWordingReviewed(
                batchAudioPath: target, expected: recording, mediaIsCurrent: { true })
            XCTAssertTrue(written)
        }
        let completed = try await queries.getDistinctBatchPathsForRefinement()
        XCTAssertTrue(completed.isEmpty)
    }

    func testOlderMixedCaptionReviewUsesOnlyBoundedMissedScopeAndPreservesTheRawRow() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_older_caption.m4a"
        let accepted = "(door closes) I have the letter."
        let id = try await seedOlderMixedCaption(queries, path: path, start: since, text: accepted)
        let rejected = "audio/batch_1800000020000_microphone_caption_only.m4a"
        let rejectedID = try await seedOlderMixedCaption(queries, path: rejected,
            start: since.addingTimeInterval(20), text: "(door closes)")
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: since, before: since.addingTimeInterval(40))
        let classifier: @Sendable (String) -> Bool = { $0 == accepted }

        let manual = try await queries.getDistinctBatchPathsForRefinement()
        XCTAssertTrue(manual.isEmpty)
        let withoutAdmission = try await AudioTranscriptionQueries.$olderCaptionReview.withValue(classifier) {
            try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
        }
        guard case .exhausted = withoutAdmission else { return XCTFail("Review admission is required") }

        try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(NativeMutationFence()) {
            let withoutClassifier = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope,
                cursor: nil, excluding: [])
            guard case .exhausted = withoutClassifier else { return XCTFail("An explicit classifier is required") }
            try await AudioTranscriptionQueries.$olderCaptionReview.withValue(classifier) {
                let recent = try await queries.automaticRefinementSelection(inputPass: 1, scope: .newestSince(since),
                    cursor: nil, excluding: [])
                guard case .exhausted = recent else { return XCTFail("The extension is scoped to missed review") }
                let contextual = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil,
                    excluding: [], requireNearbyContext: true)
                guard case .exhausted = contextual else { return XCTFail("The extension requires standalone review") }
                let recovery = try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
                    try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
                }
                guard case .exhausted = recovery else { return XCTFail("The extension excludes recovery-only work") }
                let selected = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
                guard case .candidate(let candidate) = selected else { return XCTFail("Expected eligible mixed speech") }
                XCTAssertEqual(candidate.path, path)
                let input = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                let recording = try XCTUnwrap(input)
                XCTAssertTrue(recording.isOlderMixedCaption)
                XCTAssertTrue(recording.requiresRegisteredMedia)
                XCTAssertEqual(recording.inputText, accepted)
                let context = try await queries.automaticRefinementContext(forBatchPath: path, recording: recording)
                XCTAssertNil(context)

                let withoutPrivacyFence = try await queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                    needsContext: false, mediaIsCurrent: { true })
                XCTAssertFalse(withoutPrivacyFence)
                let privacy = NativeMutationFence()
                let contextRequested = try await queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                    needsContext: true, privacyFence: privacy, mediaIsCurrent: { true })
                XCTAssertFalse(contextRequested)
                let staleMedia = try await queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                    needsContext: false, privacyFence: privacy, mediaIsCurrent: { false })
                XCTAssertFalse(staleMedia)
                try await executeAudioFixture("UPDATE audio_captures SET audio_size=48001 WHERE id=\(id)")
                let staleSize = try await queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                    needsContext: false, privacyFence: privacy, mediaIsCurrent: { true })
                XCTAssertFalse(staleSize)
                try await executeAudioFixture("UPDATE audio_captures SET audio_size=48000 WHERE id=\(id)")
                let written = try await queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                    needsContext: false, privacyFence: privacy, mediaIsCurrent: { true })
                XCTAssertTrue(written)
                let retry = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
                guard case .exhausted = retry else { return XCTFail("The kept recording already has its receipt") }
            }
        }

        let original = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(original?.text, accepted)
        XCTAssertEqual(original?.transcriptStatus, "needs_review")
        XCTAssertEqual(original?.qualityFlags,
            "junk_pattern,variant:raw,language_hint:en,attempts:1," + AudioPreparationMetadata.wordReview)
        let captionOnly = try await queries.getRetainedFirstPassEntry(id: rejectedID)
        XCTAssertEqual(captionOnly?.qualityFlags, "junk_pattern,variant:raw,language_hint:en,attempts:1")
    }

    func testOlderBatchedMixedCaptionRequiresExactCurrentRecordingBeforePublishingPassTwo() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_older_batched.m4a"
        let originalText = "(door closes) I have the letter."
        let id = try await seedOlderMixedCaption(queries, path: path, start: since, text: originalText, batched: true)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: since, before: since.addingTimeInterval(40))
        let authority = NativeMutationFence()
        let privacy = NativeMutationFence()

        do {
            _ = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
            XCTFail("The exact old junk input cannot be published")
        } catch EvidenceUnavailableReason.notPermitted {}
        do {
            _ = try await queries.getContextBatchEntries(batchAudioPath: path)
            XCTFail("The exact old junk input cannot back a context proof")
        } catch EvidenceUnavailableReason.notPermitted {}

        try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(authority) {
            try await AudioTranscriptionQueries.$olderCaptionReview.withValue({ $0 == originalText }) {
                let selected = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
                guard case .candidate(let candidate) = selected else { return XCTFail("Expected eligible batched speech") }
                XCTAssertEqual(candidate.path, path)
                let input = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                let recording = try XCTUnwrap(input)
                XCTAssertTrue(recording.isOlderMixedCaption)
                XCTAssertTrue(recording.requiresRegisteredMedia)
                let corrected = Self.captionReplacement(since: since, path: path)
                let proof = try Self.captionEvidence(corrected, recording: recording)
                let missing = try await queries.replacePass1RecordsForBatch(batchAudioPath: path,
                    with: [corrected], expectedRecording: recording, privacyFence: privacy, mediaIsCurrent: { true })
                XCTAssertTrue(missing.isEmpty)
                var wrongWords = corrected
                wrongWords.text = "I found the letter."
                var wrongTime = corrected
                wrongTime.startTime = since.addingTimeInterval(1.0 / 16_000)
                var missingWords = corrected
                missingWords.words.removeLast()
                for tampered in [wrongWords, wrongTime, missingWords] {
                    let rejected = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [tampered],
                        expectedRecording: recording, olderCaption: proof, privacyFence: privacy, mediaIsCurrent: { true })
                    XCTAssertTrue(rejected.isEmpty)
                }
                let noMedia = try await queries.replacePass1RecordsForBatch(batchAudioPath: path,
                    with: [corrected], expectedRecording: recording, olderCaption: proof, privacyFence: privacy)
                XCTAssertTrue(noMedia.isEmpty)
                try await executeAudioFixture("""
                    INSERT INTO audio_captures(text,start_time,end_time,source,batch_audio_path)
                    VALUES ('letter',1800000000000,1800000001000,'word','\(path)')
                    """)
                let stale = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [corrected],
                    expectedRecording: recording, olderCaption: proof, privacyFence: privacy, mediaIsCurrent: { true })
                XCTAssertTrue(stale.isEmpty)
                try await executeAudioFixture("DELETE FROM audio_captures WHERE source='word' AND batch_audio_path='\(path)'")
                let revoked = NativeMutationFence()
                revoked.invalidate()
                let withdrawn = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [corrected],
                    expectedRecording: recording, olderCaption: proof, privacyFence: revoked, mediaIsCurrent: { true })
                XCTAssertTrue(withdrawn.isEmpty)
                let inserted = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [corrected],
                    expectedRecording: recording, olderCaption: proof, privacyFence: privacy, mediaIsCurrent: { true })
                XCTAssertEqual(inserted.count, 1)
                let original = try await queries.getRetainedFirstPassEntry(id: id)
                XCTAssertEqual(original?.text, originalText)
                XCTAssertEqual(original?.transcriptStatus, "probable_junk")
                XCTAssertEqual(original?.qualityFlags, "junk_pattern,variant:raw,language_hint:en,attempts:2")
                let retry = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
                guard case .exhausted = retry else { return XCTFail("A later pass already exists") }
            }
        }
    }

    func testOlderCaptionSelectionRejectsChangedTextAndSwapsToAndFromOrdinaryReview() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_swapped_caption.m4a"
        let id = try await seedOlderMixedCaption(queries, path: path, start: since,
            text: "(door closes) I have the letter.")
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: since, before: since.addingTimeInterval(40))
        try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(NativeMutationFence()) {
            try await AudioTranscriptionQueries.$olderCaptionReview.withValue({ _ in true }) {
                let selection = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil,
                    excluding: [])
                guard case .candidate(let captured) = selection else { return XCTFail("Expected older caption candidate") }
                let first = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                let original = try XCTUnwrap(first)
                XCTAssertTrue(captured.matchesOlderCaptionSelection(original))
                XCTAssertEqual(original.olderCaptionAudioSize, 48_000)
                XCTAssertEqual(original.olderCaptionDurationMilliseconds, 15_000)
                try await executeAudioFixture("UPDATE audio_captures SET text='(door closes) I found the letter.' WHERE id=\(id)")
                let edited = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                XCTAssertFalse(captured.matchesOlderCaptionSelection(try XCTUnwrap(edited)))

                try await executeAudioFixture("""
                    UPDATE audio_captures SET quality_flags='\(AudioPreparationMetadata.retainedLocalDraft)' WHERE id=\(id)
                    """)
                let ordinarySelection = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil,
                    excluding: [])
                guard case .candidate(let ordinaryCandidate) = ordinarySelection else {
                    return XCTFail("Expected the ordinary retained draft")
                }
                let ordinaryInput = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                let ordinary = try XCTUnwrap(ordinaryInput)
                XCTAssertTrue(ordinaryCandidate.matchesOlderCaptionSelection(ordinary))
                XCTAssertFalse(captured.matchesOlderCaptionSelection(ordinary))
                XCTAssertFalse(ordinaryCandidate.matchesOlderCaptionSelection(original))
            }
        }
    }

    func testOlderCaptionFailsClosedWhenTheLegacyWordCheckWouldExceedItsBound() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_dense_caption.m4a"
        _ = try await seedOlderMixedCaption(queries, path: path, start: since, text: "(door closes) I have the letter.")
        try await executeAudioFixture("""
            WITH RECURSIVE words(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM words WHERE n<512)
            INSERT INTO audio_captures(text,start_time,end_time,source,batch_audio_path)
            SELECT 'invented',1800000000000+n,1800000001000+n,'word','other_path' FROM words
            """)
        try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(NativeMutationFence()) {
            try await AudioTranscriptionQueries.$olderCaptionReview.withValue({ _ in true }) {
                let overflow = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                XCTAssertNil(overflow)
                try await executeAudioFixture("""
                    DELETE FROM audio_captures WHERE source='word' AND start_time=1800000000512
                    """)
                let bounded = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                XCTAssertTrue(try XCTUnwrap(bounded).isOlderMixedCaption)
            }
        }
    }

    func testOlderRawCaptionPassTwoSupersedesSearchAndTimelineWithoutDeletingTheOriginal() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_promoted_caption.m4a"
        let original = "(door closes) I have the letter."
        let id = try await seedOlderMixedCaption(queries, path: path, start: since, text: original)
        let before = try await queries.searchTranscriptions(query: "letter")
        XCTAssertEqual(before.map(\.id), [id])
        let replacement = Self.captionReplacement(since: since, path: path)
        let unrelated = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [replacement])
        let unlinkedSearch = try await queries.searchTranscriptions(query: "letter")
        XCTAssertEqual(Set(unlinkedSearch.map(\.id)), Set(unrelated + [id]))
        let unrelatedID = try XCTUnwrap(unrelated.first)
        let removed = try await queries.deleteTranscription(id: unrelatedID)
        XCTAssertTrue(removed)
        let promoted = try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(NativeMutationFence()) {
            try await AudioTranscriptionQueries.$olderCaptionReview.withValue({ $0 == original }) {
                let input = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                let recording = try XCTUnwrap(input)
                let proof = try Self.captionEvidence(replacement, recording: recording)
                let refused = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [replacement],
                    expectedRecording: recording, olderCaption: proof, privacyFence: NativeMutationFence(), mediaIsCurrent: { false })
                XCTAssertTrue(refused.isEmpty)
                let preserved = try await queries.getRetainedFirstPassEntry(id: id)
                XCTAssertEqual(preserved, before.first)
                return try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [replacement],
                    expectedRecording: recording, olderCaption: proof, privacyFence: NativeMutationFence(), mediaIsCurrent: { true })
            }
        }
        XCTAssertEqual(promoted.count, 1)
        let search = try await queries.searchTranscriptions(query: "letter")
        XCTAssertEqual(search.map(\.id), promoted)
        let timeline = try await queries.getTranscriptions(from: since, to: since.addingTimeInterval(16))
        XCTAssertEqual(timeline.map(\.id), promoted)
        let retained = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(retained?.text, original)
        XCTAssertEqual(retained?.transcriptStatus, before.first?.transcriptStatus)
        let exactID = try XCTUnwrap(promoted.first)
        XCTAssertTrue(retained?.qualityFlags?.hasSuffix("older_caption_promoted_v1:\(exactID)") == true)
        let linkedRemoved = try await queries.deleteTranscription(id: exactID)
        XCTAssertTrue(linkedRemoved)
        let differentP2 = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [replacement])
        let afterDeletion = try await queries.searchTranscriptions(query: "letter")
        XCTAssertEqual(Set(afterDeletion.map(\.id)), Set(differentP2 + [id]))
        do {
            try await queries.updateBatchOutcome(id: id, text: original, transcriptStatus: "needs_review",
                detectedLanguage: "en", audioVariant: "raw", qualityFlags: retained?.qualityFlags)
            XCTFail("Ordinary writers cannot mint the linked promotion receipt")
        } catch DatabaseError.queryExecutionFailed {}
    }

    func testOlderMixedCaptionMalformedMetadataNeverReachesClassifier() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let invalid = [
            "detected_language='fr'", "session_id='a session'", "confidence=0.5", "source='zoom'",
            "audio_variant='normalized'", "audio_size=0", "audio_size='invalid'", "end_time=start_time+16001",
            "end_time=start_time", "text=''", "text=text||char(0)||'suffix'", "text=hex(zeroblob(1025))",
            "quality_flags=quality_flags||',unknown'", "audio_path=replace(audio_path,'.m4a','.wav')",
            "audio_path=replace(audio_path,'_microphone_','_system_')"
        ]
        for (index, mutation) in invalid.enumerated() {
            let offset = index * 20
            let path = "audio/batch_\(1_800_000_000_000 + offset * 1000)_microphone_invalid.m4a"
            let id = try await seedOlderMixedCaption(queries, path: path, start: since.addingTimeInterval(Double(offset)),
                text: "(door closes) I have the letter.")
            try await executeAudioFixture("UPDATE audio_captures SET \(mutation) WHERE id=\(id)")
        }
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: since, before: since.addingTimeInterval(310))
        try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(NativeMutationFence()) {
            try await AudioTranscriptionQueries.$olderCaptionReview.withValue({ _ in
                XCTFail("Malformed input must be rejected before lexical classification")
                return false
            }) {
                let result = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil,
                    excluding: [])
                guard case .exhausted = result else { return XCTFail("Malformed input cannot reach review") }
            }
        }
    }

    private static func captionReplacement(since: Date, path: String) -> AudioTranscriptionQueries.TranscriptionBatchRecord {
        let text = "I have the letter."
        let words = text.split(separator: " ").enumerated().map { i, word in
            TranscriptionWord(word: String(word), start: Double(i) * 0.5, end: Double(i + 1) * 0.5, confidence: 0.96)
        }
        return (nil, text, since, since.addingTimeInterval(2), .microphone, 0.96, words, path, 2, path,
                "transcribed", "en", "raw", "variant:raw,language_hint:auto,attempts:1")
    }

    private static func captionEvidence(
        _ row: AudioTranscriptionQueries.TranscriptionBatchRecord,
        recording: AudioTranscriptionQueries.RefinementRecording
    ) throws -> AudioTranscriptionQueries.OlderCaptionEvidence {
        let manifest = AudioMediaManifest(id: UUID(), nativeStoreID: UUID(), source: .microphone,
            relativePath: try XCTUnwrap(row.audioPath), sha256: String(repeating: "a", count: 64),
            frameCount: 240_000, sourceRanges: [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                    sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: row.startTime), batchStartSample: 0)
            ])
        let reading = DetailedTranscriptionResult(text: row.text, words: row.words, language: "en",
            duration: 15, wordTimingCoverage: .complete, whisperArchitecture: .largeV3Turbo)
        return try XCTUnwrap(.init(recording: recording, manifest: manifest, fileSize: 48_000, reading: reading))
    }

    private func seedOlderMixedCaption(_ queries: AudioTranscriptionQueries, path: String, start: Date,
                                       text: String, batched: Bool = false) async throws -> Int64 {
        let end = start.addingTimeInterval(15)
        if batched {
            return try await queries.insertTranscription(sessionID: nil, text: text, startTime: start,
                endTime: end, source: .microphone, confidence: nil, words: [], audioPath: path,
                batchAudioPath: path, transcriptStatus: "probable_junk", detectedLanguage: "en",
                qualityFlags: "junk_pattern,variant:raw,language_hint:en,attempts:2")
        }
        let id = try await queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
            audioPath: path, audioSize: 48_000)
        try await executeAudioFixture("""
            UPDATE audio_captures SET text='\(text)', transcript_status='needs_review', detected_language='en',
                quality_flags='junk_pattern,variant:raw,language_hint:en,attempts:1' WHERE id=\(id)
            """)
        return id
    }

    func testRefinementCandidatesExcludeNoiseAndReviewRows() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 72_000)

        let rows: [(text: String, status: String, flags: String?, batchPath: String)] = [
            ("readable speech should refine", "transcribed", nil, "audio/batch_72000000_microphone_clean.m4a"),
            ("(footsteps)", "needs_review", "short_text,variant:raw", "audio/batch_72000001_microphone_review.m4a"),
            ("(footsteps) (bell rings)", "probable_junk", "junk_pattern,variant:raw", "audio/batch_72000002_microphone_junk.m4a"),
            ("Mills, ¿is it please, sir?", "language_uncertain", "language_uncertain,variant:raw", "audio/batch_72000003_microphone_uncertain.m4a"),
            ("[silence]", "probable_silence", "low_energy", "audio/batch_72000004_microphone_silence.m4a"),
            ("( Meaning No audio )", "transcribed", nil, "audio/batch_72000005_microphone_no_audio.m4a"),
            ("(fire crackling)", "transcribed", nil, "audio/batch_72000006_microphone_fire.m4a")
        ]

        for (index, row) in rows.enumerated() {
            _ = try await queries.insertTranscription(
                sessionID: nil,
                text: row.text,
                startTime: start.addingTimeInterval(Double(index)),
                endTime: start.addingTimeInterval(Double(index + 1)),
                source: .microphone,
                confidence: 0.6,
                words: [],
                transcriptionPass: 1,
                batchAudioPath: row.batchPath,
                transcriptStatus: row.status,
                detectedLanguage: "en",
                qualityFlags: row.flags
            )
        }

        let candidates = try await queries.getDistinctBatchPathsForRefinement(limit: 10)

        XCTAssertEqual(candidates, ["audio/batch_72000000_microphone_clean.m4a"])
    }

    func testContextualRefinementCandidatesExcludeNoiseAndReviewRows() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 73_000)

        let rows: [(text: String, status: String, flags: String?, batchPath: String)] = [
            ("readable pass two speech should refine", "transcribed", nil, "audio/batch_73000000_microphone_clean.m4a"),
            ("No.", "needs_review", "short_text,variant:raw", "audio/batch_73000001_microphone_review.m4a"),
            ("ʕ ʕ ʕ ʕ ʕ", "probable_junk", "vocalization_artifact,variant:raw", "audio/batch_73000002_microphone_junk.m4a"),
            ("garbled language guess", "language_uncertain", "language_uncertain,variant:raw", "audio/batch_73000003_microphone_uncertain.m4a")
        ]

        for (index, row) in rows.enumerated() {
            _ = try await queries.insertTranscription(sessionID: nil, text: "Original pass one.",
                startTime: start.addingTimeInterval(Double(index)), endTime: start.addingTimeInterval(Double(index + 1)),
                source: .microphone, confidence: nil, words: [], batchAudioPath: row.batchPath)
            _ = try await queries.insertTranscription(
                sessionID: nil,
                text: row.text,
                startTime: start.addingTimeInterval(Double(index)),
                endTime: start.addingTimeInterval(Double(index + 1)),
                source: .microphone,
                confidence: 0.6,
                words: [],
                transcriptionPass: 2,
                batchAudioPath: row.batchPath,
                transcriptStatus: row.status,
                detectedLanguage: "en",
                qualityFlags: row.flags
            )
        }

        let candidates = try await queries.getDistinctBatchPathsForContextualRefinement(limit: 10)

        XCTAssertEqual(candidates, ["audio/batch_73000000_microphone_clean.m4a"])
    }

    func testResetStalePipelineRecordsDoesNotCreateWordRows() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 80_000)
        let batchPath = "audio/batch_80000000_microphone_test.m4a"

        _ = try await queries.insertTranscription(
            sessionID: nil,
            text: "stale refined text",
            startTime: start,
            endTime: start.addingTimeInterval(1),
            source: .microphone,
            confidence: 0.6,
            words: [TranscriptionWord(word: "stale", start: 0, end: 0.5, confidence: 0.6)],
            transcriptionPass: 2,
            batchAudioPath: batchPath,
            pipelineVersion: CURRENT_PIPELINE_VERSION - 1
        )

        let result = try await queries.resetStalePipelineRecords()

        let resetSentenceCount = try await countAudioRows(
            where: "source != 'word' AND text = 'stale refined text' AND transcription_pass = 1"
        )
        let preservedWordCount = try await countAudioRows(
            where: "source = 'word' AND text = 'stale' AND batch_audio_path = '\(batchPath)' AND transcription_pass = 1"
        )

        XCTAssertEqual(result.resetCount, 1)
        XCTAssertEqual(result.resetWords, 0)
        XCTAssertEqual(resetSentenceCount, 1)
        XCTAssertEqual(preservedWordCount, 0)
    }

    func testAutomaticPassThreeSeeksSparsePassTwoAcrossSevenDaysOfFirstPass() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_older.m4a"
        try await seedAutomaticSpeech(queries, path: path, start: start, pass: 1)
        try await seedAutomaticSpeech(queries, path: path, start: start, pass: 2)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999990000_microphone_context.m4a",
                                      start: start.addingTimeInterval(-10), pass: 1)
        // Seven days of 30-second batches with four first-pass sentences and a
        // retained outcome row per batch. The pass-2 row has an old capture time.
        try await executeAudioFixture("""
            WITH RECURSIVE old(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM old WHERE n < 5300)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,
                                       transcript_status,confidence)
            SELECT 'Prior history.', 1700000000000 + n, 1700000000500 + n,
                   'microphone', 2, 'audio/batch_1700000000000_microphone_old.m4a', 'transcribed', 0.8
            FROM old;
            """)
        try await executeAudioFixture("""
            WITH RECURSIVE batches(n) AS (
                VALUES(1) UNION ALL SELECT n+1 FROM batches WHERE n < 20160
            ), sentences(offset) AS (VALUES(0),(1),(2),(3),(4))
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,
                                       transcript_status,confidence)
            SELECT CASE WHEN offset = 0 THEN '' ELSE 'Invented speech from the first pass.' END,
                   1800000000000 + n*30000 + offset*5000, 1800000000000 + n*30000 + offset*5000 + 500,
                   'microphone', 1, 'audio/batch_' || (1800000000000 + n*30000) || '_microphone_fixture.m4a',
                   CASE WHEN offset = 0 THEN 'pending' ELSE 'transcribed' END, 0.8
            FROM batches CROSS JOIN sentences;
            """)
        let result = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let selected) = result else {
            return XCTFail("Pass 3 must seek the sparse pass-2 row on its first turn")
        }
        XCTAssertEqual(selected.path, path)
        let combined = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let candidate) = combined else {
            return XCTFail("The production combined queue must also find the sparse recording")
        }
        XCTAssertEqual(candidate.path, path)
        XCTAssertEqual(candidate.inputPass, 2)
        let excluded = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [path], requireNearbyContext: true)
        guard case .exhausted = excluded else { return XCTFail("The only sparse candidate is excluded") }
    }

    func testExpiredAutomaticReviewBudgetCannotStartAnotherPageOrLeakIntoNextTurn() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_bounded.m4a"
        try await seedAutomaticSpeech(queries, path: path, start: start, pass: 1)
        let input = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let recording = try XCTUnwrap(input)
        try await AudioTranscriptionQueries.$reviewSelectionDeadline.withValue(.now.advanced(by: .seconds(-1))) {
            for pass in [1, 2] {
                do {
                    _ = try await queries.automaticRefinementSelection(inputPass: pass, recentSince: start,
                        before: nil, excluding: [], requireNearbyContext: pass == 2, includeReviewedFirstPass: pass == 2)
                    XCTFail("A retired turn cannot start a fresh 250 ms SQLite read")
                } catch AudioContextReadError.budgetExceeded {}
            }
            do {
                _ = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
                XCTFail("A follow-up recording read cannot renew a spent budget")
            } catch AudioContextReadError.budgetExceeded {}
            do {
                _ = try await queries.automaticNearbyRefinementText(forBatchPath: path, recording: recording)
                XCTFail("A follow-up context read cannot renew a spent budget")
            } catch AudioContextReadError.budgetExceeded {}
        }
        let fresh = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: start,
            before: nil, excluding: [])
        guard case .candidate(let candidate) = fresh else { return XCTFail("The recording must still be eligible") }
        XCTAssertEqual(candidate.path, path)
    }

    func testAutomaticChronologicalScanResumesAcrossIneligiblePagesAndPreservesTimeScope() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_older.m4a"
        try await seedAutomaticSpeech(queries, path: path, start: start, pass: 1)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999990000_microphone_outside.m4a",
                                      start: start.addingTimeInterval(-10), pass: 1)
        // Equal timestamps exercise both the raw scan and exact ID tie-breaker.
        try await executeAudioFixture("""
            WITH RECURSIVE skipped(n) AS (
                VALUES(1) UNION ALL SELECT n+1 FROM skipped WHERE n < 300
            )
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,
                                       transcript_status,quality_flags)
            SELECT 'Already reviewed wording', 1800000002000, 1800000003000, 'microphone', 1,
                   'audio/batch_1800000002000_microphone_' || n || '.m4a', 'transcribed', 'word_review_v2'
            FROM skipped;
            """)
        let first = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: start,
            before: nil, excluding: [])
        guard case .scanIncomplete(let firstCursor) = first else {
            return XCTFail("An unchecked older row requires a continuation")
        }
        let second = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: start,
            before: firstCursor, excluding: [])
        guard case .scanIncomplete(let secondCursor) = second else {
            return XCTFail("Equal timestamps must advance using their row IDs")
        }
        XCTAssertNotEqual(firstCursor, secondCursor)
        let third = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: start,
            before: secondCursor, excluding: [])
        guard case .candidate(let selected) = third else { return XCTFail("Older work must receive a turn") }
        XCTAssertEqual(selected.path, path)
        let end = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: start,
            before: selected, excluding: [])
        guard case .exhausted = end else { return XCTFail("A row before the time window must be excluded") }
    }

    func testThirdPassPrefersNearestIndependentRowAfterAnOlderRepeat() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_target.m4a"
        for pass in 1...2 {
            try await seedAutomaticSpeech(queries, path: path, start: start, pass: pass)
        }
        let raw = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
        let recording = try XCTUnwrap(raw)
        let nearest = "The replacement order is pending."
        for (offset, text) in [(25, "The earlier order was cancelled."), (5, nearest)] {
            _ = try await queries.insertTranscription(sessionID: nil, text: text,
                startTime: start.addingTimeInterval(-Double(offset)),
                endTime: start.addingTimeInterval(1 - Double(offset)), source: .microphone,
                confidence: 0.7, words: [], transcriptionPass: 1,
                batchAudioPath: "audio/batch_\(1_800_000_000_000 - offset * 1000)_microphone_other.m4a")
        }
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999985000_microphone_overlap.m4a",
                                      start: start.addingTimeInterval(-15), pass: 1)
        let context = try await queries.getNearbyRefinementText(forBatchPath: path, recording: recording)
        XCTAssertEqual(context, nearest)
    }

    func testThirdPassDoesNotSplitARepeatedPhraseAcrossTheTwoClosestRows() async throws {
        try await assertRepeatedContextIsNotSplit(older: "The invented recording", newest: "includes readable speech.")
    }

    func testThirdPassDoesNotUseTailOfAnAlreadyMatchingRowAsIndependentText() async throws {
        try await assertRepeatedContextIsNotSplit(older: "The invented recording includes", newest: "readable speech.")
    }

    func testRepeatedJoinDoesNotBecomeAnIndependentHintWhenMoreWordsFollow() {
        let saved = "The invented recording includes readable speech."
        let older = "The invented recording includes."
        XCTAssertFalse(AudioRefinementHint.canUseNewerRow(older: older, newer: "ReadAble speech. Then we moved on.",
                                                         saved: saved))
        XCTAssertFalse(AudioRefinementHint.canUseNewerRow(older: older, newer: "invented recording", saved: saved))
        XCTAssertTrue(AudioRefinementHint.canUseNewerRow(older: older, newer: "Check tomorrow.", saved: saved))
    }

    func testThirdPassCannotDropTheBeginningOfAnInstructionAfterARepeatedSentence() {
        let saved = "The invented recording includes readable speech."
        for tail in [" but do not", " but do not.", " I only approved $25", " without", " unless."] {
            XCTAssertFalse(AudioRefinementHint.canUseNewerRow(older: saved + tail,
                                                             newer: "Send the replacement shipment.", saved: saved))
        }
        XCTAssertFalse(AudioRefinementHint.canUseNewerRow(older: String(saved.dropLast()),
                                                         newer: "Check tomorrow.", saved: saved))
        XCTAssertTrue(AudioRefinementHint.canUseNewerRow(older: saved + "  \n",
                                                        newer: "Check tomorrow.", saved: saved))
    }

    private func assertRepeatedContextIsNotSplit(older: String, newest: String) async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_target.m4a"
        for pass in 1...2 {
            try await seedAutomaticSpeech(queries, path: path, start: start, pass: pass)
        }
        let raw = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
        let recording = try XCTUnwrap(raw)
        for (offset, text) in [(15, older), (5, newest)] {
            _ = try await queries.insertTranscription(sessionID: nil, text: text,
                startTime: start.addingTimeInterval(-Double(offset)),
                endTime: start.addingTimeInterval(1 - Double(offset)), source: .microphone,
                confidence: 0.7, words: [], transcriptionPass: 1,
                batchAudioPath: "audio/batch_\(1_800_000_000_000 - offset * 1000)_microphone_split.m4a")
        }
        let context = try await queries.getNearbyRefinementText(forBatchPath: path, recording: recording)
        XCTAssertTrue(AudioRefinementHint.independentContext(try XCTUnwrap(context),
                                                             saved: recording.inputText).isEmpty)
    }

    func testThirdPassLooksThroughAtMostSixOverlappingContextRows() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_target.m4a"
        for pass in 1...2 {
            try await seedAutomaticSpeech(queries, path: path, start: start, pass: pass)
        }
        let raw = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
        let recording = try XCTUnwrap(raw)
        let independent = "Earlier plans cover the northern station."
        _ = try await queries.insertTranscription(sessionID: nil, text: independent,
            startTime: start.addingTimeInterval(-25), endTime: start.addingTimeInterval(-24), source: .microphone,
            confidence: 0.7, words: [], transcriptionPass: 1,
            batchAudioPath: "audio/batch_1799999975000_microphone_first.m4a")
        for offset in 1...6 {
            let overlap = "audio/batch_\(1_800_000_000_000 - offset * 1000)_microphone_overlap.m4a"
            try await seedAutomaticSpeech(queries, path: overlap,
                                          start: start.addingTimeInterval(-Double(offset)), pass: 1)
            guard offset >= 5 else { continue }
            let context = try await queries.getNearbyRefinementText(forBatchPath: path, recording: recording)
            let automatic = try await queries.automaticNearbyRefinementText(forBatchPath: path, recording: recording)
            XCTAssertEqual(automatic, context)
            if offset == 5 {
                XCTAssertEqual(context, independent)
            } else {
                let sentence = "The invented recording includes readable speech."
                XCTAssertEqual(context, sentence + " " + sentence)
                XCTAssertTrue(AudioRefinementHint.independentContext(try XCTUnwrap(context),
                                                                     saved: recording.inputText).isEmpty)
            }
        }
    }

    func testAutomaticPassThreeRequiresVisiblePrecedingTextOnTheOriginalTrack() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_target.m4a"
        let eligible = "audio/batch_1799999990000_microphone_prior.m4a"
        try await seedAutomaticSpeech(queries, path: path, start: start.addingTimeInterval(20), pass: 1)
        // The pass-2 attribution is historical and cannot establish the track.
        try await seedAutomaticSpeech(queries, path: path, start: start.addingTimeInterval(20), pass: 2, source: .system)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999995000_system_wrong_track.m4a",
                                      start: start.addingTimeInterval(-5), pass: 1, source: .system)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1800000000000_microphone_same_time.m4a",
                                      start: start, pass: 1)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1800000010000_microphone_later.m4a",
                                      start: start.addingTimeInterval(10), pass: 1)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999969000_microphone_too_old.m4a",
                                      start: start.addingTimeInterval(-31), pass: 1)
        let withoutContext = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: true)
        guard case .exhausted = withoutContext else {
            return XCTFail("Same-time, late, too old and cross-track text cannot supply context")
        }
        try await seedAutomaticSpeech(queries, path: eligible, start: start.addingTimeInterval(-10), pass: 1)
        let withContext = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let selected) = withContext else { return XCTFail("Preceding microphone speech is eligible") }
        XCTAssertEqual(selected.path, path)
        let original = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
        let recording = try XCTUnwrap(original)
        let context = try await queries.getNearbyRefinementText(forBatchPath: path, recording: recording)
        XCTAssertEqual(context, "The invented recording includes readable speech.")
        let interval = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: start)
        _ = try await database.prepareAudioPrivacyMedia(id: interval)
        let hidden = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: true)
        guard case .exhausted = hidden else { return XCTFail("Held audio cannot supply context") }
        let visibleTarget = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [])
        guard case .candidate(let stillVisible) = visibleTarget else {
            return XCTFail("The separate recording after the hold remains visible")
        }
        XCTAssertEqual(stillVisible.path, path)
        let hiddenPrompt = try await queries.getNearbyRefinementText(forBatchPath: path, recording: recording)
        XCTAssertNil(hiddenPrompt)
        let marked = try await queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                                                           expectedContext: context, mediaIsCurrent: { true })
        XCTAssertFalse(marked, "A comparison using withdrawn context must not retire the target")
    }

    func testThirdPassNeedsARealComparisonContextAndItsOwnReceipt() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_target.m4a"
        try await seedAutomaticSpeech(queries, path: path, start: start, pass: 1)
        func selected() async throws -> Int? {
            let result = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
                before: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
            if case .candidate(let candidate) = result { return candidate.inputPass }
            return nil
        }
        let input = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        let original = try XCTUnwrap(input)
        let marked = try await queries.markWordingReviewed(batchAudioPath: path, expected: original, mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let missing = try await selected()
        XCTAssertNil(missing)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999990000_microphone_prior.m4a",
                                      start: start.addingTimeInterval(-10), pass: 1)
        let found = try await selected()
        XCTAssertEqual(found, 1)
        let retained = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        let verified = try XCTUnwrap(retained)
        let stale = try await queries.markWordingReviewed(batchAudioPath: path, expected: verified,
            expectedContext: "Different context", mediaIsCurrent: { true })
        XCTAssertFalse(stale)
        let context = try await queries.getNearbyRefinementText(forBatchPath: path, recording: verified)
        let done = try await queries.markWordingReviewed(batchAudioPath: path, expected: verified,
            expectedContext: try XCTUnwrap(context), mediaIsCurrent: { true })
        XCTAssertTrue(done)
        let again = try await selected()
        XCTAssertNil(again)
        let firstAgain = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: start, before: nil, excluding: [])
        XCTAssertNil(firstAgain)
        let after = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        XCTAssertEqual(after?.inputText, original.inputText)
    }

    func testEquivalentSecondPassDoesNotConsumeAContextTurn() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_equivalent.m4a"
        try await seedAutomaticSpeech(queries, path: path, start: start, pass: 1)
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999990000_microphone_prior.m4a",
                                      start: start.addingTimeInterval(-10), pass: 1)
        let input = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        let marked = try await queries.markWordingReviewed(batchAudioPath: path, expected: try XCTUnwrap(input),
            needsContext: false, mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let next = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start, before: nil,
            excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .exhausted = next else { return XCTFail("Equivalent reading should release the turn") }
        try await executeAudioFixture("UPDATE audio_captures SET quality_flags='word_review_v2' WHERE batch_audio_path='\(path)'")
        let legacy = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start, before: nil,
            excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .exhausted = legacy else { return XCTFail("An old receipt alone does not establish disagreement") }
    }

    func testRetainedDraftGetsBothChecksWithoutLosingItsOriginalRecording() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_retained.m4a"
        try await seedAutomaticSpeech(queries, path: "audio/batch_1799999990000_microphone_prior.m4a",
                                      start: start.addingTimeInterval(-10), pass: 1)
        let id = try await seedRetainedDraft(queries, path: path, start: start,
                                             flag: AudioPreparationMetadata.reviewedWindowedExcerpt)
        let chosen = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: start,
                                                                    before: nil, excluding: [])
        XCTAssertEqual(chosen?.path, path)
        let input = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let original = try XCTUnwrap(input)
        XCTAssertEqual(original.inputText, "Do not approve eleven items.")
        XCTAssertEqual(original.startTime, start)
        let stale = try await queries.markWordingReviewed(batchAudioPath: path, expected: original, mediaIsCurrent: { false })
        XCTAssertFalse(stale)
        let marked = try await queries.markWordingReviewed(batchAudioPath: path, expected: original, mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let retry = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: start, before: nil, excluding: [])
        XCTAssertNil(retry)
        let selection = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let third) = selection else { return XCTFail("A retained disagreement must get its context turn") }
        XCTAssertEqual(third.path, path)
        XCTAssertEqual(third.inputPass, 1)
        let checked = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: third.inputPass)
        let current = try XCTUnwrap(checked)
        let hint = try await queries.getNearbyRefinementText(forBatchPath: path, recording: current)
        let done = try await queries.markWordingReviewed(batchAudioPath: path, expected: current,
            expectedContext: try XCTUnwrap(hint), mediaIsCurrent: { true })
        XCTAssertTrue(done)
        let after = try await queries.getContextEntry(id: id)
        XCTAssertEqual(after?.text, original.inputText)
        XCTAssertNil(after?.batchAudioPath)
        XCTAssertEqual(after?.audioPath, path)
        XCTAssertTrue(AudioPreparationMetadata.isWindowedExcerpt(after?.qualityFlags))
        let again = try await queries.automaticRefinementSelection(inputPass: 2, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .exhausted = again else { return XCTFail("Repeated an unchanged comparison") }
    }

    func testRetainedNativeDraftPromotionFencesOnlyTheSupersededRowAndItsSearchResult() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/batch_1800000000000_microphone_native.m4a"
        let id = try await seedRetainedDraft(queries, path: path, start: start, flag: AudioPreparationMetadata.nativeFirstPassPending)
        let manual = try await queries.getDistinctBatchPathsForRefinement(limit: 2)
        XCTAssertEqual(manual, [path])
        let resetBefore = try await queries.markHistoricalPlaceholdersPendingForRepair(
            from: start, to: start.addingTimeInterval(30), limit: 10)
        XCTAssertEqual(resetBefore, 0, "A readable draft is not a placeholder")
        let input = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        let original = try XCTUnwrap(input)
        let rows: [AudioTranscriptionQueries.TranscriptionBatchRecord] = [
            (nil, "Do not approve eleven items today.", start, start.addingTimeInterval(3), .microphone,
             0.94, [], path, 2, path, "transcribed", "en", "raw", nil)
        ]
        let unverified = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: rows, expectedRecording: original)
        XCTAssertTrue(unverified.isEmpty)
        let inserted = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: rows,
            expectedRecording: original, mediaIsCurrent: { true })
        XCTAssertEqual(inserted.count, 1)
        let visible = try await queries.searchTranscriptions(query: "eleven")
        XCTAssertEqual(visible.map(\.id), inserted)
        let resetAfter = try await queries.markHistoricalPlaceholdersPendingForRepair(
            from: start, to: start.addingTimeInterval(30), limit: 10)
        XCTAssertEqual(resetAfter, 0)
        let remaining = try await queries.getDistinctBatchPathsForRefinement(limit: 2)
        XCTAssertTrue(remaining.isEmpty)
        let old = try await queries.getContextEntry(id: id)
        XCTAssertNil(old)
        let retained = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(retained?.text, original.inputText)
        XCTAssertEqual(retained?.audioPath, path)
        let late = try await queries.markWordingReviewed(batchAudioPath: path, expected: original, mediaIsCurrent: { true })
        XCTAssertFalse(late)
    }

    func testCompletedLegacyShortAnswerCanBeCheckedLocallyWithoutEnrollingOrRewritingIt() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/2027/01/15/batch_1800000000000_microphone_original.m4a"
        let id = try await seedLegacyAnswer(queries, path: path, start: start)
        let first = try await queries.automaticRefinementSelection(inputPass: 1,
            scope: .missed(since: start, before: start.addingTimeInterval(900)), cursor: nil, excluding: [])
        guard case .candidate(let chosen) = first else { return XCTFail("A finished short answer should reach local review") }
        XCTAssertEqual(chosen.path, path)
        let snapshot = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let original = try XCTUnwrap(snapshot)
        XCTAssertEqual(original.inputText, "No thanks.")
        XCTAssertFalse(original.isRetainedWindowedExcerpt)
        let speakerRows = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertTrue(speakerRows.isEmpty)

        try await executeAudioFixture("UPDATE audio_captures SET text='Correction' WHERE id=\(id)")
        let stale = try await queries.markWordingReviewed(batchAudioPath: path, expected: original, mediaIsCurrent: { true })
        XCTAssertFalse(stale)
        let corrected = try await queries.getContextEntry(id: id)
        XCTAssertEqual(corrected?.text, "Correction")
        XCTAssertFalse(corrected?.qualityFlags?.contains(AudioPreparationMetadata.wordReview) ?? true)
    }

    func testLegacyShortReplyAcceptsNormalApostrophesAndDiacriticsButCannotRewriteByItself() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/2027/01/15/batch_1800000000000_microphone_curly.m4a"
        let id = try await seedLegacyAnswer(queries, path: path, start: start)
        try await executeAudioFixture("UPDATE audio_captures SET text='I’m José' WHERE id=\(id)")
        let current = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let input = try XCTUnwrap(current)
        let rejected = try await queries.replacePass1RecordsForBatch(batchAudioPath: path, with: [
            (nil, "I’m Joseph instead.", start, start.addingTimeInterval(2), .microphone,
             0.99, [], path, 2, path, "transcribed", "en", "raw", nil)
        ], expectedRecording: input, mediaIsCurrent: { true })
        XCTAssertTrue(rejected.isEmpty)
        let visible = try await queries.getTranscriptions(from: start, to: start.addingTimeInterval(15))
        XCTAssertEqual(visible.map(\.text), ["I’m José"])
    }

    func testLegacyReviewDoesNotUseAlphabetAsAProxyForSpeechOrAuthoriseAName() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/2027/01/15/batch_1800000000000_microphone_uncertain.m4a"
        let id = try await seedLegacyAnswer(queries, path: path, start: start)
        try await executeAudioFixture("UPDATE audio_captures SET text='[大丈夫]' WHERE id=\(id)")
        let selected = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: start,
            before: nil, excluding: [])
        XCTAssertEqual(selected?.path, path)
        let input = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        XCTAssertEqual(input?.inputText, "[大丈夫]")
        XCTAssertEqual(input?.requiresRegisteredMedia, true)
        let exposed = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertTrue(exposed.isEmpty)
    }

    func testLegacyShortAnswerExcludesPendingJunkAndAmbiguousRecordings() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let flags = "short_text,variant:raw,language_hint:en,attempts:1"
        let changes = [
            "quality_flags='short_text'", "quality_flags='\(flags),junk_pattern'",
            "quality_flags='\(flags),\(AudioPreparationMetadata.firstPassRepairPending)'",
            "quality_flags='\(flags),\(AudioPreparationMetadata.contextRequested)'",
            "pipeline_version=8", "transcript_status='needs_repair'", "detected_language='ja'",
            "audio_size=NULL", "audio_variant='enhanced'", "confidence=0.95", "start_time=start_time+1",
            "text='Three separate words'", "text='(clicking)'", "text='[silence]'",
            "text='*music*'", "text='[_TT_23]'", "text='[decode_error]'", "text='[hallucination]'",
            "text='No' || char(0) || 'thanks'", "text='No' || char(9) || 'thanks please'",
            "text='No' || char(160) || 'thanks please'", "text='No' || char(10) || 'thanks'",
            "text='...'", "text='   '", "text='? []'", "text='[ SOUND ]'", "text='[笑い]'", "text='(笑)'",
            "text='[　]'", "text='[é]' || char(10) || 'hi'"
        ]
        for (i, change) in changes.enumerated() {
            let path = "audio/2027/01/15/batch_1800000000000_microphone_unverified_\(i).m4a"
            let id = try await seedLegacyAnswer(queries, path: path, start: start)
            try await executeAudioFixture("UPDATE audio_captures SET \(change) WHERE id=\(id)")
            let input = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
            XCTAssertNil(input, "Ineligible legacy row \(i)")
        }
        let selected = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: start, before: nil, excluding: [])
        XCTAssertNil(selected)
    }

    private func seedLegacyAnswer(_ queries: AudioTranscriptionQueries, path: String, start: Date) async throws -> Int64 {
        let id = try await seedRetainedDraft(queries, path: path, start: start,
            flag: "short_text,variant:raw,language_hint:en,attempts:1")
        try await executeAudioFixture("""
            UPDATE audio_captures SET text='No thanks.', detected_language='en',
                audio_variant='raw', pipeline_version=9 WHERE id=\(id)
            """)
        return id
    }

    func testPendingRepairAndUnrecognisedRawTextCannotMasqueradeAsRetainedDrafts() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for (i, flag) in ["unknown", AudioPreparationMetadata.firstPassRepairPending,
                          AudioPreparationMetadata.windowedExcerpt, AudioPreparationMetadata.nativeFirstPassPending].enumerated() {
            let path = "audio/batch_1800000000000_microphone_invalid_\(i).m4a"
            _ = try await seedRetainedDraft(queries, path: path, start: start, flag: flag,
                                            status: i == 3 ? "needs_repair" : "needs_review")
            let invalid = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
            XCTAssertNil(invalid)
        }
        let selected = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: start, before: nil, excluding: [])
        XCTAssertNil(selected)
    }

    func testRetainedLocalProofRejectsPendingOwnershipAndConflictingOrigins() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let local = AudioPreparationMetadata.retainedLocalDraft
        for (i, flag) in [AudioPreparationMetadata.firstPassRepairPending, AudioPreparationMetadata.windowedExcerpt,
                          AudioPreparationMetadata.reviewedWindowedExcerpt, AudioPreparationMetadata.nativeFirstPassPending,
                          "unrelated"].enumerated() {
            let path = "audio/batch_1800000000000_microphone_conflict_\(i).m4a"
            let id = try await seedRetainedDraft(queries, path: path, start: start,
                                               flag: i == 4 ? local + "_unknown" : local + "," + flag)
            if i != 3 {
                try await executeAudioFixture("UPDATE audio_captures SET detected_language='nn' WHERE id=\(id)")
            }
            let input = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
            XCTAssertNil(input)
        }
        let selected = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: start, before: nil, excluding: [])
        XCTAssertNil(selected)
    }

    private func seedRetainedDraft(_ queries: AudioTranscriptionQueries, path: String, start: Date, flag: String,
                                   status: String = "needs_review") async throws -> Int64 {
        let id = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(15),
            source: .microphone, audioPath: path, audioSize: 48_000)
        try await executeAudioFixture("""
            UPDATE audio_captures SET text='Do not approve eleven items.', quality_flags='\(flag)',
            transcript_status='\(status)' WHERE id=\(id)
            """)
        return id
    }

    private func seedAutomaticSpeech(_ queries: AudioTranscriptionQueries, path: String, start: Date,
                                     pass: Int, source: AudioSource = .microphone) async throws {
        _ = try await queries.insertTranscription(sessionID: nil, text: "The invented recording includes readable speech.",
            startTime: start, endTime: start.addingTimeInterval(1), source: source,
            confidence: 0.6, words: [], transcriptionPass: pass, batchAudioPath: path)
    }

    private func executeAudioFixture(_ sql: String) async throws {
        guard let db = await database.getConnection() else {
            throw DatabaseError.connectionFailed(underlying: "database connection missing")
        }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func makeQueries() async throws -> AudioTranscriptionQueries {
        guard let db = await database.getConnection() else {
            XCTFail("database connection missing")
            throw DatabaseError.connectionFailed(underlying: "database connection missing")
        }
        return AudioTranscriptionQueries(db: db)
    }

    private func transcriptStatus(for id: Int64) async throws -> String? {
        guard let db = await database.getConnection() else {
            throw DatabaseError.connectionFailed(underlying: "database connection missing")
        }

        let sql = "SELECT transcript_status FROM audio_captures WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return nil
        }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func makeTranscription(
        text: String,
        start: Date,
        pass: Int,
        batchPath: String,
        word: String
    ) -> (
        sessionID: String?,
        text: String,
        startTime: Date,
        endTime: Date,
        source: AudioSource,
        confidence: Double?,
        words: [TranscriptionWord],
        audioPath: String?,
        transcriptionPass: Int,
        batchAudioPath: String?,
        transcriptStatus: String,
        detectedLanguage: String?,
        audioVariant: String,
        qualityFlags: String?
    ) {
        (
            sessionID: nil,
            text: text,
            startTime: start,
            endTime: start.addingTimeInterval(1),
            source: .microphone,
            confidence: 0.8,
            words: [TranscriptionWord(word: word, start: 0, end: 0.5, confidence: 0.8)],
            audioPath: nil,
            transcriptionPass: pass,
            batchAudioPath: batchPath,
            transcriptStatus: "transcribed",
            detectedLanguage: "en",
            audioVariant: "raw",
            qualityFlags: nil
        )
    }

    private func countAudioRows(where predicate: String) async throws -> Int {
        guard let db = await database.getConnection() else {
            throw DatabaseError.connectionFailed(underlying: "database connection missing")
        }

        let sql = "SELECT COUNT(*) FROM audio_captures WHERE \(predicate);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return Int(sqlite3_column_int(stmt, 0))
    }
}

extension AudioRepairPolicyTests {
    func testMissedPassTwoPagesNewestFirstInsideTheTimeWindowAndHonoursCooldown() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let before = since.addingTimeInterval(100)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(since: since, before: before)
        let lower = "audio/batch_1800000000000_microphone_lower.m4a"
        let newest = "audio/batch_1800000080000_microphone_newest.m4a"
        for (offset, path) in [(-1.0, "audio/batch_1799999999000_microphone_older.m4a"),
                               (0, lower), (80, newest),
                               (100, "audio/batch_1800000100000_microphone_upper.m4a")] {
            try await seedAutomaticSpeech(queries, path: path, start: since.addingTimeInterval(offset), pass: 1)
        }
        try await executeAudioFixture("""
            WITH RECURSIVE screened(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM screened WHERE n < 260),
                 starts(t) AS (VALUES(1799999998000),(1800000090000),(1800000102000))
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,
                                       transcript_status,quality_flags)
            SELECT 'Already reviewed wording', t, t + 1000, 'microphone', 1,
                   'audio/batch_' || t || '_microphone_screened_' || n || '.m4a',
                   'transcribed', '\(AudioPreparationMetadata.wordReview)'
            FROM screened CROSS JOIN starts;
            """)

        var cursor: AudioTranscriptionQueries.AutomaticRefinementCandidate?
        for _ in 0..<2 {
            let page = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [])
            guard case .scanIncomplete(let boundary) = page else { return XCTFail("Expected a bounded screened page") }
            XCTAssertTrue(boundary.path.isEmpty)
            XCTAssertNotEqual(boundary, cursor, "The row ID advances the page through equal timestamps")
            cursor = boundary
        }
        let next = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [])
        guard case .candidate(let selected) = next else { return XCTFail("Expected the newest recording inside the window") }
        XCTAssertEqual(selected.path, newest)
        let cooled = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [newest])
        guard case .candidate(let boundary) = cooled else { return XCTFail("Expected the eligible recording at the lower bound") }
        XCTAssertEqual(boundary.path, lower)
        let done = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: boundary, excluding: [])
        guard case .exhausted = done else { return XCTFail("The cursor must stop at the lower bound") }
    }

    func testMissedPassThreeIncludesSavedPassTwoAndRetainedDisagreementInsideTheWindow() async throws {
        let queries = try await makeQueries()
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let before = since.addingTimeInterval(100)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(since: since, before: before)
        let lower = "audio/batch_1800000000000_microphone_lower.m4a"
        let retained = "audio/batch_1800000015000_microphone_retained.m4a"
        let upper = "audio/batch_1800000100000_microphone_upper.m4a"
        for (offset, path) in [(-10.0, "audio/batch_1799999990000_microphone_hint.m4a"),
                               (0, lower), (90, "audio/batch_1800000090000_microphone_hint.m4a"), (100, upper)] {
            try await seedAutomaticSpeech(queries, path: path, start: since.addingTimeInterval(offset), pass: 1)
        }
        try await seedAutomaticSpeech(queries, path: lower, start: since, pass: 2)
        try await seedAutomaticSpeech(queries, path: upper, start: before, pass: 2)
        _ = try await seedRetainedDraft(queries, path: retained, start: since.addingTimeInterval(15),
                                        flag: AudioPreparationMetadata.reviewedWindowedExcerpt)
        let input = try await queries.automaticRecordingForRefinement(batchAudioPath: retained, inputPass: 1)
        let marked = try await queries.markWordingReviewed(batchAudioPath: retained, expected: try XCTUnwrap(input),
            mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let saved = try await queries.automaticRefinementSelection(inputPass: 2, scope: scope, cursor: nil,
            excluding: [], requireNearbyContext: true)
        guard case .candidate(let passTwo) = saved else { return XCTFail("Expected the saved pass-two recording") }
        XCTAssertEqual(passTwo.path, lower)
        XCTAssertEqual(passTwo.inputPass, 2)

        let combined = try await queries.automaticRefinementSelection(inputPass: 2, scope: scope, cursor: nil,
            excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let disagreement) = combined else { return XCTFail("Expected the newer retained disagreement") }
        XCTAssertEqual(disagreement.path, retained)
        XCTAssertEqual(disagreement.inputPass, 1)
        let next = try await queries.automaticRefinementSelection(inputPass: 2, scope: scope, cursor: disagreement,
            excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let older) = next else { return XCTFail("Expected the next saved pass-two recording") }
        XCTAssertEqual(older, passTwo)

        let hold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: hold, clickedAt: since.addingTimeInterval(1))
        _ = try await database.prepareAudioPrivacyMedia(id: hold)
        let hidden = try await queries.automaticRefinementSelection(inputPass: 2, scope: scope, cursor: nil,
            excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .exhausted = hidden else { return XCTFail("Held recordings and context cannot qualify") }
    }

    func testHistoricalQualityPagesOldestFirstAndStopsAtTheRecentCutoff() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let cutoff = start.addingTimeInterval(3)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.oldestBefore(cutoff)
        for index in 1...260 {
            try await seedAutomaticSpeech(queries, path: "audio/screened-\(index).m4a", start: start, pass: 3)
        }
        let paths = (1...4).map { "audio/batch_\(1_800_000_000_000 + $0 * 1000)_microphone_history.m4a" }
        for (offset, path) in paths.enumerated().reversed() {
            try await seedAutomaticSpeech(queries, path: path, start: start.addingTimeInterval(Double(offset + 1)), pass: 1)
        }

        var cursor: AudioTranscriptionQueries.AutomaticRefinementCandidate?
        for _ in 0..<2 {
            let page = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [])
            guard case .scanIncomplete(let boundary) = page else { return XCTFail("Expected a bounded screened page") }
            XCTAssertTrue(boundary.path.isEmpty)
            XCTAssertNotEqual(boundary, cursor, "Rows with identical times must still advance the page")
            cursor = boundary
        }
        for expected in paths.prefix(2) {
            let page = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [])
            guard case .candidate(let row) = page else { return XCTFail("Expected an older recording") }
            XCTAssertEqual(row.path, expected)
            cursor = row
        }
        let done = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [])
        guard case .exhausted = done else { return XCTFail("The historical lane reached the recent cutoff") }

        let recent = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: cutoff, before: nil, excluding: [])
        guard case .candidate(let newest) = recent else { return XCTFail("Expected newest recent recording") }
        XCTAssertEqual(newest.path, paths[3])
        let boundary = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: cutoff,
                                                                      before: newest, excluding: [])
        guard case .candidate(let firstRecent) = boundary else { return XCTFail("The cutoff belongs to the recent lane") }
        XCTAssertEqual(firstRecent.path, paths[2])
    }

    func testHistoricalContextUsesOldestEligibleSameTrackRecordingAndRespectsPrivacy() async throws {
        let queries = try await makeQueries()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let cutoff = start.addingTimeInterval(20)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.oldestBefore(cutoff)
        let hint = "audio/batch_1799999990000_microphone_hint.m4a"
        try await seedAutomaticSpeech(queries, path: hint, start: start.addingTimeInterval(-10), pass: 1)
        let oldest = "audio/batch_1800000000000_microphone_oldest.m4a"
        let newer = "audio/batch_1800000010000_microphone_newer.m4a"
        let recent = "audio/batch_1800000020000_microphone_recent.m4a"
        for (path, offset) in [(recent, 20.0), (newer, 10.0), (oldest, 0.0)] {
            for pass in 1...2 {
                try await seedAutomaticSpeech(queries, path: path, start: start.addingTimeInterval(offset), pass: pass)
            }
        }
        let first = try await queries.automaticRefinementSelection(inputPass: 2, scope: scope, cursor: nil, excluding: [],
            requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let candidate) = first else { return XCTFail("Expected the oldest eligible contextual review") }
        XCTAssertEqual(candidate.path, oldest)
        XCTAssertEqual(candidate.inputPass, 2)
        let next = try await queries.automaticRefinementSelection(inputPass: 2, scope: scope, cursor: nil, excluding: [oldest],
            requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let other) = next else { return XCTFail("Expected the next eligible contextual review") }
        XCTAssertEqual(other.path, newer)

        let hold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: hold, clickedAt: cutoff)
        let privatePage = try await queries.automaticRefinementSelection(inputPass: 2, scope: scope, cursor: nil, excluding: [],
            requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .exhausted = privatePage else { return XCTFail("A held recording must not be selected") }
    }
}
