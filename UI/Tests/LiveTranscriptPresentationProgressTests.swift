import Database
import Foundation
import Shared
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

    private func row(_ id: Int64, text: String = "", status: String = "transcribed",
                     pass: Int = 1, source: AudioSource = .microphone, flags: String? = nil,
                     offset: TimeInterval = 0) -> AudioTranscription {
        let start = day.addingTimeInterval(offset + Double(id) * 10)
        return .init(id: id, sessionID: nil, text: text, startTime: start, endTime: start.addingTimeInterval(15),
            source: source, confidence: nil, createdAt: day, audioPath: "audio/authored-\(id).m4a",
            transcriptStatus: status, qualityFlags: flags, transcriptionPass: pass)
    }
}
