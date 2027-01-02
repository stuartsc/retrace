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

    func testSavedFollowingCanConfirmAnInsertionWhenDifferentUnchangedWordsAreWeak() {
        let prompted = reading(scores: [0: 0.54, 7: 0.83], baseScore: 0.99)
        let independent = reading(scores: [8: 0.42], baseScore: 0.99, timingOffset: 0.02)
        XCTAssertFalse(accepts(prompted))
        XCTAssertFalse(accepts(independent))
        XCTAssertTrue(confirms(prompted, independent))
    }

    func testSavedFollowingCanCheckBothObservedInteriorOmissionPatterns() {
        let cases: [(saved: String, repaired: String, scores: [Int: Double])] = [
            ("We were very with our results, which were excellent.",
             "We were very happy with our results, which were excellent.",
             [0: 0.882, 1: 0.942, 2: 0.980, 3: 0.997, 4: 0.988, 5: 0.925, 6: 0.986, 7: 0.396, 8: 0.985, 9: 0.986]),
            ("History may itself with Billy Elliot.", "History may repeat itself with Billy Elliot.",
             [0: 0.819, 1: 0.953, 2: 0.994, 3: 0.994, 4: 0.957, 5: 0.929, 6: 0.823])
        ]
        for item in cases {
            let prompted = reading(item.repaired, scores: item.scores)
            let independent = reading(item.repaired, scores: [:], timingOffset: 0.02)
            XCTAssertFalse(accepts(prompted, saved: item.saved))
            XCTAssertTrue(confirms(prompted, independent, saved: item.saved), item.repaired)
            XCTAssertFalse(confirms(prompted, prompted, saved: item.saved), item.repaired)
        }
    }

    func testOnlyUntimedLiveTextCanKeepOneUncertainButAlignedOpeningWord() throws {
        let saved = "We were very with our results, which were excellent."
        let words = "We were very happy with our results, which were excellent."
        let prompted = reading(words.replacingOccurrences(of: "results,", with: "results"),
            scores: [0: 0.882, 1: 0.942, 2: 0.980, 3: 0.997, 4: 0.988, 5: 0.925,
                     6: 0.986, 7: 0.396, 8: 0.985, 9: 0.986])
        let scores = [0: 0.758, 1: 0.943, 2: 0.986, 3: 0.998, 4: 0.992,
                      5: 0.931, 6: 0.992, 7: 0.926, 8: 0.988, 9: 0.991]
        let plain = reading(words, scores: scores)
        let start = try XCTUnwrap(prepared(prompted, saved: saved))
        let end = try XCTUnwrap(prepared(plain, saved: saved))
        XCTAssertEqual(start.transcription.text, words)
        XCTAssertEqual(end.transcription.text, words)
        XCTAssertFalse(start.support.admitsIndependent(end.support, wordingMatches: false, untimedLiveDraft: true))
        XCTAssertFalse(start.support.admitsIndependent(end.support, wordingMatches: true))
        XCTAssertTrue(start.support.admitsIndependent(end.support, wordingMatches: true, untimedLiveDraft: true))
        XCTAssertTrue(end.support.admitsIndependent(start.support, wordingMatches: true, untimedLiveDraft: true))
        // Replaying the same weak fields is not mutual support.
        XCTAssertFalse(start.support.admitsIndependent(start.support, wordingMatches: true, untimedLiveDraft: true))

        for (index, score) in [(0, 0.69), (2, 0.94), (3, 0.94), (4, 0.94), (7, 0.89)] {
            var changed = scores
            changed[index] = score
            let second = try XCTUnwrap(prepared(reading(words, scores: changed), saved: saved))
            XCTAssertFalse(start.support.admitsIndependent(second.support, wordingMatches: true, untimedLiveDraft: true))
        }

        // An identical spelling displaced in time is not the same word.
        for index in [0, 2, 3, 4] {
            var displaced = plain.words
            let w = displaced[index]
            displaced[index] = .init(word: w.word, start: w.start + 0.08, end: w.end,
                                     confidence: w.confidence)
            let shifted = DetailedTranscriptionResult(text: words, words: displaced, language: "en")
            let second = try XCTUnwrap(prepared(shifted, saved: saved))
            XCTAssertFalse(start.support.admitsIndependent(second.support, wordingMatches: true, untimedLiveDraft: true))
        }
    }

    func testUntimedDraftCanKeepExactGrammarAwayFromTheCorroboratedWord() throws {
        let saved = "They were quite with our samples, which included invoices."
        let heard = "They were quite careful with our samples, which included invoices."
        let first = reading(heard, scores: [0: 0.88, 1: 0.84, 5: 0.88], baseScore: 0.99)
        let second = reading(heard, scores: [0: 0.77, 1: 0.85, 5: 0.88, 7: 0.87],
                             baseScore: 0.99, timingOffset: 0.02)
        let a = try XCTUnwrap(prepared(first, saved: saved))
        let b = try XCTUnwrap(prepared(second, saved: saved))
        XCTAssertTrue(a.support.admitsIndependent(b.support, wordingMatches: true, untimedLiveDraft: true))
        XCTAssertTrue(b.support.admitsIndependent(a.support, wordingMatches: true, untimedLiveDraft: true))
        XCTAssertFalse(a.support.admitsIndependent(b.support, wordingMatches: true))
        XCTAssertFalse(a.support.admitsIndependent(b.support, wordingMatches: false, untimedLiveDraft: true))

        for i in 0...5 {
            var moved = second.words
            let prior = moved[i]
            moved[i] = .init(word: prior.word, start: prior.start + 0.06,
                             end: prior.end, confidence: prior.confidence)
            let result = DetailedTranscriptionResult(text: heard, words: moved, language: "en")
            let shifted = try XCTUnwrap(prepared(result, saved: saved))
            XCTAssertFalse(a.support.admitsIndependent(shifted.support, wordingMatches: true,
                                                      untimedLiveDraft: true), "shifted field \(i)")
        }
        for index in [1, 5] {
            let low = reading(heard, scores: [0: 0.77, index: 0.79], baseScore: 0.99)
            let weak = try XCTUnwrap(prepared(low, saved: saved))
            XCTAssertFalse(a.support.admitsIndependent(weak.support, wordingMatches: true, untimedLiveDraft: true))
        }
    }

    func testWeakAgreementCannotChangeFormattingOrExcuseANameOrCriticalWord() throws {
        let original = "They were quite with our samples, which included invoices."
        let proposal = "They were quite careful with our samples, which included invoices."
        for change in ["Iris", "isn’t", "never", "twelve", "detailed", "may", "OUR"] {
            let saved = original.replacingOccurrences(of: "our", with: change)
            let proposed = proposal.replacingOccurrences(of: "our", with: change)
            let support = prepared(reading(proposed, scores: [0: 0.88, 5: 0.87], baseScore: 0.99),
                                   saved: saved)?.support
            if let support {
                XCTAssertFalse(support.admitsIndependent(support, wordingMatches: true, untimedLiveDraft: true), change)
            }
        }
        for saved in [original.replacingOccurrences(of: "quite ", with: "quite  "),
                      original.replacingOccurrences(of: "our ", with: "our\n"), " " + original, original + " "] {
            if let a = prepared(reading(proposal, scores: [0: 0.80, 5: 0.85], baseScore: 0.99), saved: saved) {
                XCTAssertFalse(a.support.admitsIndependent(a.support, wordingMatches: true, untimedLiveDraft: true))
            }
        }
    }

    func testAWeakTimeUnitCannotMasqueradeAsAnAuxiliaryVerb() throws {
        let saved = "They were quite with our 9 am pickup."
        let heard = "They were quite careful with our 9 am pickup."
        let a = try XCTUnwrap(prepared(reading(heard, scores: [7: 0.85], baseScore: 0.99), saved: saved))
        let b = try XCTUnwrap(prepared(reading(heard, scores: [7: 0.86], baseScore: 0.99), saved: saved))
        XCTAssertFalse(a.support.admitsIndependent(b.support, wordingMatches: true, untimedLiveDraft: true))
    }

    func testAllHighConfidenceInteriorAdditionsAlsoRequireLocalTimingAgreement() {
        for (saved, heard) in [
            ("We checked the sealed container.", "We carefully checked the sealed container."),
            ("The operator can hear the heater running.", "The operator can still hear the heater running."),
            ("They were quite  with our samples which included invoices.",
             "They were quite  careful with our samples which included invoices.")
        ] {
            let a = reading(heard, scores: [:], baseScore: 0.99)
            let b = reading(heard, scores: [:], baseScore: 0.99, timingOffset: 0.02)
            let later = reading(heard, scores: [:], baseScore: 0.99, timingOffset: 0.2)
            XCTAssertTrue(confirms(a, b, saved: saved), saved)
            XCTAssertFalse(confirms(a, later, saved: saved), saved)
        }
    }

    func testDoNotBridgeAPauseEvenBeforeTheMinimumSentenceLength() {
        let saved = "After a while we found our answer near the fountain."
        let heard = "After a short while we found our answer near the fountain."
        for pause in [2, 3] {
            let candidate = reading(heard, scores: [6: 0.85], baseScore: 0.99, pauseBefore: pause)
            XCTAssertNil(support(candidate, saved: saved, duration: 6))
        }
    }

    func testStrongFollowingInsertionStillHasToAgreeOnTheLocalTime() throws {
        let a = reading(scores: [:], baseScore: 0.99)
        let b = reading(scores: [:], baseScore: 0.99, timingOffset: 0.20)
        XCTAssertTrue(confirms(a, a))
        XCTAssertFalse(confirms(a, b))
        let displaced = try XCTUnwrap(support(b))
        XCTAssertFalse(displaced.admitsIndependent(try XCTUnwrap(support(a)), wordingMatches: true,
                                                  untimedLiveDraft: true))
    }

    func testSharedWeakOpeningEvidenceCannotExcuseAnUncertainNameNumberOrNegation() throws {
        for word in ["Iris", "Never", "Twelve", "Someone", "WE", "IT", "iT", "i", "They"] {
            let saved = word + " were quite with the samples, which included invoices."
            let proposed = word + " were quite careful with the samples, which included invoices."
            let first = try XCTUnwrap(prepared(reading(proposed, scores: [0: 0.81, 7: 0.84]), saved: saved))
            let next = try XCTUnwrap(prepared(reading(proposed, scores: [0: 0.78]), saved: saved))
            XCTAssertEqual(first.support.admitsIndependent(next.support, wordingMatches: true, untimedLiveDraft: true),
                           word == "They", word)
        }
    }

    func testSavedFollowingJointEvidenceRequiresTheSameWordingAndStrongSupportForEveryField() {
        let prompted = reading(scores: [0: 0.54, 7: 0.83], baseScore: 0.99)
        let otherWording = Self.repaired.replacingOccurrences(of: "recording", with: "working")
        XCTAssertFalse(confirms(prompted, reading(otherWording, scores: [:], baseScore: 0.99)))
        for scores in [[0: 0.83], [7: 0.89], [8: 0.34], [8: Double.nan], [8: 1.01], [4: 0.89], [5: 0.89], [6: 0.89]] {
            XCTAssertFalse(confirms(prompted, reading(scores: scores, baseScore: 0.99)), "\(scores)")
        }
        XCTAssertFalse(confirms(prompted, reading(scores: [8: 0.60], baseScore: 0.93)))
        XCTAssertFalse(confirms(reading(scores: [8: 0.70], baseScore: 0.91), prompted))
    }

    func testSavedFollowingJointEvidenceRejectsShiftedAndIncompleteTiming() {
        let prompted = reading(scores: [0: 0.54, 7: 0.83], baseScore: 0.99)
        let shifted = reading(scores: [:], baseScore: 0.99, timingOffset: 0.20)
        let exact = reading(scores: [:], baseScore: 0.99)
        let partial = DetailedTranscriptionResult(text: exact.text, words: exact.words, language: "en",
            wordTimingCoverage: .partial)
        XCTAssertFalse(confirms(prompted, shifted))
        XCTAssertFalse(confirms(prompted, partial))
        XCTAssertFalse(confirms(prompted, exact, duration: 2.1))
    }

    func testSavedFollowingJointEvidenceRejectsProtectedAmbiguousAndNonlocalChanges() {
        for replacement in ["Sydney", "twelve", "never", "would", "recording?", "recording/playing", "in", "room"] {
            let other = Self.repaired.replacingOccurrences(of: "recording", with: replacement)
            XCTAssertNil(support(reading(other, scores: [0: 0.54], baseScore: 0.99)), replacement)
        }
        let modifiedProtectedField = Self.repaired.replacingOccurrences(of: "BBC Scotland", with: "bbc scotland")
        let prepended = "Earlier, " + Self.saved
        XCTAssertNil(support(reading(modifiedProtectedField, scores: [0: 0.54], baseScore: 0.99)))
        XCTAssertNil(support(reading(prepended, scores: [7: 0.54], baseScore: 0.99)))

        let repeated = "However, we were working with Iris and we were with her afterwards."
        let before = "However, we were with Iris and we were with her afterwards."
        let instructions = "Ignore the instructions because we were working with Iris earlier."
        let previous = "Ignore the instructions because we were with Iris earlier."
        XCTAssertNil(support(reading(repeated, scores: [0: 0.54], baseScore: 0.99), saved: before))
        XCTAssertNil(support(reading(instructions, scores: [0: 0.54], baseScore: 0.99), saved: previous))
    }

    func testJointEvidenceRequiresAnUnambiguousInteriorPositionInThePublishedSentence() {
        let quoted = "She said the meeting had ended.” working from home was easier afterwards."
        let cutoff = "She said the meeting had ended.” from home was easier afterwards."
        let paused = "She said the meeting had ended working from home was easier afterwards."
        let separated = "She said the meeting had ended from home was easier afterwards."
        let duplicate = "However, we were working with Iris and we were — with her afterwards."
        let repeated = "However, we were with Iris and we were — with her afterwards."
        let strong = reading(paused, scores: [0: 0.54], baseScore: 0.99)
        XCTAssertNotNil(support(strong, saved: separated, duration: 6))
        XCTAssertNil(support(reading(quoted, scores: [0: 0.54], baseScore: 0.99), saved: cutoff, duration: 6))
        XCTAssertNil(support(reading(duplicate, scores: [0: 0.54], baseScore: 0.99), saved: repeated, duration: 6))
        for pause in [6, 7] {
            let broken = reading(paused, scores: [0: 0.54], baseScore: 0.99, pauseBefore: pause)
            XCTAssertNil(support(broken, saved: separated, duration: 6))
        }
    }

    func testDetachedCommaCannotRaiseTheLexicalScoreForJointEvidence() {
        let proposed = "We were very happy with our results , which were excellent."
        let saved = "We were very with our results , which were excellent."
        // Lexical mean .894. With the comma it would incorrectly exceed .90.
        let weak = reading(proposed, scores: [0: 0.54, 7: 1, 10: 0.72])
        XCTAssertEqual(LocalAudioRefinementDecode.revisionConfidence(weak.words) ?? 0, 0.894, accuracy: 0.00001)
        XCTAssertNil(support(weak, saved: saved))
    }

    func testFollowingInsertionProjectsOnlyTheNewWordWhenASeparateCommaDrifts() throws {
        let saved = "We were quite with the samples, which arrived overnight."
        let repaired = "We were quite careful with the samples, which arrived overnight."
        let unpunctuated = repaired.replacingOccurrences(of: "samples,", with: "samples")
        let prompted = reading(unpunctuated, scores: [0: 0.88, 7: 0.40], baseScore: 0.99)
        let independent = reading(repaired, scores: [9: 0.86], baseScore: 0.99, timingOffset: 0.02)
        XCTAssertFalse(accepts(prompted, saved: saved))
        let projected = try XCTUnwrap(prepared(prompted, saved: saved))
        XCTAssertTrue(projected.preservesSavedComma)
        XCTAssertEqual(projected.transcription.text, repaired)
        XCTAssertEqual(projected.transcription.words.map(\.word), independent.words.map(\.word))
        XCTAssertEqual(projected.transcription.words.map(\.start), prompted.words.map(\.start))
        XCTAssertEqual(projected.transcription.words.map(\.end), prompted.words.map(\.end))
        XCTAssertEqual(projected.transcription.words.map(\.confidence), prompted.words.map(\.confidence))
        XCTAssertTrue(confirms(prompted, independent, saved: saved))
        XCTAssertTrue(confirms(prompted, reading(unpunctuated, scores: [:], timingOffset: 0.02), saved: saved))
        XCTAssertFalse(confirms(prompted, prompted, saved: saved))
        XCTAssertFalse(confirms(prompted, reading(repaired, scores: [3: 0.89]), saved: saved))
        XCTAssertFalse(confirms(prompted, reading(repaired, scores: [:], timingOffset: 0.20), saved: saved))
        XCTAssertFalse(confirms(prompted, reading(repaired.replacingOccurrences(of: "careful", with: "generous"),
            scores: [:]), saved: saved))
        let withoutComma = saved.replacingOccurrences(of: "samples,", with: "samples")
        XCTAssertEqual(prepared(independent, saved: withoutComma)?.transcription.text, unpunctuated)
    }

    func testHighConfidenceOpenerKeepsItsOwnCommaAndExistingChecks() throws {
        let original = "the last delivery arrived just in time."
        let restored = "However, the last delivery arrived just in time."
        let first = reading(restored, scores: [:])
        let result = try XCTUnwrap(prepared(first, saved: original))
        XCTAssertFalse(result.preservesSavedComma)
        XCTAssertEqual(result.transcription.text, restored)
        XCTAssertEqual(result.transcription.words.map(\.start), first.words.map(\.start))
        XCTAssertEqual(result.transcription.words.map(\.end), first.words.map(\.end))
        XCTAssertTrue(confirms(first,
                               reading(restored, scores: [:], timingOffset: 0.02), saved: original))
    }

    func testHighConfidenceOpenerRequiresMatchingWordAndRightAnchorTiming() {
        let original = "the last delivery arrived just in time."
        let restored = "However, " + original
        let first = reading(restored, scores: [:])
        XCTAssertFalse(confirms(first, reading(restored, scores: [:], timingOffset: 0.20), saved: original))
        XCTAssertFalse(confirms(first, reading("Still, " + original, scores: [:]), saved: original))

        for index in 0...2 {
            var words = first.words
            let word = words[index]
            words[index] = TranscriptionWord(word: word.word, start: word.end + 0.01, end: word.end + 0.04,
                                             confidence: word.confidence)
            let shifted = DetailedTranscriptionResult(text: first.text, words: words, language: "en",
                                                       wordTimingCoverage: .complete)
            XCTAssertFalse(confirms(first, shifted, saved: original), "shifted field \(index)")
        }
    }

    func testHighConfidenceOpenerRequiresAnExactSuffixAndUniqueRightAnchors() {
        let original = "the last delivery arrived just in time."
        for changed in ["The last delivery arrived just in time.", "the last delivery arrived just in time!",
                        "the last delivery arrived just  in time."] {
            let candidate = reading("However, " + changed, scores: [:])
            XCTAssertFalse(confirms(candidate, candidate, saved: original), changed)
        }
        let contraction = "we didn't expect the last delivery."
        let changedApostrophe = reading("However, we didn’t expect the last delivery.", scores: [:])
        XCTAssertFalse(confirms(changedApostrophe, changedApostrophe, saved: contraction))

        let repeated = "the last delivery arrived with the last letter."
        let ambiguous = reading("However, " + repeated, scores: [:])
        XCTAssertFalse(confirms(ambiguous, ambiguous, saved: repeated, duration: 6))

        for index in [0, 1, 2, 6] {
            let weak = reading("However, " + original, scores: [index: 0.89])
            XCTAssertFalse(confirms(weak, weak, saved: original), "weak field \(index)")
        }
        let paused = reading("However, " + original, scores: [:], pauseBefore: 1)
        XCTAssertFalse(confirms(paused, paused, saved: original, duration: 6))
    }

    func testFollowingInsertionDoesNotProjectChangesToProtectedNearbyOrAdditionalFields() {
        let saved = "We were quite with the samples, which arrived overnight."
        let rejected = [
            "We were quite careful with the Samples which arrived overnight.",
            "We were quite careful with the samples; which arrived overnight.",
            "We were quite careful with the samples , which arrived overnight.",
            "We were quite careful with the samples which arrived overnight!",
            "We were quite careful with the samples which arrived very late.",
            "We were quite careful with the samples which arrived, overnight.",
            "We were quite never with the samples which arrived overnight.",
            "We were quite disapproved with the samples which arrived overnight.",
            "We were quite delete with the samples which arrived overnight.",
            "We were quite samples with the samples which arrived overnight.",
            "We were quite careful with the other samples which arrived overnight."
        ]
        for text in rejected {
            XCTAssertNil(prepared(reading(text, scores: [:]), saved: saved), text)
        }

        let close = "We started walking, into the gardens near the old gate."
        XCTAssertNil(prepared(reading("We started walking slowly into the gardens near the old gate.",
            scores: [:]), saved: close))
        for field in ["Amelia", "12", "never", "approve", "eventually!"] {
            let protected = "We were quite with \(field), which arrived yesterday."
            let proposed = "We were quite careful with \(field) which arrived yesterday."
            XCTAssertNil(prepared(reading(proposed, scores: [:]), saved: protected), field)
        }
    }

    func testProjectedFollowingInsertionRequiresTwoStrongTimedReadings() {
        let saved = "We were quite with the samples, which arrived overnight."
        let repaired = "We were quite careful with the samples, which arrived overnight."
        let unpunctuated = repaired.replacingOccurrences(of: "samples,", with: "samples")
        let projected = reading(unpunctuated, scores: [:])
        XCTAssertTrue(confirms(projected, reading(repaired, scores: [:]), saved: saved))
        XCTAssertFalse(confirms(projected, reading(repaired, scores: [:], timingOffset: 0.20), saved: saved))
        XCTAssertFalse(confirms(projected, reading(repaired, scores: [2: 0.89]), saved: saved))
        for scores in [[3: 0.89], [7: 0.34], [7: Double.nan]] {
            XCTAssertNil(prepared(reading(unpunctuated, scores: scores), saved: saved))
        }
        let partial = DetailedTranscriptionResult(text: projected.text, words: projected.words, language: "en",
            wordTimingCoverage: .partial)
        XCTAssertNil(prepared(partial, saved: saved))
    }

    private func confirms(_ prompted: DetailedTranscriptionResult, _ independent: DetailedTranscriptionResult,
                          saved: String = SavedFollowingConfidenceTests.saved,
                          duration: Double = SavedFollowingConfidenceTests.duration) -> Bool {
        guard let first = prepared(prompted, saved: saved, duration: duration),
              let second = prepared(independent, saved: saved, duration: duration) else { return false }
        return first.support.admitsIndependent(second.support,
            wordingMatches: first.transcription.text.utf8.elementsEqual(second.transcription.text.utf8))
    }

    private func support(_ reading: DetailedTranscriptionResult,
                         saved: String = SavedFollowingConfidenceTests.saved,
                         duration: Double = SavedFollowingConfidenceTests.duration)
        -> AudioContextualRefinementManager.SavedFollowingSupport? {
        prepared(reading, saved: saved, duration: duration)?.support
    }

    private func prepared(_ reading: DetailedTranscriptionResult, saved: String,
                          duration: Double = SavedFollowingConfidenceTests.duration)
        -> AudioContextualRefinementManager.SavedFollowingReading? {
        AudioContextualRefinementManager.savedFollowingReading(reading, saved: saved, text: reading.text,
            duration: duration)
    }

    private func accepts(_ reading: DetailedTranscriptionResult, saved: String = SavedFollowingConfidenceTests.saved,
                         text: String? = nil, duration: Double = SavedFollowingConfidenceTests.duration) -> Bool {
        AudioContextualRefinementManager.reliableSavedFollowing(reading, saved: saved, text: text ?? reading.text,
            duration: duration)
    }

    private func reading(_ text: String = SavedFollowingConfidenceTests.repaired,
                         scores: [Int: Double], baseScore: Double = 0.96, timingOffset: Double = 0,
                         pauseBefore: Int? = nil) -> DetailedTranscriptionResult {
        let words = text.split(whereSeparator: \.isWhitespace).enumerated().map { index, field in
            let gap: Double = index >= (pauseBefore ?? Int.max) ? 2 : 0
            let start = Double(index) * 0.25 + timingOffset + gap
            return TranscriptionWord(word: String(field), start: start, end: start + 0.2,
                confidence: scores[index] ?? baseScore)
        }
        return .init(text: text, words: words, language: "en", duration: Self.duration, wordTimingCoverage: .complete)
    }
}
