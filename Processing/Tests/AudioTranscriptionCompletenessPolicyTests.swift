import XCTest
import Shared
import Storage
@testable import Processing

final class TranscriptRevisionQualityTests: XCTestCase {
    func testNeverReplaceClearSpeechWithChangedMeaningOrLessEvidence() {
        for stage in [TranscriptRevisionQuality.Stage.firstPass, .quality, .context] {
            for (saved, proposed) in [
                ("without interfering", "with interfering"),
                ("I will approve the renewal tomorrow", "I will refuse to approve the renewal tomorrow"),
                ("Please review this order before the meeting", "Please urgently review this order before the meeting"),
                ("Do not approve the final amount.", "Do approve the final amount."),
                ("I will approve it today", "I will disapprove it today"),
                ("The invoice is $13,118.", "The invoice is $131.18."),
                ("Move the meeting to 7:30", "Move the meeting to 7:03"),
                ("The job costs minus five dollars", "The job costs five dollars"),
                ("The result was 9.5 percent", "The result was 95 percent"),
                ("Is this ready? Have you finished this?", "Is this ready? Have you finished"),
                ("Can you check that order again", "Can you check that order"),
                ("hold hold the payment", "hold the payment"),
                ("turn the sound on again", "turn the sound on again on again on again"),
                ("Please tell Jane about the changes", "Please tell James about the changes"),
                ("Call them now", "Totally unrelated words were spoken and should not replace them."),
                ("The live transcript is already working", "The trap law of transcript is already working"),
                ("Check the draft", "(water running)"),
                ("These are the confirmed totals", "These are the *confirmed* totals for the f*cking project")
            ] {
                let assessment = TranscriptRevisionQuality.evaluate(stage: stage, saved: saved,
                    candidate: proposed, confidence: 0.99, candidateIsClean: true)
                XCTAssertFalse(assessment.accept, "\(stage) \(saved) → \(proposed) \(assessment.diagnostic)")
            }
        }
    }

    func testAllowSupportedCorrectionsAndGenuinelyLongerCoverage() {
        let s = "Please check the final account before sending a reply"
        let c = "Please check the final amount before sending a reply"
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            XCTAssertTrue(TranscriptRevisionQuality.evaluate(stage: stage, saved: s, candidate: c,
                confidence: 0.91, candidateIsClean: true, wordEvidence: [(c, 0.91)]).accept)
            XCTAssertFalse(TranscriptRevisionQuality.evaluate(stage: stage, saved: s, candidate: c,
                confidence: 0.99, candidateIsClean: true, wordEvidence: [("Please check the final", 1),
                    ("amount", 0.4), ("before sending a reply", 1)]).accept)
            XCTAssertFalse(TranscriptRevisionQuality.evaluate(stage: stage, saved: s, candidate: c,
                confidence: 0.41, candidateIsClean: true).accept)
            XCTAssertFalse(TranscriptRevisionQuality.evaluate(stage: stage, saved: s, candidate: c,
                confidence: nil, candidateIsClean: false).accept)
        }
        XCTAssertTrue(TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: "check the invoice",
            candidate: "Please check the invoice for $120 this morning.", confidence: nil, candidateIsClean: true).accept)
        XCTAssertTrue(TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: "Don’t approve the invoice",
            candidate: "don't approve the invoice.", confidence: nil, candidateIsClean: true).accept)
    }

    func testSentenceStartCapitalisationDoesNotBlockASupportedCorrection() {
        let saved = "We checked the previous draft. Searching the archive showed a missing receipt."
        let candidate = "We checked the previous draft. Sharing the archive showed a missing receipt."
        XCTAssertTrue(review(saved, candidate).accept)
        XCTAssertFalse(review("We closed the ticket. Jane watched the account during the review",
                              "We closed the ticket. James watched the account during the review").accept)
        XCTAssertFalse(review("We closed the ticket. Rose filed the notes during the review",
                              "We closed the ticket. Daisy filed the notes during the review").accept)
        XCTAssertFalse(review("We asked Jane to check the account during the morning call",
                              "We asked James to check the account during the morning call").accept)
        XCTAssertFalse(review("We asked QA to check the account during the morning call",
                              "We asked QI to check the account during the morning call").accept)
    }

    func testLeadingAdditionNeedsEvidenceAndKeepsTheFirstWord() {
        let saved = "The server is responding slowly during our review"
        let extended = "Actually the server is responding slowly during our review"
        XCTAssertTrue(review(saved, extended).accept)
        XCTAssertFalse(review(saved, extended, evidence: [("Actually", 0.70)] + evidence(saved)).accept)
        XCTAssertFalse(review(saved, "Actually server is responding slowly during our review").accept)
        XCTAssertFalse(review(saved, "Not the server is responding slowly during our review").accept)
    }

    func testNegationsAndSpokenIdentifiersSurviveStrongAcousticScores() {
        for (saved, candidate) in [
            ("We can review the agreement when the figures are known", "We can not review the agreement when the figures are known"),
            ("We hardly saw the warning during the morning test", "We clearly saw the warning during the morning test"),
            ("The task fs-121 needs another review before the end", "The task fs -121 needs another review before the end"),
            ("The task ab-12d needs another review before the end", "The task ab-12b needs another review before the end")
        ] {
            XCTAssertFalse(review(saved, candidate).accept, "\(saved) → \(candidate)")
        }
    }

    func testShortExcerptCanGainAContinuousAcousticallySupportedTail() {
        let saved = "We tested the export again"
        let candidate = saved + " and found the footer in the letter"
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            XCTAssertTrue(review(saved, candidate, stage: stage).accept)
            XCTAssertFalse(review(saved, candidate, stage: stage, evidence: []).accept)
            XCTAssertFalse(review(saved, candidate, stage: stage, evidence: [(candidate, 0.95)]).accept)
            XCTAssertFalse(review(saved, candidate, stage: stage, evidence: Array(evidence(candidate).dropLast())).accept)
            var weak = evidence(candidate)
            weak[weak.count - 1].1 = 0.45
            XCTAssertFalse(review(saved, candidate, stage: stage, evidence: weak).accept)
            XCTAssertFalse(review(saved, candidate + " and everyone wanted a fresh draft from the office",
                                  stage: stage).accept)
            XCTAssertFalse(review(saved, "We tested the new export again and found the footer",
                                  stage: stage).accept)
            XCTAssertFalse(review(saved, saved + " or we tested the export again", stage: stage).accept)
        }
    }

    func testASupportedCorrectionCannotEraseAnExistingRepetition() {
        XCTAssertFalse(review("I think we should hold hold the payment during the review",
                              "I think we should just hold the payment during the review").accept)
        XCTAssertFalse(review("The worker said take care take care until the morning call",
                              "The worker said take care take notes until the morning call").accept)
        XCTAssertFalse(review("I think we should hold hold the payment during the review",
                              "I think we should hold hold the payment during the meeting").accept)
        XCTAssertTrue(review("I think we should hold hold the payment during the review",
                             "I think we should hold hold the payment during our review").accept)
    }

    private func review(_ saved: String, _ candidate: String, stage: TranscriptRevisionQuality.Stage = .quality,
                        evidence scores: [(String, Double?)]? = nil) -> TranscriptRevisionQuality {
        TranscriptRevisionQuality.evaluate(stage: stage, saved: saved, candidate: candidate, confidence: 0.94,
            candidateIsClean: true, wordEvidence: scores ?? evidence(candidate))
    }

    private func evidence(_ text: String) -> [(String, Double?)] {
        text.split(separator: " ").map { (String($0), 0.94) }
    }

    func testDiagnosticsAreBoundedAndContainNoTranscriptOrIdentity() {
        let result = TranscriptRevisionQuality.evaluate(stage: .quality, saved: "Fictionalidentifier cannot go",
            candidate: "Fictionalidentifier can go", confidence: .nan, candidateIsClean: true)
        XCTAssertFalse(result.accept)
        XCTAssertTrue(result.diagnostic.contains("stage=quality"))
        XCTAssertFalse(result.diagnostic.lowercased().contains("fictionalidentifier"))
        XCTAssertLessThan(result.diagnostic.count, 220)
        XCTAssertFalse(TranscriptRevisionQuality.evaluate(stage: .quality, saved: "keep this",
            candidate: String(repeating: "more ", count: 5000), confidence: 1, candidateIsClean: true).accept)
    }
}

final class AudioTranscriptionCompletenessPolicyTests: XCTestCase {
    func testShortUtterancesAreReviewableSpeechNotDiscardedJunk() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "Yes",
            language: "en",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.02,
                activeWindowRMS: 0.03,
                activeDuration: 0.8
            )
        )

        XCTAssertEqual(assessment.status, .needsReview)
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testRepeatedOutroPhraseIsStoredAsProbableJunkForManualReview() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "Thanks for watching thanks for watching thanks for watching thanks for watching",
            language: "en",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.02,
                activeWindowRMS: 0.03,
                activeDuration: 2.0
            )
        )

        XCTAssertEqual(assessment.status, .probableJunk)
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testNonSpeechSoundCaptionsAreStoredAsProbableJunkForManualReview() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "*sound of wind*",
            language: "en",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: true,
                fullBatchRMS: 0.003,
                activeWindowRMS: 0.004,
                activeDuration: 1.5
            )
        )

        XCTAssertEqual(assessment.status, .probableJunk)
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testSpeechAroundSoundLabelsGetsALocalCheckWithoutBeingTreatedAsClean() {
        let activity = AudioSpeechActivityPolicy.Evaluation(
            shouldTranscribe: true, isProbablySilence: false, fullBatchRMS: 0.01,
            activeWindowRMS: 0.012, activeDuration: 1.5
        )
        for text in [
            "[music] I will send the minutes tomorrow. [music]",
            "(door closes) Can you bring the blue book?",
            "Please leave the parcel in the hall. [footsteps]",
            "*keyboard clicks* We have three invoices to check. *cough*",
            "[I will bring the box to the window]",
            "(We sent Isabelle the final report.)",
            "[music] Can you close the door? [music]",
            "Yes. (music) Absolutely.",
            "[music] Yes, please. [music]",
            "No. [ringing]",
            "[music] ありがとう。 [music]",
            "(music) Хурал дууслаа. (music)"
        ] {
            let assessed = AudioTranscriptQualityPolicy.assess(text: text, language: "en", activity: activity)
            XCTAssertEqual(assessed.status, .needsReview, text)
            XCTAssertEqual(assessed.flags, ["speech_with_caption"], text)
            XCTAssertTrue(assessed.shouldStoreText && assessed.shouldRetryWithEnhancement, text)
            XCTAssertTrue(AudioTranscriptQualityPolicy.canReviewRetainedWords(text, flags: assessed.flags), text)
        }
        for text in [
            "(music) (phone ringing)", "[doorbell ringing]", "[laughing]", "(footsteps)", "*typing*",
            "[A firetruck is passing in the distance]", "[music] (phone ringing) [music]",
            "(knocking at the door)", "[Click] [applause]", "[breathing heavily in the background]",
            "[music] This is fine [door", "[music] The bell is ringing [music]",
            "[music] Thanks for watching our latest show. [music]",
            "[music] I said I said I said I said I said [music]", "[music] [I said yes] [music]",
            "[music] This is the new report from [_BEG_] [music]"
        ] {
            let assessed = AudioTranscriptQualityPolicy.assess(text: text, language: "en", activity: activity)
            XCTAssertEqual(assessed.status, .probableJunk, text)
            XCTAssertFalse(AudioTranscriptQualityPolicy.canReviewRetainedWords(text, flags: assessed.flags), text)
        }
        XCTAssertFalse(AudioTranscriptQualityPolicy.canReviewRetainedWords(
            "[music] We have three invoices to check [music]", flags: ["junk_pattern"]
        ), "Never reinterpret a historical junk receipt as a fresh review handoff")
    }

    func testCommonSoundEffectCaptionsAreStoredAsProbableJunkForManualReview() {
        let captions = [
            "(footsteps)",
            "(footsteps) (bell rings)",
            "(fire crackling)",
            "( Meaning No audio )",
            "[door closes]",
            "*keyboard clicks*",
            "[Loud",
            "Click]",
            "*music",
            "typing*"
        ]

        for caption in captions {
            let assessment = AudioTranscriptQualityPolicy.assess(
                text: caption,
                language: "en",
                activity: .init(
                    shouldTranscribe: true,
                    isProbablySilence: false,
                    fullBatchRMS: 0.01,
                    activeWindowRMS: 0.012,
                    activeDuration: 1.5
                )
            )

            XCTAssertEqual(assessment.status, .probableJunk, caption)
            XCTAssertTrue(assessment.shouldStoreText, caption)
            XCTAssertTrue(assessment.shouldRetryWithEnhancement, caption)
        }
    }

    func testRepeatedPhoneticArtifactsAreStoredAsProbableJunkForManualReview() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "ɔːɔːɔːɔːɔːɔː",
            language: "nn",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.004,
                activeWindowRMS: 0.006,
                activeDuration: 2.0
            )
        )

        XCTAssertEqual(assessment.status, .probableJunk)
        XCTAssertTrue(assessment.flags.contains("vocalization_artifact"))
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testParenthesizedJapaneseLaughCaptionIsStoredAsProbableJunkForManualReview() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "(笑)",
            language: "nn",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.004,
                activeWindowRMS: 0.006,
                activeDuration: 1.0
            )
        )

        XCTAssertEqual(assessment.status, .probableJunk)
        XCTAssertTrue(assessment.flags.contains("junk_pattern"))
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testParenthesizedSpeechWithPronounIsNotTreatedAsAmbientCaption() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "(I am here)",
            language: "en",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.02,
                activeWindowRMS: 0.03,
                activeDuration: 1.0
            )
        )

        XCTAssertEqual(assessment.status, .transcribed)
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertFalse(assessment.shouldRetryWithEnhancement)
    }

    func testPunctuationOnlyDecoderArtifactsAreStoredAsProbableJunkForManualReview() {
        let artifacts = ["[", "]", "(", ")", "*", "..."]

        for artifact in artifacts {
            let assessment = AudioTranscriptQualityPolicy.assess(
                text: artifact,
                language: "en",
                activity: .init(
                    shouldTranscribe: true,
                    isProbablySilence: false,
                    fullBatchRMS: 0.01,
                    activeWindowRMS: 0.012,
                    activeDuration: 1.0
                )
            )

            XCTAssertEqual(assessment.status, .probableJunk, artifact)
            XCTAssertTrue(assessment.flags.contains("punctuation_artifact"), artifact)
            XCTAssertTrue(assessment.shouldStoreText, artifact)
            XCTAssertTrue(assessment.shouldRetryWithEnhancement, artifact)
        }
    }

    func testUnsupportedScriptGarbageIsStoredAsProbableJunkForManualReview() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "සිසිසිස",
            language: "nn",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.004,
                activeWindowRMS: 0.006,
                activeDuration: 1.0
            )
        )

        XCTAssertEqual(assessment.status, .probableJunk)
        XCTAssertTrue(assessment.flags.contains("unsupported_script_artifact"))
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testModifierHeavyPhoneticArtifactsAreStoredAsProbableJunkForManualReview() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "ʻɔːɟːɟːɟː",
            language: "nn",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.004,
                activeWindowRMS: 0.006,
                activeDuration: 2.0
            )
        )

        XCTAssertEqual(assessment.status, .probableJunk)
        XCTAssertTrue(assessment.flags.contains("vocalization_artifact"))
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testEmptyLowEnergyResultIsProbableSilenceAfterTranscriptionNotBefore() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "",
            language: nil,
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: true,
                fullBatchRMS: 0.0001,
                activeWindowRMS: 0.0001,
                activeDuration: 0
            )
        )

        XCTAssertEqual(assessment.status, .probableSilence)
        XCTAssertFalse(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testUnexpectedDetectedLanguageIsQueuedForRepairNotFinalTranscript() {
        let assessment = AudioTranscriptQualityPolicy.assess(
            text: "stainless steel meter screen KAREN tomato",
            language: "nn",
            activity: .init(
                shouldTranscribe: true,
                isProbablySilence: false,
                fullBatchRMS: 0.006,
                activeWindowRMS: 0.008,
                activeDuration: 2.5
            )
        )

        XCTAssertEqual(assessment.status, .languageUncertain)
        XCTAssertTrue(assessment.flags.contains("language_uncertain"))
        XCTAssertTrue(assessment.shouldStoreText)
        XCTAssertTrue(assessment.shouldRetryWithEnhancement)
    }

    func testExpectedLanguageHintsPreferAutoThenEnglishJapaneseAndMongolian() {
        XCTAssertEqual(
            AudioTranscriptionLanguageHint.retryOrder.map(\.rawValue),
            ["auto", "en", "ja", "mn"]
        )
    }

    func testRetryPipelineExhaustsEnhancementsBeforeAcceptingEmptySpeechEnergy() async throws {
        let service = ScriptedTranscriptionService(
            results: Array(
                repeating: DetailedTranscriptionResult(text: "", words: [], language: "nn", duration: 1.0),
                count: 32
            )
        )
        try await service.initialize()

        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.02),
            sampleRate: 16_000,
            channels: 1,
            transcriptionService: service,
            wordLevel: true,
            initialPrompt: nil
        )

        let expectedAttempts = 1 + (AudioEnhancementVariant.retryOrder.count - 1) * AudioTranscriptionLanguageHint.retryOrder.count
        XCTAssertEqual(decision.status, .needsReview)
        XCTAssertEqual(decision.attempts, expectedAttempts)
    }

    func testRetryPipelinePrefersLongerEnhancedCandidateOverShortRawQuietCandidate() async throws {
        let short = Self.result("quiet speech starts")
        let long = Self.result("quiet speech starts and then continues with more words that raw whisper missed")
        let service = ScriptedTranscriptionService(
            results: [short, long] + Array(repeating: short, count: 32)
        )
        try await service.initialize()

        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.02),
            sampleRate: 16_000,
            channels: 1,
            transcriptionService: service,
            wordLevel: true,
            initialPrompt: nil
        )

        XCTAssertEqual(decision.transcription.text, long.text)
        XCTAssertGreaterThan(decision.attempts, 1)
    }

    func testLiveRetryProfileStopsAfterOneEmptyProbableSilenceAttempt() async throws {
        let service = ScriptedTranscriptionService(
            results: Array(
                repeating: DetailedTranscriptionResult(text: "", words: [], language: "nn", duration: 1.0),
                count: 32
            )
        )
        try await service.initialize()

        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.004),
            sampleRate: 16_000,
            channels: 1,
            transcriptionService: service,
            wordLevel: true,
            initialPrompt: nil,
            profile: .liveFirstPass
        )

        XCTAssertEqual(decision.status, .probableSilence)
        XCTAssertEqual(decision.attempts, 1)
    }

    func testLiveFirstPassReturnsReviewableRawResultWithoutSpendingEnhancementAttempts() async throws {
        let junk = DetailedTranscriptionResult(
            text: "ɔːɔːɔːɔːɔːɔː",
            words: [],
            language: "nn",
            duration: 1.0
        )
        let readable = Self.result("this is readable live English speech")
        let service = ScriptedTranscriptionService(results: [junk, readable])
        try await service.initialize()

        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.02),
            sampleRate: 16_000,
            channels: 1,
            transcriptionService: service,
            wordLevel: true,
            initialPrompt: nil,
            profile: .liveFirstPass
        )

        let languageHints = await service.languageHintsSeen()
        XCTAssertEqual(decision.transcription.text, junk.text)
        XCTAssertEqual(decision.status, .probableJunk)
        XCTAssertEqual(decision.attempts, 1)
        XCTAssertEqual(languageHints, ["en"])
        XCTAssertTrue(decision.shouldStoreText, "First-pass uncertainty must not erase captured text")
    }

    func testBlankBelowEitherQuietThresholdKeepsVoicedAudioEligibleForOneSeparateCheck() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "authored", withExtension: "wav",
                                                  subdirectory: "WhisperTimedWords"))
        let recording = try AudioFileDecoder.decodeToPCM(fileURL: url)
        let original = recording.data
        for attenuation: Int16 in [100, 32] {
            let samples = original.withUnsafeBytes {
                $0.bindMemory(to: Int16.self).map { (Int16(littleEndian: $0) / attenuation).littleEndian }
            }
            var input = samples.withUnsafeBytes { Data($0) }
            input.append(Data(count: 480_000 - input.count))
            let activity = AudioSpeechActivityPolicy.evaluate(input, sampleRate: 16_000, channels: 1)
            XCTAssertTrue(activity.isBackgroundNoiseLevel)
            XCTAssertEqual(activity.isProbablySilence, attenuation == 100)
            let words = "Please do not approve the payment."
            let heard = ScriptedTranscriptionService(results: [Self.result(words), Self.result("Approve the payment.")])
            try await heard.initialize()
            let successful = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: input, sampleRate: 16_000, channels: 1, transcriptionService: heard,
                wordLevel: false, initialPrompt: nil, profile: .liveFirstPass)
            XCTAssertEqual(successful.transcription.text, words)
            XCTAssertFalse(AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(successful))
            XCTAssertTrue(successful.shouldStoreText)
            XCTAssertEqual(successful.attempts, 1)
            XCTAssertEqual(successful.audioVariant, .raw)

            let service = ScriptedTranscriptionService(results: [Self.result("  "), Self.result("")])
            try await service.initialize()
            let draft = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: input, sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: "A previous sentence", profile: .liveFirstPass)
            XCTAssertEqual(draft.attempts, 1)
            XCTAssertFalse(draft.shouldStoreText)
            XCTAssertEqual(draft.status, .needsReview)
            XCTAssertTrue(draft.qualityFlags.contains("faint_voice"))
            XCTAssertFalse(draft.qualityFlags.contains(AudioTranscriptQualityPolicy.firstPassNoSpeechFlag))
            XCTAssertTrue(AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(draft))

            let repair = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: input, sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: "A previous sentence", profile: .deferredFirstPassRepair,
                retainedFirstPass: draft.transcription, retainedFaintBlank: true)
            XCTAssertFalse(repair.shouldStoreText)
            XCTAssertEqual(repair.attempts, 1)
            let prompts = await service.initialPromptsSeen()
            XCTAssertEqual(prompts, [nil, nil])

            // The same samples without the durable hint retain the old
            // enhanced route, even when the current voicing check is positive.
            let old = ScriptedTranscriptionService(results: [Self.result(words)])
            try await old.initialize()
            let legacy = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: input, sampleRate: 16_000, channels: 1, transcriptionService: old,
                wordLevel: false, initialPrompt: nil, profile: .deferredFirstPassRepair,
                retainedFirstPass: draft.transcription)
            XCTAssertEqual(legacy.audioVariant, .normalized)
        }
    }

    func testBlankLiveFirstPassOnNoiseLevelAudioIsFinalNoSpeechNotRepair() async throws {
        let service = ScriptedTranscriptionService(results: Array(repeating: Self.result(""), count: 8))
        try await service.initialize()
        // Sine amplitude 0.0075: RMS ~0.0053, above the silence floors, below the noise-level ceilings.
        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.0075),
            sampleRate: 16_000, channels: 1, transcriptionService: service,
            wordLevel: false, initialPrompt: nil, profile: .liveFirstPass)

        XCTAssertEqual(decision.status, .probableSilence)
        XCTAssertEqual(decision.attempts, 1)
        XCTAssertFalse(decision.shouldStoreText)
        XCTAssertTrue(decision.qualityFlags.contains("empty_text"))
        XCTAssertTrue(decision.qualityFlags.contains(AudioTranscriptQualityPolicy.firstPassNoSpeechFlag))
        XCTAssertFalse(decision.qualityFlags.contains("speech_energy"))
        XCTAssertFalse(AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(decision))
    }

    func testBlankLiveFirstPassOnSpeechLevelAudioStillQueuesOneRepair() async throws {
        let service = ScriptedTranscriptionService(results: Array(repeating: Self.result(""), count: 8))
        try await service.initialize()
        // Amplitude 0.02: RMS ~0.014, above the noise-level ceilings.
        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.02),
            sampleRate: 16_000, channels: 1, transcriptionService: service,
            wordLevel: false, initialPrompt: nil, profile: .liveFirstPass)

        XCTAssertEqual(decision.status, .needsReview)
        XCTAssertEqual(decision.attempts, 1)
        XCTAssertTrue(decision.qualityFlags.contains("speech_energy"))
        XCTAssertFalse(decision.qualityFlags.contains(AudioTranscriptQualityPolicy.firstPassNoSpeechFlag))
        XCTAssertTrue(AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(decision))
    }

    func testNonBlankJunkOnNoiseLevelAudioStillQueuesRepair() async throws {
        let junk = DetailedTranscriptionResult(text: "ɔːɔːɔːɔːɔːɔː", words: [], language: "nn", duration: 1.0)
        let service = ScriptedTranscriptionService(results: [junk])
        try await service.initialize()
        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.0075),
            sampleRate: 16_000, channels: 1, transcriptionService: service,
            wordLevel: false, initialPrompt: nil, profile: .liveFirstPass)

        XCTAssertEqual(decision.status, .probableJunk)
        XCTAssertFalse(decision.qualityFlags.contains(AudioTranscriptQualityPolicy.firstPassNoSpeechFlag))
        XCTAssertTrue(AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(decision))
    }

    func testDeferredRepairOfBlankNoiseLevelAudioIsNotRelabelledAsFirstPassNoSpeech() async throws {
        let service = ScriptedTranscriptionService(results: Array(repeating: Self.result(""), count: 8))
        try await service.initialize()
        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.0075),
            sampleRate: 16_000, channels: 1, transcriptionService: service,
            wordLevel: false, initialPrompt: nil, profile: .deferredFirstPassRepair)

        XCTAssertEqual(decision.status, .needsReview)
        XCTAssertFalse(decision.qualityFlags.contains(AudioTranscriptQualityPolicy.firstPassNoSpeechFlag))
    }

    func testLiveRetryProfileDoesNotSeedDecoderWithPreviousBatchText() async throws {
        let service = ScriptedTranscriptionService(
            results: [Self.result("fresh speech from the current audio batch")]
        )
        try await service.initialize()

        _ = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.02),
            sampleRate: 16_000,
            channels: 1,
            transcriptionService: service,
            wordLevel: true,
            initialPrompt: "text from an earlier batch must not leak into live speech",
            profile: .liveFirstPass
        )

        let prompts = await service.initialPromptsSeen()
        XCTAssertEqual(prompts.count, 1)
        XCTAssertNil(prompts[0])
    }

    func testExcerptTimingKeepsAnUntimedDecisionAndTheSameSmallReadingSeparately() async throws {
        let raw = Self.result("The parcel is ready for collection tomorrow.", architecture: .small)
        let audio = Self.pcmSine(duration: 1, sampleRate: 16_000, amplitude: 0.04)
        for profile: AudioTranscriptionProfile in [.liveFirstPass, .deferredFirstPassRepair] {
            let isDeferred = profile == .deferredFirstPassRepair
            let ordinary = ScriptedTranscriptionService(results: [raw], honorsWordLevel: true)
            let measured = ScriptedTranscriptionService(results: [raw], honorsWordLevel: true)
            try await ordinary.initialize()
            try await measured.initialize()
            let baseline = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: audio, sampleRate: 16_000, channels: 1, transcriptionService: ordinary,
                wordLevel: true, initialPrompt: nil, profile: profile, compareEnhancedSilence: isDeferred)
            let (decision, reading) = try await AudioTranscriptionRetryPipeline.transcribeBestWithExcerptReading(
                audioData: audio, sampleRate: 16_000, channels: 1, transcriptionService: measured,
                wordLevel: true, initialPrompt: nil, profile: profile, compareEnhancedSilence: isDeferred,
                collectExcerptWordTiming: true)

            XCTAssertEqual(decision.status, .transcribed)
            XCTAssertEqual(decision.status, baseline.status)
            XCTAssertEqual(decision.audioVariant, baseline.audioVariant)
            XCTAssertEqual(decision.languageHint, baseline.languageHint)
            XCTAssertEqual(decision.qualityFlags, baseline.qualityFlags)
            XCTAssertEqual(decision.attempts, baseline.attempts)
            XCTAssertEqual(decision.transcription.text, baseline.transcription.text)
            XCTAssertEqual(decision.transcription.language, baseline.transcription.language)
            XCTAssertEqual(decision.transcription.duration, baseline.transcription.duration)
            XCTAssertEqual(decision.transcription.whisperArchitecture, baseline.transcription.whisperArchitecture)
            XCTAssertEqual(decision.transcription.wordTimingCoverage, .unavailable)
            XCTAssertTrue(decision.transcription.words.isEmpty)
            XCTAssertEqual(reading?.text, raw.text)
            XCTAssertEqual(reading?.words.map(\.word), raw.words.map(\.word))
            XCTAssertEqual(reading?.words.map(\.start), raw.words.map(\.start))
            let ordinaryRequests = await ordinary.wordLevelsSeen()
            let measuredRequests = await measured.wordLevelsSeen()
            let hints = await measured.languageHintsSeen()
            let prompts = await measured.initialPromptsSeen()
            XCTAssertEqual(ordinaryRequests, [false])
            XCTAssertEqual(measuredRequests, [true])
            XCTAssertEqual(hints, ["en"])
            XCTAssertEqual(prompts, [nil])
        }
    }

    func testExcerptTimingIsLimitedToTheRawUnpromptedFirstAttempt() async throws {
        let raw = Self.result("The parcel is ready for collection tomorrow.", architecture: .small)
        let audio = Self.pcmSine(duration: 1, sampleRate: 16_000, amplitude: 0.04)
        let cases: [(AudioTranscriptionProfile, String?, String, String?)] = [
            (.dashboardFirstPass, nil, "auto", nil),
            (.exhaustiveRepair, "earlier words", "auto", "earlier words"),
            (.deferredFirstPassRepair, nil, "en", nil),
            (.liveFirstPass, "earlier words", "en", nil)
        ]
        for (profile, prompt, hint, effectivePrompt) in cases {
            let service = ScriptedTranscriptionService(results: [raw])
            try await service.initialize()
            let (decision, reading) = try await AudioTranscriptionRetryPipeline.transcribeBestWithExcerptReading(
                audioData: audio, sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: prompt, profile: profile, collectExcerptWordTiming: true)
            let requests = await service.wordLevelsSeen()
            let hints = await service.languageHintsSeen()
            let prompts = await service.initialPromptsSeen()
            XCTAssertEqual(requests, [false], "\(profile)")
            XCTAssertEqual(hints, [hint], "\(profile)")
            XCTAssertEqual(prompts, [effectivePrompt], "\(profile)")
            XCTAssertEqual(decision.transcription.words.map(\.word), raw.words.map(\.word))
            XCTAssertNil(reading)
        }
    }

    func testExcerptTimingDoesNotSupplyAnEnhancedOrNonSmallReading() async throws {
        let raw = Self.result("The parcel is ready for collection tomorrow.", architecture: .small)
        let other = Self.result(raw.text, architecture: .largeV3Turbo)
        let junk = Self.result("[applause]", architecture: .small)
        let audio = Self.pcmSine(duration: 1, sampleRate: 16_000, amplitude: 0.04)
        for results in [[other], [junk, raw]] {
            let service = ScriptedTranscriptionService(results: results, honorsWordLevel: true)
            try await service.initialize()
            let (decision, reading) = try await AudioTranscriptionRetryPipeline.transcribeBestWithExcerptReading(
                audioData: audio, sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: nil, profile: .deferredFirstPassRepair,
                compareEnhancedSilence: true, collectExcerptWordTiming: true)
            let requests = await service.wordLevelsSeen()
            let hints = await service.languageHintsSeen()
            XCTAssertEqual(requests, results.count == 1 ? [true] : [true, false])
            XCTAssertEqual(hints, Array(repeating: "en", count: results.count))
            XCTAssertEqual(decision.transcription.text, raw.text)
            XCTAssertEqual(decision.audioVariant, results.count == 1 ? .raw : .normalized)
            XCTAssertTrue(decision.transcription.words.isEmpty)
            XCTAssertNil(reading)
        }
    }

    func testFailedExcerptTimingDoesNotRetryInference() async throws {
        let service = ScriptedTranscriptionService(results: [], failure: .transcriptionFailed)
        try await service.initialize()
        do {
            _ = try await AudioTranscriptionRetryPipeline.transcribeBestWithExcerptReading(
                audioData: Self.pcmSine(duration: 1, sampleRate: 16_000, amplitude: 0.04),
                sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: nil, profile: .liveFirstPass, collectExcerptWordTiming: true)
            XCTFail("Expected the original decoder failure")
        } catch TranscriptionError.transcriptionFailed {}
        let requests = await service.wordLevelsSeen()
        let hints = await service.languageHintsSeen()
        let prompts = await service.initialPromptsSeen()
        XCTAssertEqual(requests, [true])
        XCTAssertEqual(hints, ["en"])
        XCTAssertEqual(prompts, [nil])
    }

    func testExhaustiveRepairRetainsExplicitContextPrompt() async throws {
        let service = ScriptedTranscriptionService(
            results: [Self.result("repaired speech uses its explicit neighboring context")]
        )
        try await service.initialize()

        _ = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.02),
            sampleRate: 16_000,
            channels: 1,
            transcriptionService: service,
            wordLevel: true,
            initialPrompt: "trusted neighboring transcript",
            profile: .exhaustiveRepair
        )

        let prompts = await service.initialPromptsSeen()
        XCTAssertEqual(prompts.first ?? nil, "trusted neighboring transcript")
    }

    func testMixedCaptionNeverSettlesAFirstPassOrOutranksAReadableReply() async throws {
        for text in [
            "[noise] Please check the document tomorrow morning.",
            "We have to review the draft. [applause]",
            "(We sent Isabelle the final report.)"
        ] {
            let mixed = Self.result(text)
            let service = ScriptedTranscriptionService(results: [mixed, Self.result("Not approved.")])
            try await service.initialize()
            let audio = Self.pcmSine(duration: 1, sampleRate: 16_000, amplitude: 0.02)
            let first = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: audio, sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: nil, profile: .liveFirstPass)
            XCTAssertEqual(first.transcription.text, text)
            XCTAssertEqual(first.attempts, 1)
            XCTAssertEqual(first.status, .needsReview)
            XCTAssertTrue(AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(first))
            let repaired = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: audio, sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: nil, profile: .deferredFirstPassRepair, retainedFirstPass: mixed)
            XCTAssertEqual(repaired.transcription.text, "Not approved.")
            XCTAssertEqual(repaired.attempts, 1)
        }
    }

    func testLiveFirstPassKeepsCaptionForReviewAndLeavesEnhancementToRepair() async throws {
        let caption = DetailedTranscriptionResult(
            text: "(fire crackling)",
            words: [],
            language: "en",
            duration: 1.0
        )
        let readable = Self.result("this is the live transcript we should show")
        let service = ScriptedTranscriptionService(results: [caption, readable])
        try await service.initialize()

        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
            audioData: Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.02),
            sampleRate: 16_000,
            channels: 1,
            transcriptionService: service,
            wordLevel: true,
            initialPrompt: nil,
            profile: .liveFirstPass
        )

        XCTAssertEqual(decision.transcription.text, caption.text)
        XCTAssertEqual(decision.status, .probableJunk)
        XCTAssertEqual(decision.attempts, 1)
        XCTAssertTrue(decision.shouldStoreText)
    }

    func testDeferredRepairPrefersShortReadableSpeechToLongRetainedJunk() async throws {
        let junk = Self.result("Thanks for watching. " + String(repeating: "Keep these unrelated caption words. ", count: 12))
        for text in ["The invoice is paid.", "Paid."] {
            let service = ScriptedTranscriptionService(results: [Self.result(text)])
            try await service.initialize()
            let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: Self.pcmSine(duration: 1, sampleRate: 16_000, amplitude: 0.02),
                sampleRate: 16_000, channels: 1, transcriptionService: service,
                wordLevel: false, initialPrompt: nil, profile: .deferredFirstPassRepair,
                retainedFirstPass: junk)
            XCTAssertEqual(decision.transcription.text, text, "Junk length must not outrank readable speech")
            XCTAssertEqual(decision.audioVariant, .normalized)
            XCTAssertEqual(decision.attempts, 1)
        }
    }

    func testSentenceSegmenterKeepsTextWhenWordTimingsAreMissing() {
        let sentences = SentenceSegmenter.segment(
            words: [],
            fullText: "これは静かな日本語のテストです",
            fallbackDuration: 3.5
        )

        XCTAssertEqual(sentences.count, 1)
        XCTAssertEqual(sentences[0].text, "これは静かな日本語のテストです")
        XCTAssertEqual(sentences[0].startTime, 0)
        XCTAssertEqual(sentences[0].endTime, 3.5)
    }

    func testWhisperDecoderPolicyDisablesInternalNoSpeechSkip() {
        XCTAssertEqual(WhisperCppTranscriptionService.recallFirstNoSpeechThreshold, 1.0)
        XCTAssertLessThanOrEqual(WhisperCppTranscriptionService.recallFirstLogprobThreshold, -10.0)
    }

    func testAutoLanguageHintUsesTranscriptionModeNotDetectionOnlyMode() {
        XCTAssertNil(WhisperCppTranscriptionService.normalizedLanguageHint(nil))
        XCTAssertNil(WhisperCppTranscriptionService.normalizedLanguageHint("auto"))
        XCTAssertEqual(WhisperCppTranscriptionService.normalizedLanguageHint(" ja "), "ja")
    }

    func testWhisperCppUsesCrashSafeCPUBackendByDefault() {
        XCTAssertFalse(WhisperCppTranscriptionService.defaultUseGPU)

        let defaultService = WhisperCppTranscriptionService(modelPath: "/tmp/nonexistent.bin")
        XCTAssertFalse(defaultService.useGPU)

        let explicitGPUService = WhisperCppTranscriptionService(
            modelPath: "/tmp/nonexistent.bin",
            useGPU: true
        )
        XCTAssertTrue(explicitGPUService.useGPU)
    }

    private static func result(_ text: String, architecture: WhisperModelArchitecture? = nil) -> DetailedTranscriptionResult {
        let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let words = parts.enumerated().map { index, word in
            let start = Double(index) * 0.1
            return TranscriptionWord(word: word, start: start, end: start + 0.08, confidence: 0.85)
        }
        return DetailedTranscriptionResult(text: text, words: words, language: "en",
            duration: Double(parts.count) * 0.1, whisperArchitecture: architecture)
    }

    private static func pcmSine(duration: TimeInterval, sampleRate: Int, amplitude: Double) -> Data {
        let totalSamples = Int(duration * Double(sampleRate))
        var samples: [Int16] = []
        samples.reserveCapacity(totalSamples)

        for index in 0..<totalSamples {
            let wave = sin(2.0 * Double.pi * 220.0 * Double(index) / Double(sampleRate))
            samples.append(Int16(max(-1.0, min(1.0, wave * amplitude)) * 32767.0))
        }

        return Data(bytes: samples, count: samples.count * MemoryLayout<Int16>.size)
    }
}

private actor ScriptedTranscriptionService: TranscriptionProtocol {
    private var isInitialized = false
    private var results: [DetailedTranscriptionResult]
    private var callIndex = 0
    private var languageHints: [String] = []
    private var initialPrompts: [String?] = []
    private var wordLevels: [Bool] = []
    private let honorsWordLevel: Bool
    private let failure: TranscriptionError?

    init(results: [DetailedTranscriptionResult], honorsWordLevel: Bool = false, failure: TranscriptionError? = nil) {
        self.results = results
        self.honorsWordLevel = honorsWordLevel
        self.failure = failure
    }

    func initialize() async throws {
        isInitialized = true
    }

    func cleanup() {
        isInitialized = false
    }

    func transcribe(_ audioData: Data) async throws -> TranscriptionResult {
        let detailed = try await transcribeWithTimestamps(audioData, wordLevel: false, initialPrompt: nil)
        return TranscriptionResult(
            text: detailed.text,
            confidence: 0.8,
            language: detailed.language,
            duration: detailed.duration
        )
    }

    func transcribeWithTimestamps(
        _ audioData: Data,
        wordLevel: Bool,
        initialPrompt: String?
    ) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(
            audioData,
            wordLevel: wordLevel,
            initialPrompt: initialPrompt,
            languageHint: nil
        )
    }

    func transcribeWithTimestamps(
        _ audioData: Data,
        wordLevel: Bool,
        initialPrompt: String?,
        languageHint: String?
    ) async throws -> DetailedTranscriptionResult {
        guard isInitialized else {
            throw TranscriptionError.notInitialized
        }
        languageHints.append(languageHint ?? "nil")
        initialPrompts.append(initialPrompt)
        wordLevels.append(wordLevel)
        if let failure { throw failure }
        let result = results[min(callIndex, results.count - 1)]
        callIndex += 1
        if wordLevel || !honorsWordLevel { return result }
        return .init(text: result.text, words: [], language: result.language,
                     duration: result.duration, whisperArchitecture: result.whisperArchitecture)
    }

    func languageHintsSeen() -> [String] {
        languageHints
    }

    func initialPromptsSeen() -> [String?] {
        initialPrompts
    }

    func wordLevelsSeen() -> [Bool] {
        wordLevels
    }
}
