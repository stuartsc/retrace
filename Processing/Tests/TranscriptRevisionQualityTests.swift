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
            // A complete reading normally capitalises its opening word.
            XCTAssertTrue(accepts("Please share \(saved) during lunch."))
            XCTAssertTrue(accepts("The team shared \(saved) during lunch."))
            XCTAssertTrue(accepts("review the notes then share \(saved) at lunch."))
            XCTAssertFalse(accepts("review the notes then share \(saved) at lunch.", weakIndex: 6))
            XCTAssertFalse(accepts("review the notes then share \(saved) at lunch.", coverage: .partial))
            XCTAssertFalse(accepts("The meeting was about \(saved) and \(saved)."))
            XCTAssertFalse(accepts("the manager did not share \(saved) at lunch."))
            XCTAssertFalse(accepts("Please share \(saved) during lunch.", weakIndex: 0))
            XCTAssertFalse(accepts("Please share \(saved) during lunch.", coverage: .partial))
            XCTAssertFalse(accepts("Please never share \(saved) during lunch."))
            XCTAssertFalse(accepts("Please tell Elizabeth about \(saved) during lunch."))
            XCTAssertFalse(accepts("The Smith firm shared \(saved) during lunch."))
            XCTAssertFalse(accepts("Please share \(saved) including \(saved)."))
            XCTAssertFalse(accepts("An extra copy of \(saved) at 4:00."))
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

    func testHighSentenceMeanCannotRescueReplacementOfAShortWord() {
        assertRevision(
            "The courier carried the folders in the office",
            "The courier carried the folders into the office",
            accept: false, changedWord: ("into", 0.817), confidence: 0.93
        )
    }

    func testReplacementWithAShortWordAlsoRequiresHigherConfidence() {
        assertRevision(
            "The samples shipped from the field laboratory yesterday",
            "The samples shipped for the field laboratory yesterday",
            accept: false, changedWord: ("for", 0.849), confidence: 0.93
        )
    }

    func testShortWordReplacementAcceptsThresholdWithLowerSentenceMean() {
        assertRevision(
            "The courier carried the folders in the office",
            "The courier carried the folders into the office",
            accept: true, changedWord: ("into", 0.85), confidence: 0.84
        )
        assertRevision(
            "We need the paper cups in a clean towel",
            "We need the paper cups and a clean towel",
            accept: true, changedWord: ("and", 0.872), confidence: 0.97
        )
        assertRevision(
            "We need the paper cups in a clean towel",
            "We need the paper cups and a clean towel",
            accept: false, changedWord: ("and", 0.97), confidence: 0.79
        )
    }

    func testLongWordReplacementKeepsUsualWordConfidenceFloor() {
        assertRevision(
            "The unexpected delays usually happen during the inspection",
            "The unexpected delays usually happened during the inspection",
            accept: true, changedWord: ("happened", 0.843), confidence: 0.84
        )
    }

    func testShortWordInsertionKeepsUsualWordConfidenceFloor() {
        assertRevision(
            "The technician checked the pressure the valve",
            "The technician checked the pressure at the valve",
            accept: true, changedWord: ("at", 0.843), confidence: 0.84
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
        _ saved: String, _ candidate: String, accept: Bool,
        changedWord: (text: String, score: Double)? = nil, confidence: Double = 0.95,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let words = candidate.split(whereSeparator: \.isWhitespace).map(String.init)
        var unchangedScore = confidence
        if let changedWord {
            XCTAssertEqual(words.filter { $0 == changedWord.text }.count, 1, file: file, line: line)
            unchangedScore = (confidence * Double(words.count) - changedWord.score) / Double(words.count - 1)
        }
        let evidence: [(String, Double?)] = words.map { word in
            if let changedWord, word == changedWord.text { return (word, changedWord.score) }
            return (word, unchangedScore)
        }
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            let decision = TranscriptRevisionQuality.evaluate(
                stage: stage, saved: saved, candidate: candidate, confidence: confidence,
                candidateIsClean: true, wordEvidence: evidence
            )
            XCTAssertEqual(decision.accept, accept, decision.diagnostic, file: file, line: line)
        }
    }
}
