import XCTest
import Shared
@testable import Processing

final class MixedStockPhraseTests: XCTestCase {
    private let speech = AudioSpeechActivityPolicy.Evaluation(
        shouldTranscribe: true, isProbablySilence: false, fullBatchRMS: 0.02,
        activeWindowRMS: 0.03, activeDuration: 3
    )

    func testSubstantialSpeechAroundOneStockPhraseStaysAvailableForLocalReview() {
        for text in [
            "I will see you in the next planning session and bring our revised agenda.",
            "We finalised the budget, said ‘PLEASE, SUBSCRIBE’, and emailed the amended agreement to Morgan.",
            "I’ll see you in the next video about our overdue quarterly audit and revised invoices.",
            "We will review last month's shipping figures. DON’T forget to subscribe.",
            "Morgan sent a revised schedule and compiled client notes. PLEASE SUBSCRIBE.",
            "I can hear squealing above the central service platform, and Morgan can verify the schedule. Thanks for watching."
        ] {
            let result = assess(text)
            XCTAssertEqual(result.status, .needsReview, text)
            XCTAssertEqual(result.flags, [AudioPreparationMetadata.speechWithCaption], text)
            XCTAssertTrue(result.shouldStoreText, text)
            XCTAssertTrue(result.shouldRetryWithEnhancement, text)
            XCTAssertTrue(AudioTranscriptQualityPolicy.isMixedStockSpeech(text), text)
            XCTAssertTrue(AudioTranscriptQualityPolicy.canReviewRetainedWords(text, flags: result.flags), text)
            XCTAssertFalse(AudioTranscriptQualityPolicy.canReviewRetainedWords(text, flags: []), text)
            XCTAssertFalse(AudioTranscriptQualityPolicy.canReviewRetainedWords(text, flags: ["junk_pattern"]), text)

            let decision = AudioTranscriptionDecision(
                transcription: .init(text: text, words: [], language: "en", duration: 3),
                status: result.status, audioVariant: .raw, languageHint: .english,
                qualityFlags: result.flags, attempts: 1
            )
            XCTAssertTrue(AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(decision), text)
        }
    }

    func testWordBoundariesAvoidMatchingFragmentsOfLongerWords() {
        let text = "An independent editor translated byte sequences for twenty minutes during the workshop."
        XCTAssertEqual(assess(text).status, .transcribed)
        XCTAssertFalse(AudioTranscriptQualityPolicy.isMixedStockSpeech(text))
    }

    func testStockWordsAcrossSentenceBoundariesStayOrdinarySpeech() {
        for text in [
            "The editor translated. By Tuesday we shipped the revised contract.",
            "We called to thank you. For watching the meter readings, we stationed a second technician.",
            "Is that the exhibit you see? You in the next room can confirm the serial numbers.",
            "The editor translated… By Tuesday we shipped the revised contract."
        ] {
            XCTAssertEqual(assess(text).status, .transcribed, text)
            XCTAssertFalse(AudioTranscriptQualityPolicy.isMixedStockSpeech(text), text)
        }
    }

    func testBareSoundDescriptionsCannotSupplyIndependentSpeech() {
        for text in [
            "Thanks for watching. Squealing squeaking clanking whistling chirping.",
            "Thanks for watching. Metallic grinding, intermittent whirring, distant rattling, sudden scraping.",
            "Please subscribe. A loud shuffling, crackling and vibrating in the dark hallway."
        ] {
            XCTAssertEqual(assess(text).status, .probableJunk, text)
            XCTAssertFalse(AudioTranscriptQualityPolicy.isMixedStockSpeech(text), text)
        }
    }

    func testStockPhrasesWithoutIndependentSpeechStayJunk() {
        for text in [
            "Thanks for watching.",
            "THANKS-FOR-WATCHING!",
            "Don’t forget to subscribe.",
            "See you in the next meeting tomorrow.",
            "Please subscribe and have a really very, very nice day.",
            "Thanks for watching 1 2 3 4 5 6 7 8 9 101.",
            "Thanks for watching um ah huh yeah well okay right.",
            "Thanks for watching. aaaa eeee iiii oooo uuuu.",
            "Thanks for watching. qwrts sphrt clrks prmts flrst.",
            "Please subscribe, agenda agenda agenda agenda agenda agenda.",
            "Thanks for watching and thank you for watching.",
            "We finalised the shipping figures and revised the agreement. Thanks for watching! Please subscribe.",
            "I will see you in the next planning session. I will see you in the next finance meeting.",
            "Thanks for watching. We sent the revised agenda. THANKS—FOR—WATCHING.",
            "[music] Thanks for watching and leave a comment. [music]",
            "Thanks for watching. [The crew revised the recording schedule and finalised the agenda.]",
            "[music] We revised the shipping schedule and finalised the production agreement. Please subscribe. [music]",
            "Thanks for watching. [_BEG_] We revised the shipping schedule and finalised the agreement.",
            "Thanks for watching. <|endoftext|> We revised the shipping schedule and finalised the agreement.",
            "Thanks for watching. ��� We revised the shipping schedule and finalised the agreement.",
            "Thanks for watching. ස්තුතියි නැවත හමුවෙමු We revised the shipping schedule and finalised the agreement.",
            "Thanks for watching. Wind noise background clicks ringing footsteps and coughing."
        ] {
            let result = assess(text)
            XCTAssertEqual(result.status, .probableJunk, text)
            XCTAssertFalse(AudioTranscriptQualityPolicy.isMixedStockSpeech(text), text)
            XCTAssertFalse(AudioTranscriptQualityPolicy.canReviewRetainedWords(text, flags: result.flags), text)
        }
    }

    func testMixedStockSpeechRequiresKnownLanguageAndMeaningfulAudio() {
        let text = "I will see you in the next planning session and bring our revised agenda."
        for language in [nil, "", "auto", "unknown", "und", "nn", "ja", "de"] {
            XCTAssertEqual(assess(text, language: language).status, .probableJunk, String(describing: language))
        }

        let silence = AudioSpeechActivityPolicy.Evaluation(
            shouldTranscribe: true, isProbablySilence: true, fullBatchRMS: 0.001,
            activeWindowRMS: 0.002, activeDuration: 0
        )
        let background = AudioSpeechActivityPolicy.Evaluation(
            shouldTranscribe: true, isProbablySilence: false, fullBatchRMS: 0.004,
            activeWindowRMS: 0.01, activeDuration: 2
        )
        for activity in [silence, background] {
            XCTAssertEqual(
                AudioTranscriptQualityPolicy.assess(text: text, language: "en", activity: activity).status,
                .probableJunk
            )
        }
    }

    func testHistoricalMatcherRejectsOversizedReadingsWithoutTruncating() {
        let text = "I will see you in the next planning session and bring our revised agenda."
        let oversized = text + String(repeating: " ", count: 2048)
        XCTAssertFalse(AudioTranscriptQualityPolicy.isMixedStockSpeech(oversized))
    }

    private func assess(_ text: String, language: String? = "en") -> AudioTranscriptQualityAssessment {
        AudioTranscriptQualityPolicy.assess(text: text, language: language, activity: speech)
    }
}
