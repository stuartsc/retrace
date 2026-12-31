import App
import Database
import Foundation
import Shared
import SQLCipher
import XCTest
@testable import Retrace

@MainActor
final class LiveTranscriptPresentationProgressTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    func testWaitingRunsKeepEveryOriginalAndNeverCrossWordsOutcomesOrDays() throws {
        let waiting = row(8, status: "pending")
        let review = row(7, status: "needs_review", source: .system)
        let words = row(6, text: "Saved words")
        let repair = row(5, status: "needs_repair")
        let noSpeech = row(4, status: "probable_silence")
        let last = row(3, status: "pending")
        let yesterday = row(2, status: "pending", offset: -86_400)
        let source = [waiting, review, words, repair, noSpeech, last, yesterday]
        let feed = LiveTranscriptFeed(items: source.map(LiveTranscriptItem.recording))

        XCTAssertEqual(feed.rows.count, 6)
        XCTAssertEqual(feed.rows.flatMap { row -> [AudioTranscription] in
            switch row {
            case .item(let item): return item.recording.map { [$0] } ?? []
            case .waiting(let run): return run.recordings
            }
        }, source)
        guard case .waiting(let first) = feed.rows[0] else { return XCTFail("Expected one expandable run") }
        XCTAssertEqual(first.waitingCount, 1)
        XCTAssertEqual(first.reviewCount, 1)
        XCTAssertEqual(first.startTime, review.startTime)
        XCTAssertEqual(first.endTime, waiting.endTime)
        XCTAssertEqual(feed.rows[0].lastItemID, LiveTranscriptItem.recording(review).id)
        XCTAssertEqual(feed.rows[1].id, LiveTranscriptItem.recording(words).id)
        XCTAssertEqual(feed.rows[3].lastItemID, LiveTranscriptItem.recording(noSpeech).id)
        XCTAssertEqual(feed.rows.last?.lastItemID, LiveTranscriptItem.recording(yesterday).id)
    }

    func testLikelySilenceKeepsExactRecordingsAndSharesNeitherPendingCountsNorWordTargets() {
        let pending = row(12, status: "pending")
        let quiet = row(11, status: "probable_silence")
        let sentinel = row(10, text: " [SILENCE]\n", status: "probable_silence", source: .system)
        let words = row(9, text: "A faint voice", status: "probable_silence")
        let failed = row(8, status: "decode_failed")
        let diagnostic = row(7, text: "[decode_error]", status: "probable_silence")
        let uncertain = row(6, status: "language_uncertain")
        let newerQuiet = row(5, status: "probable_silence")
        let yesterday = row(4, status: "probable_silence", offset: -86_400)
        let source = [pending, quiet, sentinel, words, failed, diagnostic, uncertain, newerQuiet, yesterday]
        let feed = LiveTranscriptFeed(items: source.map(LiveTranscriptItem.recording))
        XCTAssertEqual(feed.rows.count, 8)
        guard case .waiting(let waiting) = feed.rows[0], case .waiting(let silence) = feed.rows[1] else {
            return XCTFail("Waiting audio and likely silence must remain separate")
        }
        XCTAssertFalse(waiting.isLikelySilent)
        XCTAssertEqual(waiting.likelySilentCount, 0)
        XCTAssertTrue(silence.isLikelySilent)
        XCTAssertEqual(silence.recordings, [quiet, sentinel])
        XCTAssertEqual(silence.likelySilentCount, 2)
        XCTAssertEqual(silence.waitingCount, 0)
        XCTAssertEqual(silence.reviewCount, 0)
        XCTAssertEqual(silence.lastItemID, LiveTranscriptItem.recording(sentinel).id)
        XCTAssertEqual(feed.rows[2...5].map(\.id), [words, failed, diagnostic, uncertain].map { LiveTranscriptItem.recording($0).id })
        XCTAssertNil(feed.latestSavedWords)
        XCTAssertNil(feed.latestDraft)
        XCTAssertNil(feed.latestCompleted)

        // Arrival at the head and an older page can extend the same open group.
        let first = LiveTranscriptFeed(items: [quiet, sentinel].map(LiveTranscriptItem.recording))
        let extended = [row(12, status: "probable_silence"), quiet, sentinel, row(9, status: "probable_silence")]
        let next = LiveTranscriptFeed(items: extended.map(LiveTranscriptItem.recording), previous: first)
        XCTAssertEqual(next.rows.map(\.id), first.rows.map(\.id))
    }

    func testWaitingRunRetainsExpansionIdentityWhenBothEndsGrowAndWhenTextSplitsTheRun() {
        let initial = [row(5, status: "needs_review"), row(4, status: "pending")]
        let first = LiveTranscriptFeed(items: initial.map(LiveTranscriptItem.recording))
        let extended = [row(6, status: "pending")] + initial + [row(3, status: "pending")]
        let second = LiveTranscriptFeed(items: extended.map(LiveTranscriptItem.recording), previous: first)
        XCTAssertEqual(first.rows.map(\.id), second.rows.map(\.id))
        let split = [extended[0], extended[1], row(4, text: "This now has words"), extended[3]]
        let third = LiveTranscriptFeed(items: split.map(LiveTranscriptItem.recording), previous: second)
        XCTAssertEqual(third.rows.count, 3)
        XCTAssertEqual(third.rows[0].id, first.rows[0].id)
        XCTAssertEqual(Set(third.rows.map(\.id)).count, 3)
    }

    func testJumpUsesNewerReadableDraftOrQualityIndependentlyOfUnfinishedRecordingsAndSpeakerNames() {
        let invalid = [
            row(25, text: "[BLANK_AUDIO]", pass: 2), row(24, text: "[_TT_500]", pass: 3),
            row(23, text: "conflicting older metadata", pass: 2, flags: AudioPreparationMetadata.firstPassRepairPending),
            row(22, text: "?", pass: 3), row(21, text: "  [HALLUCINATION]\n", pass: 2),
            row(20, text: "[silence]", pass: 2), row(19, text: "[decode_error]", pass: 2),
            row(18, text: "retained failed output", status: "refinement_failed", pass: 3),
            row(17, text: "unprepared text", status: "pending"), row(16, text: "unprepared", pass: 0),
            row(15, text: "suspect", status: "probable_junk"), row(14, text: "suspect", status: "language_uncertain"),
            row(13, status: "pending")
        ]
        let invalidFeed = LiveTranscriptFeed(items: invalid.map(LiveTranscriptItem.recording))
        XCTAssertNil(invalidFeed.latestSavedWords)
        XCTAssertNil(invalidFeed.latestDraft)
        XCTAssertNil(invalidFeed.latestCompleted)

        let draft = row(12, text: "I approve", status: "needs_repair", source: .system)
        let reviewed = row(11, text: "Getting there", status: "needs_review", pass: 3)
        let ready = row(10, text: "Numbers 204", pass: 2)
        let older = row(9, text: "Earlier reviewed text", pass: 3)
        let feed = LiveTranscriptFeed(items: (invalid + [draft, reviewed, ready, older]).map(LiveTranscriptItem.recording))
        XCTAssertEqual(feed.latestSavedWords?.id, LiveTranscriptItem.recording(draft).id)
        XCTAssertEqual(feed.latestSavedWords?.recordingTime, draft.startTime)
        XCTAssertEqual(feed.latestSavedWords?.isProvisional, true)
        XCTAssertEqual(feed.latestSavedWords, feed.latestDraft)
        XCTAssertEqual(feed.latestCompleted?.id, LiveTranscriptItem.recording(ready).id)
        XCTAssertEqual(feed.latestCompleted?.stage, .verified)
        XCTAssertEqual(feed.latestCompleted?.isProvisional, false)

        let sameStart = row(9, text: "Simultaneous draft", offset: 10)
        let simultaneous = LiveTranscriptFeed(items: [.recording(sameStart), .recording(ready)])
        XCTAssertEqual(simultaneous.latestSavedWords, simultaneous.latestCompleted)

        let excerpt = row(13, text: "Saved excerpt", status: "pending", flags: AudioPreparationMetadata.windowedExcerpt)
        let excerptOnly = LiveTranscriptFeed(items: [.recording(excerpt)])
        XCTAssertEqual(excerptOnly.latestDraft?.stage, .preview)
        XCTAssertNil(excerptOnly.latestCompleted)
        XCTAssertEqual(LiveTranscriptFeed.readableWords("  25  "), "25")
    }

    func testLoadedChecksDistinguishRetainedDraftsFromCompletedContext() {
        let word = AudioPreparationMetadata.wordReview
        let context = AudioPreparationMetadata.contextReview
        let requested = AudioPreparationMetadata.contextRequested
        let excerpt = AudioPreparationMetadata.reviewedWindowedExcerpt
        let rows = [
            row(1, text: "Still a draft"),
            row(2, text: "Original words kept", status: "needs_review", flags: "\(excerpt),\(word)"),
            row(3, text: "Waiting for context", flags: "\(word),\(requested)"),
            row(4, text: "Context kept the original wording", flags: "\(word),\(requested),\(context)"),
            row(5, text: "Second pass words", pass: 2),
            row(6, text: "Second pass context checked", pass: 2, flags: word),
            row(7, text: "Third pass words", pass: 3)
        ]

        assertLoadedChecks(rows, withWords: 7, checked: 6, withContext: 3, keptDraft: 3, awaitingContext: 1)
        assertLoadedChecks(rows.filter { $0.id != 3 }, withWords: 6, checked: 5, withContext: 3,
                           keptDraft: 2, awaitingContext: 0)
    }

    func testLoadedChecksUseExactRecordingAndSourceAndKeepOnlyTheHighestStage() {
        let batch = "audio/batch.m4a"
        let word = AudioPreparationMetadata.wordReview
        let requested = AudioPreparationMetadata.contextRequested
        let rows = [
            row(1, text: "First sentence", flags: "\(word),\(requested)", batchAudioPath: batch),
            row(2, text: "Second sentence", hasAudioPath: false, batchAudioPath: batch),
            row(3, text: "Review superseded both sentences", pass: 3, audioPath: batch, batchAudioPath: ""),
            row(4, text: "Separate system audio", source: .system, batchAudioPath: batch),
            row(5, text: "First filename", audioPath: "audio/caf\u{00E9}.m4a"),
            row(6, text: "Distinct filename bytes", audioPath: "audio/cafe\u{0301}.m4a")
        ]

        assertLoadedChecks(rows, withWords: 4, checked: 1, withContext: 1, keptDraft: 0, awaitingContext: 0)
        assertLoadedChecks(Array(rows.reversed()), withWords: 4, checked: 1, withContext: 1,
                           keptDraft: 0, awaitingContext: 0)
        // Conflicting sentence receipts cannot prove the entire recording was checked.
        assertLoadedChecks(rows.filter { $0.id != 3 }, withWords: 4, checked: 0, withContext: 0,
                           keptDraft: 0, awaitingContext: 0)
        assertLoadedChecks(rows.filter { $0.id > 3 || $0.id == 1 }, withWords: 4, checked: 1, withContext: 0,
                           keptDraft: 1, awaitingContext: 1)
    }

    func testUncertainAndUnchangedFirstReadingsRemainVisibleAfterAFollowUp() {
        let word = AudioPreparationMetadata.wordReview
        let request = AudioPreparationMetadata.contextRequested
        let context = AudioPreparationMetadata.contextReview
        let uncertain = row(1, text: "Saved draft", status: "language_uncertain", flags: "\(word),\(request)")
        let completed = row(1, text: "Saved draft", status: "language_uncertain", flags: "\(word),\(request),\(context)")
        let failed = row(2, text: "Failed to improve", status: "refinement_failed")
        let skipped = row(3, text: "Skipped for now", status: "refinement_skipped")
        assertLoadedChecks([uncertain, failed, skipped], withWords: 3, checked: 1, withContext: 0,
                           keptDraft: 1, awaitingContext: 1)
        assertLoadedChecks([completed, failed, skipped], withWords: 3, checked: 1, withContext: 1,
                           keptDraft: 1, awaitingContext: 0)
    }

    func testFailedThirdAttemptDoesNotUndoPublishedSecondPassOrSettleARequest() {
        let failed = row(1, text: "Saved second pass", status: "refinement_failed", pass: 2)
        let requested = row(2, text: "Request alone", flags: AudioPreparationMetadata.contextRequested)
        let unauthorised = row(3, text: "Marker alone", flags: AudioPreparationMetadata.contextReview)
        assertLoadedChecks([failed, requested, unauthorised], withWords: 3, checked: 1, withContext: 0,
                           keptDraft: 0, awaitingContext: 0)
    }

    func testLoadedChecksRejectUnusableRecordingsAndLookalikeReceipts() {
        let word = AudioPreparationMetadata.wordReview
        let context = AudioPreparationMetadata.contextReview
        let requested = AudioPreparationMetadata.contextRequested
        let unusable = [
            row(1, text: "Missing audio link", pass: 3, hasAudioPath: false),
            row(2, text: "Empty audio links", pass: 3, audioPath: "", batchAudioPath: ""),
            row(3, text: "Third-party words", pass: 3, source: .zoom),
            row(4, text: "Broken output", status: "refinement_failed", pass: 3),
            row(5, text: "(water running)", pass: 3),
            row(6, text: "[BLANK_AUDIO]", pass: 3),
            row(7, text: "  ", pass: 3),
            row(8, text: "Unknown pass", pass: 4, flags: word),
            row(9, text: "Invalid pass", pass: 0, flags: word)
        ]
        assertLoadedChecks(unusable, withWords: 0, checked: 0, withContext: 0, keptDraft: 0, awaitingContext: 0)

        let fakeWord = row(10, text: "Draft", flags: "prefix_\(word),\(requested)")
        let fakeContext = row(11, text: "Still waiting", flags: "\(word),\(requested),\(context)_suffix")
        let fakeRequest = row(12, text: "Draft kept", flags: "\(word),\(requested)_suffix")
        let repairPending = row(13, text: "Conflicting receipt", pass: 2,
                                flags: "\(word),\(AudioPreparationMetadata.firstPassRepairPending)")
        assertLoadedChecks([fakeWord, fakeContext, fakeRequest], withWords: 3, checked: 2,
                           withContext: 0, keptDraft: 2, awaitingContext: 1)
        let repair = TranscriptPreparation.loadedChecks([repairPending])
        XCTAssertEqual(repair.checked, 0)
        XCTAssertEqual(repair.withContext, 0)
    }

    func testExplicitSearchPagesPastPendingAudioWithABudgetAndRetainsThePinnedScope() async throws {
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let connection = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        var ids: [Int64] = []
        for minutesAgo in 1...4 {
            let start = day.addingTimeInterval(-Double(minutesAgo) * 60)
            let id = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(15),
                source: .microphone, audioPath: "audio/authored-\(minutesAgo).m4a", audioSize: 20)
            ids.append(id)
        }
        let oldest = day.addingTimeInterval(-300)
        let savedID = try await queries.insertTranscription(sessionID: nil, text: "Located exact words", startTime: oldest,
            endTime: oldest.addingTimeInterval(5), source: .system, confidence: nil, words: [])
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            try await queries.getContextPage(from: interval.start, to: interval.end, limit: 1, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) })
        model.setActive(true)
        await model.refresh(now: day)
        let scope = model.interval
        XCTAssertEqual(model.transcripts.map(\.id), Array(ids.prefix(1)))
        XCTAssertNil(model.transcriptFeed.latestSavedWords)
        XCTAssertTrue(model.followingLive)
        XCTAssertTrue(model.canFindEarlierSavedWords)
        let firstClick = await model.findEarlierSavedWords()
        XCTAssertNil(firstClick)
        XCTAssertEqual(model.transcripts.map(\.id), ids, "One request reads at most three earlier pages")
        XCTAssertTrue(model.canFindEarlierSavedWords)
        XCTAssertFalse(model.followingLive)
        let result = await model.findEarlierSavedWords()
        XCTAssertEqual(result?.id, "recording:system:\(savedID)")
        XCTAssertEqual(result?.recordingTime, oldest)
        XCTAssertEqual(model.transcripts.map(\.id), ids + [savedID])
        XCTAssertEqual(model.interval, scope)
        XCTAssertFalse(model.canFindEarlierSavedWords)
        XCTAssertFalse(model.isFindingEarlierSavedWords)
        model.setActive(false)
        try await db.close()
    }

    func testLiveFindsSavedWordsPastTwelveThousandPendingRowsAndKeepsTheNormalCursor() async throws {
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let connection = await db.getConnection()
        let pointer = try XCTUnwrap(connection)
        let queries = AudioTranscriptionQueries(db: pointer)
        let savedAt = day.addingTimeInterval(-14_000)
        let earlierAt = savedAt.addingTimeInterval(-10)
        let earlierID = try await queries.insertTranscription(sessionID: nil, text: "Earlier saved passage",
            startTime: earlierAt, endTime: earlierAt.addingTimeInterval(2), source: .microphone, confidence: nil, words: [])
        let savedID = try await queries.insertTranscription(sessionID: nil, text: "Latest saved passage",
            startTime: savedAt, endTime: savedAt.addingTimeInterval(2), source: .microphone, confidence: nil, words: [])
        let pendingStart = Int64(day.addingTimeInterval(-13_000).timeIntervalSince1970 * 1_000)
        XCTAssertEqual(sqlite3_exec(pointer, """
            WITH RECURSIVE pending(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM pending WHERE n < 12000)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcript_status)
            SELECT '',\(pendingStart)+n*1000,\(pendingStart)+n*1000+500,'microphone','pending' FROM pending
            """, nil, nil, nil), SQLITE_OK)
        _ = try await queries.insertTranscription(sessionID: nil, text: "[decode_error]",
            startTime: day.addingTimeInterval(-15), endTime: day.addingTimeInterval(-10),
            source: .system, confidence: nil, words: [])

        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            try await queries.getContextPage(from: interval.start, to: interval.end, limit: 100, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: {
            try await queries.getContextEntry(id: $0)
        }, loadSavedWordCandidates: {
            try await queries.getRecentSavedWordCandidates(from: $0.start, to: $0.end)
        })
        model.setActive(true)
        await model.refresh(now: day)
        XCTAssertTrue(model.followingLive)
        XCTAssertEqual(model.conversationReading.rows(live: []).map(\.text), ["Latest saved passage", "Earlier saved passage"])
        XCTAssertEqual(model.transcriptFeed.latestSavedWords?.id, "recording:microphone:\(savedID)")

        let liveIdentity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: day)
        let preview = VoiceRecognitionUpdate(source: liveIdentity, startSample: 0, endSample: 100,
            text: "Live preview", tokens: [], isFinal: false)
        XCTAssertEqual(model.conversationReading.rows(live: [.init(source: .microphone, update: preview)]).map(\.text),
            ["Live preview", "Latest saved passage", "Earlier saved passage"])

        await model.refresh(now: day.addingTimeInterval(8))
        XCTAssertEqual(model.conversationReading.rows(live: []).first?.id, "recording:microphone:\(savedID)")
        let saved = try XCTUnwrap(model.transcripts.first(where: { $0.id == savedID }))
        let admitted = await model.validateForAction([saved])
        XCTAssertTrue(admitted, "The discovered passage uses the ordinary exact recording action")
        let cursor = model.nextCursor
        await model.loadOlderIfNeeded()
        XCTAssertFalse(model.followingLive)
        XCTAssertNotEqual(model.nextCursor, cursor)
        XCTAssertEqual(model.transcripts.filter { $0.transcriptStatus == "pending" }.count, 199)
        XCTAssertEqual(model.transcripts.filter { $0.id == earlierID || $0.id == savedID }.count, 2)
        model.setActive(false)
        try await db.close()
    }

    func testConversationScrollSpansTwoQuietDaysWithoutConsumingTheDetailsCursor() async throws {
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let connection = await db.getConnection()
        let pointer = try XCTUnwrap(connection)
        let queries = AudioTranscriptionQueries(db: pointer)
        let old = day.addingTimeInterval(-300_000)
        let oldID = try await queries.insertTranscription(sessionID: nil, text: "Friday's last sentence.",
            startTime: old, endTime: old.addingTimeInterval(4), source: .microphone, confidence: nil, words: [])
        let origin = Int64(day.addingTimeInterval(-250_000).timeIntervalSince1970 * 1_000)
        XCTAssertEqual(sqlite3_exec(pointer, """
            WITH RECURSIVE quiet(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM quiet WHERE n < 24649)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcript_status)
            SELECT '',\(origin)+n*10000,\(origin)+n*10000+15000,'microphone','pending' FROM quiet
            """, nil, nil, nil), SQLITE_OK)
        let recent = day.addingTimeInterval(-20)
        let recentID = try await queries.insertTranscription(sessionID: nil, text: "Monday's first sentence.",
            startTime: recent, endTime: recent.addingTimeInterval(4), source: .microphone, confidence: nil, words: [])
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            try await queries.getContextPage(from: interval.start, to: interval.end, limit: 100, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { try await queries.getContextEntry(id: $0) },
           loadConversationPage: { interval, cursor in
               try await queries.getConversationContextPage(from: interval.start, to: interval.end, before: cursor)
           })
        model.setActive(true)
        await model.refresh(now: day)
        let originalCursor = try XCTUnwrap(model.nextCursor)
        let firstID = try XCTUnwrap(model.conversationReading.rows(live: []).first?.id)
        model.noteReadingPosition(firstID)
        await model.loadEarlierConversation()
        XCTAssertFalse(model.followingLive)
        XCTAssertEqual(model.pinnedReadingID, firstID)
        XCTAssertEqual(model.nextCursor, originalCursor)
        XCTAssertFalse(model.canLoadEarlierConversation)
        XCTAssertTrue(model.canLoadOlder)
        XCTAssertEqual(model.transcripts.count, 101)
        XCTAssertEqual(model.conversationReading.rows(live: []).compactMap { $0.item?.recording?.id }, [recentID, oldID])
        let selected = try XCTUnwrap(model.transcripts.first { $0.id == oldID })
        let playable = await model.validateForAction([selected])
        XCTAssertTrue(playable)
        await model.loadOlderIfNeeded()
        XCTAssertNotEqual(model.nextCursor, originalCursor)
        XCTAssertEqual(model.transcripts.filter { $0.transcriptStatus == "pending" }.count, 199)
        XCTAssertEqual(model.conversationReading.rows(live: []).map(\.id).first, firstID)
        model.returnToLive()
        await model.refresh(now: day)
        XCTAssertTrue(model.followingLive)
        XCTAssertTrue(model.canLoadEarlierConversation)
        XCTAssertEqual(model.transcripts.count, 100)
        model.setActive(false)
        try await db.close()
    }

    func testScrollDuringSuspendedHeadKeepsThePublishedCursorDates() async throws {
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let raw = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(raw))
        for n in 1...3 {
            let time = day.addingTimeInterval(-Double(n) * 15)
            _ = try await queries.insertTranscription(sessionID: nil, text: "Line \(n)", startTime: time,
                endTime: time.addingTimeInterval(10), source: .microphone, confidence: nil, words: [])
        }
        let entered = expectation(description: "Next head read has started")
        let release = AsyncStream<Void>.makeStream()
        let next = day.addingTimeInterval(8)
        let model = LiveContextWorkspaceModel(loadAudio: { scope, cursor, query in
            if scope.end == next {
                entered.fulfill()
                for await _ in release.stream { break }
            }
            return try await queries.getContextPage(from: scope.start, to: scope.end, limit: 1, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, loadConversationPage: { scope, cursor in
            try await queries.getConversationContextPage(from: scope.start, to: scope.end, before: cursor)
        })
        model.setActive(true)
        await model.refresh(now: day)
        let original = model.interval
        let changed = Task { await model.refresh(now: next) }
        await fulfillment(of: [entered], timeout: 2)
        model.pauseFollowing()
        release.continuation.finish()
        await changed.value
        await model.loadEarlierConversation()
        XCTAssertEqual(model.interval, original)
        XCTAssertFalse(model.earlierConversationFailed)
        XCTAssertEqual(model.conversationReading.rows(live: []).map(\.text), ["Line 1", "Line 2", "Line 3"])
        model.setActive(false)
        try await db.close()
    }

    func testConversationOnlyHidesKnownStandaloneSoundCaptions() {
        let texts = ["(water running)", "[no sound]", "(Silence)", "(indistinct) please check it",
                     "No sound", "(Keep this note)", "Yes", "Yes"]
        let items = texts.enumerated().map { LiveTranscriptItem.recording(row(Int64($0.offset), text: $0.element)) }
        let feed = LiveTranscriptFeed(items: items)
        XCTAssertEqual(feed.items.count, texts.count)
        let rows = ConversationReading(feed: feed).rows(live: [])
        XCTAssertEqual(rows.map(\.text), Array(texts.dropFirst(3)))
    }

    func testInvalidatingLiveScopeRejectsLateSavedWordDiscovery() async {
        let entered = expectation(description: "The saved word lookup is in progress")
        let release = AsyncStream<Void>.makeStream()
        let saved = row(1, text: "Withheld authored words")
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in .init(entries: [], nextCursor: nil) },
            loadScreens: { _ in .init(rows: [], hasMore: false) }, loadSavedWordCandidates: { _ in
                entered.fulfill()
                for await _ in release.stream { break }
                return [saved]
            })
        model.setActive(true)
        let refresh = Task { await model.refresh(now: day) }
        await fulfillment(of: [entered], timeout: 2)
        model.sourceChanged()
        release.continuation.finish()
        await refresh.value
        XCTAssertFalse(model.presentationReady)
        XCTAssertTrue(model.conversationReading.rows(live: []).isEmpty)
        model.setActive(false)
    }

    func testChangingScopeWithdrawsAnInFlightJumpEvenIfItsReaderReturnsLate() async {
        let entered = expectation(description: "The user requested an older speaker page")
        let release = AsyncStream<Void>.makeStream()
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in .init(entries: [], nextCursor: nil) },
            loadScreens: { _ in .init(rows: [], hasMore: false) }, loadSpeakers: { _, cursor in
                if cursor == nil { return .init(items: [], nextCursor: "older", incomplete: false) }
                entered.fulfill()
                for await _ in release.stream { break }
                return .init(items: [], nextCursor: "stale", incomplete: false)
            })
        model.setActive(true)
        await model.refresh(now: day)
        let find = Task { await model.findEarlierSavedWords() }
        await fulfillment(of: [entered], timeout: 2)
        model.sourceChanged()
        release.continuation.finish()
        let result = await find.value
        XCTAssertNil(result)
        XCTAssertNil(model.speakerCursor)
        XCTAssertNil(model.transcriptFeed.latestSavedWords)
        XCTAssertFalse(model.isFindingEarlierSavedWords)
        model.setActive(false)
    }

    private func assertLoadedChecks(_ rows: [AudioTranscription], withWords: Int, checked: Int, withContext: Int,
                                    keptDraft: Int, awaitingContext: Int, file: StaticString = #filePath, line: UInt = #line) {
        let counts = TranscriptPreparation.loadedChecks(rows)
        XCTAssertEqual(counts.withWords, withWords, file: file, line: line)
        XCTAssertEqual(counts.checked, checked, file: file, line: line)
        XCTAssertEqual(counts.withContext, withContext, file: file, line: line)
        XCTAssertEqual(counts.keptDraft, keptDraft, file: file, line: line)
        XCTAssertEqual(counts.awaitingContext, awaitingContext, file: file, line: line)
    }

    private func row(_ id: Int64, text: String = "", status: String = "transcribed",
                     pass: Int = 1, source: AudioSource = .microphone, flags: String? = nil,
                     offset: TimeInterval = 0, audioPath: String? = nil, hasAudioPath: Bool = true,
                     batchAudioPath: String? = nil) -> AudioTranscription {
        let start = day.addingTimeInterval(offset + Double(id) * 10)
        let recordingPath = hasAudioPath ? (audioPath ?? "audio/authored-\(id).m4a") : nil
        return .init(id: id, sessionID: nil, text: text, startTime: start, endTime: start.addingTimeInterval(15),
            source: source, confidence: nil, createdAt: day, audioPath: recordingPath, batchAudioPath: batchAudioPath,
            transcriptStatus: status, qualityFlags: flags, transcriptionPass: pass)
    }
}
