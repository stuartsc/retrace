import Foundation
import SQLCipher
import XCTest
@testable import Database
@testable import Retrace

struct RecordedConversationWitness: Sendable {
    let stage: Int
    let words: String

    fileprivate init(stage: Int, words: String) {
        self.stage = stage
        self.words = words
    }
}

@MainActor
enum RecordedConversationProjection {
    enum IntegrityError: Error, Equatable {
        case truncated, differentWording(stage: Int)
    }

    static func words(_ rows: [AudioTranscription], within interval: DateInterval) throws -> String {
        // Each replay has ordinary saved microphone sentences from one recording,
        // with no live previews, speaker turns or cross-recording overlaps.
        let projection = LiveTranscriptProjection.make(recordings: rows, speakers: [], interval: interval)
        guard !projection.truncated else { throw IntegrityError.truncated }
        let feed = LiveTranscriptFeed(items: projection.items)
        // Live lists newest first. Score the same passages in spoken order.
        return ConversationReading(feed: feed).rows(live: []).reversed().map(\.text).joined(separator: " ")
    }

    static func verify(_ rows: [AudioTranscription], within interval: DateInterval,
                       stage: Int) throws -> RecordedConversationWitness {
        // Keep the raw SQLite wording that the replay also uses for the next prompt.
        let scoreInput = RecordedPassRun.scoringWords(rows)
        let displayed = try words(rows, within: interval)
        guard displayed.utf8.elementsEqual(scoreInput.utf8) else {
            throw IntegrityError.differentWording(stage: stage)
        }
        return .init(stage: stage, words: scoreInput)
    }
}

@MainActor
final class RecordedConversationProjectionTests: XCTestCase {
    private let interval = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 15)

    func testCueAndUncertainLanguageCannotBeScoredAsDisplayedSpeech() async throws {
        let page = try await savedRows([
            ("[Music]", "transcribed", 1, 1),
            ("Uncertain language guesses.", "language_uncertain", 3, 1),
        ])
        XCTAssertEqual(Set(page.map(\.transcriptStatus)), ["transcribed", "language_uncertain"])
        XCTAssertEqual(try RecordedConversationProjection.words(page, within: interval), "")
        for row in page {
            XCTAssertThrowsError(try RecordedConversationProjection.verify([row], within: interval, stage: 1)) {
                XCTAssertEqual($0 as? RecordedConversationProjection.IntegrityError, .differentWording(stage: 1))
            }
        }
    }

    func testSpeechWithACueAndOrdinarySentencesKeepTheirWordingAndOrder() async throws {
        let page = try await savedRows([
            ("The final sentence.", "transcribed", 7, 1),
            ("The first sentence.", "transcribed", 1, 1),
            ("She said [Music] stood out.", "transcribed", 4, 1),
        ])
        XCTAssertEqual(try RecordedConversationProjection.words(page, within: interval),
                       "The first sentence. She said [Music] stood out. The final sentence.")
        _ = try RecordedConversationProjection.verify(page, within: interval, stage: 1)
    }

    func testEqualStartTimesUseEndTimeThenRowIDForScoring() async throws {
        let page = try await savedRows([
            ("Ends later.", "transcribed", 1, 2),
            ("First short sentence.", "transcribed", 1, 1),
            ("Second short sentence.", "transcribed", 1, 1),
        ])
        let witness = try RecordedConversationProjection.verify(page, within: interval, stage: 1)
        XCTAssertEqual(witness.words, "First short sentence. Second short sentence. Ends later.")
    }

    private func savedRows(_ fixture: [(text: String, status: String, offset: TimeInterval, duration: TimeInterval)]) async throws -> [AudioTranscription] {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(":memory:", &connection,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        defer {
            if let connection { XCTAssertEqual(sqlite3_close_v2(connection), SQLITE_OK) }
        }
        XCTAssertEqual(result, SQLITE_OK)
        let db = try XCTUnwrap(connection)
        try await MigrationRunner(db: db).runMigrations()
        let queries = AudioTranscriptionQueries(db: db)
        let path = "audio/batch_1800000000000_microphone_fixture.m4a"
        for row in fixture {
            let start = interval.start.addingTimeInterval(row.offset)
            _ = try await queries.insertTranscription(sessionID: nil, text: row.text, startTime: start,
                endTime: start.addingTimeInterval(row.duration), source: .microphone, confidence: nil, words: [],
                audioPath: path, batchAudioPath: path, transcriptStatus: row.status)
        }
        let page = try await queries.getContextPage(from: interval.start, to: interval.end)
        XCTAssertNil(page.nextCursor)
        XCTAssertFalse(page.scanIncomplete)
        XCTAssertEqual(page.entries.count, fixture.count)
        return page.entries
    }
}
