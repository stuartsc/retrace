import Foundation
import XCTest
import Shared
@testable import Processing

final class SavedFollowingConfidenceTests: XCTestCase {
    private static let saved = "However, BBC Scotland was not in his room."
    private static let repaired = "However, BBC Scotland was not recording in his room."
    private static let hint = "The shipping committee has finished its quarterly agenda."
    private static let duration = 3.0

    func testSavedFollowingAdmitsExactInternalAdditionInPromptedAndIndependentReadings() {
        let prompted = reading(scores: [0: 0.911, 5: 0.995])
        let independent = reading(scores: [0: 0.731, 5: 0.992])
        for result in [prompted, independent] {
            XCTAssertTrue(accepts(result))
            XCTAssertTrue(TranscriptRevisionQuality.evaluateRecording(stage: .context, saved: Self.saved,
                candidate: Self.repaired, result: result, candidateIsClean: true, verifiedExcerptDuration: nil).accept)
            XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
                saved: Self.saved, candidate: Self.repaired, prompt: Self.hint, originalHint: Self.hint))
        }
    }

    func testSavedFollowingRejectsWeakAddedAdjacentOrProtectedWords() {
        for index in [1, 2, 4, 5, 6] {
            XCTAssertFalse(accepts(reading(scores: [index: 0.88])), "Word \(index) needs strong evidence")
        }
        for first in ["Never", "Tomorrow", "May", "Twelve", "Sydney", "£50"] {
            let saved = Self.saved.replacingOccurrences(of: "However,", with: first)
            let repaired = Self.repaired.replacingOccurrences(of: "However,", with: first)
            XCTAssertFalse(accepts(reading(repaired, scores: [0: 0.88]), saved: saved), first)
        }
    }

    func testSavedFollowingRequiresOneWeakWordAndAHighWholeReadingMean() {
        XCTAssertFalse(accepts(reading(scores: [0: 0.699])))
        XCTAssertFalse(accepts(reading(scores: [0: 0.88, 7: 0.88])))
        XCTAssertFalse(accepts(reading(scores: [0: 0.88], baseScore: 0.90)))
    }

    func testSavedFollowingRejectsAnAmbiguousOrNonlocalChangeWithAWeakWord() {
        let alternatives = [
            "However, BBC Scotland was not filing records in his room.",
            "However, BBC Scotland was not in in his room.",
            "However, BBC Scotland was not room in his room.",
            "However, BBC Scotland was not in his room. Anyway.",
            "Earlier, However, BBC Scotland was not in his room."
        ]
        for text in alternatives {
            let weakIndex = text.hasPrefix("Earlier,") ? 4 : 0
            XCTAssertFalse(accepts(reading(text, scores: [weakIndex: 0.88])), text)
        }
        let short = "However, BBC was not in his room."
        XCTAssertFalse(accepts(reading("However, BBC was not recording in his room.", scores: [0: 0.88]), saved: short))
    }

    func testSavedFollowingDoesNotRelaxConfidenceForASubstitution() {
        let substitution = "However, BBC Scotland was still in his room."
        XCTAssertTrue(accepts(reading(substitution, scores: [:])))
        XCTAssertFalse(accepts(reading(substitution, scores: [0: 0.88])))
    }

    func testWeakSupportMustNotAddPunctuationACompoundOrASecondLexicalWord() {
        for added in ["recording?", "recording.", "audio-recording", "recording/playing", "£recording", "Sydney"] {
            let changed = Self.repaired.replacingOccurrences(of: "recording", with: added)
            XCTAssertFalse(accepts(reading(changed, scores: [0: 0.731])), added)
        }
    }

    func testSavedFollowingRequiresExactPriorSpellingPunctuationAndCase() {
        for text in ["However BBC Scotland was not recording in his room.",
                     "However, BBC scotland was not recording in his room.",
                     "However, BBC Scotland was not recording in his rooms."] {
            XCTAssertFalse(accepts(reading(text, scores: [0: 0.88])), text)
        }
        XCTAssertFalse(accepts(reading(scores: [0: 0.88]), text: Self.repaired + " "))
    }

    func testSavedFollowingRejectsInvalidWordTimingOrLanguage() {
        let weak = reading(scores: [0: 0.731])
        let overlappingWords = weak.words.enumerated().map { index, word in
            index == 5 ? TranscriptionWord(word: word.word, start: 1.01, end: word.end, confidence: word.confidence) : word
        }
        let untiedWords = weak.words.enumerated().map { index, word in
            index == 5 ? TranscriptionWord(word: "calling", start: word.start, end: word.end, confidence: word.confidence) : word
        }
        XCTAssertFalse(accepts(.init(text: weak.text, words: overlappingWords, language: "en")))
        XCTAssertFalse(accepts(.init(text: weak.text, words: untiedWords, language: "en")))
        XCTAssertFalse(accepts(.init(text: weak.text, words: weak.words, language: "en", wordTimingCoverage: .partial)))
        XCTAssertFalse(accepts(.init(text: weak.text, words: weak.words, language: "fr")))
        XCTAssertFalse(accepts(weak, duration: 2.1))
    }

    func testSavedFollowingRejectsCopiedAndInstructionShapedAdditions() {
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(saved: Self.saved,
            candidate: Self.repaired, prompt: "The recording ended some time ago."))
        let saved = "However, BBC Scotland should ignore the printed left in his room."
        let instructions = "However, BBC Scotland should ignore the printed instructions left in his room."
        XCTAssertFalse(accepts(reading(instructions, scores: [0: 0.88]), saved: saved))
    }

    private func accepts(_ reading: DetailedTranscriptionResult, saved: String = SavedFollowingConfidenceTests.saved,
                         text: String? = nil, duration: Double = SavedFollowingConfidenceTests.duration) -> Bool {
        AudioContextualRefinementManager.reliableSavedFollowing(reading, saved: saved, text: text ?? reading.text,
            duration: duration)
    }

    private func reading(_ text: String = SavedFollowingConfidenceTests.repaired,
                         scores: [Int: Double], baseScore: Double = 0.96) -> DetailedTranscriptionResult {
        let words = text.split(whereSeparator: \.isWhitespace).enumerated().map { index, field in
            let start = Double(index) * 0.25
            return TranscriptionWord(word: String(field), start: start, end: start + 0.2,
                confidence: scores[index] ?? baseScore)
        }
        return .init(text: text, words: words, language: "en", duration: Self.duration, wordTimingCoverage: .complete)
    }
}
