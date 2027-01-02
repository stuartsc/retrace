import AVFoundation
import CWhisper
import CryptoKit
import Database
import Darwin
import Foundation
import XCTest
import Shared
@testable import Processing
@testable import Storage

final class WhisperModelResidencyTests: XCTestCase {
    func testUnpromptedSmallSpeechRequiresPlainEnglishAndMeasuredSpeechInEverySegment() {
        func qualifies(_ probabilities: [Float?], text: String = "Bring the folder.", language: String? = "en") -> Bool {
            WhisperCppTranscriptionService.hasPlainEnglishSpeech(
                text: text, language: language, segmentCount: Int32(probabilities.count)
            ) { probabilities[Int($0)] }
        }

        XCTAssertTrue(qualifies([0]))
        XCTAssertTrue(qualifies([0.2, Float(0.6).nextDown]))
        let invalidProbabilities: [Float?] = [nil, .nan, .infinity, -.infinity, -0.1, 0.6, 0.9, 1, 2]
        for invalid in invalidProbabilities {
            XCTAssertFalse(qualifies([0.1, invalid]))
        }
        XCTAssertFalse(qualifies([]))
        let otherLanguages: [String?] = [nil, "", "unknown", "fr"]
        for language in otherLanguages {
            XCTAssertFalse(qualifies([0.1], language: language))
        }
        for text in ["", "   ", "...", "♪", "[Music]", "[Applause] Bring the folder.",
                     "(Bring the folder.)", "Thanks for watching."] {
            XCTAssertFalse(qualifies([0.1], text: text), text)
        }
    }

    func testManuallyConstructedSmallResultHasNoNativeSpeechReceipt() {
        let result = DetailedTranscriptionResult(
            text: "Bring the folder.", words: [], language: "en", whisperArchitecture: .small
        )
        XCTAssertFalse(result.hasUnpromptedSmallSpeech)
    }

    func testRecallFirstDecodingPreservesNativeRepetitionFallback() {
        for strategy in [WHISPER_SAMPLING_GREEDY, WHISPER_SAMPLING_BEAM_SEARCH] {
            let defaults = whisper_full_default_params(strategy)
            var params = defaults
            WhisperCppTranscriptionService.configureRecallFirstDecoding(&params)

            // whisper.cpp computes entropy over the last 32 tokens.
            // A threshold above ln(32) rejects every sequence subject to this check.
            XCTAssertEqual(params.entropy_thold, defaults.entropy_thold)
            XCTAssertGreaterThan(params.entropy_thold, 0)
            XCTAssertLessThan(params.entropy_thold, log(Float(32)))
            XCTAssertGreaterThan(params.temperature_inc, 0)
            XCTAssertLessThanOrEqual(params.temperature + params.temperature_inc, 1)

            // Recall-first decoding leaves silence decisions to the outer audio pipeline.
            XCTAssertEqual(params.no_speech_thold, 1.0)
            XCTAssertEqual(params.logprob_thold, -10.0)
        }
    }

    func testOnlyShortTinyPreviewAvoidsRepeatedTemperatureRetries() {
        typealias Service = WhisperCppTranscriptionService
        func configuration(frames: Int, width: Int32 = 384) -> whisper_full_params {
            var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            Service.configureRecallFirstDecoding(&params)
            Service.configurePreview(&params, sampleCount: frames, modelContext: 1_500, audioLayers: 4, audioWidth: width)
            return params
        }
        for frames in [9_600, 19_200, 80_000] {
            let preview = configuration(frames: frames)
            XCTAssertEqual(preview.audio_ctx, 352)
            XCTAssertEqual(preview.temperature_inc, 0)
            XCTAssertEqual(preview.no_speech_thold, Service.recallFirstNoSpeechThreshold)
            XCTAssertEqual(preview.logprob_thold, Service.recallFirstLogprobThreshold)
        }
        var ordinary = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        Service.configureRecallFirstDecoding(&ordinary)
        XCTAssertGreaterThan(ordinary.temperature_inc, 0)
        for other in [configuration(frames: 80_001), configuration(frames: 19_200, width: 768)] {
            XCTAssertEqual(other.temperature_inc, ordinary.temperature_inc)
            XCTAssertEqual(other.audio_ctx, ordinary.audio_ctx)
        }
    }

    func testShortCPUPreviewIncludesAllSamplesAndRetainsPaddingOnTheTestedModelOnly() {
        func context(_ count: Int, width: Int32 = 384, layers: Int32 = 4, capacity: Int32 = 1_500) -> Int32 {
            WhisperCppTranscriptionService.previewAudioContext(sampleCount: count, modelContext: capacity,
                audioLayers: layers, audioWidth: width)
        }
        for count in [1, 319, 320, 321, 9_600, 19_201, 25_600, 63_877, 79_999, 80_000] {
            XCTAssertEqual(context(count), 352)
            XCTAssertGreaterThanOrEqual(Int(context(count)) * 320, count + 32_000)
        }
        for unsupported in [Int.min, 0, 80_001, 240_000, Int.max] {
            XCTAssertEqual(context(unsupported), 0)
        }
        XCTAssertEqual(context(19_200, width: 768), 0)
        XCTAssertEqual(context(19_200, layers: 12), 0)
        XCTAssertEqual(context(19_200, capacity: 256), 0)
    }

    #if DEBUG
    func testUnavailableMetalStopsBeforeLoadingTheModel() async throws {
        let modelPath = Self.missingModelPath()
        let service = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: true,
            modelResidency: .onDemand(idleTimeout: .seconds(1)))
        await service.setMetalBackendProbeForTesting { false }

        do {
            _ = try await service.transcribe(Data(repeating: 0, count: 32_000))
            XCTFail("An unavailable Metal backend must stop before GPU model load")
        } catch let error as TranscriptionError {
            XCTAssertTrue(WhisperCppTranscriptionService.isMetalUnavailable(error))
        }
    }

    func testCPUModelLoadsWithoutCheckingMetal() async throws {
        let modelPath = Self.missingModelPath()
        let service = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: false)
        await service.setMetalBackendProbeForTesting {
            XCTFail("CPU model loading must not probe Metal")
            return false
        }

        do {
            try await service.initialize()
            XCTFail("The missing CPU model must fail to load")
        } catch TranscriptionError.modelLoadFailed(let message) {
            XCTAssertTrue(message.contains(modelPath))
            XCTAssertFalse(WhisperCppTranscriptionService.isMetalUnavailable(.modelLoadFailed(message)))
        }
    }

    func testMetalProbeRechecksPermitBeforeLoadingTheModel() async throws {
        let service = WhisperCppTranscriptionService(modelPath: Self.missingModelPath(), useGPU: true)
        let permit = BackgroundProcessingPermit(threadCount: 2)
        await service.setMetalBackendProbeForTesting {
            permit.cancellation.cancel()
            return true
        }

        do {
            try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await service.initialize()
            }
            XCTFail("A permit revoked during the Metal probe must stop model loading")
        } catch is CancellationError {}
    }

    func testReviewWithoutAReadyModelDoesNotSpendRecognition() async throws {
        let service = WhisperCppTranscriptionService(modelPath: Self.missingModelPath(), useGPU: false)
        var dispatch = AutomaticReviewDispatch.noRequest
        do {
            _ = try await LocalAudioRefinementDecode.run(
                .init(data: Data(repeating: 0, count: 32_000), sampleRate: 16_000, duration: 1),
                service: service, prompt: nil, dispatch: &dispatch)
            XCTFail("An uninitialised resident recogniser must refuse the request")
        } catch TranscriptionError.notInitialized {}
        XCTAssertEqual(dispatch, .unavailable)
    }

    func testReviewRevokedAtNativeSubmissionCountsOnlyThatRequest() async throws {
        let modelPath = try Self.requiredEnvironment("RETRACE_WHISPER_WORD_TEST_MODEL_PATH")
        let fixtureURL = try XCTUnwrap(Bundle.module.url(forResource: "authored", withExtension: "wav",
            subdirectory: "WhisperTimedWords"))
        let fixture = try Self.readAuthoredPCM(at: fixtureURL.path)
        let service = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: false)
        try await service.initialize()
        addTeardownBlock { await service.cleanup() }
        let permit = BackgroundProcessingPermit(threadCount: 2)
        await service.setNativeInferenceStartedForTesting { permit.cancellation.cancel() }
        var dispatch = AutomaticReviewDispatch.noRequest
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await LocalAudioRefinementDecode.run(
                    .init(data: fixture.pcm, sampleRate: 16_000, duration: Double(fixture.pcm.count) / 32_000),
                    service: service, prompt: nil, dispatch: &dispatch)
            }
            XCTFail("Revoked recognition cannot produce a revision")
        } catch is CancellationError {}
        XCTAssertTrue(permit.cancellation.isCancelled)
        XCTAssertEqual(dispatch, .submitted)
    }

    func testReviewRevokedWhileCheckingPowerDoesNotEnterWhisperOrSpendTheTurn() async throws {
        let path = try Self.requiredEnvironment("RETRACE_WHISPER_WORD_TEST_MODEL_PATH")
        let audio = try Self.authoredReviewAudio()
        for trial in [false, true] {
            let service = WhisperCppTranscriptionService(modelPath: path, useGPU: false, reviewEncoder: trial ? .trial : .stock)
            try await service.initialize()
            for closeScheduler in [true, false] {
                let grant = NativeMutationFence()
                let permit = BackgroundProcessingPermit(threadCount: 1)
                await service.setNativeInferenceStartedForTesting {
                    XCTFail("Revocation during admission must stop before the native call")
                    permit.cancellation.cancel()
                }
                var dispatch = AutomaticReviewDispatch.noRequest
                do {
                    _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                        try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(grant) {
                            try await LocalAudioRefinementDecode.run(audio, service: service,
                                prompt: nil, dispatch: &dispatch, automatic: true) {
                                if closeScheduler { grant.closeAdmission() }
                                else { permit.cancellation.cancel() }
                                return true
                            }
                        }
                    }
                    XCTFail("Expired review must not produce a result")
                } catch is CancellationError {}
                XCTAssertEqual(dispatch, .interrupted)
            }
            await service.cleanup()
        }
    }

    func testAutomaticReviewEncoderReuseTrialMatchesDefaultCPUResults() async throws {
        let modelPath = try Self.requiredEnvironment("RETRACE_WHISPER_WORD_TEST_MODEL_PATH")
        let audio = try Self.authoredReviewAudio()
        let prompt = "The blue proposal and the green proposal."
        // whisper.cpp's fallback sampler is stateful. Compare identical
        // request sequences, including each warmed call, across two contexts.
        // Even the shipped decoder can change scores between calls 1 and 2.
        func sequence(trial: Bool) async throws -> [DetailedTranscriptionResult] {
            let service = WhisperCppTranscriptionService(modelPath: modelPath, samplingStrategy: .beamSearch(beamSize: 5),
                useGPU: false, reviewEncoder: trial ? .trial : .stock)
            try await service.initialize()
            addTeardownBlock { await service.cleanup() }
            let automaticSubmission = await observeReviewEncoderSubmission(service,
                expectedReuse: trial && Self.expectsReviewEncoderReuse)
            let automatic = try await runAuthoredReview(audio, service: service, prompt: prompt)
            await fulfillment(of: [automaticSubmission], timeout: 1)

            let explicitSubmission = await observeReviewEncoderSubmission(service, expectedReuse: false)
            let explicit = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                try await runAuthoredReview(audio, service: service, prompt: prompt)
            }
            await fulfillment(of: [explicitSubmission], timeout: 1)

            let noScheduler = await observeReviewEncoderSubmission(service, expectedReuse: false)
            let unowned = try await runAuthoredReview(audio, service: service, prompt: prompt, admission: nil)
            await fulfillment(of: [noScheduler], timeout: 1)

            let manualSubmission = await observeReviewEncoderSubmission(service, expectedReuse: false)
            let manual = try await runAuthoredReview(audio, service: service, prompt: prompt, automatic: false)
            await fulfillment(of: [manualSubmission], timeout: 1)

            let warmedSubmission = await observeReviewEncoderSubmission(service,
                expectedReuse: trial && Self.expectsReviewEncoderReuse)
            let warmed = try await runAuthoredReview(audio, service: service, prompt: nil)
            await fulfillment(of: [warmedSubmission], timeout: 1)
            await service.cleanup()
            return [automatic, explicit, unowned, manual, warmed]
        }

        let baseline = try await sequence(trial: false)
        let trial = try await sequence(trial: true)
        XCTAssertEqual(baseline.count, 5)
        XCTAssertEqual(trial.count, baseline.count)
        // The fixture must exercise measured timing. Some recognisers can
        // withhold it on later calls, which must still match exactly.
        XCTAssertTrue(try XCTUnwrap(baseline.first).words.contains { $0.confidence != nil })
        for (observed, reference) in zip(trial, baseline) {
            XCTAssertFalse(reference.text.isEmpty)
            assertExactReviewResult(observed, matches: reference)
        }
    }

    func testAutomaticReviewEncoderReuseTrialCancelsAfterSubmissionAndKeepsModelUsable() async throws {
        let modelPath = try Self.requiredEnvironment("RETRACE_WHISPER_WORD_TEST_MODEL_PATH")
        let audio = try Self.authoredReviewAudio()
        // A cancelled submission must leave the next two reads identical
        // to the corresponding cold and warm reads of an untouched decoder.
        let stock = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: false)
        try await stock.initialize()
        addTeardownBlock { await stock.cleanup() }
        let cold = try await BackgroundProcessingContext.$permit.withValue(.init(threadCount: 2)) {
            try await stock.transcribeWithTimestamps(audio.data, wordLevel: true, initialPrompt: nil, languageHint: nil)
        }
        let warm = try await runAuthoredReview(audio, service: stock, prompt: nil)
        await stock.cleanup()

        let trial = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: false, reviewEncoder: .trial)
        try await trial.initialize()
        addTeardownBlock { await trial.cleanup() }

        let revoked = NativeMutationFence()
        revoked.closeAdmission()
        await trial.setReviewEncoderReuseProbeForTesting { _ in XCTFail("An expired scheduler grant must not start inference") }
        var rejected = AutomaticReviewDispatch.noRequest
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(.init(threadCount: 2)) {
                try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(revoked) {
                    try await LocalAudioRefinementDecode.run(audio, service: trial, prompt: nil,
                        dispatch: &rejected, automatic: true)
                }
            }
            XCTFail("Expected the expired scheduler grant to stop this request")
        } catch is CancellationError {}
        XCTAssertEqual(rejected, .interrupted)

        let permit = BackgroundProcessingPermit(threadCount: 2)
        let cancelledSubmission = await observeReviewEncoderSubmission(trial, expectedReuse: Self.expectsReviewEncoderReuse) {
            permit.cancellation.cancel()
        }
        var dispatch = AutomaticReviewDispatch.noRequest
        let started = ContinuousClock.now
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(NativeMutationFence()) {
                    try await LocalAudioRefinementDecode.run(audio, service: trial, prompt: nil,
                        dispatch: &dispatch, automatic: true)
                }
            }
            XCTFail("A revoked review must yield no transcription")
        } catch is CancellationError {}
        XCTAssertLessThan(started.duration(to: .now), .seconds(5), "A permit revoked at submission must yield promptly")
        await fulfillment(of: [cancelledSubmission], timeout: 1)
        XCTAssertTrue(permit.cancellation.isCancelled)
        XCTAssertEqual(dispatch, .submitted)

        let ordinarySubmission = await observeReviewEncoderSubmission(trial, expectedReuse: false)
        let ordinary = try await BackgroundProcessingContext.$permit.withValue(.init(threadCount: 2)) {
            try await trial.transcribeWithTimestamps(audio.data, wordLevel: true, initialPrompt: nil, languageHint: nil)
        }
        await fulfillment(of: [ordinarySubmission], timeout: 1)
        XCTAssertFalse(ordinary.text.isEmpty)

        let retrySubmission = await observeReviewEncoderSubmission(trial, expectedReuse: Self.expectsReviewEncoderReuse)
        let retry = try await runAuthoredReview(audio, service: trial, prompt: nil)
        await fulfillment(of: [retrySubmission], timeout: 1)
        XCTAssertFalse(retry.text.isEmpty)
        assertExactReviewResult(ordinary, matches: cold)
        assertExactReviewResult(retry, matches: warm)
    }

    private static var expectsReviewEncoderReuse: Bool {
        ProcessInfo.processInfo.environment["RETRACE_EXPECT_REVIEW_ENCODER_REUSE"] == "1"
    }

    private static func authoredReviewAudio() throws -> AudioFileDecoder.DecodedAudio {
        let fixtureURL = try XCTUnwrap(Bundle.module.url(forResource: "authored", withExtension: "wav",
            subdirectory: "WhisperTimedWords"))
        let fixture = try readAuthoredPCM(at: fixtureURL.path)
        return .init(data: fixture.pcm, sampleRate: 16_000, duration: Double(fixture.frames) / 16_000)
    }

    private func observeReviewEncoderSubmission(_ service: WhisperCppTranscriptionService, expectedReuse: Bool,
                                                onSubmission: @escaping @Sendable () -> Void = {}) async -> XCTestExpectation {
        let submitted = expectation(description: "Native submission with review encoder reuse = \(expectedReuse)")
        submitted.assertForOverFulfill = true
        await service.setReviewEncoderReuseProbeForTesting { actualReuse in
            XCTAssertEqual(actualReuse, expectedReuse)
            onSubmission()
            submitted.fulfill()
        }
        return submitted
    }

    private func runAuthoredReview(_ audio: AudioFileDecoder.DecodedAudio, service: WhisperCppTranscriptionService,
                                   prompt: String?, automatic: Bool = true,
                                   admission: NativeMutationFence? = NativeMutationFence()) async throws -> DetailedTranscriptionResult {
        var dispatch = AutomaticReviewDispatch.noRequest
        let result = try await BackgroundProcessingContext.$permit.withValue(.init(threadCount: 2)) {
            try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(admission) {
                try await LocalAudioRefinementDecode.run(audio, service: service, prompt: prompt,
                    dispatch: &dispatch, automatic: automatic)
            }
        }
        XCTAssertEqual(dispatch, .submitted)
        return result.transcription
    }

    private func assertExactReviewResult(_ result: DetailedTranscriptionResult, matches baseline: DetailedTranscriptionResult,
                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.text, baseline.text, file: file, line: line)
        XCTAssertEqual(result.language, baseline.language, file: file, line: line)
        XCTAssertEqual(result.duration, baseline.duration, file: file, line: line)
        XCTAssertEqual(result.wordTimingCoverage, baseline.wordTimingCoverage, file: file, line: line)
        XCTAssertEqual(result.words.map(\.word), baseline.words.map(\.word), file: file, line: line)
        XCTAssertEqual(result.words.map(\.start), baseline.words.map(\.start), file: file, line: line)
        XCTAssertEqual(result.words.map(\.end), baseline.words.map(\.end), file: file, line: line)
        XCTAssertEqual(result.words.map(\.confidence), baseline.words.map(\.confidence), file: file, line: line)
    }

    func testNativePermitRevocationJoinsInferenceAndModelRemainsUsable() async throws {
        try await assertNativePermitRevocation(languageHint: "en")
    }

    func testNativeAutomaticLanguageDetectionHonoursPermitRevocation() async throws {
        try await assertNativePermitRevocation(languageHint: nil)
    }

    private func assertNativePermitRevocation(languageHint: String?) async throws {
        let modelPath = try Self.requiredEnvironment("RETRACE_WHISPER_WORD_TEST_MODEL_PATH")
        let fixtureURL = try XCTUnwrap(Bundle.module.url(forResource: "authored", withExtension: "wav",
            subdirectory: "WhisperTimedWords"))
        let fixture = try Self.readAuthoredPCM(at: fixtureURL.path)
        let service = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: false)
        try await service.initialize()
        addTeardownBlock { await service.cleanup() }
        let entered = expectation(description: "Native cancellation handler installed")
        await service.setNativeInferenceStartedForTesting { entered.fulfill() }
        var longerInput = Data()
        for _ in 0..<3 { longerInput.append(fixture.pcm) }
        let input = longerInput
        let permit = BackgroundProcessingPermit(threadCount: 2)
        let inference = Task.detached(priority: .utility) {
            try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await service.transcribeWithTimestamps(input, wordLevel: true, initialPrompt: nil, languageHint: languageHint)
            }
        }
        await fulfillment(of: [entered], timeout: 30)
        // This gives whisper_full an opportunity to enter; exact internal phase is not observed.
        try await Task.sleep(for: .milliseconds(100), clock: .continuous)
        let start = ContinuousClock.now
        permit.cancellation.cancel()
        do {
            _ = try await inference.value
            XCTFail("Revoked native inference must not return usable text")
        } catch is CancellationError {}
        let elapsed = start.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        XCTAssertLessThan(seconds, 5, "Native inference must yield promptly to foreground use")
        await service.setNativeInferenceStartedForTesting(nil)
        let result = try await service.transcribeWithTimestamps(fixture.pcm, wordLevel: false,
            initialPrompt: nil, languageHint: "en")
        XCTAssertFalse(result.text.isEmpty, "Cancellation must leave the native context reusable")
        print("WHISPER_NATIVE_CANCELLATION language=\(languageHint ?? "automatic") join_seconds=\(seconds) reused_model_nonempty=\(!result.text.isEmpty)")
    }
    #endif

    func testCancelledCallerDoesNotLoadOnDemandModel() async {
        let service = WhisperCppTranscriptionService(modelPath: Self.missingModelPath(),
            modelResidency: .onDemand(idleTimeout: .seconds(1)))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await service.transcribe(Data(repeating: 0, count: 32_000))
                XCTFail("Cancelled work must not enter the native model")
            } catch is CancellationError {
            } catch { XCTFail("Expected cancellation before model loading, got \(error)") }
        }
        await task.value
    }

    /// Opt-in real inference on the reviewed, authored (never recorded) fixture.
    /// A complete alignment must cover the full hypothesis. Some models can put
    /// contextual text outside the recording and must report partial coverage.
    func testTimedWordsCoverReturnedTextOnExplicitAuthoredAudio() async throws {
        let modelPath = try Self.requiredEnvironment("RETRACE_WHISPER_WORD_TEST_MODEL_PATH")
        let (audio, reference) = try await Task.detached(priority: .utility) {
            let audioURL = try XCTUnwrap(Bundle.module.url(
                forResource: "authored", withExtension: "wav", subdirectory: "WhisperTimedWords"
            ), "The reviewed authored audio must be bundled with ProcessingTests")
            let referenceURL = try XCTUnwrap(Bundle.module.url(
                forResource: "reference", withExtension: "txt", subdirectory: "WhisperTimedWords"
            ), "The authored reference must be bundled with ProcessingTests")
            guard (try referenceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 4_096 else {
                throw AuthoredAudioFailure.invalidReference
            }
            return (try Self.readAuthoredPCM(at: audioURL.path), try String(contentsOf: referenceURL, encoding: .utf8))
        }.value
        XCTAssertEqual(audio.frames, 171_707, "This opt-in case uses the reviewed 10.73-second authored fixture")
        XCTAssertEqual(audio.pcm.count, audio.frames * MemoryLayout<Int16>.size)
        let pcmHash = SHA256.hash(data: audio.pcm).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(pcmHash, "b1295d561ac7a320eec47d9f5e5ccb58ed4e1e20f52dc3119b445f1d88952b41",
                       "Short AVAudioFile reads must be drained before inference")

        let concreteService = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: false)
        let service: any TranscriptionProtocol = concreteService
        addTeardownBlock { await service.cleanup() }
        try await service.initialize()
        let result = try await service.transcribeWithTimestamps(
            audio.pcm, wordLevel: true, initialPrompt: nil, languageHint: nil
        )
        XCTAssertFalse(result.hasUnpromptedSmallSpeech, "Automatic language detection cannot produce the receipt")
        if let expected = ProcessInfo.processInfo.environment["RETRACE_WHISPER_WORD_TEST_TIMESTAMP_COVERAGE"] {
            XCTAssertEqual(result.wordTimingCoverage, try XCTUnwrap(TranscriptionWordTimingCoverage(rawValue: expected)))
        }
        try Self.assertTimedWordCoverage(result, audio: audio, reference: reference, pcmHash: pcmHash, entryPoint: "timestamps")
        // The contextual entry point is not part of TranscriptionProtocol. Use
        // the same initialized CPU service, without loading a second model.
        let contextual = try await concreteService.transcribeWithContext(
            audio.pcm, wordLevel: true, initialPrompt: "The blue proposal and the green proposal."
        )
        XCTAssertFalse(contextual.hasUnpromptedSmallSpeech, "Prompted decoding cannot produce the receipt")
        if let expected = ProcessInfo.processInfo.environment["RETRACE_WHISPER_WORD_TEST_CONTEXT_COVERAGE"] {
            let coverage = try XCTUnwrap(TranscriptionWordTimingCoverage(rawValue: expected))
            XCTAssertEqual(contextual.wordTimingCoverage, coverage)
        }
        try Self.assertTimedWordCoverage(contextual, audio: audio, reference: reference, pcmHash: pcmHash, entryPoint: "context")
    }

    private static func assertTimedWordCoverage(_ result: DetailedTranscriptionResult, audio: AuthoredPCM,
                                               reference: String, pcmHash: String, entryPoint: String) throws {
        let textWords = Self.normalizedWords(result.text)
        let timedWords = result.words.flatMap { Self.normalizedWords($0.word) }
        let referenceWords = Self.normalizedWords(reference)
        XCTAssertFalse(referenceWords.isEmpty)
        XCTAssertGreaterThanOrEqual(Set(textWords).intersection(referenceWords).count, max(1, Set(referenceWords).count / 2),
                                    "The authored reference establishes a meaningful decode, not exact recognition accuracy")
        XCTAssertEqual(try XCTUnwrap(result.duration), Double(audio.frames) / 16_000, accuracy: 0.0001)

        // This receipt contains only explicitly supplied authored fixture content.
        // Run the opt-in case with the documented live-log write denial.
        let report: [String: Any] = [
            "fixture_kind": "authored_TTS_not_human_recording",
            "backend": "cpu", "entry_point": entryPoint, "frames": audio.frames, "read_calls": audio.readCalls,
            "word_timing_coverage": result.wordTimingCoverage.rawValue,
            "pcm_sha256": pcmHash, "reference_words": referenceWords,
            "full_text_words": textWords, "timed_words": timedWords,
            "spans": result.words.map { ["word": $0.word, "start": $0.start, "end": $0.end] as [String: Any] }
        ]
        let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        print("WHISPER_TIMED_WORD_REGRESSION " + String(decoding: json, as: UTF8.self))
        fflush(stdout)
        switch result.wordTimingCoverage {
        case .complete:
            XCTAssertEqual(timedWords, textWords, "\(entryPoint): Complete alignment includes every lexical word and segment tail")
        case .partial:
            XCTAssertFalse(timedWords.isEmpty)
            XCTAssertLessThan(timedWords.count, textWords.count)
            var remaining = textWords[...]
            for word in timedWords {
                guard let index = remaining.firstIndex(of: word) else {
                    return XCTFail("A supported word was missing or reordered in the full recording text")
                }
                remaining = remaining[remaining.index(after: index)...]
            }
        case .unavailable:
            XCTFail("The reviewed authored fixture has at least one supported native segment")
        }
        for word in result.words {
            XCTAssertTrue(word.start.isFinite && word.end.isFinite)
            XCTAssertGreaterThanOrEqual(word.start, 0)
            XCTAssertGreaterThan(word.end, word.start)
            XCTAssertLessThanOrEqual(word.end, Double(audio.frames) / 16_000)
        }
        for (previous, next) in zip(result.words, result.words.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next.start, previous.start)
            XCTAssertGreaterThanOrEqual(next.end, previous.end)
        }
    }

    func testNativeSegmentKeepsAbsoluteWordEndsPausesAndRepeatWords() throws {
        typealias Token = WhisperCppTranscriptionService.WordToken
        let words = try XCTUnwrap(WhisperCppTranscriptionService.timedWords(text: "Yes yes, agreed.", tokens: [
            Token(text: " Yes", start: 404, end: 430, confidence: 0.9),
            Token(text: " yes", start: 450, end: 469, confidence: 0.8),
            Token(text: ",", start: 469, end: 472, confidence: 0.7),
            Token(text: " agreed", start: 504, end: 561, confidence: 0.6),
            Token(text: ".", start: 561, end: 561, confidence: 0.5)
        ], start: 403, end: 575, after: 395, limit: 1_073))
        XCTAssertEqual(words.map(\.word), ["Yes", "yes,", "agreed."])
        XCTAssertEqual(words.map(\.start), [4.04, 4.50, 5.04])
        XCTAssertEqual(words.map(\.end), [4.30, 4.72, 5.61])
        XCTAssertEqual(words.map(\.confidence), [0.9, 0.8, 0.6])
    }

    func testWordTrustCannotComeFromAPeriodOrTheLastPieceOfAWrongWord() throws {
        typealias Token = WhisperCppTranscriptionService.WordToken
        for leading in [0.18, Double.nan, -1, 1.5] {
            let words = try XCTUnwrap(WhisperCppTranscriptionService.timedWords(
                text: "refraction. next", tokens: [
                    Token(text: " ref", start: 0, end: 6, confidence: leading),
                    Token(text: "raction", start: 6, end: 36, confidence: 0.98),
                    Token(text: ".", start: 36, end: 36, confidence: 0.99),
                    Token(text: " next", start: 37, end: 60, confidence: 0.91)
                ], start: 0, end: 60, after: 0, limit: 60))
            XCTAssertEqual(words.map(\.confidence), [(0...1).contains(leading) ? leading : nil, 0.91])
        }
    }

    func testNativeLastFrameKeepsOnlyTimesInsideTheRecording() {
        typealias Token = WhisperCppTranscriptionService.WordToken
        // Real final frame boundaries from public speech, with invented words.
        for (samples, segmentEnd, wordEnd) in [(43_040, 270, 268), (100_006, 626, 625), (56_785, 356, 354)] {
            let last = Int64(wordEnd)
            let words = WhisperCppTranscriptionService.timedWords(text: "Two notes.", tokens: [
                Token(text: " Two", start: 0, end: 22, confidence: 0.8),
                Token(text: " notes", start: 30, end: last, confidence: 0.9),
                Token(text: ".", start: last, end: last, confidence: 0.95)
            ], start: 0, end: Int64(segmentEnd), after: 0, limit: Int64(samples / 160), finalSampleCount: samples)
            XCTAssertEqual(words?.map(\.word), ["Two", "notes."], "Lost timing for \(samples) samples")
            XCTAssertEqual(words?.map(\.start), [0, 0.30])
            XCTAssertEqual(words?.map(\.end), [0.22, Double(wordEnd) / 100])
        }
    }

    func testRoundingTheLastSegmentCannotGrantTimeToAPaddedToken() {
        typealias Token = WhisperCppTranscriptionService.WordToken
        func aligned(_ samples: Int? = 43_040, limit: Int64 = 269, end: Int64 = 270,
                     wordEnd: Int64 = 268, punctuationEnd: Int64 = 268,
                     after: Int64 = 0) -> [TranscriptionWord]? {
            WhisperCppTranscriptionService.timedWords(text: "Two notes.", tokens: [
                Token(text: " Two", start: 0, end: 22, confidence: 0.8),
                Token(text: " notes", start: 30, end: wordEnd, confidence: 0.9),
                Token(text: ".", start: wordEnd, end: punctuationEnd, confidence: 0.95)
            ], start: 0, end: end, after: after, limit: limit, finalSampleCount: samples)
        }
        XCTAssertNotNil(aligned())
        XCTAssertNil(aligned(nil), "Earlier segments have no rounding allowance")
        XCTAssertNil(aligned(-1))
        XCTAssertNil(aligned(43_200), "Inconsistent sample count and recording limit")
        XCTAssertNil(aligned(42_880, limit: 268), "An exact frame has no remainder")
        XCTAssertNil(aligned(end: 271), "The next frame boundary is the only acceptable excess")
        XCTAssertNil(aligned(end: 272))
        XCTAssertNil(aligned(wordEnd: 270, punctuationEnd: 270))
        XCTAssertNil(aligned(punctuationEnd: 270), "Punctuation cannot extend a valid word past the recording")
        XCTAssertNil(aligned(after: 1), "A final segment must still follow its predecessor")
    }

    func testFinalFrameOverhangRetainsFourteenWordTimesAndFullSentenceFallback() throws {
        typealias Service = WhisperCppTranscriptionService
        typealias Token = Service.WordToken
        // Replay the decoder's sample and final-frame bounds with invented text.
        let prefix = ["The", "blue-green", "folder", "holds", "an", "older", "copy", "of", "our",
                      "quarterly", "\"notes\"", "for", "the", "budget"]
        let text = prefix.joined(separator: " ") + " meeting."
        let starts = prefix.indices.map { Int64(1_962 + $0 * 36) }
        let tokens = zip(prefix, starts).flatMap { word, start -> [Token] in
            switch word {
            case "blue-green":
                return [Token(text: " blue", start: start, end: start + 11, confidence: 0.9),
                        Token(text: "-", start: start + 11, end: start + 11, confidence: 0.99),
                        Token(text: "green", start: start + 11, end: start + 29, confidence: 0.92)]
            case "\"notes\"":
                return [Token(text: " \"", start: start, end: start, confidence: 0.99),
                        Token(text: "notes", start: start, end: start + 29, confidence: 0.9),
                        Token(text: "\"", start: start + 29, end: start + 29, confidence: 0.99)]
            default:
                return [Token(text: " " + word, start: start, end: start + 29, confidence: 0.9)]
            }
        } + [Token(text: " meeting.", start: 2_482, end: 2_506, confidence: 0.99)]
        let samples = 400_800
        let limit = Int64(samples / 160)

        XCTAssertNil(Service.timedWords(text: text, tokens: tokens, start: 1_962, end: 2_506,
                                       after: 1_962, limit: limit, finalSampleCount: samples))
        let words = try XCTUnwrap(Service.timedPrefixAtPaddedFinalFrame(
            text: text, tokens: tokens, start: 1_962, end: 2_506,
            after: 1_962, limit: limit, finalSampleCount: samples))
        XCTAssertEqual(words.count, 14)
        XCTAssertEqual(words.map(\.word), prefix)
        XCTAssertEqual(words.map(\.start), starts.map { Double($0) / 100 })
        XCTAssertEqual(words.map(\.end), starts.map { Double($0 + 29) / 100 })
        XCTAssertTrue(words.allSatisfy { $0.confidence == 0.9 })

        let coverage = TranscriptionWordTimingCoverage.comparing(text, with: words)
        XCTAssertEqual(coverage, .partial)
        let duration = Double(samples) / 16_000
        let sentences = SentenceSegmenter.segment(words: words, fullText: text, fallbackDuration: duration,
                                                  wordTimingCoverage: coverage)
        XCTAssertEqual(sentences.count, 1)
        let sentence = try XCTUnwrap(sentences.first)
        XCTAssertEqual(sentence.text, text)
        XCTAssertEqual(sentence.startTime, 0)
        XCTAssertEqual(sentence.endTime, duration)
        XCTAssertTrue(sentence.words.isEmpty)
        XCTAssertNil(sentence.confidence)
    }

    func testFinalFramePunctuationOverhangWithholdsTheEntireLastWord() throws {
        typealias Service = WhisperCppTranscriptionService
        typealias Token = Service.WordToken
        let text = "Two notes."
        let tokens = [
            Token(text: " Two", start: 0, end: 22, confidence: 0.8),
            Token(text: " no", start: 240, end: 248, confidence: 0.7),
            Token(text: "tes", start: 248, end: 268, confidence: 0.95),
            Token(text: ".", start: 268, end: 270, confidence: 0.99)
        ]
        let words = try XCTUnwrap(Service.timedPrefixAtPaddedFinalFrame(
            text: text, tokens: tokens, start: 0, end: 270, after: 0, limit: 269, finalSampleCount: 43_040))
        XCTAssertEqual(words.map(\.word), ["Two"])
        XCTAssertEqual(words.map(\.end), [0.22])
        XCTAssertEqual(TranscriptionWordTimingCoverage.comparing(text, with: words), .partial)
    }

    func testFinalFrameRecoveryRequiresTheFullTranscriptToMatchAcrossSegmentBoundaries() {
        typealias Service = WhisperCppTranscriptionService
        let tokens: [Service.WordToken] = [
            .init(text: "thing", start: 100, end: 140, confidence: 0.8),
            .init(text: " from", start: 140, end: 180, confidence: 0.8),
            .init(text: " storage.", start: 240, end: 270, confidence: 0.9)
        ]
        func recover(_ text: String, opening: String) -> [TranscriptionWord]? {
            let earlier = opening.split(separator: " ").enumerated().map { i, field in
                TranscriptionWord(word: String(field), start: Double(i) / 5, end: Double(i + 1) / 5, confidence: 0.99)
            }
            return Service.timedPrefixAtPaddedFinalFrame(
                text: "thing from storage.", tokens: tokens, start: 100, end: 270, after: 100,
                limit: 269, finalSampleCount: 43_040, earlierWords: earlier, fullText: text)
        }
        XCTAssertNil(recover("We need something from storage.", opening: "We need some"))
        XCTAssertNil(recover("Bring one thing from storage.", opening: "Bring"))
        XCTAssertNil(recover("Storage, one thing from storage.", opening: "Storage, one"))
        XCTAssertEqual(recover("Bring one thing from storage.", opening: "Bring one")?.map(\.word), ["thing", "from"])
    }

    func testFinalFrameOverhangWithholdsPrefixWhenOnlyOneMissingPlacementCannotBeProven() {
        typealias Service = WhisperCppTranscriptionService
        typealias Token = Service.WordToken
        func reject(_ reason: String, _ tokens: [Token], text: String = "Two notes.",
                    end: Int64 = 270, after: Int64 = 0, samples: Int? = 43_040) {
            XCTAssertNil(Service.timedPrefixAtPaddedFinalFrame(
                text: text, tokens: tokens, start: 0, end: end, after: after,
                limit: Int64((samples ?? 43_040) / 160), finalSampleCount: samples), reason)
        }

        let first = Token(text: " Two", start: 0, end: 22, confidence: 0.8)
        let last = Token(text: " notes.", start: 240, end: 270, confidence: 0.9)
        let valid = [first, last]
        reject("Earlier native segment", valid, samples: nil)
        reject("Exact boundary", valid, samples: 43_200)
        reject("Segment end exceeds the rounded frame", valid, end: 271)
        reject("Overlapping previous segment", valid, after: 1)
        reject("Different native text", valid, text: "Two pages.")
        reject("No prefix", [last], text: "notes.")
        reject("Disordered token range", [first, Token(text: " notes.", start: 271, end: 270, confidence: 0.9)])
        reject("Token end exceeds rounded frame", [first, Token(text: " notes.", start: 240, end: 271, confidence: 0.9)])
        reject("Final token entirely beyond the supported word range",
               [first, Token(text: " notes.", start: 269, end: 270, confidence: 0.9)])
        reject("Repeated lexical label after ignoring case and punctuation",
               [Token(text: " Notes,", start: 0, end: 22, confidence: 0.8), last], text: "Notes, notes.")
        reject("Multiple words in one token", [Token(text: " Two old", start: 0, end: 22, confidence: 0.8), last],
               text: "Two old notes.")
        reject("Extra zero-span word", [first, Token(text: " old", start: 23, end: 23, confidence: 0.9), last],
               text: "Two old notes.")
        reject("Internal token overrun",
               [first, Token(text: " notes", start: 240, end: 270, confidence: 0.9),
                Token(text: ".", start: 270, end: 270, confidence: 0.9)])
        reject("End of prefix overlaps the terminal word",
               [Token(text: " Two", start: 0, end: 241, confidence: 0.8), last])
        reject("Subword fragments introduce a false token boundary",
               [Token(text: " Tw ", start: 0, end: 10, confidence: 0.8),
                Token(text: "o", start: 10, end: 22, confidence: 0.8), last])
        reject("A whitespace token must not hide a backwards position",
               [first, Token(text: " ", start: -1, end: 10, confidence: 0.9), last])
        reject("Do not recover from overlapping subwords",
               [Token(text: " Tw", start: 0, end: 12, confidence: 0.9),
                Token(text: "o", start: 10, end: 22, confidence: 0.9), last])
        reject("Punctuation is not an independent omitted word",
               [first, Token(text: " .", start: 240, end: 270, confidence: 0.9)], text: "Two .")
    }

    func testUnsupportedSegmentOrLexicalTokenWithholdsTheWholeAlignment() {
        typealias Token = WhisperCppTranscriptionService.WordToken
        let first = Token(text: " The", start: 758, end: 855, confidence: 0.7)
        func words(_ second: Token, start: Int64 = 756, end: Int64 = 1_073, after: Int64 = 740) -> [TranscriptionWord]? {
            WhisperCppTranscriptionService.timedWords(text: "The proposal", tokens: [first, second],
                                                       start: start, end: end, after: after, limit: 1_073)
        }
        let local = Token(text: " proposal", start: 855, end: 950, confidence: 0.9)
        XCTAssertNotNil(words(local))
        XCTAssertNil(words(local, end: 2_044), "Tokens in the padded portion of a bad segment cannot be located")
        XCTAssertNil(words(local, after: 760), "An overlapping native segment must not reset absolute time")
        XCTAssertNil(words(Token(text: " proposal", start: 855, end: 1_200, confidence: 0.9)))
        XCTAssertNil(words(Token(text: " proposal", start: 870, end: 860, confidence: 0.9)))
        XCTAssertNil(words(Token(text: " proposal", start: 718, end: 940, confidence: 0.9)))
        XCTAssertNil(words(Token(text: " proposal", start: 800, end: 940, confidence: 0.9)))
        XCTAssertNil(words(Token(text: " elsewhere", start: 855, end: 940, confidence: 0.9)))
    }

    func testZeroSpanWordsLosePlacementAndUnmeasuredConfidenceStaysUnknown() throws {
        typealias Token = WhisperCppTranscriptionService.WordToken
        let timed = try XCTUnwrap(WhisperCppTranscriptionService.timedWords(text: "hold the rate", tokens: [
            Token(text: " hold", start: 3, end: 30, confidence: .nan),
            Token(text: " the", start: 31, end: 31, confidence: 0.8),
            Token(text: " rate", start: 38, end: 63, confidence: 1.2)
        ], start: 0, end: 64, after: 0, limit: 64))
        XCTAssertEqual(timed.map(\.word), ["hold", "rate"])
        XCTAssertTrue(timed.allSatisfy { $0.confidence == nil })
        XCTAssertEqual(TranscriptionWordTimingCoverage.comparing("hold the rate", with: timed), .partial)
        XCTAssertEqual(TranscriptionWordTimingCoverage.comparing("hold rate", with: timed), .complete)
        XCTAssertEqual(TranscriptionWordTimingCoverage.comparing("holdrate", with: timed), .partial)
        XCTAssertEqual(TranscriptionWordTimingCoverage.comparing("hold the rate", with: []), .unavailable)
    }

    func testResidentModelStillRequiresExplicitInitialization() async {
        let service = WhisperCppTranscriptionService(
            modelPath: Self.missingModelPath(),
            modelResidency: .resident
        )

        do {
            _ = try await service.transcribe(Data())
            XCTFail("Expected transcription to require explicit initialization")
        } catch TranscriptionError.notInitialized {
            // Expected.
        } catch {
            XCTFail("Expected notInitialized, received \(error)")
        }
    }

    func testOnDemandModelAttemptsToLoadForFirstTranscription() async {
        let modelPath = Self.missingModelPath()
        let service = WhisperCppTranscriptionService(
            modelPath: modelPath,
            modelResidency: .onDemand(idleTimeout: .seconds(1))
        )

        do {
            _ = try await service.transcribe(Data())
            XCTFail("Expected the missing model load to fail")
        } catch TranscriptionError.modelLoadFailed(let message) {
            XCTAssertTrue(message.contains(modelPath))
        } catch {
            XCTFail("Expected modelLoadFailed, received \(error)")
        }
    }

    private static func missingModelPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-whisper-\(UUID().uuidString).bin")
            .path
    }

    private enum AuthoredAudioFailure: Error { case invalidAudio, invalidReference, prematureEndOfAudio }

    private struct AuthoredPCM: Sendable {
        let pcm: Data
        let frames: Int
        let readCalls: Int
    }

    private static func requiredEnvironment(_ key: String) throws -> String {
        guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else {
            throw XCTSkip("Real Whisper word coverage requires an explicit local model path")
        }
        return value
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func readAuthoredPCM(at path: String) throws -> AuthoredPCM {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= 16_000 * 30,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw AuthoredAudioFailure.invalidAudio
        }
        let expectedFrames = Int(file.length)
        var pcm = Data()
        pcm.reserveCapacity(expectedFrames * MemoryLayout<Int16>.size)
        var reads = 0
        while pcm.count / MemoryLayout<Int16>.size < expectedFrames {
            let remaining = expectedFrames - pcm.count / MemoryLayout<Int16>.size
            try file.read(into: buffer, frameCount: AVAudioFrameCount(remaining))
            guard buffer.frameLength > 0, Int(buffer.frameLength) <= remaining,
                  let samples = buffer.int16ChannelData?[0] else { throw AuthoredAudioFailure.prematureEndOfAudio }
            pcm.append(Data(bytes: samples, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size))
            reads += 1
        }
        return AuthoredPCM(pcm: pcm, frames: expectedFrames, readCalls: reads)
    }
}
