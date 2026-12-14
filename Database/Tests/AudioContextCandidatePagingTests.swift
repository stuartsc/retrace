import Database
import Foundation
import Shared
import SQLCipher
import XCTest

final class AudioContextCandidatePagingTests: XCTestCase {
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var pointer: OpaquePointer!

    override func setUp() async throws {
        database = DatabaseManager(databasePath: "file:audio_candidate_\(UUID())?mode=memory&cache=shared")
        try await database.initialize()
        let connection = await database.getConnection()
        pointer = try XCTUnwrap(connection)
        queries = AudioTranscriptionQueries(db: pointer)
    }

    override func tearDown() async throws {
        try await database.close()
        queries = nil
        database = nil
        pointer = nil
    }

    func testPartialFinalPageRetainsMatchesAndFindsEarlierLongOverlapWithoutDrainingHistory() async throws {
        let start = Date(timeIntervalSince1970: 20_000)
        let end = start.addingTimeInterval(10)
        let longOverlap = try await insert("Long overlap", at: start.addingTimeInterval(-10_000), end: end)
        // These expired rows sit between the recent matches and the much earlier
        // overlap. Their exclusion must advance an explicit raw continuation.
        for index in 1...1_100 {
            let time = start.addingTimeInterval(-Double(index))
            _ = try await insert("Expired authored recording", at: time, end: time.addingTimeInterval(0.5))
        }
        var recent: [Int64] = []
        for _ in 0..<178 {
            recent.append(try await insert("Recent authored recording", at: start, end: end))
        }
        let first = try await queries.getContextPage(from: start, to: end, limit: 100)
        XCTAssertEqual(first.entries.count, 100)
        XCTAssertTrue(first.hasMoreMatches)
        XCTAssertFalse(first.scanIncomplete)
        XCTAssertEqual(first.scannedCandidates, 101)
        let second = try await queries.getContextPage(from: start, to: end, limit: 100,
            before: XCTUnwrap(first.nextCursor))
        XCTAssertEqual(second.entries.count, 78, "Keep useful matches instead of discarding a partial final page")
        XCTAssertTrue(second.scanIncomplete)
        XCTAssertFalse(second.hasMoreMatches, "Unchecked history does not prove another match")
        XCTAssertEqual(second.scannedCandidates, AudioTranscriptionQueries.contextCandidateLimit)
        let third = try await queries.getContextPage(from: start, to: end, limit: 100,
            before: XCTUnwrap(second.nextCursor))
        XCTAssertTrue(third.entries.isEmpty)
        XCTAssertTrue(third.scanIncomplete)
        XCTAssertNotEqual(third.nextCursor, second.nextCursor, "An empty accepted page still advances inspected history")
        let fourth = try await queries.getContextPage(from: start, to: end, limit: 100,
            before: XCTUnwrap(third.nextCursor))
        XCTAssertEqual(fourth.entries.map(\.id), [longOverlap])
        XCTAssertNil(fourth.nextCursor)
        XCTAssertFalse(fourth.scanIncomplete)
        let all = [first, second, third, fourth].flatMap { $0.entries.map(\.id) }
        XCTAssertEqual(all, Array(recent.reversed()) + [longOverlap])
        XCTAssertEqual(Set(all).count, all.count)
        XCTAssertTrue([first, second, third, fourth].allSatisfy { $0.scannedCandidates <= 512 })
    }

    func testSparsePhrasePagesPreserveSourceLatestPassAndCursorScope() async throws {
        let start = Date(timeIntervalSince1970: 30_000)
        let end = start.addingTimeInterval(2_000)
        _ = try await insert("purple banana stale", at: start, end: start.addingTimeInterval(3),
            source: .microphone, pass: 1, batch: "authored/refined.m4a")
        let wanted = try await insert("purple banana corrected", at: start, end: start.addingTimeInterval(3),
            source: .system, pass: 2, batch: "authored/refined.m4a")
        _ = try await insert("purple banana excluded source", at: start.addingTimeInterval(1),
            end: start.addingTimeInterval(3), source: .microphone)
        for index in 1...520 {
            let time = start.addingTimeInterval(Double(index + 10))
            _ = try await insert("Unrelated authored conversation", at: time, end: time.addingTimeInterval(1), source: .system)
        }
        let first = try await queries.getContextPage(from: start, to: end, source: .system, limit: 1, query: "purple banana")
        XCTAssertTrue(first.entries.isEmpty)
        XCTAssertTrue(first.scanIncomplete)
        XCTAssertEqual(first.scannedCandidates, 512)
        let cursor = try XCTUnwrap(first.nextCursor)
        let other = AudioTranscriptionQueries(db: pointer)
        let invalidOperations: [() async throws -> AudioContextPage] = [
            { try await self.queries.getContextPage(from: start, to: end, source: .microphone, before: cursor, query: "purple banana") },
            { try await self.queries.getContextPage(from: start, to: end.addingTimeInterval(1), source: .system, before: cursor, query: "purple banana") },
            { try await self.queries.getContextPage(from: start, to: end, source: .system, before: cursor, query: "purple") },
            { try await other.getContextPage(from: start, to: end, source: .system, before: cursor, query: "purple banana") }
        ]
        for operation in invalidOperations {
            do { _ = try await operation(); XCTFail("A partial continuation cannot change reader or scope") }
            catch AudioContextReadError.invalidContinuation { }
        }
        let second = try await queries.getContextPage(from: start, to: end, source: .system,
            limit: 1, before: cursor, query: "purple banana")
        XCTAssertEqual(second.entries.map(\.id), [wanted])
        XCTAssertNil(second.nextCursor)
        XCTAssertFalse(second.scanIncomplete)
    }

    func testEqualStartRowsUseExistingIndexEndThenIDOrderWithoutSkippingMatchingSentinel() async throws {
        let start = Date(timeIntervalSince1970: 40_000)
        var expected: [(end: Int, id: Int64)] = []
        for duration in [1, 3, 2, 3, 1, 2, 3] {
            expected.append((duration, try await insert("Authored tie", at: start,
                end: start.addingTimeInterval(Double(duration)))))
        }
        expected.sort { $0.end == $1.end ? $0.id > $1.id : $0.end > $1.end }
        var cursor: AudioContextCursor?
        var received: [Int64] = []
        var requests = 0
        repeat {
            requests += 1
            let page = try await queries.getContextPage(from: start, to: start.addingTimeInterval(10),
                limit: 2, before: cursor)
            received += page.entries.map(\.id)
            XCTAssertFalse(page.scanIncomplete)
            XCTAssertLessThanOrEqual(page.scannedCandidates, 3)
            cursor = page.nextCursor
        } while cursor != nil && requests < 8
        XCTAssertEqual(received, expected.map { $0.id })
        XCTAssertNil(cursor)
    }

    func testSavedWordSeekKeepsLatestPassAndNeverReturnsPendingOrWordRows() async throws {
        let start = Date(timeIntervalSince1970: 50_000)
        let end = start.addingTimeInterval(10)
        _ = try await insert("Superseded text", at: start, end: end, batch: "audio/authored-current.m4a")
        let latest = try await insert("Current text", at: start, end: end, pass: 2, batch: "audio/authored-current.m4a")
        let draft = try await queries.insertTranscription(sessionID: nil, text: "Draft undergoing repair",
            startTime: start.addingTimeInterval(1), endTime: end, source: .microphone, confidence: nil, words: [],
            transcriptStatus: "needs_repair")
        XCTAssertEqual(sqlite3_exec(pointer, """
            INSERT INTO audio_captures(text,start_time,end_time,source,transcript_status)
              VALUES ('word fragment',50003000,50004000,'word','transcribed'),
                     ('',50005000,50006000,'microphone','pending')
            """, nil, nil, nil), SQLITE_OK)
        // Legacy per-word tokens and blank repair rows once used all 24 slots.
        XCTAssertEqual(sqlite3_exec(pointer, """
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<300)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcript_status)
                SELECT 'word fragment',50004000+i,50005000+i,'word','transcribed' FROM n
                UNION ALL SELECT '',50004000+i,50005000+i,'microphone','needs_repair' FROM n
            """, nil, nil, nil), SQLITE_OK)
        for i in 1...30 {
            _ = try await insert("Superseded", at: start.addingTimeInterval(Double(i) / 10),
                                 end: end, batch: "audio/authored-current.m4a")
        }
        let words = try await queries.getRecentSavedWordCandidates(from: start, to: end)
        XCTAssertEqual(words.map(\.id), [draft, latest])
    }

    func testConversationContinuationCrossesMoreThanTwentyFourThousandQuietRows() async throws {
        let start = Date(timeIntervalSince1970: 60_000)
        let wordsAt = start.addingTimeInterval(1)
        let older = try await insert("Older saved conversation", at: wordsAt, end: wordsAt.addingTimeInterval(1))
        let sameTime = try await insert("Later row at the same time", at: wordsAt, end: wordsAt.addingTimeInterval(1))
        let longer = try await insert("Longer row at the same time", at: wordsAt, end: wordsAt.addingTimeInterval(2))
        let end = start.addingTimeInterval(100)

        XCTAssertEqual(sqlite3_exec(pointer, """
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<25000)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcript_status)
            SELECT '',60010000+i,60010001+i,'microphone',
                   CASE WHEN i%2=0 THEN 'pending' ELSE 'probable_silence' END FROM n
            """, nil, nil, nil), SQLITE_OK)
        let first = try await insert("Newest saved conversation", at: start.addingTimeInterval(70), end: end)
        let head = try await queries.getContextPage(from: start, to: end, limit: 1)
        let rawCursor = try XCTUnwrap(head.nextCursor)
        XCTAssertEqual(head.entries.map(\.id), [first])
        XCTAssertTrue(head.hasMoreMatches)

        let page = try await queries.getConversationContextPage(from: start, to: end, limit: 2, before: rawCursor)
        XCTAssertEqual(page.entries.map(\.id), [longer, sameTime])
        XCTAssertEqual(page.scannedCandidates, 25_003)
        XCTAssertTrue(page.hasMoreMatches)
        let wordCursor = try XCTUnwrap(page.nextCursor)

        let last = try await queries.getConversationContextPage(from: start, to: end, limit: 2, before: wordCursor)
        XCTAssertEqual(last.entries.map(\.id), [older])
        XCTAssertNil(last.nextCursor)
        XCTAssertFalse(last.scanIncomplete)

        let rawOlder = try await queries.getContextPage(from: start, to: end, limit: 1, before: rawCursor)
        XCTAssertEqual(rawOlder.entries.map(\.text), [""])
        do {
            _ = try await queries.getContextPage(from: start, to: end, before: wordCursor)
            XCTFail("The general pager cannot accept a cursor which skipped recording-only rows")
        } catch AudioContextReadError.invalidContinuation { }
    }

    func testConversationContinuationRespectsPrivacyLatestPassAndLegacyText() async throws {
        let start = Date(timeIntervalSince1970: 70_000)
        let end = start.addingTimeInterval(1_000)
        let at = start.addingTimeInterval(700)
        let outside = start.addingTimeInterval(150)
        let pending = try await queries.insertTranscription(sessionID: nil, text: "Words from a recorded window",
            startTime: outside, endTime: outside.addingTimeInterval(1), source: .microphone, confidence: nil, words: [],
            transcriptStatus: "pending", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
        let legacy = try await queries.insertTranscription(sessionID: nil, text: "Legacy speech with an unknown status",
            startTime: outside, endTime: outside.addingTimeInterval(1), source: .system, confidence: nil, words: [],
            transcriptStatus: "legacy_unknown")
        for token in ["[silence]", " [Hallucination] ", "[DECODE_ERROR]", "[blank_audio]", "[no audio]", "[_beg_]",
                      "[_TT_250]", "…", "\n\t"] {
            _ = try await insert(token, at: outside, end: outside.addingTimeInterval(10))
        }
        _ = try await insert("Old unstable text", at: outside, end: outside.addingTimeInterval(10), batch: "authored/updated.m4a")
        let latest = try await insert("Latest saved text", at: outside, end: outside.addingTimeInterval(10),
            pass: 2, batch: "authored/updated.m4a")
        _ = try await insert("Hidden recording", at: at, end: at.addingTimeInterval(10))
        _ = try await insert("Retained head", at: end.addingTimeInterval(-1), end: end)
        XCTAssertEqual(sqlite3_exec(pointer, """
            INSERT INTO audio_captures(text,start_time,end_time,source,transcript_status)
            VALUES ('legacy word token',70160000,70160010,'word','transcribed')
            """, nil, nil, nil), SQLITE_OK)

        let head = try await queries.getContextPage(from: start, to: end, limit: 1)
        let cursor = try XCTUnwrap(head.nextCursor)
        let id = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: id, clickedAt: end.addingTimeInterval(-10))
        let held = try await queries.getConversationContextPage(from: start, to: end, before: cursor)
        XCTAssertTrue(held.entries.isEmpty, "A newly provisioned hold must fence earlier pages before media inventory")
        _ = try await database.prepareAudioPrivacyMedia(id: id)
        let safe = try await queries.getConversationContextPage(from: start, to: end, before: cursor)
        XCTAssertEqual(safe.entries.map(\.id), [latest, legacy, pending])
        XCTAssertNil(safe.nextCursor)
    }

    func testConversationContinuationRejectsOtherReadScopes() async throws {
        let start = Date(timeIntervalSince1970: 80_000)
        let end = start.addingTimeInterval(10)
        for index in 1...3 {
            _ = try await insert("Saved conversation", at: start.addingTimeInterval(Double(index)), end: end)
        }
        let raw = try await queries.getContextPage(from: start, to: end, limit: 1)
        let filtered = try await queries.getContextPage(from: start, to: end, source: .microphone, limit: 1)
        let phrase = try await queries.getContextPage(from: start, to: end, limit: 1, query: "saved")
        let other = AudioTranscriptionQueries(db: pointer)
        let foreign = try await other.getContextPage(from: start, to: end, limit: 1)
        for page in [filtered, phrase, foreign] {
            do {
                _ = try await queries.getConversationContextPage(from: start, to: end, before: XCTUnwrap(page.nextCursor))
                XCTFail("A Live continuation must keep the original unfiltered reader scope")
            } catch AudioContextReadError.invalidContinuation { }
        }
        do {
            _ = try await queries.getConversationContextPage(from: start, to: end.addingTimeInterval(1), before: XCTUnwrap(raw.nextCursor))
            XCTFail("A Live continuation cannot change the original date interval")
        } catch AudioContextReadError.invalidContinuation { }
    }

    private func insert(_ text: String, at start: Date, end: Date,
                        source: AudioSource = .microphone, pass: Int = 1, batch: String? = nil) async throws -> Int64 {
        try await queries.insertTranscription(sessionID: nil, text: text, startTime: start, endTime: end,
            source: source, confidence: nil, words: [], transcriptionPass: pass, batchAudioPath: batch)
    }
}
