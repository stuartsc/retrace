import Shared
import XCTest
@testable import Processing

final class OlderCaptionReviewTests: XCTestCase {
    private let saved = "*door closes* Can you send the memo?"
    private let spoken = "Can you send the memo?"

    func testOlderCaptionEligibility() {
        for value in [
            saved,
            "(We should bring the papers in today)",
            "[applause] Please bring the revised papers. (keyboard typing)",
            "Can you [door closes] send the memo?"
        ] {
            XCTAssertTrue(AudioTranscriptQualityPolicy.canRecheckOlderCaption(value), value)
        }
    }

    func testNoSecondAttemptForSplitStockOrPathologicallyLongUtterances() {
        XCTAssertFalse(AudioTranscriptQualityPolicy.canRecheckOlderCaption("Please [door closes] subscribe to the newsletter."))
        let long = (1...500).map { "x\($0)" }.joined(separator: " ")
        XCTAssertFalse(AudioTranscriptQualityPolicy.canRecheckOlderCaption("[door closes] Please listen " + long))
    }

    func testACompleteReadingCanStartAtSampleZero() {
        XCTAssertTrue(accepts(spoken, reading: decision(spoken, words: words(spoken, firstStart: 0))))
    }

    func testIneligibleReadingsDoNotEnterCaptionReview() {
        for value in [
            "Can you send the memo?", "(door closes)", "(a firetruck in the distance)",
            "[door closes Can you send the memo?", "[[music]] Can you send the memo?",
            "[door closes] Can you send the memo? [sorry, I meant the draft]",
            "[inaudible] Can you send the memo?", "[silence] Can you send the memo?",
            "[door closes] <|endoftext|> Can you send the memo?",
            "[door closes] [_BEG_] Can you send the memo?",
            "[door closes] Can you send the **** memo?",
            "[door closes] Can you send the f**king memo?",
            "[door closes] Can you send the memo? ♪", "[door closes] \u{FFFD} Can you send the memo?",
            "[door closes] Please subscribe and ring the bell.",
            "[door closes] Send it! Send it. Send it! Send it, Send it.",
            "[door closes] Can you send the memo? Can you send the memo?",
            "[door closes] Memo memo memo.",
            "[door closes] *music* (keyboard typing)", "[door closes] Wind noise keyboard typing.",
            saved + String(repeating: " ", count: 2048)
        ] {
            XCTAssertFalse(AudioTranscriptQualityPolicy.canRecheckOlderCaption(value), value)
        }
    }

    func testSingleIndependentReadingPreservesEverySpokenWord() {
        XCTAssertTrue(accepts(spoken))
        XCTAssertTrue(OlderCaptionReview.accepts(
            saved: "(We should bring the papers in today)", candidate: "We should bring the papers in today.",
            decision: decision("We should bring the papers in today."), duration: 6
        ))
        XCTAssertTrue(OlderCaptionReview.accepts(
            saved: "You should [door closes] send Morgan 15 copies.",
            candidate: "You should send Morgan 15 copies.",
            decision: decision("You should send Morgan 15 copies."), duration: 6
        ))
    }

    func testRefusesChangesAndUncertainParentheticals() {
        for value in [
            "Can you send the memo.", "Can you send the memo? Please answer.", "Can you send the?",
            "Can you not send the memo?", "Can you send a memo?", "can you send the memo?",
            "Can you send the memo", "Can you send... the memo?", "Can you send the m***?"
        ] {
            XCTAssertFalse(accepts(value), value)
        }
        for value in [
            "You should send Morgan 50 copies.", "You should send Martin 15 copies.",
            "You should send morgan 15 copies.", "You should send Morgan fifteen copies."
        ] {
            XCTAssertFalse(OlderCaptionReview.accepts(
                saved: "You should [door closes] send Morgan 15 copies.", candidate: value,
                decision: decision(value), duration: 6
            ), value)
        }
        XCTAssertFalse(OlderCaptionReview.accepts(
            saved: "Can you send the memo? (Before Nora leaves.)", candidate: spoken,
            decision: decision(spoken), duration: 6
        ))
        XCTAssertFalse(OlderCaptionReview.accepts(
            saved: "(We should bring the papers in today)", candidate: "We should bring the papers in today?",
            decision: decision("We should bring the papers in today?"), duration: 6
        ))
    }

    func testRefusesWeakPartialOrUnregisteredModelEvidence() {
        let evidence = [
            decision("Can you send a memo?"),
            decision(spoken, architecture: .small), decision(spoken, architecture: nil),
            decision(spoken, language: "ja"), decision(spoken, status: .needsReview),
            decision(spoken, flags: ["incomplete_text"]), decision(spoken, variant: .normalized),
            decision(spoken, hint: .english), decision(spoken, attempts: 2),
            decision(spoken, coverage: .partial), decision(spoken, duration: 6.5),
            decision(spoken, words: words(spoken, confidence: 0.89)),
            decision(spoken, words: words(spoken, confidence: nil)),
            decision(spoken, words: words("Can you send the")),
            decision(spoken, words: words("Can you send a memo?")),
            decision(spoken, words: words(spoken, firstStart: 5.1)),
            decision(spoken, words: words(spoken, firstStart: .nan)),
            decision(spoken, words: words(spoken, spacing: 0.10))
        ]
        for (index, reading) in evidence.enumerated() {
            XCTAssertFalse(accepts(spoken, reading: reading), "evidence case \(index)")
        }
    }

    private func accepts(_ candidate: String, reading: AudioTranscriptionDecision? = nil) -> Bool {
        OlderCaptionReview.accepts(saved: saved, candidate: candidate, decision: reading ?? decision(candidate), duration: 6)
    }

    private func words(_ text: String, confidence: Double? = 0.97, firstStart: Double = 0.1,
                       spacing: Double = 0.25) -> [TranscriptionWord] {
        text.split(separator: " ").enumerated().map { index, field in
            let start = firstStart + Double(index) * spacing
            return TranscriptionWord(word: String(field), start: start, end: start + 0.15, confidence: confidence)
        }
    }

    private func decision(_ text: String, words wordEvidence: [TranscriptionWord]? = nil,
                          architecture: WhisperModelArchitecture? = .largeV3Turbo,
                          language: String = "en", status: AudioTranscriptStatus = .transcribed,
                          flags: [String] = [], variant: AudioEnhancementVariant = .raw,
                          hint: AudioTranscriptionLanguageHint = .auto, attempts: Int = 1,
                          coverage: TranscriptionWordTimingCoverage = .complete,
                          duration: Double = 6) -> AudioTranscriptionDecision {
        .init(transcription: .init(text: text, words: wordEvidence ?? words(text), language: language,
                                  duration: duration, wordTimingCoverage: coverage, whisperArchitecture: architecture),
              status: status, audioVariant: variant, languageHint: hint, qualityFlags: flags, attempts: attempts)
    }
}
