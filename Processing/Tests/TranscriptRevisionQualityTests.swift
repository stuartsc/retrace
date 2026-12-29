import XCTest
import Shared
@testable import Processing

final class TranscriptRevisionProtectionTests: XCTestCase {
    func testInteriorWordsNeedPriorExcerptProofAndPreciseOrderedTimingsAcrossTheWholeFile() {
        let saved = "the folder with the review team"
        let whole = "please share \(saved) during lunch."
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            func accepts(_ text: String, duration: Double? = 4, coverage: TranscriptionWordTimingCoverage = .complete,
                         weakIndex: Int? = nil, repeatTime: Bool = false) -> Bool {
                let words = text.split(separator: " ").enumerated().map { index, word in
                    let start = repeatTime ? 0 : Double(index) * 0.18
                    return TranscriptionWord(word: String(word), start: start, end: start + 0.16,
                                             confidence: index == weakIndex ? 0.63 : 0.96)
                }
                let result = DetailedTranscriptionResult(text: text, words: words, wordTimingCoverage: coverage)
                return TranscriptRevisionQuality.evaluateRecording(stage: stage, saved: saved, candidate: text,
                    result: result, candidateIsClean: true, verifiedExcerptDuration: duration).accept
            }
            XCTAssertTrue(accepts(whole))
            // A suffix goes through the ordinary short-prefix rule, and a
            // one-word addition through the generic correction rule. Neither
            // may silently upgrade an incomplete excerpt with dubious timing.
            for proposed in [saved, "\(saved) please", "\(saved) over lunch"] {
                XCTAssertTrue(accepts(proposed))
                XCTAssertFalse(accepts(proposed, coverage: .partial))
                XCTAssertFalse(accepts(proposed, repeatTime: true))
                XCTAssertFalse(accepts(proposed, duration: 0.2))
            }
            XCTAssertTrue(accepts("\(saved) please", duration: nil, coverage: .partial))
            XCTAssertFalse(accepts("\(saved) today"))
            XCTAssertFalse(accepts(whole, duration: nil))
            XCTAssertFalse(accepts(whole, duration: 1.20))
            XCTAssertFalse(accepts(whole, coverage: .partial))
            XCTAssertFalse(accepts(whole, weakIndex: 0))
            XCTAssertFalse(accepts(whole, weakIndex: 4))
            XCTAssertFalse(accepts(whole, repeatTime: true))
            XCTAssertFalse(accepts("please share the folder with the marketing team during lunch"))
            XCTAssertFalse(accepts("please share \(saved) including \(saved)"))
            XCTAssertFalse(accepts("do not share \(saved) during lunch"))
            XCTAssertFalse(accepts("please share \(saved) at 9:00"))
            XCTAssertFalse(accepts("please share \(saved) with Elizabeth"))
        }
    }

    func testLaterPassesKeepNegationAndQuantifierScopeDespiteHighConfidence() {
        assertKept(
            "We didnʼt receive the signed copy during the review",
            "We did receive the signed copy during the review"
        )
        assertKept(
            "The receiving team should inspect half the shipment today",
            "The receiving team should inspect all the shipment today"
        )
        assertKept(
            "The receiving team should check each item before shipping",
            "The receiving team should check any item before shipping"
        )
        assertKept(
            "You can bring the monitor or printer to the desk",
            "You can bring the monitor and printer to the desk"
        )
    }

    func testNumericNotationCannotChangeTogetherWithAnOtherwiseSupportedCorrection() {
        assertKept(
            "The recorded balance was −20 and the folder included a receipt",
            "The recorded balance was 20 and the envelope included a receipt"
        )
        assertKept(
            "The recorded balance was .5 and the folder included a receipt",
            "The recorded balance was 5 and the envelope included a receipt"
        )
        assertKept(
            "The recorded values were 12–14 and the folder included a receipt",
            "The recorded values were 12 14 and the envelope included a receipt"
        )
        assertAccepted(
            "The recorded balance was −20 and the folder included a receipt",
            "The recorded balance was −20 and the envelope included a receipt"
        )
    }

    func testAcronymSpellingCannotChangeTogetherWithAnOtherwiseSupportedCorrection() {
        assertKept(
            "Please remind US staff the folder contains the final form",
            "Please remind us staff the envelope contains the final form"
        )
        assertAccepted(
            "Please remind US staff the folder contains the final form",
            "Please remind US staff the envelope contains the final form"
        )
    }

    func testAWordOfALongRepeatedPhraseCannotBeReplaced() {
        let phrase = "please keep this section in the draft until we get the final receipt"
        assertKept(
            "I said \(phrase) \(phrase) so the reader can review it",
            "I said please keep this session in the draft until we get the final receipt \(phrase) so the reader can review it"
        )
        assertAccepted(
            "I said \(phrase) \(phrase) so the reader can review it",
            "I said \(phrase) \(phrase) so the editor can review it"
        )
    }

    func testASecondPassCannotHideDroppedWordsWithAdditionalText() {
        assertKept(
            "Please keep the cleared labels on the cartons in the warehouse",
            "Please keep the cartons in the warehouse beside the tables"
        )
    }

    func testSentenceInitialNameAfterExtendedGraphemesRetainsProtection() {
        assertKept(
            "We checked 🧑🏽‍💻 the cafe\u{301} queue. Rose filed the revised notes this morning.",
            "We checked 🧑🏽‍💻 the cafe\u{301} queue. Daisy filed the revised notes this morning."
        )
    }

    private func assertKept(_ saved: String, _ candidate: String, file: StaticString = #filePath, line: UInt = #line) {
        assertRevision(saved, candidate, accept: false, file: file, line: line)
    }

    private func assertAccepted(_ saved: String, _ candidate: String, file: StaticString = #filePath, line: UInt = #line) {
        assertRevision(saved, candidate, accept: true, file: file, line: line)
    }

    private func assertRevision(
        _ saved: String, _ candidate: String, accept: Bool, file: StaticString, line: UInt
    ) {
        let evidence: [(String, Double?)] = candidate.split(whereSeparator: \.isWhitespace).map { (String($0), 0.95) }
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            let decision = TranscriptRevisionQuality.evaluate(
                stage: stage, saved: saved, candidate: candidate, confidence: 0.95,
                candidateIsClean: true, wordEvidence: evidence
            )
            XCTAssertEqual(decision.accept, accept, decision.diagnostic, file: file, line: line)
        }
    }
}
