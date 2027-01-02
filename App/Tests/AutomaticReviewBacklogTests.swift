import CryptoKit
import Darwin
import Foundation
import Shared
import SQLCipher
import Storage
import XCTest
@testable import App
@testable import Database
@testable import Processing

#if DEBUG
final class AutomaticReviewBacklogTests: XCTestCase {
    private static let original = "Please do not approve the twelve invoices for the Brisbane project."
    private static let regression = "Please do approve the twelve revised invoices for the Brisbane project."
    private static let neighbour = "The shipping committee has finished its quarterly agenda."
    private static let missedDraft = "Please do not release the catalogue for the spring exhibition."
    private static let olderDraft = "Please do not open the archive for public inspection."
    private static let quietCount = 207_307
    private static let unclassifiedCount = 1_031

    func testAutomaticQualityAndContextKeepFinishedDraftDespitePendingBacklog() async throws {
        try await checkBacklog(missedHours: 2, lowPowerDuringCatchUp: false)
    }

    func testQuietLowPowerGrantReviews36HourOldDraftAtOrdinaryPace() async throws {
        try await checkBacklog(missedHours: 36, lowPowerDuringCatchUp: true)
    }

    func testScheduledReviewEncoderRequiresMeasuredHostAndAcceptsExplicitOff() {
        func profile(_ preference: Any? = nil, chip: String? = "Apple M1 Max",
                     build: String? = "25B78", useGPU: Bool = false) -> WhisperCppTranscriptionService.ReviewEncoder {
            ServiceContainer.reviewEncoderProfile(preference: preference, chip: chip, osBuild: build, useGPU: useGPU)
        }
        XCTAssertEqual(profile(), .measuredTurbo)
        XCTAssertEqual(profile(true), .measuredTurbo)
        XCTAssertEqual(profile(false), .stock)
        XCTAssertEqual(profile("yes"), .stock)
        XCTAssertEqual(profile(NSNumber(value: 1)), .stock)
        XCTAssertEqual(profile(true, chip: "Apple M3 Max"), .stock)
        XCTAssertEqual(profile(chip: nil), .stock)
        XCTAssertEqual(profile(build: "25C1"), .stock)
        XCTAssertEqual(profile(build: nil), .stock)
        XCTAssertEqual(profile(true, useGPU: true), .stock)
        XCTAssertEqual(profile(useGPU: true), .stock)
    }

    func testScheduledWhisperReviewEncoderReuseMatchesStockThroughApp() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let modelPath = environment["RETRACE_WHISPER_WORD_TEST_MODEL_PATH"] else {
            throw XCTSkip("Supply a local Whisper model for the authored CPU review")
        }
        let checkFactory = environment["RETRACE_CHECK_SCHEDULED_FACTORY"] == "1"
        let checkFallback = checkFactory && environment["RETRACE_CHECK_SCHEDULED_FALLBACK"] == "1"
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        // Three seconds of authored speech, pinned by the audio worker readiness check.
        let wave = try Data(contentsOf: project.appendingPathComponent("scripts/audio_worker/readiness.wav"))
        XCTAssertEqual(SHA256.hash(data: wave).map { String(format: "%02x", $0) }.joined(),
            "219f45e81868debd31b2d248fa6769facdae1f4b069212724421c18ae41ffbed")
        let pcm = Data(wave.dropFirst(44))
        XCTAssertEqual(pcm.count, 48_000 * MemoryLayout<Int16>.size)

        func runReviews(trial: Bool) async throws -> [DetailedTranscriptionResult] {
            let fixture = try await makeRecoveryReviewFixture()
            try await fixture.owner.configure(nil)
            let authority = try XCTUnwrap(fixture.owner.localReviewAuthority)
            let recording = try await captureRecoveryWave(fixture, authoredPCM: pcm)
            try await preserveReviewDraft(id: recording.batch.id, text: Self.original, queries: fixture.queries,
                media: recording.proof)
            await fixture.writer.simulateUnsupportedAACForTesting()
            try await saveContext(start: recording.batch.startTime.addingTimeInterval(-10),
                writer: fixture.writer, queries: fixture.queries)

            let model: WhisperCppTranscriptionService
            if checkFactory {
                model = ServiceContainer.scheduledQualityModel(path: modelPath, useGPU: false,
                    reusePreference: trial ? nil : false)
            } else {
                model = WhisperCppTranscriptionService(modelPath: modelPath, samplingStrategy: .beamSearch(beamSize: 5),
                    useGPU: false, reviewEncoder: trial ? .trial : .stock)
            }
            let service: any TranscriptionProtocol
            let metalRejection: XCTestExpectation?
            if checkFallback {
                let accelerator = ServiceContainer.scheduledQualityModel(path: modelPath, useGPU: true,
                    reusePreference: trial ? nil : false)
                let rejected = expectation(description: "The unavailable Metal backend is rejected once")
                rejected.assertForOverFulfill = true
                await accelerator.setMetalBackendProbeForTesting {
                    rejected.fulfill()
                    return false
                }
                metalRejection = rejected
                service = LocalQualityBackend(accelerator: accelerator, cpu: model)
            } else {
                metalRejection = nil
                service = model
            }
            let wrapper = BackgroundTranscriptionService(service: service, governor: fixture.governor,
                qualityModelURL: URL(fileURLWithPath: modelPath))
            addTeardownBlock { await wrapper.cleanup() }
            let submissions = expectation(description: "Second and third reviews both submit to native Whisper")
            submissions.expectedFulfillmentCount = 2
            submissions.assertForOverFulfill = true
            let usesReuse = trial && environment["RETRACE_EXPECT_REVIEW_ENCODER_REUSE"] == "1"
            await model.setReviewEncoderReuseProbeForTesting { reuse in
                XCTAssertEqual(reuse, usesReuse)
                submissions.fulfill()
            }
            // The production factory must load cold inside an admitted turn.
            if !checkFactory { try await wrapper.initialize() }
            let observer = ObservedWhisperReviews(wrapper)
            let reader = verifiedMediaReader(markers: fixture.markers, media: fixture.media)
            let automaticReader: AutomaticAudioReviewReader = { fixture.reader }
            let quality = AudioRefinementManager(transcriptionService: observer, transcriptionQueries: fixture.queries,
                audioWriter: fixture.writer, storageRoot: fixture.root, mediaReader: reader, automaticReader: automaticReader)
            let context = AudioContextualRefinementManager(transcriptionService: observer, transcriptionQueries: fixture.queries,
                audioWriter: fixture.writer, storageRoot: fixture.root, mediaReader: reader, automaticReader: automaticReader,
                power: { (true, false) })

            let priority = try await runTurn(priority: .init(), governor: fixture.governor, quality: quality,
                context: context, now: fixture.now, authority: authority, timeout: .seconds(180))
            let second = try await fixture.reader.getRetainedFirstPassEntry(id: recording.batch.id)
            XCTAssertTrue(reviewFlags(second).contains(AudioPreparationMetadata.wordReview))
            let afterSecond = await observer.reads
            XCTAssertEqual(afterSecond.map(\.prompt), [nil])

            fixture.clock.advance(60)
            await fixture.governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: fixture.now,
                sampleUptime: fixture.clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
                oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
            _ = try await runTurn(priority: priority, governor: fixture.governor, quality: quality,
                context: context, now: fixture.now, authority: authority, timeout: .seconds(180))
            let third = try await fixture.reader.getRetainedFirstPassEntry(id: recording.batch.id)
            XCTAssertTrue(reviewFlags(third).contains(AudioPreparationMetadata.contextReview))
            XCTAssertEqual(third?.text, Self.original)
            XCTAssertEqual(try Data(contentsOf: recording.file), recording.bytes)
            let reads = await observer.reads
            XCTAssertEqual(reads.map(\.prompt), [nil, Self.neighbour])
            XCTAssertTrue(reads.allSatisfy { $0.pcm == pcm && $0.threadCount == 1 })
            var receipts = [submissions]
            if let metalRejection { receipts.append(metalRejection) }
            await fulfillment(of: receipts, timeout: 1)
            await wrapper.cleanup()
            return reads.map(\.result)
        }

        let stock = try await runReviews(trial: false)
        let trial = try await runReviews(trial: true)
        XCTAssertEqual(stock.count, 2)
        XCTAssertEqual(trial.count, 2)
        let first = try XCTUnwrap(stock.first)
        let referenceWords = Set(first.text.lowercased().split(whereSeparator: { !$0.isLetter }))
        XCTAssertTrue(["blue", "proposal", "draft"].allSatisfy { referenceWords.contains(Substring($0)) })
        for (expected, actual) in zip(stock, trial) {
            XCTAssertEqual(expected.language, "en")
            XCTAssertTrue(expected.words.contains { $0.end > $0.start && $0.confidence != nil })
            XCTAssertEqual(actual.text, expected.text)
            XCTAssertEqual(actual.language, expected.language)
            XCTAssertEqual(actual.duration, expected.duration)
            XCTAssertEqual(actual.wordTimingCoverage, expected.wordTimingCoverage)
            XCTAssertEqual(actual.whisperArchitecture, expected.whisperArchitecture)
            XCTAssertEqual(actual.words.map(\.word), expected.words.map(\.word))
            XCTAssertEqual(actual.words.map(\.start), expected.words.map(\.start))
            XCTAssertEqual(actual.words.map(\.end), expected.words.map(\.end))
            XCTAssertEqual(actual.words.map(\.confidence), expected.words.map(\.confidence))
        }
    }

    func testAutomaticReviewsKeepRegisteredUnmarkedShortReply() async throws {
        try await checkRegisteredShortReply(agree: false)
    }

    func testAutomaticReviewFinishesRegisteredShortReplyOnStrongAgreement() async throws {
        try await checkRegisteredShortReply(agree: true)
    }

    func testStandaloneContextUsesSavedFollowingBatchAfterRestartAndKeepsNegation() async throws {
        try await checkSavedFollowingContext(reading: Self.regression)
    }

    func testStandaloneContextKeepsTargetWhenRecognitionCopiesFollowingPrompt() async throws {
        try await checkSavedFollowingContext(reading: Self.neighbour)
    }

    private static let expanded = "Please do not approve the twelve paper invoices for the Brisbane project."

    func testStandaloneContextWaitsForTargetOnlyAgreementBeforeAddingAWrittenWord() async throws {
        try await checkSavedFollowingContext(reading: Self.expanded, independent: Self.expanded)
    }

    func testStandaloneContextPublishesInternalRepairDespiteOneDistantUnchangedWord() async throws {
        // The last word stays verbatim in the saved, prompted and unprompted readings.
        try await checkSavedFollowingContext(reading: Self.expanded, independent: Self.expanded,
            independentScores: [6: 0.992, 11: 0.731])
    }

    func testStandaloneContextRetainsDraftWhenTheInsertedWordIsWeakOnConfirmation() async throws {
        try await checkSavedFollowingContext(reading: Self.expanded, independent: Self.expanded,
            independentScores: [6: 0.831], expectKept: true)
    }

    func testStandaloneContextCannotKeepAnAdditionFromThePromptedReadAlone() async throws {
        try await checkSavedFollowingContext(reading: Self.expanded, independent: Self.original)
    }

    func testStandaloneContextMovesPastAnInvalidFirstNeighbourToAnIndependentOne() async throws {
        try await checkSavedFollowingContext(reading: Self.expanded, independent: Self.expanded, invalidFirst: true)
    }

    func testStandaloneContextRechecksBothRecordingsBetweenOpportunities() async throws {
        try await checkSavedFollowingContext(reading: Self.expanded, independent: Self.expanded, replaceFile: true)
    }

    func testMissedContextConfirmsSavedDraftWhenNewerMissedSpeechBecomesEligible() async throws {
        let grant = ConsumableBackgroundGrant()
        let fixture = try await makeRecoveryReviewFixture(paired: false, privacy: AudioPrivacyOutput(), scheduler: grant)
        var priority = AudioReviewPriority()
        let (target, _) = try await saveMissedFollowingPair(fixture, hoursAgo: 36, cue: Self.neighbour)
        await fixture.model.returnConfidentReading(Self.expanded)

        try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)
        let proposed = try await fixture.reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        XCTAssertEqual(proposed?.text, Self.original)

        let newerCue = "The workshop registration will resume after the afternoon break."
        let (newer, _) = try await saveMissedFollowingPair(fixture, hoursAgo: 35, cue: newerCue)
        try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)

        let confirmed = await fixture.model.calls
        XCTAssertEqual(confirmed.map(\.prompt), [Self.neighbour, nil],
            "A newer eligible row must not displace the independent reading of the first proposal")
        let revised = try await fixture.queries.searchTranscriptions(query: "paper")
        XCTAssertEqual(revised.map(\.audioPath), [target.relativePath])
        XCTAssertEqual(revised.map(\.transcriptionPass), [3])
        let untouched = try await fixture.reader.getRetainedFirstPassEntry(id: newer.rawBatchID)
        XCTAssertEqual(untouched?.text, Self.original)

        try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.prompt), [Self.neighbour, nil, newerCue])
        XCTAssertTrue(calls.allSatisfy(\.automaticallyAdmitted))
    }

    func testMissedContextRetainsUnpromptedTurnAfterTransientContextTimeout() async throws {
        let grant = ConsumableBackgroundGrant()
        let reads = PairedReviewRecordingReads(revokeOnFirstRead: false)
        let fixture = try await makeRecoveryReviewFixture(paired: false, privacy: AudioPrivacyOutput(),
            scheduler: grant, wrapReader: { PairedReviewRecordingReader(reader: $0, reads: reads) })
        var priority = AudioReviewPriority()
        let (target, _) = try await saveMissedFollowingPair(fixture, hoursAgo: 36, cue: Self.neighbour)
        await fixture.model.returnConfidentReading(Self.expanded)
        try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)
        // Interrupt the exact context lookup, after selecting the original target.
        await reads.beginContention()
        try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)
        let before = await fixture.model.calls
        XCTAssertEqual(before.map(\.prompt), [Self.neighbour])
        let used = await reads.endContention()
        XCTAssertTrue(used)
        _ = try await saveMissedFollowingPair(fixture, hoursAgo: 35,
            cue: "The workshop registration will resume after the afternoon break.")
        try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.prompt), [Self.neighbour, nil])
        let revised = try await fixture.queries.searchTranscriptions(query: "paper")
        XCTAssertEqual(revised.map(\.audioPath), [target.relativePath])
    }

    func testMissedContextRepeatedlyChangedCueYieldsToOlderMissedSpeech() async throws {
        let grant = ConsumableBackgroundGrant()
        let fixture = try await makeRecoveryReviewFixture(paired: false, privacy: AudioPrivacyOutput(), scheduler: grant)
        var priority = AudioReviewPriority()
        let (target, following) = try await saveMissedFollowingPair(fixture, hoursAgo: 36, cue: Self.neighbour)
        let olderCue = "The workshop registration will resume after the afternoon break."
        let (older, _) = try await saveMissedFollowingPair(fixture, hoursAgo: 37, cue: olderCue)
        let originalCueBytes = try Data(contentsOf: following.fileURL)
        await fixture.model.returnConfidentReading(Self.expanded)

        try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)
        let first = await fixture.model.calls
        XCTAssertEqual(first.map(\.prompt), [Self.neighbour])
        // Every later opportunity starts with the same registered bytes on a
        // different inode. Each old proposal has therefore lost its file proof.
        for _ in 0..<4 {
            try originalCueBytes.write(to: following.fileURL, options: .atomic)
            try await runMissedFollowingTurn(fixture, grant: grant, priority: &priority)
        }

        let calls = await fixture.model.calls
        guard let olderIndex = calls.firstIndex(where: { $0.prompt == olderCue }) else {
            return XCTFail("Repeated proposals over changed files must yield a missed-context opportunity")
        }
        XCTAssertLessThanOrEqual(olderIndex, 3)
        XCTAssertTrue(calls.allSatisfy(\.automaticallyAdmitted))
        let unchanged = try await fixture.reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        XCTAssertEqual(unchanged?.text, Self.original)
        let revised = try await fixture.queries.searchTranscriptions(query: "paper")
        XCTAssertFalse(revised.contains { $0.audioPath == target.relativePath })
        XCTAssertEqual(revised.map(\.audioPath), [older.relativePath],
            "The older recording can complete its own independent check while the changed cue never publishes")
        XCTAssertEqual(try Data(contentsOf: following.fileURL), originalCueBytes)
    }

    private func saveMissedFollowingPair(_ fixture: RecoveryReviewFixture, hoursAgo: TimeInterval,
                                         cue: String) async throws
        -> (PersistedAudioBatchReceipt, PersistedAudioBatchReceipt) {
        let target = try await saveReviewRecording(fixture, target: nil,
            start: fixture.now.addingTimeInterval(-hoursAgo * 3_600), issue: nil, wording: Self.original)
        let registered = try await fixture.markers.audioManifest(relativePath: target.relativePath)
        let original = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: target.relativePath, inputPass: 1)
        let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: target.relativePath,
            expected: XCTUnwrap(original), mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let following = try await saveReviewRecording(fixture, target: XCTUnwrap(registered),
            start: target.startTimestamp.addingTimeInterval(20), issue: nil, wording: cue)
        return (target, following)
    }

    private func runMissedFollowingTurn(_ fixture: RecoveryReviewFixture, grant: ConsumableBackgroundGrant,
                                        priority: inout AudioReviewPriority) async throws {
        fixture.clock.advance(60)
        grant.grant()
        await fixture.governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: fixture.now,
            sampleUptime: fixture.clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        let before = await fixture.model.calls.count
        priority = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: XCTUnwrap(fixture.owner.localReviewAuthority))
        let after = await fixture.model.calls.count
        XCTAssertLessThanOrEqual(after - before, 1, "One grant can submit at most one model read")
    }

    func testStandaloneContextDoesNotReopenAnotherFileUnderLowPowerGrant() async throws {
        try await checkSavedFollowingContext(issue: .lowPower)
    }

    func testStandaloneContextRejectsOneSampleOfOverlap() async throws {
        try await checkSavedFollowingContext(issue: .overlap)
    }

    func testStandaloneContextRejectsWrongContinuity() async throws {
        try await checkSavedFollowingContext(issue: .differentContinuity)
    }

    func testStandaloneContextRejectsMissingFollowingManifest() async throws {
        try await checkSavedFollowingContext(issue: .missingManifest)
    }

    func testStandaloneContextRejectsMissingFollowingAudio() async throws {
        try await checkSavedFollowingContext(issue: .missingFile)
    }

    func testStandaloneContextRejectsChangedFollowingAudio() async throws {
        try await checkSavedFollowingContext(issue: .changedFile)
    }

    func testStandaloneContextRejectsFollowingRegistrationChangedDuringInference() async throws {
        try await checkSavedFollowingContext(issue: .changedManifestDuringInference)
    }

    func testStandaloneContextRejectsFollowingFileChangedDuringInference() async throws {
        try await checkSavedFollowingContext(issue: .changedFileDuringInference)
    }

    func testStandaloneContextRejectsFollowingRowEditedDuringInference() async throws {
        try await checkSavedFollowingContext(issue: .changedRowDuringInference)
    }

    func testStandaloneContextRejectsFollowingAudioWhenPrivacyClosesDuringRead() async throws {
        try await checkSavedFollowingContext(issue: .privacy)
    }

    func testPairedContextDoesNotUseTheSavedFollowingBatch() async throws {
        try await checkSavedFollowingContext(issue: .paired)
    }

    private enum FollowingContextIssue {
        case overlap, differentContinuity, missingManifest, missingFile, changedFile, privacy, paired, lowPower
        case changedManifestDuringInference, changedFileDuringInference, changedRowDuringInference

        var occursDuringInference: Bool {
            self == .changedManifestDuringInference || self == .changedFileDuringInference || self == .changedRowDuringInference
        }
    }

    func testSavedFollowingRetainsOriginalCommaWhenTwoReadingsRecoverAnInteriorWord() async throws {
        let draft = "We were quite with the samples, which included invoices."
        let target = "We were quite careful with the samples, which included invoices."
        let heard = "We were quite careful with the samples which included invoices."
        try await checkSavedFollowingContext(reading: heard, independent: target,
            draft: draft, expectedProjection: target)
        try await checkSavedFollowingContext(reading: target, independent: heard,
            draft: draft, expectedProjection: target)
    }

    func testSavedFollowingKeepsDraftWhenSecondReadingWithdrawsProjectedWord() async throws {
        let draft = "We were quite with the samples, which included invoices."
        let heard = "We were quite careful with the samples which included invoices."
        try await checkSavedFollowingContext(reading: heard, independent: draft,
            expectKept: true, draft: draft)
    }

    func testTwoStrongReadingsRepairAnUntimedDraftWithoutMovingAnUncertainOpening() async throws {
        // Real confidence pattern from a pair of independent decodes with
        // and without a prompt. Only the interior adjective was missing.
        try await checkSavedFollowingContext(
            reading: "We were quite careful with the samples which included invoices.",
            independent: "We were quite careful with the samples, which included invoices.",
            firstScores: [0: 0.882, 1: 0.942, 2: 0.980, 3: 0.997, 4: 0.988, 5: 0.925,
                          6: 0.986, 7: 0.396, 8: 0.985, 9: 0.986],
            independentScores: [0: 0.758, 1: 0.943, 2: 0.986, 3: 0.998, 4: 0.992,
                                5: 0.931, 6: 0.992, 7: 0.926, 8: 0.988, 9: 0.991],
            draft: "We were quite with the samples, which included invoices.",
            expectedProjection: "We were quite careful with the samples, which included invoices.")
    }

    func testLocalRepairAcrossTwoReadingsWithSoftUnchangedGrammarAfterRestart() async throws {
        // Reproduce the confidence pattern measured after recording and
        // decoding public speech, without relying on that particular text.
        let repaired = "They were quite careful with our samples, which included invoices."
        try await checkSavedFollowingContext(
            reading: repaired, independent: repaired,
            firstScores: [0: 0.88, 1: 0.84, 2: 0.98, 3: 0.99, 4: 0.99, 5: 0.88,
                          6: 0.99, 7: 0.94, 8: 0.98, 9: 0.99],
            independentScores: [0: 0.77, 1: 0.85, 2: 0.99, 3: 0.99, 4: 0.99, 5: 0.88,
                                6: 0.99, 7: 0.87, 8: 0.98, 9: 0.99],
            draft: "They were quite with our samples, which included invoices.", expectedProjection: repaired)
    }

    func testUntimedDraftStaysIntactIfTheIndependentReadingIsWeak() async throws {
        try await checkSavedFollowingContext(
            reading: "We were quite careful with the samples which included invoices.",
            independent: "We were quite careful with the samples, which included invoices.",
            firstScores: [0: 0.882, 3: 0.997, 4: 0.988, 7: 0.396],
            independentScores: [0: 0.758, 3: 0.94], expectKept: true,
            draft: "We were quite with the samples, which included invoices.")
    }

    private func checkSavedFollowingContext(reading: String = AutomaticReviewBacklogTests.regression,
                                            independent: String? = nil, invalidFirst: Bool = false,
                                            replaceFile: Bool = false,
                                            firstScores: [Int: Double] = [:],
                                            independentScores: [Int: Double] = [:], expectKept: Bool = false,
                                            issue: FollowingContextIssue? = nil,
                                            draft: String = AutomaticReviewBacklogTests.original,
                                            expectedProjection: String? = nil) async throws {
        let initial = try await makeRecoveryReviewFixture(paired: false)
        let targetAge: TimeInterval = 36 * 3_600
        let target = try await saveReviewRecording(initial, target: nil,
            start: initial.now.addingTimeInterval(-targetAge), issue: nil, wording: draft)
        let registered = try await initial.markers.audioManifest(relativePath: target.relativePath)
        let targetManifest = try XCTUnwrap(registered)
        let input = try await initial.reader.automaticRecordingForRefinement(batchAudioPath: target.relativePath, inputPass: 1)
        let marked = try await initial.queries.markWordingReviewed(batchAudioPath: target.relativePath,
            expected: XCTUnwrap(input), mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let before = try await initial.reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        let retained = try XCTUnwrap(before)
        XCTAssertTrue(reviewFlags(retained).contains(AudioPreparationMetadata.contextRequested))
        XCTAssertFalse(reviewFlags(retained).contains(AudioPreparationMetadata.contextReview))

        if invalidFirst {
            // The nearest plausible candidate belongs to another recording clock.
            _ = try await saveReviewRecording(initial, target: targetManifest, start: target.startTimestamp.addingTimeInterval(16),
                issue: .differentContinuity, wording: "The unrelated conversation has just ended.")
        }
        let following = try await saveReviewRecording(initial, target: targetManifest, start: target.startTimestamp.addingTimeInterval(20),
            issue: issue)
        let followingManifest = try await initial.markers.audioManifest(relativePath: following.relativePath)
        let savedRows = try await initial.queries.searchTranscriptions(query: "shipping")
        XCTAssertEqual(savedRows.count, 1)
        let savedNext = try XCTUnwrap(savedRows.first)
        XCTAssertEqual(savedNext.audioPath, following.relativePath)
        XCTAssertEqual(savedNext.batchAudioPath, following.relativePath)
        let targetBytes = try Data(contentsOf: target.fileURL)
        let followingBytes = try Data(contentsOf: following.fileURL)
        func samples(_ bytes: Data, _ receipt: PersistedAudioBatchReceipt) throws -> Data {
            if AudioRecoveryPath.isRecording(receipt.relativePath) {
                return try AudioFileDecoder.decodeRecoveryPCM(bytes, expectedFrames: receipt.frameCount).data
            }
            return try AudioFileDecoder.decodeVerified(bytes, expectedFrames: receipt.frameCount).data
        }
        let targetPCM = try samples(targetBytes, target)
        let followingPCM = try samples(followingBytes, following)
        XCTAssertEqual(followingPCM.count, Int(following.frameCount) * 2)
        XCTAssertNotEqual(followingBytes, targetBytes)
        XCTAssertNotEqual(followingPCM, targetPCM)

        try await initial.owner.close()
        await initial.adapter.shutdown()
        await initial.reader.close()
        try await initial.markers.close()
        try await initial.database.close()

        let privacy = AudioPrivacyOutput()
        let grant = ConsumableBackgroundGrant()
        let fixture = try await makeRecoveryReviewFixture(existingRoot: initial.root, now: initial.now, paired: issue == .paired,
            privacy: privacy, scheduler: grant, lowPower: issue == .lowPower, observeMedia: { event in
                if issue == .privacy, event == .verified(following.relativePath) { privacy.block() }
            })
        let durableNext = try await fixture.markers.audioManifest(relativePath: following.relativePath)
        XCTAssertEqual(durableNext, followingManifest)
        XCTAssertEqual(followingManifest == nil, issue == .missingManifest)
        if issue == .missingFile { try FileManager.default.removeItem(at: following.fileURL) }
        if issue == .changedFile { try targetBytes.write(to: following.fileURL, options: .atomic) }

        let authority = try XCTUnwrap(fixture.owner.localReviewAuthority)
        XCTAssertEqual(authority.route, issue == .paired ? .recoveryOnly : .standalone)
        if let scan = authority.earlier {
            _ = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        }
        if issue == .lowPower {
            fixture.clock.advance(60)
            grant.grant()
            await fixture.governor.updateEnvironment(.init(idleSeconds: 600, lowPowerMode: true,
                resourceUsage: .init(observedAt: fixture.now, sampleUptime: fixture.clock.now, cpuPercent: 12,
                    systemFiveSecondCPUPercent: 25,
                    oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        }
        await fixture.model.returnConfidentReading(reading, scores: firstScores)

        let gate = AsyncStream<Void>.makeStream()
        if issue?.occursDuringInference == true { await fixture.model.holdNextResult(until: gate.stream) }
        let turn = Task {
            try await runTurn(priority: .init(), governor: fixture.governor, quality: fixture.quality,
                context: fixture.context, now: fixture.now, authority: authority)
        }
        do {
            if issue?.occursDuringInference == true {
                try await waitForReviewFixture("Context review must reach the model before the saved hint changes") {
                    await fixture.model.calls.count == 1
                }
                switch issue {
                case .changedManifestDuringInference:
                    let manifest = try XCTUnwrap(followingManifest)
                    try await replaceFollowingRegistration(manifest, fixture: fixture)
                case .changedFileDuringInference:
                    try targetBytes.write(to: following.fileURL, options: .atomic)
                case .changedRowDuringInference:
                    try await fixture.queries.updateTranscriptionText(id: savedNext.id, text: Self.neighbour + " We adjourned.")
                default: break
                }
            }
            gate.continuation.finish()
            _ = try await turn.value
        } catch {
            gate.continuation.finish()
            turn.cancel()
            _ = await turn.result
            throw error
        }
        let calls = await fixture.model.calls
        if issue == nil || issue?.occursDuringInference == true {
            XCTAssertEqual(calls.map(\.prompt), [Self.neighbour])
            XCTAssertEqual(calls.map(\.pcm), [targetPCM])
            XCTAssertEqual(calls.map(\.automaticallyAdmitted), [true])
        } else {
            XCTAssertTrue(calls.isEmpty, "\(String(describing: issue))")
        }
        if let independent {
            let pending = try await fixture.reader.getRetainedFirstPassEntry(id: target.rawBatchID)
            XCTAssertEqual(pending, retained, "The contextual result alone cannot settle a proposed change")
            let firstSearch = try await fixture.queries.searchTranscriptions(query: "invoices")
            XCTAssertEqual(firstSearch, [retained])
            await fixture.model.returnConfidentReading(independent, scores: independentScores)
            if replaceFile {
                // The registered bytes still agree, but the old file proof must expire.
                try followingBytes.write(to: following.fileURL, options: .atomic)
            }
            let opportunities = replaceFile ? 2 : 1
            for _ in 0..<opportunities {
                fixture.clock.advance(60)
                await fixture.governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: fixture.now,
                    sampleUptime: fixture.clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
                    oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
                _ = try await runTurn(priority: .init(), governor: fixture.governor, quality: fixture.quality,
                    context: fixture.context, now: fixture.now, authority: authority)
            }
            let checked = await fixture.model.calls
            XCTAssertEqual(checked.map(\.prompt), Array(repeating: Optional(Self.neighbour), count: opportunities) + [nil])
            XCTAssertEqual(checked.map(\.pcm), Array(repeating: targetPCM, count: opportunities + 1))
            XCTAssertEqual(checked.map(\.automaticallyAdmitted), Array(repeating: true, count: opportunities + 1))
            if (independent == reading || expectedProjection != nil) && !expectKept {
                let revised = try await fixture.queries.searchTranscriptions(query: "invoices")
                XCTAssertEqual(revised.map(\.text), [expectedProjection ?? Self.expanded])
                if !firstScores.isEmpty {
                    XCTAssertEqual(revised.first?.startTime, retained.startTime, "Keep whole-recording playback")
                    XCTAssertEqual(revised.first?.endTime, retained.endTime)
                }
                XCTAssertEqual(revised.map(\.transcriptionPass), [3])
                XCTAssertEqual(revised.map(\.audioPath), [target.relativePath])
                XCTAssertEqual(try Data(contentsOf: target.fileURL), targetBytes)
                XCTAssertEqual(try Data(contentsOf: following.fileURL), followingBytes)
                return
            }
        }
        if issue == .lowPower {
            let reads = await fixture.reads.events
            XCTAssertFalse(reads.contains(.verified(following.relativePath)))
        }
        if issue == .privacy {
            let reads = await fixture.reads.events
            XCTAssertTrue(reads.contains(.verified(following.relativePath)), "Invalidate privacy during the real hint lookup")
            XCTAssertThrowsError(try privacy.permit())
        }

        let after = try await fixture.reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        if issue == nil {
            XCTAssertEqual(after?.text, retained.text)
            XCTAssertEqual(after?.transcriptStatus, retained.transcriptStatus)
            XCTAssertEqual(after?.transcriptionPass, 1)
            XCTAssertEqual(after?.audioPath, retained.audioPath)
            XCTAssertNil(after?.batchAudioPath)
            XCTAssertEqual(reviewFlags(after), reviewFlags(retained).union([AudioPreparationMetadata.contextReview]))
        } else {
            XCTAssertEqual(after, retained)
        }
        let searched = try await fixture.queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(searched, [try XCTUnwrap(after)])
        let nextAfter = try await fixture.queries.searchTranscriptions(query: "shipping")
        if issue == .changedRowDuringInference {
            XCTAssertEqual(nextAfter.map(\.text), [Self.neighbour + " We adjourned."])
        } else {
            XCTAssertEqual(nextAfter, [savedNext])
        }
        XCTAssertEqual(try Data(contentsOf: target.fileURL), targetBytes)
        switch issue {
        case .missingFile: XCTAssertFalse(FileManager.default.fileExists(atPath: following.fileURL.path))
        case .changedFile, .changedFileDuringInference: XCTAssertEqual(try Data(contentsOf: following.fileURL), targetBytes)
        default: XCTAssertEqual(try Data(contentsOf: following.fileURL), followingBytes)
        }
    }

    private func saveReviewRecording(_ fixture: RecoveryReviewFixture, target: AudioMediaManifest?, start: Date,
                                     issue: FollowingContextIssue?, wording: String = AutomaticReviewBacklogTests.neighbour)
        async throws -> PersistedAudioBatchReceipt {
        let frames: Int64 = target == nil ? 240_000 : 64_000
        let end = start.addingTimeInterval(Double(frames) / 16_000)
        let clock = target?.sourceRanges.first?.source ?? LiveAudioSampleIdentity(
            recordingGeneration: UUID(), continuityID: UUID(), startSample: 0, sampleCount: frames,
            sampleRate: 16_000, approximateOrigin: start)
        // Keep the later saved timestamps in the overlap case. The native sample
        // mapping must reject the shared sample even when the wall times look safe.
        let scheduled = Int64((start.timeIntervalSince(clock.approximateOrigin) * 16_000).rounded())
        let offset = issue == .overlap ? clock.startSample + clock.sampleCount - 1 : scheduled
        let offsetClock = LiveAudioSampleIdentity(recordingGeneration: clock.recordingGeneration,
            continuityID: issue == .differentContinuity ? UUID() : clock.continuityID,
            startSample: offset, sampleCount: frames, sampleRate: clock.sampleRate, approximateOrigin: clock.approximateOrigin)
        let ranges = [AudioBatchSourceRange(source: offsetClock, batchStartSample: 0)]
        let media = try await fixture.writer.writeRecording(audioData: signal(frames: Int(frames)),
            sampleRate: 16_000, channels: 1, timestamp: start, source: .microphone) { id, path, bytes, hash in
                RecoveryRecording(id: id, relativePath: path, bytes: bytes, start: start, end: end,
                    source: .microphone, frameCount: frames, sha256: hash, sourceRanges: ranges,
                    sourceMappingIncomplete: false, privacySampleMap: nil, deferForLowEnergy: false)
            }
        let id: Int64
        if let recovery = media.recovery {
            let inserted = try await fixture.queries.commitRecoveryRecording(recovery, awaitingManifest: true)
            id = try XCTUnwrap(inserted)
        } else {
            id = try await fixture.queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
                audioPath: media.filePath, audioSize: media.fileSize)
        }
        let receipt = PersistedAudioBatchReceipt(rawBatchID: id, relativePath: media.filePath,
            fileURL: fixture.root.appendingPathComponent(media.filePath), fileSize: media.fileSize, frameCount: frames,
            sampleRate: 16_000, channels: 1, source: .microphone, startTimestamp: start, endTimestamp: end,
            sourceRanges: ranges)
        let manifest = try await fixture.media.register(receipt)
        if let recovery = media.recovery {
            try await fixture.queries.acknowledgeRecoveryManifest(recovery, rawID: id)
            try await fixture.writer.finishRecoveryRecording(recovery)
        }
        let url = receipt.fileURL
        let version = try XCTUnwrap(SavedAACVersion(url))
        let proof = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: manifest, privacyFence: .init(),
            isCurrent: { SavedAACVersion(url) == version })
        if target == nil {
            try await preserveReviewDraft(id: id, text: wording, queries: fixture.queries, media: proof)
            return receipt
        }
        let pending = try await fixture.queries.getUntranscribedBatches()
        let raw = try XCTUnwrap(pending.first { $0.id == id })
        let completed = try await fixture.queries.completePendingRawBatch(raw, with: [(
            nil, wording, start, end, .microphone, nil, [],
            receipt.relativePath, 1, receipt.relativePath, "transcribed", "en", "raw", nil
        )], verifiedExcerptMedia: proof)
        XCTAssertTrue(completed)
        let input = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: receipt.relativePath, inputPass: 1)
        let settled = try await fixture.queries.markWordingReviewed(batchAudioPath: receipt.relativePath,
            expected: XCTUnwrap(input), needsContext: false, mediaIsCurrent: { true })
        XCTAssertTrue(settled)
        if issue == .missingManifest { try await removeFollowingRegistration(manifest, fixture: fixture) }
        return receipt
    }

    private func removeFollowingRegistration(_ original: AudioMediaManifest, fixture: RecoveryReviewFixture) async throws {
        do {
            let path = fixture.root.appendingPathComponent("context/context.db").path
            var handle: OpaquePointer?
            let opened = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
            defer { if let handle { sqlite3_close_v2(handle) } }
            XCTAssertEqual(opened, SQLITE_OK)
            _ = sqlite3_busy_timeout(handle, 1_000)
            let connection = SQLiteConnection(db: try XCTUnwrap(handle))
            _ = try connection.execute(sql: "PRAGMA foreign_keys=ON")
            _ = try connection.execute(sql: "BEGIN IMMEDIATE")
            let ranges = try connection.execute(sql: "DELETE FROM audio_media_ranges WHERE manifest_id='\(original.id.uuidString)'")
            let manifest = try connection.execute(sql: "DELETE FROM audio_media_manifests WHERE id='\(original.id.uuidString)'")
            _ = try connection.execute(sql: "COMMIT")
            XCTAssertEqual(ranges, 1)
            XCTAssertEqual(manifest, 1)
        }
    }

    private func replaceFollowingRegistration(_ original: AudioMediaManifest, fixture: RecoveryReviewFixture) async throws {
        try await removeFollowingRegistration(original, fixture: fixture)
        let replacement = AudioMediaManifest(nativeStoreID: original.nativeStoreID,
            source: original.source, relativePath: original.relativePath, sha256: original.sha256,
            frameCount: original.frameCount, sampleRate: original.sampleRate, sourceRanges: original.sourceRanges)
        _ = try await fixture.markers.registerAudioManifest(replacement)
        let current = try await fixture.markers.audioManifest(relativePath: original.relativePath)
        XCTAssertEqual(current, replacement)
    }

    func testQuietCatchUpRecoversPreviouslyFlaggedSpeechInRawAndBatchedAAC() async throws {
        try await checkMissedCaption()
        try await checkMissedCaption(batched: true)
        try await checkMissedCaption(wrapped: true)
    }

    func testOlderCaptionDisagreementGetsOneCheckAndKeepsOriginal() async throws {
        try await checkMissedCaption(issue: .changedWords)
    }

    func testOlderCaptionNeedsStandaloneQuietPowerAndRegisteredOriginal() async throws {
        for issue in [MissedCaptionIssue.unregistered, .shortPause, .lowPower, .paired, .recent, .ordinaryNoise,
                      .truncatedInterval, .wrongByteCount, .unplugged] {
            try await checkMissedCaption(issue: issue)
        }
    }

    private enum MissedCaptionIssue { case unregistered, shortPause, lowPower, paired, recent, ordinaryNoise, changedWords
        case truncatedInterval, wrongByteCount, unplugged }

    private func checkMissedCaption(batched: Bool = false, wrapped: Bool = false, issue: MissedCaptionIssue? = nil) async throws {
        let grant = ConsumableBackgroundGrant()
        let fixture = try await makeRecoveryReviewFixture(power: issue == .unplugged ? PairedReviewMains() : nil,
            paired: issue == .paired, privacy: AudioPrivacyOutput(),
            scheduler: grant, lowPower: issue == .lowPower)
        let authority = try XCTUnwrap(fixture.owner.localReviewAuthority)
        let receipt = try await fixedAAC(fixture, age: issue == .recent ? 45 : 36 * 3_600, prepareDraft: false)
        let original = try Data(contentsOf: receipt.fileURL)
        let pcm = try AudioFileDecoder.decodeVerified(original, expectedFrames: receipt.frameCount).data
        let spoken = wrapped ? "We should bring the invoices in today." : Self.original
        let first = wrapped ? "(" + spoken + ")" :
            (issue == .ordinaryNoise ? "(door closes)" : "(door closes) " + Self.original)
        let flags = "junk_pattern,variant:raw,language_hint:en,attempts:" + (batched ? "2" : "1")
        let id = receipt.rawBatchID
        try await fixture.queries.updateBatchOutcome(id: id, text: first,
            transcriptStatus: batched ? "probable_junk" : "needs_review",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: flags)
        if batched {
            let db = await fixture.database.getConnection()
            let changed = try SQLiteConnection(db: XCTUnwrap(db)).execute(sql:
                "UPDATE audio_captures SET batch_audio_path=audio_path,audio_size=NULL WHERE id=\(id) AND audio_size>0")
            XCTAssertEqual(changed, 1)
        }
        if issue == .truncatedInterval || issue == .wrongByteCount {
            let db = await fixture.database.getConnection()
            let mutation = issue == .truncatedInterval ? "end_time=start_time+200" : "audio_size=audio_size+1"
            let changed = try SQLiteConnection(db: XCTUnwrap(db)).execute(sql:
                "UPDATE audio_captures SET \(mutation) WHERE id=\(id)")
            XCTAssertEqual(changed, 1)
        }
        if issue != .unregistered { _ = try await fixture.media.register(receipt) }
        await fixture.model.returnConfidentReading(issue == .changedWords ? Self.regression : spoken, turbo: true)
        // Ordinary automatic and explicit selection must stay narrow.
        let ordinary = try await fixture.queries.getDistinctBatchPathsForRefinement()
        XCTAssertFalse(ordinary.contains(receipt.relativePath))
        if issue == nil || issue == .changedWords {
            XCTAssertTrue(AudioTranscriptQualityPolicy.canRecheckOlderCaption(first))
            try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(authority.admission) {
                try await AudioTranscriptionQueries.$olderCaptionReview.withValue({
                    AudioTranscriptQualityPolicy.canRecheckOlderCaption($0)
                }) {
                    let selected = try await fixture.reader.selectAutomaticRefinement(inputPass: 1,
                        scope: .missed(since: fixture.now.addingTimeInterval(-604_800), before: fixture.now.addingTimeInterval(-900)),
                        cursor: nil, excluding: [], requireNearbyContext: false)
                    guard case .candidate(let candidate) = selected else { return XCTFail("Expected an eligible saved caption") }
                    XCTAssertEqual(candidate.path, receipt.relativePath)
                    let loaded = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: candidate.path, inputPass: 1)
                    XCTAssertTrue(loaded?.isOlderMixedCaption == true)
                }
            }
        }
        func quietTurn() async throws {
            if issue != .shortPause {
                fixture.clock.advance(60)
                grant.grant()
                await fixture.governor.updateEnvironment(.init(idleSeconds: 600, lowPowerMode: issue == .lowPower,
                    resourceUsage: .init(observedAt: fixture.now, sampleUptime: fixture.clock.now, cpuPercent: 12,
                        systemFiveSecondCPUPercent: 25,
                        oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
            }
            _ = try await runTurn(priority: .init(), governor: fixture.governor, quality: fixture.quality,
                context: fixture.context, now: fixture.now, authority: authority,
                expectedRest: issue == nil || issue == .changedWords ? .seconds(3) : .seconds(15))
        }
        try await quietTurn()
        let calls = await fixture.model.calls
        let expected = issue == .changedWords || issue == nil ? 1 : 0
        XCTAssertEqual(calls.count, expected, String(describing: issue))
        XCTAssertTrue(calls.allSatisfy { $0.pcm == pcm && $0.prompt == nil && $0.automaticallyAdmitted })
        let results = try await fixture.queries.searchTranscriptions(query: "invoices")
        if issue == nil {
            XCTAssertEqual(results.map(\.text), [spoken])
            XCTAssertEqual(results.map(\.transcriptionPass), [2])
            XCTAssertEqual(results.map(\.audioPath), [receipt.relativePath])
        } else {
            XCTAssertTrue(results.allSatisfy { $0.text == first && $0.transcriptionPass == 1 })
            let row = try await fixture.queries.getRetainedFirstPassEntry(id: id)
            XCTAssertEqual(row?.text, first)
            XCTAssertEqual(row?.qualityFlags, issue == .changedWords ? flags + "," + AudioPreparationMetadata.wordReview : flags)
        }
        XCTAssertEqual(try Data(contentsOf: receipt.fileURL), original)
    }

    private func checkRegisteredShortReply(agree: Bool) async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let authority = try XCTUnwrap(fixture.owner.localReviewAuthority)
        let original = "No thanks."
        let originalFlags = "short_text,variant:raw,language_hint:en,attempts:1"
        let receipt = try await fixedAAC(fixture, age: 35, prepareDraft: false)
        let start = receipt.startTimestamp
        let end = receipt.endTimestamp
        let path = receipt.relativePath
        let file = receipt.fileURL
        let bytes = try Data(contentsOf: file)
        let pcm = try AudioFileDecoder.decodeVerified(bytes, expectedFrames: receipt.frameCount).data
        let id = receipt.rawBatchID
        // Seed the finished 2612.29.1 row before the retained-local-draft flag existed.
        try await fixture.queries.updateBatchOutcome(id: id, text: original, transcriptStatus: "needs_review",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: originalFlags)
        let connection = await fixture.database.getConnection()
        let pinned = try SQLiteConnection(db: XCTUnwrap(connection)).execute(sql:
            "UPDATE audio_captures SET pipeline_version=9 WHERE id=\(id) AND audio_size>0")
        XCTAssertEqual(pinned, 1)
        let manifest = try await fixture.media.register(receipt)
        let earlier = start.addingTimeInterval(-15)
        let contextPath = "audio/batch_\(Int64(earlier.timeIntervalSince1970 * 1000))_microphone_context.m4a"
        try FileManager.default.copyItem(at: file, to: fixture.root.appendingPathComponent(contextPath))
        for pass in [1, 3] {
            _ = try await fixture.queries.insertTranscription(sessionID: nil, text: Self.neighbour,
                startTime: earlier, endTime: earlier.addingTimeInterval(1), source: .microphone, confidence: nil,
                words: [], audioPath: contextPath, transcriptionPass: pass, batchAudioPath: contextPath)
        }
        if agree { await fixture.model.returnConfidentReading(original) }

        try await assertDefaultReviewPicks(path, pass: 1, fixture: fixture)
        let priority = try await runTurn(priority: AudioReviewPriority(), governor: fixture.governor,
            quality: fixture.quality, context: fixture.context, now: fixture.now, authority: authority)
        let afterQuality = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        if agree {
            XCTAssertEqual(afterQuality?.text, original)
            XCTAssertEqual(afterQuality?.qualityFlags, originalFlags + "," + AudioPreparationMetadata.wordReview)
            let calls = await fixture.model.calls
            XCTAssertEqual(calls.count, 1)
            XCTAssertTrue(calls.allSatisfy { $0.automaticallyAdmitted && $0.pcm == pcm && $0.prompt == nil })
            let next = try await fixture.queries.automaticRefinementCandidate(inputPass: 2,
                recentSince: earlier, before: nil, excluding: [])
            XCTAssertNil(next)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            return
        }
        let qualityFlags = [originalFlags, AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        XCTAssertEqual(afterQuality?.qualityFlags, qualityFlags.joined(separator: ","))
        XCTAssertEqual(afterQuality?.text, original)

        try await assertDefaultReviewPicks(path, pass: 2, fixture: fixture)
        fixture.clock.advance(60)
        await fixture.governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: fixture.now,
            sampleUptime: fixture.clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        _ = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)

        let afterContext = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        let retained = try XCTUnwrap(afterContext)
        XCTAssertEqual(retained.qualityFlags, (qualityFlags + [AudioPreparationMetadata.contextReview]).joined(separator: ","))
        XCTAssertEqual(retained.text, original)
        XCTAssertEqual(retained.transcriptionPass, 1)
        XCTAssertEqual(retained.transcriptStatus, "needs_review")
        XCTAssertEqual(retained.audioPath, path)
        XCTAssertNil(retained.batchAudioPath)
        let found = try await fixture.queries.searchTranscriptions(query: "thanks")
        XCTAssertEqual(found, [retained])
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.prompt), [nil, Self.neighbour])
        XCTAssertTrue(calls.allSatisfy { $0.pcm == pcm && $0.automaticallyAdmitted })
        let reads = await fixture.reads.events
        XCTAssertTrue(reads.contains(.verified(path)))
        let registered = try await fixture.markers.audioManifest(relativePath: path)
        XCTAssertEqual(registered, manifest)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingQualityMedia() async throws {
        try await checkMissingMedia(.missingFile, needsContext: false)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingContextMedia() async throws {
        try await checkMissingMedia(.missingFile, needsContext: true)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingQualityManifest() async throws {
        try await checkMissingMedia(.missingManifest, needsContext: false)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingContextManifest() async throws {
        try await checkMissingMedia(.missingManifest, needsContext: true)
    }

    func testOrdinaryGrantStopsQualityReviewWhenMediaChanges() async throws {
        try await checkMissingMedia(.changed, needsContext: false)
    }

    func testOrdinaryGrantStopsContextReviewWhenMediaChanges() async throws {
        try await checkMissingMedia(.changed, needsContext: true)
    }

    func testOrdinaryGrantStopsQualityReviewWhenUnregisteredAudioIsReplaced() async throws {
        try await checkMissingMedia(.replacedDuringManifestLookup, needsContext: false)
    }

    func testOrdinaryGrantStopsContextReviewWhenUnregisteredAudioIsReplaced() async throws {
        try await checkMissingMedia(.replacedDuringManifestLookup, needsContext: true)
    }

    func testSlowQualityReviewCommitsDuringContinuedSavedAudioArrivals() async throws {
        try await checkSlowReviewWithSavedWaiters(needsContext: false)
    }

    func testSlowContextReviewCommitsDuringContinuedSavedAudioArrivals() async throws {
        try await checkSlowReviewWithSavedWaiters(needsContext: true)
    }

    func testReconfiguringDuringTheGovernorWaitJoinsTheCancelledRequest() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        let old = try XCTUnwrap(fixture.owner.localReviewAuthority)
        let active = try await fixture.governor.tryAcquire(.freshTranscription)
        let held = try XCTUnwrap(active)
        let pending = Task {
            var priority = AudioReviewPriority()
            return await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: fixture.governor,
                quality: fixture.quality, context: fixture.context, authority: old, stillEnabled: { true })
        }
        defer { pending.cancel() }
        try await waitForReviewFixture("Review should be queued behind first-pass work") {
            await fixture.governor.snapshot().waitingCount == 1
        }
        _ = fixture.owner.reserveConfiguration()
        try await waitForReviewFixture("The old request must leave before the first-pass slot reopens") {
            await fixture.governor.snapshot().waitingCount == 0
        }
        XCTAssertFalse(held.cancellation.isCancelled)
        await fixture.governor.release(held)
        _ = await pending.value
        let calls = await fixture.model.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testChangeDuringRecoveryInferenceKeepsTheOldWordsAndNextReviewEligible() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        let recovered = try await captureRecoveryWave(fixture)
        try await preserveReviewDraft(id: recovered.batch.id, text: Self.original, queries: fixture.queries, media: recovered.proof)
        let initial = try await fixture.reader.getRetainedFirstPassEntry(id: recovered.batch.id)
        let gate = AsyncStream<Void>.makeStream()
        await fixture.model.holdNextResult(until: gate.stream)
        let old = try XCTUnwrap(fixture.owner.localReviewAuthority)
        let task = Task {
            var priority = AudioReviewPriority()
            return await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: fixture.governor,
                quality: fixture.quality, context: fixture.context, authority: old, stillEnabled: { true })
        }
        defer { gate.continuation.finish(); task.cancel() }
        try await waitForReviewFixture("The real selected recording must reach the quality model") {
            await fixture.model.calls.count == 1
        }
        let next = fixture.owner.reserveConfiguration()
        gate.continuation.finish()
        _ = await task.value
        try await fixture.owner.configure(nil, reservation: next)
        let after = try await fixture.reader.getRetainedFirstPassEntry(id: recovered.batch.id)
        XCTAssertEqual(initial, after)
        let pending = try await fixture.reader.hasRecoveryRecordingsForReview()
        XCTAssertTrue(pending)
        XCTAssertEqual(fixture.owner.localReviewAuthority?.route, .standalone)
        XCTAssertFalse(fixture.owner.localReviewAuthority === old)
        let snapshot = await fixture.governor.snapshot()
        XCTAssertNil(snapshot.activeKind)
    }

    func testChangingOwnershipAtTheLastWriterCheckRollsBackReviewFlags() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        let recovered = try await captureRecoveryWave(fixture)
        try await preserveReviewDraft(id: recovered.batch.id, text: Self.original, queries: fixture.queries, media: recovered.proof)
        let path = recovered.batch.audioPath
        let input = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let recording = try XCTUnwrap(input)
        let owner = fixture.owner
        let old = try XCTUnwrap(owner.localReviewAuthority)
        do {
            let changed = try await AudioTranscriptionQueries.$automaticReviewAdmission.withValue(old.admission) {
                try await fixture.queries.markWordingReviewed(batchAudioPath: path, expected: recording, mediaIsCurrent: {
                    _ = owner.reserveConfiguration()
                    return true
                })
            }
            XCTAssertFalse(changed)
        } catch is CancellationError {}
        XCTAssertNil(owner.localReviewAuthority)
        let after = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        XCTAssertEqual(after, recording)
    }

    // Use an authored, pre-encoded mono batch in ownership tests so the
    // reader, registration and review run even on a host with no AAC encoder.
    // The packet table declares 171,707 valid frames after priming and padding.
    private func fixedAAC(_ fixture: RecoveryReviewFixture, age: TimeInterval,
                          text: String = AutomaticReviewBacklogTests.original,
                          prepareDraft: Bool = true) async throws -> PersistedAudioBatchReceipt {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let input = project.appendingPathComponent(
            "docs/fixtures/responsiveness/2026-09-28/authored-codec-output/existing-quality-based.m4a")
        let bytes = try Data(contentsOf: input)
        XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                       "56006cfef72a014ceaaf2753340e972291d43a2b62a37b15107dff0aeddf891c")
        let start = fixture.now.addingTimeInterval(-age)
        let frames: Int64 = 171_707
        let end = start.addingTimeInterval(Double(frames) / 16_000)
        let path = "audio/2026/12/01/batch_\(Int64(start.timeIntervalSince1970 * 1000))_microphone_\(UUID()).m4a"
        let file = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .withoutOverwriting)
        let id = try await fixture.queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
            audioPath: path, audioSize: Int64(bytes.count))
        if prepareDraft {
            try await preserveReviewDraft(id: id, text: text, queries: fixture.queries, reader: fixture.reader)
        }
        return .init(rawBatchID: id, relativePath: path, fileURL: file, fileSize: Int64(bytes.count), frameCount: frames,
            sampleRate: 16_000, channels: 1, source: .microphone, startTimestamp: start, endTimestamp: end, sourceRanges: [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                    sampleCount: frames, sampleRate: 16_000, approximateOrigin: start), batchStartSample: 0)
            ])
    }

    private func pairAgain(_ fixture: RecoveryReviewFixture) async throws -> LocalReviewAuthority {
        try await fixture.owner.configure(.init(endpoint: URL(string: "http://127.0.0.1:9013/retrace-companion")!,
            bearerToken: String(repeating: "x", count: 48)))
        return try XCTUnwrap(fixture.owner.localReviewAuthority)
    }

    func testPairedReviewKeepsEarlierUnassignedAACLocalAndDoesNotTouchEnrolledAudio() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        let first = try await fixture.media.register(prior)
        let authority = try await pairAgain(fixture)
        let fresh = try await fixedAAC(fixture, age: 20, text: Self.olderDraft)
        let second = try await fixture.media.register(fresh)
        let unchanged = try await fixture.reader.getRetainedFirstPassEntry(id: fresh.rawBatchID)
        let scan = try XCTUnwrap(authority.earlier)
        let eligible = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        XCTAssertTrue(eligible)
        _ = try await runTurn(priority: AudioReviewPriority(), governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)
        let reviewed = try await fixture.reader.getRetainedFirstPassEntry(id: prior.rawBatchID)
        XCTAssertEqual(reviewed?.text, Self.original)
        XCTAssertTrue(reviewFlags(reviewed).contains(AudioPreparationMetadata.wordReview))
        let reads = await fixture.reads.events
        XCTAssertTrue(reads.contains(.verified(prior.relativePath)))
        XCTAssertFalse(reads.contains(.lookup(fresh.relativePath)))
        let untouched = try await fixture.reader.getRetainedFirstPassEntry(id: fresh.rawBatchID)
        XCTAssertEqual(untouched, unchanged)
        let previousJob = try await fixture.markers.companionBatchCandidate(manifestID: first.id)
        let currentJob = try await fixture.markers.companionBatchCandidate(manifestID: second.id)
        XCTAssertNil(previousJob)
        XCTAssertEqual(currentJob?.manifest, second)
    }

    func testRetainedFirstPassCannotRetireAnEditDeletionOrCancelledRepair() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        let id = prior.rawBatchID
        func setPending(_ text: String, _ flags: [String] = []) async throws {
            let values = flags + [AudioPreparationMetadata.firstPassRepairPending]
            try await fixture.queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_repair",
                detectedLanguage: "en", audioVariant: "raw", qualityFlags: values.joined(separator: ","))
        }
        try await setPending(Self.original)
        let selected = try await fixture.reader.selectPendingAudio(.oldestRepair(after: nil))
        let pending = try XCTUnwrap(selected)
        let before = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        await fixture.queries.setPendingTransactionWillCommitForTesting { permit.cancellation.cancel() }
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await preserveFirstPassDraft(pending, queries: fixture.queries, media: nil)
            }
            XCTFail("A cancelled repair published")
        } catch is CancellationError {}
        await fixture.queries.setPendingTransactionWillCommitForTesting(nil)
        let cancelled = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(cancelled, before)
        try await setPending("A correction made after selection.")
        let edited = try await preserveFirstPassDraft(pending, queries: fixture.queries, media: nil)
        XCTAssertFalse(edited)
        let saved = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(saved?.text, "A correction made after selection.")
        XCTAssertEqual(saved?.transcriptStatus, "needs_repair")
        try await setPending(Self.original, ["junk_pattern"])
        let completed = try await preserveFirstPassDraft(pending, queries: fixture.queries, media: nil)
        XCTAssertTrue(completed)
        let classified = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(classified?.qualityFlags, "junk_pattern", "Current exclusions must survive an older model response")
        try await setPending(Self.original)
        let removed = try await fixture.queries.deleteTranscription(id: id)
        XCTAssertTrue(removed)
        let late = try await preserveFirstPassDraft(pending, queries: fixture.queries, media: nil)
        XCTAssertFalse(late)
        let absent = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        XCTAssertNil(absent)
    }

    func testRetainedFirstPassFinishesOnceThroughBriefWriterContention() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        _ = try await fixture.media.register(prior)
        let flags = [AudioPreparationMetadata.nativeFirstPassPending,
                     AudioPreparationMetadata.firstPassRepairPending].joined(separator: ",")
        try await fixture.queries.updateBatchOutcome(id: prior.rawBatchID, text: Self.original,
            transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw", qualityFlags: flags)
        let selected = try await fixture.reader.selectPendingAudio(.oldestRepair(after: nil))
        let pending = try XCTUnwrap(selected)
        let connection = await fixture.database.getConnection()
        let mutexAddress = UInt(bitPattern: try XCTUnwrap(sqlite3_db_mutex(try XCTUnwrap(connection))))
        let joined = DispatchGroup()
        joined.enter()
        defer { joined.wait() }
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                let mutex = OpaquePointer(bitPattern: mutexAddress)
                sqlite3_mutex_enter(mutex)
                started.resume()
                // Hold the real connection while a completed inference tries
                // to retain the original words. No actual device is needed.
                Thread.sleep(forTimeInterval: 0.12)
                sqlite3_mutex_leave(mutex)
                joined.leave()
            }
        }
        let finished = try await preserveFirstPassDraft(pending, queries: fixture.queries, media: nil)
        XCTAssertTrue(finished)
        let repeated = try await preserveFirstPassDraft(pending, queries: fixture.queries, media: nil)
        XCTAssertFalse(repeated)
        let saved = try await fixture.reader.getRetainedFirstPassEntry(id: pending.id)
        XCTAssertEqual(saved?.text, Self.original)
        XCTAssertEqual(saved?.transcriptStatus, "needs_review")
        XCTAssertEqual(saved?.detectedLanguage, "en")
        XCTAssertEqual(saved?.qualityFlags, AudioPreparationMetadata.nativeFirstPassPending)
    }

    func testPairedReviewMovesPastEnrolledRowsWithoutWaitingForAFullReviewCyclePerPage() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 800)
        _ = try await fixture.media.register(prior)
        _ = try await pairAgain(fixture)
        // A previous pairing can own a long run of newer, unfinished jobs.
        // Neither re-pairing nor its local metadata walk should reopen those files.
        for index in 0..<28 {
            let enrolled = try await fixedAAC(fixture, age: TimeInterval(20 + 15 * index))
            _ = try await fixture.media.register(enrolled)
        }
        try await fixture.owner.configure(nil)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        let initial = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        XCTAssertFalse(initial, "The first search must be bounded")
        let deferred = LiveAudioContextReader(openConnection: { throw AudioContextReadError.budgetExceeded })
        let readyDuringDeferral = try await scan.prepare(reader: deferred, recoveryWaiting: false, now: fixture.now,
                                                         continuing: true)
        await deferred.close()
        XCTAssertFalse(readyDuringDeferral)
        for _ in 0..<6 {
            let advancing = await scan.hasMoreToCheck
            XCTAssertTrue(advancing)
            if try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now,
                                      continuing: true) { break }
        }
        let finished = await scan.hasMoreToCheck
        XCTAssertFalse(finished)
        let busy = LiveAudioContextReader(openConnection: { throw AudioContextReadError.connectionBusy })
        let buffered = try await scan.prepare(reader: busy, recoveryWaiting: false, now: fixture.now)
        await busy.close()
        XCTAssertTrue(buffered, "A busy reader must not hide an already identified local recording")
        let target = await scan.offer(.recentQuality)?.target
        XCTAssertEqual(target?.candidate.path, prior.relativePath, "A full six-lane wait per page strands earlier audio")
        let reads = await fixture.reads.events
        let calls = await fixture.model.calls
        XCTAssertTrue(reads.isEmpty)
        XCTAssertTrue(calls.isEmpty)
    }

    func testPairedReviewReservesFourthTurnForOldestEarlierRecording() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let oldest = try await fixedAAC(fixture, age: 8 * 86_400)
        _ = try await fixture.media.register(oldest)
        let missed = try await fixedAAC(fixture, age: 7_200, text: Self.missedDraft)
        _ = try await fixture.media.register(missed)
        let recent = try await fixedAAC(fixture, age: 75, text: Self.olderDraft)
        _ = try await fixture.media.register(recent)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        for _ in 0..<4 {
            _ = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        }
        var priority = AudioReviewPriority()
        for _ in 0..<3 { await priority.runTurn { $0 == .recentQuality } }
        XCTAssertTrue(priority.owesHistoricalTurn)
        _ = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)
        let checked = try await fixture.reader.getRetainedFirstPassEntry(id: oldest.rawBatchID)
        XCTAssertTrue(reviewFlags(checked).contains(AudioPreparationMetadata.wordReview))
        let reads = await fixture.reads.events
        XCTAssertTrue(reads.contains(.verified(oldest.relativePath)))
        XCTAssertFalse(reads.contains(.lookup(recent.relativePath)))
        XCTAssertFalse(reads.contains(.lookup(missed.relativePath)))
    }

    func testPairedReviewKeepsEarlierMissedSpeechEligibleAndUsesOnlyItsOwnManifest() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let oldest = try await fixedAAC(fixture, age: 8 * 86_400, text: Self.olderDraft)
        let otherManifest = try await fixture.media.register(oldest)
        let missed = try await fixedAAC(fixture, age: 7 * 86_400)
        _ = try await fixture.media.register(missed)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        for _ in 0..<3 {
            _ = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        }
        let target = await scan.offer(.missedQuality)?.target
        let selected = try XCTUnwrap(target)
        XCTAssertEqual(selected.candidate.path, missed.relativePath)
        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            try await AudioTranscriptionQueries.$earlierReview.withValue(selected) {
                XCTAssertFalse(AudioTranscriptionQueries.permitsReviewMedia(otherManifest))
                let wrong = try await fixture.reader.automaticRecordingForRefinement(
                    batchAudioPath: oldest.relativePath, inputPass: 1)
                XCTAssertNil(wrong)
            }
        }
        // A pre-empted turn is only an in-memory hint. Rediscover it with a
        // fresh authority and the same original recording after a reconnect.
        try await fixture.owner.configure(nil)
        let reconnected = try await pairAgain(fixture)
        let after = try XCTUnwrap(reconnected.earlier)
        for _ in 0..<4 {
            _ = try await after.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        }
        _ = try await runTurn(priority: AudioReviewPriority(), governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: reconnected)
        let checked = try await fixture.reader.getRetainedFirstPassEntry(id: missed.rawBatchID)
        XCTAssertTrue(reviewFlags(checked).contains(AudioPreparationMetadata.wordReview))
        let reads = await fixture.reads.events
        XCTAssertTrue(reads.contains(.verified(missed.relativePath)))
        XCTAssertFalse(reads.contains(.lookup(oldest.relativePath)))
    }

    func testPairedReviewRejectsARecordingReviewedBetweenSelectionAndLoad() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        _ = try await fixture.media.register(prior)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        _ = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        let next = await scan.offer(.recentQuality)?.target
        let target = try XCTUnwrap(next)
        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            try await AudioTranscriptionQueries.$earlierReview.withValue(target) {
                let selected = try await fixture.reader.selectAutomaticRefinement(inputPass: 1,
                    scope: .newestSince(fixture.now.addingTimeInterval(-900)),
                    cursor: nil, excluding: [], requireNearbyContext: false)
                guard case .candidate(let candidate) = selected else { return XCTFail("Missing selected recording") }
                XCTAssertEqual(candidate, target.candidate)
                let before = try await fixture.reader.automaticRecordingForRefinement(
                    batchAudioPath: prior.relativePath, inputPass: 1)
                let changed = try await fixture.queries.markWordingReviewed(batchAudioPath: prior.relativePath,
                    expected: XCTUnwrap(before), mediaIsCurrent: { true })
                XCTAssertTrue(changed)
                let stale = try await fixture.reader.automaticRecordingForRefinement(
                    batchAudioPath: prior.relativePath, inputPass: 1)
                XCTAssertNil(stale, "Review eligibility changed while waiting to load the selected recording")
            }
        }
    }

    func testRevokedPairingTurnCannotConsumeReadyReview() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let recording = try await fixedAAC(fixture, age: 36 * 3_600)
        _ = try await fixture.media.register(recording)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        for _ in 0..<3 {
            _ = try await scan.prepare(reader: fixture.reader, recoveryWaiting: true, now: fixture.now)
        }

        // Cancellation can land on the hop from the priority chooser to
        // this actor. Keep both the prepared row and its turn against WAVE.
        let revoked = BackgroundProcessingPermit(threadCount: 1)
        revoked.cancellation.cancel()
        let stale = await BackgroundProcessingContext.$permit.withValue(revoked) {
            await scan.offer(.missedQuality)?.target
        }
        XCTAssertNil(stale)
        let retry = await scan.offer(.missedQuality)?.target
        XCTAssertEqual(retry?.candidate.path, recording.relativePath)
    }

    func testPairedQualityRetriesTheSameEarlierAACAfterExactReadRevocation() async throws {
        try await checkPairedReviewRetryAfterRevocation(needsContext: false)
    }

    func testPairedContextRetriesTheSameEarlierAACAfterExactReadRevocation() async throws {
        try await checkPairedReviewRetryAfterRevocation(needsContext: true)
    }

    func testPairedQualityRetriesAfterRevocationBeforeGovernedInference() async throws {
        try await checkPairedReviewRetryAfterRevocation(needsContext: false, revokeBeforeInference: true)
    }

    func testPairedContextRetriesAfterLosingMainsDuringMediaVerification() async throws {
        try await checkPairedReviewRetryAfterRevocation(needsContext: true, power: PairedReviewMains())
    }

    func testPairedContextRetriesInjectedDecodeFailureOnPowerLoss() async throws {
        try await checkRecoveryContextAfterDecodeFailure(losesMains: true)
    }

    func testPairedContextMovesOnAfterInjectedDecodeFailureOnMains() async throws {
        try await checkRecoveryContextAfterDecodeFailure(losesMains: false)
    }

    func testPairedContextMovesOnAfterInjectedInvalidFormatEvenOnPowerLoss() async throws {
        try await checkRecoveryContextAfterDecodeFailure(losesMains: true, error: .unsupportedFormat)
    }

    // Inject at the verified-bytes seam. The retry still has to decode real PCM.
    private func checkRecoveryContextAfterDecodeFailure(losesMains: Bool, error: ExactAudioDecodeError = .decodeFailed) async throws {
        let shouldRetry = losesMains && error == .decodeFailed
        let power = losesMains ? PairedReviewMains() : nil
        let failure = OneReviewDecodeFailure(error)
        let fixture = try await makeRecoveryReviewFixture(power: power, decodeFailure: failure)
        let original = try await captureRecoveryWave(fixture)
        try await preserveReviewDraft(id: original.batch.id, text: Self.original, queries: fixture.queries, media: original.proof)
        await failure.arm(path: original.batch.audioPath)
        await fixture.writer.simulateUnsupportedAACForTesting()
        try await saveContext(start: fixture.now.addingTimeInterval(-60), writer: fixture.writer, queries: fixture.queries)
        let originalInput = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: original.batch.audioPath, inputPass: 1)
        let originalMarked = try await fixture.queries.markWordingReviewed(batchAudioPath: original.batch.audioPath,
            expected: XCTUnwrap(originalInput), mediaIsCurrent: { true })
        XCTAssertTrue(originalMarked)
        let before = try await fixture.reader.getRetainedFirstPassEntry(id: original.batch.id)
        let authority = try XCTUnwrap(fixture.owner.localReviewAuthority)
        XCTAssertEqual(authority.route, .recoveryOnly)

        var priority = AudioReviewPriority()
        for _ in 0..<2 { await priority.runTurn { _ in true } }
        priority = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)
        let firstReads = await fixture.reads.events
        XCTAssertEqual(firstReads, [.lookup(original.batch.audioPath), .verified(original.batch.audioPath)])
        let failedPaths = await failure.failedPaths
        XCTAssertEqual(failedPaths, [original.batch.audioPath])
        let firstCalls = await fixture.model.calls
        XCTAssertTrue(firstCalls.isEmpty)
        let afterFailure = try await fixture.reader.getRetainedFirstPassEntry(id: original.batch.id)
        XCTAssertEqual(afterFailure, before)
        XCTAssertFalse(priority.owesHistoricalTurn)
        if let power { XCTAssertFalse(power.onAC) }

        power?.restore()
        let expected: RecoveryReviewRecording
        if shouldRetry {
            expected = original
        } else {
            // Keep the failed recording newer so it would win the next probe without its cooldown.
            let other = try await captureRecoveryWave(fixture, age: 55, frames: 64_000)
            try await preserveReviewDraft(id: other.batch.id, text: Self.olderDraft, queries: fixture.queries, media: other.proof)
            let otherInput = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: other.batch.audioPath, inputPass: 1)
            let otherMarked = try await fixture.queries.markWordingReviewed(batchAudioPath: other.batch.audioPath,
                expected: XCTUnwrap(otherInput), mediaIsCurrent: { true })
            XCTAssertTrue(otherMarked)
            expected = other
        }
        fixture.clock.advance(15)
        await fixture.governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: fixture.now,
            sampleUptime: fixture.clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))

        priority = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)
        let allReads = await fixture.reads.events
        XCTAssertEqual(allReads, firstReads + [.lookup(expected.batch.audioPath), .verified(expected.batch.audioPath)])
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.prompt), [Self.neighbour])
        XCTAssertEqual(calls.map(\.pcm), [expected.pcm])
        XCTAssertEqual(calls.map(\.automaticallyAdmitted), [true])
        let reviewed = try await fixture.reader.getRetainedFirstPassEntry(id: expected.batch.id)
        XCTAssertTrue(reviewFlags(reviewed).contains(AudioPreparationMetadata.contextReview))
        XCTAssertTrue(priority.owesHistoricalTurn)
        if !shouldRetry {
            let stillPending = try await fixture.reader.getRetainedFirstPassEntry(id: original.batch.id)
            XCTAssertEqual(stillPending, before)
        }
    }

    private func checkPairedReviewRetryAfterRevocation(needsContext: Bool, revokeBeforeInference: Bool = false,
                                                      power: PairedReviewMains? = nil) async throws {
        let exactReads = PairedReviewRecordingReads(revokeOnFirstRead: !revokeBeforeInference && power == nil)
        let fixture = try await makeRecoveryReviewFixture(revokeBeforeInference: revokeBeforeInference, power: power) { reader in
            PairedReviewRecordingReader(reader: reader, reads: exactReads)
        }
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        let manifest = try await fixture.media.register(prior)
        if needsContext {
            let start = fixture.now.addingTimeInterval(-95)
            let path = "audio/batch_\(Int64(start.timeIntervalSince1970 * 1000))_microphone_context.m4a"
            try FileManager.default.copyItem(at: prior.fileURL, to: fixture.root.appendingPathComponent(path))
            for pass in [1, 3] {
                _ = try await fixture.queries.insertTranscription(sessionID: nil, text: Self.neighbour,
                    startTime: start, endTime: start.addingTimeInterval(1), source: .microphone, confidence: nil, words: [],
                    audioPath: path, transcriptionPass: pass, batchAudioPath: path)
            }
            let input = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: prior.relativePath, inputPass: 1)
            let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: prior.relativePath,
                expected: XCTUnwrap(input), mediaIsCurrent: { true })
            XCTAssertTrue(marked)
        }
        let before = try await fixture.reader.getRetainedFirstPassEntry(id: prior.rawBatchID)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        let ready = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        XCTAssertTrue(ready)

        var priority = AudioReviewPriority()
        for _ in 0..<2 { await priority.runTurn { _ in true } }
        priority = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)

        let cancelledReads = await exactReads.entries
        XCTAssertEqual(cancelledReads.map(\.path), [prior.relativePath])
        XCTAssertEqual(cancelledReads.map(\.pass), [needsContext ? 2 : 1])
        let cancelledCalls = await fixture.model.calls
        XCTAssertTrue(cancelledCalls.isEmpty)
        let cancelledMedia = await fixture.reads.events
        if revokeBeforeInference {
            let revokedPermitID = await fixture.revokingInference?.revokedPermitID
            XCTAssertNotNil(revokedPermitID)
            XCTAssertEqual(revokedPermitID, cancelledReads.first?.permitID)
            XCTAssertEqual(cancelledMedia, [.lookup(prior.relativePath), .verified(prior.relativePath)])
        } else if let power {
            XCTAssertFalse(power.onAC)
            XCTAssertEqual(cancelledMedia, [.lookup(prior.relativePath), .verified(prior.relativePath)])
        } else {
            XCTAssertTrue(cancelledMedia.isEmpty)
        }
        let cancelledRow = try await fixture.reader.getRetainedFirstPassEntry(id: prior.rawBatchID)
        XCTAssertEqual(cancelledRow, before)
        XCTAssertFalse(priority.owesHistoricalTurn, "Revoking before recognition must leave the third attempt available")

        let coolingDown = try await fixture.governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(coolingDown)
        if let coolingDown { await fixture.governor.release(coolingDown) }
        power?.restore()
        fixture.clock.advance(15)
        await fixture.governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: fixture.now,
            sampleUptime: fixture.clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))

        // Go straight to the next permit with the same authority and prepared target.
        priority = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)
        let retriedReads = await exactReads.entries
        XCTAssertEqual(retriedReads.map(\.path), [prior.relativePath, prior.relativePath])
        XCTAssertEqual(retriedReads.map(\.pass), [needsContext ? 2 : 1, needsContext ? 2 : 1])
        XCTAssertEqual(Set(retriedReads.map(\.permitID)).count, 2)
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.prompt), [needsContext ? Self.neighbour : nil])
        XCTAssertEqual(calls.map(\.automaticallyAdmitted), [true])
        let pcm = try AudioFileDecoder.decodeVerified(Data(contentsOf: prior.fileURL), expectedFrames: manifest.frameCount).data
        XCTAssertEqual(calls.map(\.pcm), [pcm])
        let completed = try await fixture.reader.getRetainedFirstPassEntry(id: prior.rawBatchID)
        XCTAssertEqual(completed?.text, Self.original)
        let receipt = needsContext ? AudioPreparationMetadata.contextReview : AudioPreparationMetadata.wordReview
        XCTAssertTrue(reviewFlags(completed).contains(receipt))
        XCTAssertTrue(priority.owesHistoricalTurn, "The started attempt must consume the third slot exactly once")
    }

    func testPairedReviewRechecksTheExactRowBeforeStartingTheModel() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        _ = try await fixture.media.register(prior)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        let eligible = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        XCTAssertTrue(eligible)
        let original = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: prior.relativePath, inputPass: 1)
        let reviewed = try await fixture.queries.markWordingReviewed(batchAudioPath: prior.relativePath,
            expected: XCTUnwrap(original), mediaIsCurrent: { true })
        XCTAssertTrue(reviewed)
        _ = try await runTurn(priority: AudioReviewPriority(), governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)
        let calls = await fixture.model.calls
        let reads = await fixture.reads.events
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(reads.isEmpty)
    }

    func testPairedReviewRetiresEarlierAACDuringInferenceWithoutChangingSavedWords() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        _ = try await fixture.media.register(prior)
        let initial = try await fixture.reader.getRetainedFirstPassEntry(id: prior.rawBatchID)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        let eligible = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        XCTAssertTrue(eligible)
        let gate = AsyncStream<Void>.makeStream()
        await fixture.model.holdNextResult(until: gate.stream)
        let task = Task {
            var priority = AudioReviewPriority()
            return await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: fixture.governor,
                quality: fixture.quality, context: fixture.context, authority: authority, stillEnabled: { true })
        }
        defer { gate.continuation.finish(); task.cancel() }
        try await waitForReviewFixture("The earlier AAC must reach the model without a companion job") {
            await fixture.model.calls.count == 1
        }
        let next = fixture.owner.reserveConfiguration()
        gate.continuation.finish()
        _ = await task.value
        try await fixture.owner.configure(nil, reservation: next)
        let after = try await fixture.reader.getRetainedFirstPassEntry(id: prior.rawBatchID)
        XCTAssertEqual(initial, after)
    }

    func testPairedReviewChecksEarlierContextWithoutChangingTheFirstReading() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        try await fixture.owner.configure(nil)
        let prior = try await fixedAAC(fixture, age: 75)
        let manifest = try await fixture.media.register(prior)
        try await saveContext(start: fixture.now.addingTimeInterval(-85), writer: fixture.writer, queries: fixture.queries)
        let initial = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: prior.relativePath, inputPass: 1)
        let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: prior.relativePath,
            expected: XCTUnwrap(initial), mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let authority = try await pairAgain(fixture)
        let scan = try XCTUnwrap(authority.earlier)
        _ = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        let eligible = try await scan.prepare(reader: fixture.reader, recoveryWaiting: false, now: fixture.now)
        XCTAssertTrue(eligible)
        _ = try await runTurn(priority: AudioReviewPriority(), governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: authority)
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.prompt), [Self.neighbour])
        let result = try await fixture.reader.getRetainedFirstPassEntry(id: prior.rawBatchID)
        XCTAssertEqual(result?.text, Self.original)
        XCTAssertTrue(reviewFlags(result).contains(AudioPreparationMetadata.contextReview))
        let assignment = try await fixture.markers.companionBatchCandidate(manifestID: manifest.id)
        XCTAssertNil(assignment)
    }

    func testRecoveryOnlyQualityReviewsRetainedWaveAheadOfNewerAAC() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        let recovered = try await captureRecoveryWave(fixture)
        try await preserveReviewDraft(id: recovered.batch.id, text: Self.original, queries: fixture.queries, media: recovered.proof)
        let ordinary = try await fixedAAC(fixture, age: 20, text: Self.olderDraft)
        let ordinaryManifest = try await fixture.media.register(ordinary)
        XCTAssertEqual(ordinary.fileURL.pathExtension, "m4a")
        let enrolled = try await fixture.markers.companionBatchCandidate(manifestID: ordinaryManifest.id)
        XCTAssertEqual(enrolled?.manifest, ordinaryManifest)
        let ordinaryBefore = try await fixture.reader.getRetainedFirstPassEntry(id: ordinary.rawBatchID)
        let pending = try await fixture.reader.hasRecoveryRecordingsForReview()
        XCTAssertTrue(pending)
        do {
            _ = try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
                try await ServiceContainer.verifiedReviewBytes(for: ordinaryManifest, source: .microphone,
                                                               reader: fixture.media)
            }
            XCTFail("A recovery turn must not load ordinary audio")
        } catch MarkerAudioMediaError.invalidMedia {}
        try await assertDefaultReviewPicks(ordinary.relativePath, pass: 1, fixture: fixture)

        try await runRecoveryReview(fixture, recording: recovered, prompt: nil)

        let after = try await fixture.reader.getRetainedFirstPassEntry(id: recovered.batch.id)
        XCTAssertEqual(after?.text, Self.original)
        XCTAssertEqual(after?.transcriptionPass, 1)
        XCTAssertEqual(after?.transcriptStatus, "needs_review")
        XCTAssertEqual(reviewFlags(after), [AudioPreparationMetadata.nativeFirstPassPending,
            AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested])
        let ordinaryAfter = try await fixture.reader.getRetainedFirstPassEntry(id: ordinary.rawBatchID)
        XCTAssertEqual(ordinaryAfter, ordinaryBefore)
    }

    func testRecoveryOnlyContextReviewsVerifiedWaveAheadOfUnregisteredWave() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        let recovered = try await captureRecoveryWave(fixture)
        try await preserveReviewDraft(id: recovered.batch.id, text: Self.original, queries: fixture.queries, media: recovered.proof)
        let unregisteredWriter = AudioSegmentWriter(storageRoot: fixture.root)
        await unregisteredWriter.simulateUnsupportedAACForTesting()
        let unregistered = try await saveFinishedDraft(start: fixture.now.addingTimeInterval(-20),
            writer: unregisteredWriter, queries: fixture.queries, root: fixture.root, text: Self.missedDraft, frames: 64_000)
        XCTAssertTrue(AudioRecoveryPath.isRecording(unregistered.relativePath))
        let absent = try await fixture.markers.audioManifest(relativePath: unregistered.relativePath)
        XCTAssertNil(absent)
        try await saveContext(start: fixture.now.addingTimeInterval(-45), writer: fixture.writer, queries: fixture.queries)

        for path in [recovered.batch.audioPath, unregistered.relativePath] {
            let input = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
            let recording = try XCTUnwrap(input)
            let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                mediaIsCurrent: { true })
            XCTAssertTrue(marked)
        }
        let before = try await fixture.reader.getRetainedFirstPassEntry(id: recovered.batch.id)
        let unregisteredBefore = try await fixture.reader.getRetainedFirstPassEntry(id: unregistered.rawBatchID)
        try await assertDefaultReviewPicks(unregistered.relativePath, pass: 2, fixture: fixture)

        try await runRecoveryReview(fixture, recording: recovered, prompt: Self.neighbour,
            unregisteredPath: unregistered.relativePath)

        let after = try await fixture.reader.getRetainedFirstPassEntry(id: recovered.batch.id)
        XCTAssertEqual(after?.text, Self.original)
        XCTAssertEqual(after?.transcriptionPass, 1)
        XCTAssertEqual(after?.transcriptStatus, "needs_review")
        XCTAssertEqual(reviewFlags(after), reviewFlags(before).union([AudioPreparationMetadata.contextReview]))
        let unregisteredAfter = try await fixture.reader.getRetainedFirstPassEntry(id: unregistered.rawBatchID)
        XCTAssertEqual(unregisteredAfter, unregisteredBefore)
        let candidates = try await fixture.markers.companionBatchCandidates(now: Date(), limit: 8)
        XCTAssertTrue(candidates.isEmpty)
    }

    func testRecoveryOnlyHistoricalContextOpensPairedReviewForRetainedWave() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        let age = AudioTranscriptionQueries.missedReviewWindow + 600
        let recovered = try await captureRecoveryWave(fixture, age: age)
        try await preserveReviewDraft(id: recovered.batch.id, text: Self.original, queries: fixture.queries, media: recovered.proof)
        let path = recovered.batch.audioPath
        let input = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
        let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: path, expected: XCTUnwrap(input),
            needsContext: true, mediaIsCurrent: { true })
        XCTAssertTrue(marked)
        let retained = try await fixture.reader.getRetainedFirstPassEntry(id: recovered.batch.id)
        let before = try XCTUnwrap(retained)
        XCTAssertEqual(reviewFlags(before), [AudioPreparationMetadata.nativeFirstPassPending,
            AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested])

        let ordinary = try await fixedAAC(fixture, age: 20, text: Self.olderDraft)
        let ordinaryManifest = try await fixture.media.register(ordinary)
        let ordinaryBefore = try await fixture.reader.getRetainedFirstPassEntry(id: ordinary.rawBatchID)
        let ordinaryBytes = try Data(contentsOf: ordinary.fileURL)
        let withoutHint = try await fixture.reader.hasRecoveryRecordingsForReview()
        XCTAssertFalse(withoutHint)

        // The earlier sentence is settled on the same input track. Use pinned
        // AAC so the fixture does not depend on the host's native AAC encoder.
        try await saveSettledAACContext(fixture, age: age + 20, text: Self.neighbour)

        let recoveryWaiting = try await fixture.reader.hasRecoveryRecordingsForReview()
        XCTAssertTrue(recoveryWaiting, "A historical draft awaiting context must open the paired review gate")

        try await runRecoveryReview(fixture, recording: recovered, prompt: Self.neighbour)

        let after = try await fixture.reader.getRetainedFirstPassEntry(id: recovered.batch.id)
        XCTAssertEqual(after?.text, before.text)
        XCTAssertEqual(after?.transcriptionPass, 1)
        XCTAssertEqual(after?.transcriptStatus, before.transcriptStatus)
        XCTAssertEqual(reviewFlags(after), reviewFlags(before).union([AudioPreparationMetadata.contextReview]))
        let moreRecovery = try await fixture.reader.hasRecoveryRecordingsForReview()
        XCTAssertFalse(moreRecovery)
        let ordinaryAfter = try await fixture.reader.getRetainedFirstPassEntry(id: ordinary.rawBatchID)
        let ordinaryDelivery = try await fixture.markers.companionBatchCandidate(manifestID: ordinaryManifest.id)
        XCTAssertEqual(ordinaryAfter, ordinaryBefore)
        XCTAssertEqual(ordinaryDelivery?.manifest, ordinaryManifest)
        XCTAssertEqual(try Data(contentsOf: ordinary.fileURL), ordinaryBytes)
    }

    func testRecoveryOnlyLegacyHistoricalContextMovesPastAnOverlapOnlyDraft() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let fixture = try await makeRecoveryReviewFixture(scheduler: scheduler)
        let authority = try XCTUnwrap(fixture.owner.localReviewAuthority)
        let age = AudioTranscriptionQueries.missedReviewWindow + 600
        let older = try await captureRecoveryWave(fixture, age: age + 60, frames: 64_000)
        try await preserveReviewDraft(id: older.batch.id, text: Self.olderDraft, queries: fixture.queries, media: older.proof)
        let target = try await captureRecoveryWave(fixture, age: age)
        try await preserveReviewDraft(id: target.batch.id, text: Self.original, queries: fixture.queries, media: target.proof)
        for wave in [older, target] {
            let path = wave.batch.audioPath
            let input = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 1)
            let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: path, expected: XCTUnwrap(input),
                needsContext: true, mediaIsCurrent: { true })
            XCTAssertTrue(marked)
        }
        try await saveSettledAACContext(fixture, age: age + 80, text: Self.olderDraft)
        try await saveSettledAACContext(fixture, age: age + 20, text: Self.neighbour)
        let olderInput = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: older.batch.audioPath, inputPass: 1)
        let olderRecording = try XCTUnwrap(olderInput)
        let overlap = try await fixture.reader.automaticNearbyRefinementText(forBatchPath: older.batch.audioPath,
            recording: olderRecording)
        XCTAssertEqual(overlap, Self.olderDraft)
        XCTAssertTrue(AudioRefinementHint.independentContext(try XCTUnwrap(overlap), saved: olderRecording.inputText).isEmpty)

        let ordinary = try await fixedAAC(fixture, age: 20, text: Self.missedDraft)
        let ordinaryManifest = try await fixture.media.register(ordinary)
        let ordinaryBefore = try await fixture.reader.getRetainedFirstPassEntry(id: ordinary.rawBatchID)
        let ordinaryBytes = try Data(contentsOf: ordinary.fileURL)
        let olderBefore = try await fixture.reader.getRetainedFirstPassEntry(id: older.batch.id)
        let targetBefore = try await fixture.reader.getRetainedFirstPassEntry(id: target.batch.id)
        XCTAssertTrue(reviewFlags(olderBefore).contains(AudioPreparationMetadata.contextRequested))
        XCTAssertTrue(reviewFlags(targetBefore).contains(AudioPreparationMetadata.contextRequested))

        // Model the legacy store without the path index. Keep the original capture receipts and media registrations.
        let connection = await fixture.database.getConnection()
        let db = try XCTUnwrap(connection)
        let ids: [PipelineSQL.Value] = [.integer(older.batch.id), .integer(target.batch.id)]
        try PipelineSQL.execute(db, "DELETE FROM main.retrace_recovery_review_sources WHERE raw_id IN (?,?)", ids)
        XCTAssertEqual(sqlite3_changes(db), 2)
        let receipts = try PipelineSQL.integers(db,
            "SELECT COUNT(*) FROM main.retrace_recovery_recording WHERE raw_id IN (?,?)", ids)
        XCTAssertEqual(receipts, [2])

        var priority = AudioReviewPriority()
        for _ in 0..<4 {
            let available = try await fixture.reader.hasRecoveryRecordingsForReview()
            if available {
                priority = try await runTurn(priority: priority, governor: fixture.governor, quality: fixture.quality,
                    context: fixture.context, now: fixture.now, authority: authority)
                let calls = await fixture.model.calls
                if !calls.isEmpty { break }
            }
            fixture.clock.advance(15)
            scheduler.grant()
            await fixture.governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: fixture.now,
                sampleUptime: fixture.clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
                oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        }

        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.pcm), [target.pcm], "The later WAVE must reach the recogniser within four wakes")
        XCTAssertEqual(calls.map(\.prompt), [Self.neighbour])
        XCTAssertEqual(calls.map(\.automaticallyAdmitted), [true])
        let reads = await fixture.reads.events
        XCTAssertEqual(reads, [.lookup(target.batch.audioPath), .verified(target.batch.audioPath)])
        let olderAfter = try await fixture.reader.getRetainedFirstPassEntry(id: older.batch.id)
        XCTAssertEqual(olderAfter, olderBefore)
        let targetAfter = try await fixture.reader.getRetainedFirstPassEntry(id: target.batch.id)
        XCTAssertEqual(targetAfter?.text, targetBefore?.text)
        XCTAssertEqual(targetAfter?.transcriptionPass, 1)
        XCTAssertEqual(targetAfter?.transcriptStatus, targetBefore?.transcriptStatus)
        XCTAssertEqual(reviewFlags(targetAfter), reviewFlags(targetBefore).union([AudioPreparationMetadata.contextReview]))
        for wave in [older, target] {
            let manifest = try await fixture.markers.audioManifest(relativePath: wave.batch.audioPath)
            XCTAssertEqual(manifest, wave.manifest)
            XCTAssertEqual(try Data(contentsOf: wave.file), wave.bytes)
        }
        let ordinaryAfter = try await fixture.reader.getRetainedFirstPassEntry(id: ordinary.rawBatchID)
        let ordinaryDelivery = try await fixture.markers.companionBatchCandidate(manifestID: ordinaryManifest.id)
        XCTAssertEqual(ordinaryAfter, ordinaryBefore)
        XCTAssertEqual(ordinaryDelivery?.manifest, ordinaryManifest)
        XCTAssertEqual(try Data(contentsOf: ordinary.fileURL), ordinaryBytes)
    }

    private func saveSettledAACContext(_ fixture: RecoveryReviewFixture, age: TimeInterval, text: String) async throws {
        let hint = try await fixedAAC(fixture, age: age, prepareDraft: false)
        let pending = try await fixture.queries.getUntranscribedBatches()
        let hintBatch = try XCTUnwrap(pending.first { $0.id == hint.rawBatchID })
        let completed = try await fixture.queries.completePendingRawBatch(hintBatch, with: [
            (sessionID: nil, text: text, startTime: hint.startTimestamp, endTime: hint.endTimestamp,
                source: hint.source, confidence: nil, words: [], audioPath: hint.relativePath, transcriptionPass: 1,
                batchAudioPath: hint.relativePath, transcriptStatus: "transcribed", detectedLanguage: "en",
                audioVariant: "raw", qualityFlags: nil)
        ])
        XCTAssertTrue(completed)
        _ = try await fixture.queries.insertTranscription(sessionID: nil, text: text,
            startTime: hint.startTimestamp, endTime: hint.endTimestamp, source: hint.source, confidence: nil, words: [],
            audioPath: hint.relativePath, transcriptionPass: 3, batchAudioPath: hint.relativePath)
    }

    func testRecoveryOnlyQualityReviewsCompletedFirstPassWaveAfterRawRowRetires() async throws {
        let fixture = try await makeRecoveryReviewFixture()
        let recovered = try await captureRecoveryWave(fixture)
        let batch = recovered.batch
        let completed = try await fixture.queries.completePendingRawBatch(batch, with: [
            (sessionID: nil, text: Self.original, startTime: batch.startTime, endTime: batch.endTime, source: batch.source,
                confidence: nil, words: [], audioPath: batch.audioPath, transcriptionPass: 1, batchAudioPath: batch.audioPath,
                transcriptStatus: "transcribed", detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)
        ], verifiedExcerptMedia: recovered.proof)
        XCTAssertTrue(completed)
        let retired = try await fixture.reader.getRetainedFirstPassEntry(id: batch.id)
        XCTAssertNil(retired)
        let before = try await fixture.queries.getContextBatchEntries(batchAudioPath: batch.audioPath)
        let firstPass = try XCTUnwrap(before.first)
        XCTAssertEqual(before.count, 1)

        try await runRecoveryReview(fixture, recording: recovered, prompt: nil)

        let found = try await fixture.queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(found.map(\.id), [firstPass.id])
        XCTAssertEqual(found.map(\.text), [Self.original])
        XCTAssertEqual(found.map(\.transcriptionPass), [1])
        XCTAssertTrue(reviewFlags(found.first).contains(AudioPreparationMetadata.wordReview))
    }

    private struct RecoveryReviewFixture {
        let database: DatabaseManager
        let adapter: DataAdapter
        let owner: CompanionController
        let root: URL
        let now: Date
        let queries: AudioTranscriptionQueries
        let reader: LiveAudioContextReader
        let writer: AudioSegmentWriter
        let markers: TimelineMarkerService
        let media: MarkerAudioMediaService
        let governor: BackgroundProcessingGovernor
        let clock: QuietGrantClock
        let model: BacklogReviewTranscriber
        let revokingInference: RevokeBeforeReviewInference?
        let reads: RecoveryReviewMediaReads
        let quality: AudioRefinementManager
        let context: AudioContextualRefinementManager
    }

    private func makeRecoveryReviewFixture(
        revokeBeforeInference: Bool = false,
        power: PairedReviewMains? = nil,
        decodeFailure: OneReviewDecodeFailure? = nil,
        existingRoot: URL? = nil,
        now: Date = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
        paired: Bool = true,
        privacy: AudioPrivacyOutput? = nil,
        scheduler: ConsumableBackgroundGrant = .init(),
        lowPower: Bool = false,
        observeMedia: (@Sendable (ReviewMediaRead) async -> Void)? = nil,
        wrapReader: (@Sendable (LiveAudioContextReader) -> any AutomaticAudioReviewReading)? = nil
    ) async throws -> RecoveryReviewFixture {
        let root = existingRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("automatic-wave-review-\(UUID())")
        if existingRoot == nil {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            addTeardownBlock { try FileManager.default.removeItem(at: root) }
        }
        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let reader = LiveAudioContextReader(database: database)
        addTeardownBlock { await reader.close() }
        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        addTeardownBlock { try await markers.close() }
        let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
        try await adapter.initialize()
        addTeardownBlock { await adapter.shutdown() }
        let recall = ProgressiveRecallService(database: database, adapter: adapter, configuration: { CaptureConfig() },
            imageReader: { _ in throw EvidenceUnavailableReason.recordingMissing })
        let owner = CompanionController(storageRoot: root.appendingPathComponent("companion"), nativeStoreID: storeID,
            databasePath: root.appendingPathComponent("recordings.db").path, adapter: adapter, recall: recall,
            markers: markers, verifiedBytes: { _ in throw CompanionError.unavailable }, policy: {},
            transportWrapper: { _ in OfflineReviewTransport() })
        addTeardownBlock { try await owner.close() }
        if paired {
            try await owner.configure(.init(endpoint: URL(string: "http://127.0.0.1:9013/retrace-companion")!,
                                            bearerToken: String(repeating: "x", count: 48)))
            let enrollment = try await markers.companionEnrollment()
            XCTAssertEqual(enrollment?.active, true)
            XCTAssertEqual(owner.localReviewAuthority?.route, .recoveryOnly)
        } else {
            try await owner.configure(nil)
        }
        let media: MarkerAudioMediaService
        if let privacy {
            media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID },
                output: privacy, check: { _ in })
        } else {
            media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        }

        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now },
            reviewOnMains: { power?.onAC ?? true })
        addTeardownBlock { await governor.close() }
        await governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .init(observedAt: now,
            sampleUptime: clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        let model = BacklogReviewTranscriber(text: Self.regression, governor: governor)
        let governedInference = BackgroundTranscriptionService(service: model, governor: governor)
        let revokingInference = revokeBeforeInference ? RevokeBeforeReviewInference(service: governedInference) : nil
        let inference: any TranscriptionProtocol
        if let revokingInference { inference = revokingInference }
        else { inference = governedInference }
        let writer = AudioSegmentWriter(storageRoot: root)
        let reads = RecoveryReviewMediaReads()
        let mediaReader = verifiedMediaReader(markers: markers, media: media, decodeFailure: decodeFailure, privacy: privacy, observe: { event in
            await reads.append(event)
            if case .verified = event { power?.disconnectOnce() }
            await observeMedia?(event)
        })
        let automaticReader: AutomaticAudioReviewReader = { wrapReader?(reader) ?? reader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (power?.onAC ?? true, lowPower) })
        return .init(database: database, adapter: adapter, owner: owner, root: root, now: now, queries: queries, reader: reader, writer: writer, markers: markers,
            media: media, governor: governor, clock: clock, model: model, revokingInference: revokingInference,
            reads: reads, quality: quality, context: context)
    }

    private struct RecoveryReviewRecording {
        var proof: UntranscribedBatch.VerifiedMedia {
            .init(rowID: batch.id, manifest: manifest, privacyFence: .init(), isCurrent: { true })
        }

        let batch: UntranscribedBatch
        let manifest: AudioMediaManifest
        let file: URL
        let bytes: Data
        let pcm: Data
    }

    private func captureRecoveryWave(_ fixture: RecoveryReviewFixture, age: TimeInterval = 35,
                                     frames: Int = 48_000, authoredPCM: Data? = nil) async throws -> RecoveryReviewRecording {
        let pcm = authoredPCM ?? signal(frames: frames)
        let start = fixture.now.addingTimeInterval(-age)
        let duration = Double(frames) / 16_000
        let waveWriter = AudioSegmentWriter(storageRoot: fixture.root)
        await waveWriter.simulateUnsupportedAACForTesting()
        // The real capture writer stages, publishes and acknowledges a recovery recording.
        // The mock first-pass model leaves its saved row pending for each test to prepare.
        let capture = AudioProcessingManager(transcriptionService: MockTranscriptionService(),
            transcriptionQueries: fixture.queries, audioWriter: waveWriter, governor: fixture.governor,
            config: .init(maxBufferDuration: duration))
        let media = fixture.media
        let installed = await capture.setPersistedBatchRegistration { try await media.register($0) }
        XCTAssertTrue(installed)
        let packet = CapturedAudio(timestamp: start, audioData: pcm, duration: duration, source: .microphone,
            sampleIdentity: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: Int64(frames), sampleRate: 16_000, approximateOrigin: start))
        await capture.startProcessing(audioStream: AsyncStream { $0.yield(packet); $0.finish() })

        let pending = try await fixture.queries.getUntranscribedBatches()
        XCTAssertEqual(pending.count, 1)
        let batch = try XCTUnwrap(pending.first)
        XCTAssertTrue(AudioRecoveryPath.isRecording(batch.audioPath))
        let registered = try await fixture.markers.audioManifest(relativePath: batch.audioPath)
        let manifest = try XCTUnwrap(registered)
        let journal = try await waveWriter.pendingRecoveryRecordings()
        XCTAssertTrue(journal.ready.isEmpty)
        XCTAssertFalse(journal.incomplete)
        let file = fixture.root.appendingPathComponent(batch.audioPath)
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(try AudioFileDecoder.decodeRecoveryPCM(bytes).data, pcm)
        return .init(batch: batch, manifest: manifest, file: file, bytes: bytes, pcm: pcm)
    }

    private func assertDefaultReviewPicks(_ path: String, pass: Int, fixture: RecoveryReviewFixture) async throws {
        let selected = try await fixture.reader.selectAutomaticRefinement(inputPass: pass,
            recentSince: fixture.now.addingTimeInterval(-900), before: nil, excluding: [], requireNearbyContext: pass == 2)
        guard case .candidate(let candidate) = selected else {
            return XCTFail("The ordinary review queue should offer the newer recording")
        }
        XCTAssertEqual(candidate.path, path)
    }

    private func runRecoveryReview(_ fixture: RecoveryReviewFixture, recording: RecoveryReviewRecording,
                                   prompt: String?, unregisteredPath: String? = nil) async throws {
        _ = try await runTurn(priority: AudioReviewPriority(), governor: fixture.governor, quality: fixture.quality,
            context: fixture.context, now: fixture.now, authority: try XCTUnwrap(fixture.owner.localReviewAuthority))
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.map(\.pcm), [recording.pcm])
        XCTAssertEqual(calls.map(\.prompt), [prompt])
        XCTAssertTrue(calls.allSatisfy(\.automaticallyAdmitted))
        let reads = await fixture.reads.events
        let target = recording.batch.audioPath
        XCTAssertTrue(reads.contains(.verified(target)))
        XCTAssertTrue(reads.allSatisfy { event in
            event == .lookup(target) || event == .verified(target) || event == unregisteredPath.map(ReviewMediaRead.lookup)
        })
        if let unregisteredPath {
            XCTAssertLessThanOrEqual(reads.filter { $0 == .lookup(unregisteredPath) }.count, 1)
        }
        XCTAssertEqual(try Data(contentsOf: recording.file), recording.bytes)
        let manifest = try await fixture.markers.audioManifest(relativePath: recording.batch.audioPath)
        XCTAssertEqual(manifest, recording.manifest)
        let delivery = try await fixture.markers.companionBatchCandidate(manifestID: recording.manifest.id)
        XCTAssertNil(delivery)
    }

    func testSlowQualityReviewCommitsAfterShortPauseTimeoutsWithoutAnIdleGrant() async throws {
        try await checkSlowMainsRecovery(needsContext: false)
    }

    func testSlowContextReviewCommitsAfterShortPauseTimeoutsWithoutAnIdleGrant() async throws {
        try await checkSlowMainsRecovery(needsContext: true)
    }

    func testMissedQualityCommitsOnRecoveryDespiteNewerDrafts() async throws {
        try await checkMissedReviewRecovery(needsContext: false)
    }

    func testMissedContextCommitsOnRecoveryDespiteNewerDrafts() async throws {
        try await checkMissedReviewRecovery(needsContext: true)
    }

    private func checkMissedReviewRecovery(needsContext: Bool) async throws {
        let grant = ConsumableBackgroundGrant()
        grant.finish(deferred: true)
        let fixture = try await makeRecoveryReviewFixture(paired: false, scheduler: grant)
        let authority = try XCTUnwrap(fixture.owner.localReviewAuthority)
        XCTAssertEqual(authority.route, .standalone)
        let governor = fixture.governor, clock = fixture.clock, now = fixture.now
        let quality = fixture.quality, context = fixture.context, model = fixture.model

        func saveDraft(age: TimeInterval, frames: Int64, contextual: Bool = false) async throws -> PersistedAudioBatchReceipt {
            let start = now.addingTimeInterval(-age)
            let draft = try await saveFinishedDraft(start: start, writer: fixture.writer, queries: fixture.queries,
                root: fixture.root, frames: frames)
            _ = try await fixture.media.registerAuthoredBatch(draft)
            if contextual {
                try await saveContext(start: start.addingTimeInterval(-10), writer: fixture.writer, queries: fixture.queries)
                let input = try await fixture.reader.automaticRecordingForRefinement(batchAudioPath: draft.relativePath, inputPass: 1)
                let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: draft.relativePath,
                    expected: XCTUnwrap(input), mediaIsCurrent: { true })
                XCTAssertTrue(marked)
            }
            return draft
        }

        let interrupted = try await saveDraft(age: 2 * 3_600, frames: 48_000, contextual: needsContext)
        // A submitted attempt cools its row independently of the lane. Use another
        // eligible recording in that lane so the test needs no real-time row cooldown.
        let missed = try await saveDraft(age: 3 * 3_600, frames: 56_000, contextual: needsContext)
        let history = try await saveDraft(age: 8 * 86_400, frames: 40_000)
        let recentContext = try await saveDraft(age: 80, frames: 44_000, contextual: true)
        let newer = try await saveDraft(age: 15, frames: 52_000)

        func refresh(idle: Double) async {
            await governor.updateEnvironment(.init(idleSeconds: idle, resourceUsage: .init(
                observedAt: now, sampleUptime: clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
                oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        }

        func heldReview(_ priority: AudioReviewPriority, expires: Bool) async throws -> AudioReviewPriority {
            let before = await model.calls.count
            let gate = AsyncStream<Void>.makeStream()
            await model.holdNextResult(until: gate.stream)
            return try await withThrowingTaskGroup(of: AudioReviewPriority.self) { group in
                group.addTask {
                    var next = priority
                    let rest = await AppCoordinator.runLocalAudioRefinementTurn(priority: &next, governor: governor,
                        quality: quality, context: context, now: { now }, authority: authority, stillEnabled: { true })
                    XCTAssertEqual(rest, .seconds(15))
                    return next
                }
                defer {
                    gate.continuation.finish()
                    group.cancelAll()
                }
                try await waitForReviewFixture("The review should reach inference before the clock advances") {
                    await model.calls.count == before + 1
                }
                clock.advance(expires ? 15 : 20)
                await refresh(idle: expires ? 25 : 80)
                let status = await governor.automaticReviewStatus()
                XCTAssertEqual(status, expires ? .idle : .admitted)
                gate.continuation.finish()
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw ReviewTimeout()
                }
                let completed = try await group.next()
                return try XCTUnwrap(completed)
            }
        }

        var priority = AudioReviewPriority()
        let earlierLanes: [AudioReviewPriority.Lane] = [
            .recentQuality, .recentQuality, .recentContext, .historicalQuality,
            .recentQuality, .recentQuality, .recentContext, .historicalContext, .recentQuality,
        ]
        for lane in earlierLanes { await priority.runTurn { $0 == lane } }

        // Model unrelated short timeouts through ordinary permits. The actual
        // missed timeout and each recovery turn go through the app coordinator.
        func timeout(_ lane: AudioReviewPriority.Lane, after delay: Double = 15) async throws {
            clock.advance(delay)
            await refresh(idle: 10)
            let offer = try await governor.tryAcquire(.localAudioRefinement)
            let permit = try XCTUnwrap(offer)
            await governor.noteAutomaticReviewSubmitted(permit)
            clock.advance(15)
            await refresh(idle: 25)
            XCTAssertTrue(permit.cancellation.isCancelled)
            _ = await governor.finishAutomaticReview(permit)
            await priority.runTurn { $0 == lane }
        }

        let interruptedBefore = try await fixture.reader.getRetainedFirstPassEntry(id: interrupted.rawBatchID)
        let missedBefore = try await fixture.reader.getRetainedFirstPassEntry(id: missed.rawBatchID)
        let newerBefore = try await fixture.reader.getRetainedFirstPassEntry(id: newer.rawBatchID)
        await refresh(idle: 10)
        priority = try await heldReview(priority, expires: true) // #10 missed
        try await timeout(.recentContext) // #11

        clock.advance(15)
        await refresh(idle: 60)
        priority = try await runTurn(priority: priority, governor: governor, quality: quality,
            context: context, now: now, authority: authority) // #12 historical
        let historyAfter = try await fixture.reader.getRetainedFirstPassEntry(id: history.rawBatchID)
        XCTAssertTrue(reviewFlags(historyAfter).contains(AudioPreparationMetadata.wordReview))

        try await timeout(.recentQuality, after: 300) // #13, after the deferral expires
        try await timeout(.recentQuality) // #14
        clock.advance(15)
        await refresh(idle: 60)
        priority = try await runTurn(priority: priority, governor: governor, quality: quality,
            context: context, now: now, authority: authority) // #15 recent context
        let recentAfter = try await fixture.reader.getRetainedFirstPassEntry(id: recentContext.rawBatchID)
        XCTAssertTrue(reviewFlags(recentAfter).contains(AudioPreparationMetadata.contextReview))

        try await timeout(.historicalContext, after: 300) // #16
        try await timeout(.recentQuality) // #17
        clock.advance(15)
        await refresh(idle: 60)
        try await assertDefaultReviewPicks(newer.relativePath, pass: 1, fixture: fixture)
        priority = try await heldReview(priority, expires: false) // #18 missed recovery

        let interruptedAfter = try await fixture.reader.getRetainedFirstPassEntry(id: interrupted.rawBatchID)
        let missedAfter = try await fixture.reader.getRetainedFirstPassEntry(id: missed.rawBatchID)
        let newerAfter = try await fixture.reader.getRetainedFirstPassEntry(id: newer.rawBatchID)
        let receipt = needsContext ? AudioPreparationMetadata.contextReview : AudioPreparationMetadata.wordReview
        XCTAssertEqual(interruptedAfter, interruptedBefore)
        XCTAssertFalse(reviewFlags(missedBefore).contains(receipt))
        XCTAssertTrue(reviewFlags(missedAfter).contains(receipt))
        XCTAssertEqual(missedAfter?.text, Self.original)
        XCTAssertEqual(missedAfter?.transcriptionPass, 1)
        XCTAssertEqual(newerAfter, newerBefore)

        // The successful 20-second reread left room for a fresh recording.
        // Confirm the real coordinator's durable receipt unlocks one further
        // turn, with a new selection and a separate exact media verification.
        clock.advance(15)
        await refresh(idle: 95)
        _ = try await heldReview(priority, expires: false) // #19 back to fresh speech
        let freshResult = try await fixture.reader.getRetainedFirstPassEntry(id: newer.rawBatchID)
        XCTAssertFalse(reviewFlags(newerBefore).contains(AudioPreparationMetadata.wordReview))
        XCTAssertTrue(reviewFlags(freshResult).contains(AudioPreparationMetadata.wordReview))
        XCTAssertEqual(freshResult?.text, newerBefore?.text)
        let calls = await model.calls
        let verified = await fixture.reads.events.filter {
            if case .verified = $0 { return true }
            return false
        }
        let expected = [interrupted, history, recentContext, missed, newer]
        XCTAssertEqual(verified, expected.map { .verified($0.relativePath) })
        XCTAssertEqual(calls.map(\.pcm.count), expected.map { Int($0.frameCount * 2) })
        XCTAssertEqual(calls.map(\.prompt), [needsContext ? Self.neighbour : nil, nil, Self.neighbour, needsContext ? Self.neighbour : nil, nil])
        XCTAssertTrue(calls.allSatisfy(\.automaticallyAdmitted))
        XCTAssertFalse(grant.allowsProcessing)
    }

    // The prior timeouts describe this host, not a claim against this fresh recording.
    // The next eligible turn must reach a durable decision, without another first-pass
    // request being needed to wake it and without publishing a poorer candidate.
    private func checkSlowMainsRecovery(needsContext: Bool) async throws {
        let grant = ConsumableBackgroundGrant()
        grant.finish(deferred: true)
        let fixture = try await makeRecoveryReviewFixture(paired: false, scheduler: grant)
        let target = try await captureRecoveryWave(fixture)
        let id = target.batch.id
        try await preserveReviewDraft(id: id, text: Self.original, queries: fixture.queries, media: target.proof)
        if needsContext {
            await fixture.writer.simulateUnsupportedAACForTesting()
            try await saveContext(start: fixture.now.addingTimeInterval(-45), writer: fixture.writer, queries: fixture.queries)
            let input = try await fixture.reader.automaticRecordingForRefinement(
                batchAudioPath: target.batch.audioPath, inputPass: 1)
            let marked = try await fixture.queries.markWordingReviewed(batchAudioPath: target.batch.audioPath,
                expected: XCTUnwrap(input), mediaIsCurrent: { true })
            XCTAssertTrue(marked)
        }
        let before = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        let governor = fixture.governor, clock = fixture.clock
        func refresh(_ idle: Double) async {
            await governor.updateEnvironment(.init(idleSeconds: idle, resourceUsage: .init(
                observedAt: fixture.now, sampleUptime: clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
                oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        }
        for _ in 0..<2 {
            await refresh(10)
            let offer = try await governor.tryAcquire(.localAudioRefinement)
            let permit = try XCTUnwrap(offer)
            await governor.noteAutomaticReviewSubmitted(permit)
            clock.advance(15)
            await refresh(25)
            XCTAssertTrue(permit.cancellation.isCancelled)
            let rest = await governor.finishAutomaticReview(permit)
            XCTAssertEqual(rest, .seconds(15))
            clock.advance(15)
        }
        clock.advance(20)
        await refresh(60)
        let gate = AsyncStream<Void>.makeStream()
        await fixture.model.holdNextResult(until: gate.stream)
        let quality = fixture.quality, context = fixture.context, now = fixture.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var priority = AudioReviewPriority()
                let rest = await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: governor,
                    quality: quality, context: context, now: { now }, authority: .init(.standalone), stillEnabled: { true })
                XCTAssertEqual(rest, .seconds(15))
            }
            defer {
                gate.continuation.finish()
                group.cancelAll()
            }
            try await waitForReviewFixture("Idle recovery could not reach the native read") {
                await fixture.model.calls.count == 1
            }
            for step in [15.0, 35.0] {
                clock.advance(step)
                await refresh(step == 15 ? 75 : 110)
                let status = await governor.automaticReviewStatus()
                XCTAssertEqual(status, .admitted)
                let interim = try await fixture.reader.getRetainedFirstPassEntry(id: id)
                XCTAssertEqual(interim, before)
            }
            gate.continuation.finish()
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw ReviewTimeout()
            }
            _ = try await group.next()
        }
        let calls = await fixture.model.calls
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        XCTAssertTrue(call.automaticallyAdmitted)
        XCTAssertEqual(call.pcm, target.pcm)
        XCTAssertEqual(call.prompt, needsContext ? Self.neighbour : nil)
        let after = try await fixture.reader.getRetainedFirstPassEntry(id: id)
        let expected = needsContext ? AudioPreparationMetadata.contextReview : AudioPreparationMetadata.wordReview
        XCTAssertFalse(reviewFlags(before).contains(expected))
        XCTAssertTrue(reviewFlags(after).contains(expected))
        XCTAssertEqual(after?.text, Self.original)
        XCTAssertEqual(after?.transcriptionPass, 1)
        XCTAssertEqual(try Data(contentsOf: target.file), target.bytes)
    }

    private func checkSlowReviewWithSavedWaiters(needsContext: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let reader = LiveAudioContextReader(database: database)
        addTeardownBlock { await reader.close() }

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let writer = AudioSegmentWriter(storageRoot: root)
        let target = try await saveFinishedDraft(start: now.addingTimeInterval(-120), writer: writer,
            queries: queries, root: root)
        let interrupted = try await saveFinishedDraft(start: now.addingTimeInterval(-30), writer: writer,
            queries: queries, root: root, text: Self.olderDraft, frames: 64_000)
        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        addTeardownBlock { try await markers.close() }
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        for receipt in [target, interrupted] {
            _ = try await media.registerAuthoredBatch(receipt)
            if needsContext {
                try await saveContext(start: receipt.startTimestamp.addingTimeInterval(-10), writer: writer, queries: queries)
                let input = try await reader.automaticRecordingForRefinement(batchAudioPath: receipt.relativePath, inputPass: 1)
                let marked = try await queries.markWordingReviewed(batchAudioPath: receipt.relativePath,
                    expected: XCTUnwrap(input), mediaIsCurrent: { true })
                XCTAssertTrue(marked)
            }
        }
        let before = try await reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        let interruptedBefore = try await reader.getRetainedFirstPassEntry(id: interrupted.rawBatchID)

        let clock = QuietGrantClock()
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now },
            reviewOnMains: { true })
        addTeardownBlock { await governor.close() }
        let refresh: @Sendable () async -> Void = {
            await governor.updateEnvironment(.init(idleSeconds: 600, resourceUsage: .init(
                observedAt: now, sampleUptime: clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
                oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        }
        await refresh()
        let model = BacklogReviewTranscriber(text: Self.regression, governor: governor)
        let inference = BackgroundTranscriptionService(service: model, governor: governor)
        let mediaReader = verifiedMediaReader(markers: markers, media: media)
        let automaticReader: AutomaticAudioReviewReader = { reader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (true, false) })

        for (index, mayFinish) in [false, true].enumerated() {
            let gate = AsyncStream<Void>.makeStream()
            await model.holdNextResult(until: gate.stream)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var priority = AudioReviewPriority()
                    let rest = await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: governor,
                        quality: quality, context: context, now: { now }, authority: .init(.standalone), stillEnabled: { true })
                    XCTAssertEqual(rest, .seconds(15))
                }
                defer {
                    gate.continuation.finish()
                    group.cancelAll()
                }
                try await waitForReviewFixture("Review never reached inference") {
                    await model.calls.count == index + 1
                }
                clock.advance(10)
                await refresh()
                let start = now.addingTimeInterval(Double(index * 10))
                let audio = try await writer.writeFullBatch(audioData: Data(count: 32_000),
                    timestamp: start, source: .microphone)
                let saved = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(1),
                    source: .microphone, audioPath: audio.filePath, audioSize: audio.fileSize)
                group.addTask {
                    try await BackgroundProcessingContext.run(governor: governor, kind: .freshTranscription) {
                        try await queries.updateBatchOutcome(id: saved, text: "",
                            transcriptStatus: AudioTranscriptStatus.probableSilence.rawValue, detectedLanguage: nil,
                            audioVariant: "raw", qualityFlags: nil)
                        let permit = try XCTUnwrap(BackgroundProcessingContext.permit)
                        await governor.noteFreshTranscriptionCommitted(permit)
                    }
                }
                try await waitForReviewFixture("Saved audio never queued behind the running review") {
                    await governor.snapshot().waitingCount == 1
                }
                let waiting = try await queries.getUntranscribedBatchCount()
                XCTAssertEqual(waiting, 1)
                clock.advance(5)
                await refresh()
                let afterOrdinaryDeadline = await governor.automaticReviewStatus()
                XCTAssertEqual(afterOrdinaryDeadline, mayFinish ? .admitted : .idle,
                    mayFinish ? "An ordinary timeout followed by a saved first pass should give the next quiet review more time"
                    : "The first saved recording must still be able to preempt a quiet review at 15 seconds")
                if mayFinish {
                    clock.advance(35)
                    await refresh()
                    let atFiftySeconds = await governor.automaticReviewStatus()
                    XCTAssertEqual(atFiftySeconds, .admitted,
                        "A slow quiet review must still be admitted after 50 seconds with a saved recording waiting")
                    let blocked = await governor.snapshot()
                    XCTAssertEqual(blocked.activeKind, .localAudioRefinement)
                    XCTAssertEqual(blocked.waitingCount, 1)
                }
                gate.continuation.finish()
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw ReviewTimeout()
                }
                _ = try await group.next()
                _ = try await group.next()
            }
            let pendingAfterRelease = try await queries.getUntranscribedBatchCount()
            XCTAssertEqual(pendingAfterRelease, 0, "The queued first pass must finish after the review releases")
            if !mayFinish {
                let targetAfterTimeout = try await reader.getRetainedFirstPassEntry(id: target.rawBatchID)
                let afterTimeout = try await reader.getRetainedFirstPassEntry(id: interrupted.rawBatchID)
                XCTAssertEqual(targetAfterTimeout, before)
                XCTAssertEqual(afterTimeout, interruptedBefore)
                clock.advance(15)
                grant.grant()
                await refresh()
            }
        }

        let targetAfter = try await reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        let expected = needsContext
            ? [AudioPreparationMetadata.contextReview]
            : [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        XCTAssertEqual(reviewFlags(targetAfter), reviewFlags(before).union(expected),
            "Slow automatic review must commit its receipt to the retained draft")
        XCTAssertEqual(targetAfter?.text, Self.original)
        XCTAssertEqual(targetAfter?.transcriptionPass, 1)
        XCTAssertEqual(targetAfter?.transcriptStatus, "needs_review")
        let calls = await model.calls
        XCTAssertEqual(calls.map { $0.pcm.count }, [Int(interrupted.frameCount * 2), Int(target.frameCount * 2)])
        XCTAssertEqual(calls.map { $0.prompt != nil }, [needsContext, needsContext])
        XCTAssertTrue(calls.allSatisfy(\.automaticallyAdmitted))
    }

    private func waitForReviewFixture(_ message: String, ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await ready()) {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw ReviewTimeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private enum ReviewMediaIssue {
        case missingFile
        case missingManifest
        case changed
        case replacedDuringManifestLookup
    }

    private func checkMissingMedia(_ issue: ReviewMediaIssue, needsContext: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let reader = LiveAudioContextReader(database: database)
        addTeardownBlock { await reader.close() }

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let writer = AudioSegmentWriter(storageRoot: root)
        let playable = try await saveFinishedDraft(start: now.addingTimeInterval(-40), writer: writer,
            queries: queries, root: root)
        let newest = try await saveFinishedDraft(start: now.addingTimeInterval(-30), writer: writer,
            queries: queries, root: root, frames: 64_000)
        let newestAAC = try Data(contentsOf: newest.fileURL)

        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        addTeardownBlock { try await markers.close() }
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        let manifest = try await media.registerAuthoredBatch(playable)
        if issue != .missingManifest && issue != .replacedDuringManifestLookup {
            _ = try await media.registerAuthoredBatch(newest)
        }
        let stagedReplacement = newest.fileURL.appendingPathExtension("replacement")
        let replacementInode: UInt64?
        if issue == .replacedDuringManifestLookup {
            try newestAAC.write(to: stagedReplacement)
            let stagedInode = try inode(at: stagedReplacement)
            XCTAssertNotEqual(try inode(at: newest.fileURL), stagedInode)
            replacementInode = stagedInode
        } else {
            replacementInode = nil
        }
        let decoded = try AudioFileDecoder.decodeVerified(Data(contentsOf: playable.fileURL),
            expectedFrames: manifest.frameCount)
        let mediaReader = verifiedMediaReader(markers: markers, media: media,
            changedPath: issue == .changed ? newest.relativePath : nil,
            replaceOnMissingManifest: replacementInode == nil ? nil : (newest.relativePath, newest.fileURL, stagedReplacement))

        if needsContext {
            try await saveContext(start: playable.startTimestamp.addingTimeInterval(-10), writer: writer, queries: queries)
            for receipt in [playable, newest] {
                let input = try await reader.automaticRecordingForRefinement(batchAudioPath: receipt.relativePath, inputPass: 1)
                let recording = try XCTUnwrap(input)
                let marked = try await queries.markWordingReviewed(batchAudioPath: receipt.relativePath,
                    expected: recording, mediaIsCurrent: { true })
                XCTAssertTrue(marked)
                let nearby = try await reader.automaticNearbyRefinementText(forBatchPath: receipt.relativePath,
                    recording: recording)
                XCTAssertEqual(nearby, Self.neighbour)
            }
        }
        if issue == .missingFile {
            // Leave the transcript and its media manifest in place when the file goes missing.
            try FileManager.default.removeItem(at: newest.fileURL)
        }
        let initialNewest = try await reader.getRetainedFirstPassEntry(id: newest.rawBatchID)
        let newestBefore = try XCTUnwrap(initialNewest)
        let initialPlayable = try await reader.getRetainedFirstPassEntry(id: playable.rawBatchID)
        let playableBefore = try XCTUnwrap(initialPlayable)
        let recentSince = now.addingTimeInterval(-15 * 60)
        let inputPass = needsContext ? 2 : 1
        let first = try await reader.selectAutomaticRefinement(inputPass: inputPass, recentSince: recentSince,
            before: nil, excluding: [], requireNearbyContext: needsContext)
        guard case .candidate(let firstCandidate) = first else { return XCTFail("The newest draft must be selected first") }
        XCTAssertEqual(firstCandidate.path, newest.relativePath)
        let next = try await reader.selectAutomaticRefinement(inputPass: inputPass, recentSince: recentSince,
            before: nil, excluding: [newest.relativePath], requireNearbyContext: needsContext)
        guard case .candidate(let nextCandidate) = next else { return XCTFail("The playable draft must be eligible") }
        XCTAssertEqual(nextCandidate.path, playable.relativePath)
        if needsContext {
            let qualityCandidate = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: recentSince,
                before: nil, excluding: [], requireNearbyContext: false)
            guard case .exhausted = qualityCandidate else { return XCTFail("Only context review should be eligible") }
        }

        let clock = QuietGrantClock()
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
        addTeardownBlock { await governor.close() }
        let sample = ResourceUsageSnapshot(observedAt: now, sampleUptime: 1, cpuPercent: 12,
            systemFiveSecondCPUPercent: 25, oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60),
            isCurrent: true)
        await governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: sample))
        let model = BacklogReviewTranscriber(text: Self.regression, governor: governor)
        let inference = BackgroundTranscriptionService(service: model, governor: governor)
        let automaticReader: AutomaticAudioReviewReader = { reader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (true, false) })

        _ = try await runTurn(priority: AudioReviewPriority(), governor: governor, quality: quality, context: context, now: now)

        let newestAfter = try await reader.getRetainedFirstPassEntry(id: newest.rawBatchID)
        XCTAssertEqual(newestAfter, newestBefore)
        if issue == .missingFile {
            XCTAssertFalse(FileManager.default.fileExists(atPath: newest.fileURL.path))
        } else {
            XCTAssertEqual(try Data(contentsOf: newest.fileURL), newestAAC)
        }
        if let replacementInode {
            XCTAssertEqual(try inode(at: newest.fileURL), replacementInode,
                "The manifest lookup must have installed the staged inode")
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagedReplacement.path))
        }
        let calls = await model.calls
        let playableAfter = try await reader.getRetainedFirstPassEntry(id: playable.rawBatchID)
        if issue == .changed || issue == .replacedDuringManifestLookup {
            XCTAssertTrue(calls.isEmpty, "A media change must end this grant before any model call")
            XCTAssertEqual(playableAfter, playableBefore)
            return
        }
        XCTAssertEqual(calls.count, 1, "The same automatic grant must reach the playable recording once")
        XCTAssertEqual(calls.first?.pcm, decoded.data)
        XCTAssertEqual(calls.first?.prompt, needsContext ? Self.neighbour : nil)
        XCTAssertEqual(calls.first?.automaticallyAdmitted, true)
        XCTAssertEqual(playableAfter?.text, playableBefore.text)
        XCTAssertEqual(playableAfter?.transcriptStatus, playableBefore.transcriptStatus)
        let receiptFlags = needsContext
            ? [AudioPreparationMetadata.contextReview]
            : [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        XCTAssertEqual(reviewFlags(playableAfter), reviewFlags(playableBefore).union(receiptFlags))
    }

    private func checkBacklog(missedHours: Int, lowPowerDuringCatchUp: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let handle = try XCTUnwrap(connection)
        let queries = AudioTranscriptionQueries(db: handle)
        let reader = LiveAudioContextReader(database: database)
        addTeardownBlock { await reader.close() }

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let start = now.addingTimeInterval(-30)
        try seedBacklog(SQLiteConnection(db: handle), now: now)
        let writer = AudioSegmentWriter(storageRoot: root)
        let recording = try await saveFinishedDraft(start: start, writer: writer, queries: queries, root: root)
        try await saveContext(start: start.addingTimeInterval(-10), writer: writer, queries: queries)
        let missedStart = now.addingTimeInterval(-Double(missedHours) * 3_600)
        let missed = try await saveFinishedDraft(start: missedStart, writer: writer, queries: queries,
            root: root, text: Self.missedDraft, frames: 64_000)
        try await saveContext(start: missedStart.addingTimeInterval(-10), writer: writer, queries: queries)
        // Put a reviewable recording before the blank rows so the old history-first fallback can reach it.
        let older = try await saveFinishedDraft(start: now.addingTimeInterval(-8 * 86_400), writer: writer,
            queries: queries, root: root, text: Self.olderDraft, frames: 32_000)

        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        addTeardownBlock { try await markers.close() }
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        let manifest = try await media.registerAuthoredBatch(recording)
        let missedManifest = try await media.registerAuthoredBatch(missed)
        _ = try await media.registerAuthoredBatch(older)
        let missedAAC = try Data(contentsOf: missed.fileURL)
        let originalAAC = try Data(contentsOf: recording.fileURL)
        let decoded = try AudioFileDecoder.decodeVerified(originalAAC, expectedFrames: manifest.frameCount)
        let mediaReader = verifiedMediaReader(markers: markers, media: media)

        let clock = QuietGrantClock()
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
        addTeardownBlock { await governor.close() }
        let sample = ResourceUsageSnapshot(observedAt: now, sampleUptime: 1, cpuPercent: 12,
            systemFiveSecondCPUPercent: 25, oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60),
            isCurrent: true)
        let environment = BackgroundProcessingEnvironment(idleSeconds: 10, resourceUsage: sample)
        await governor.updateEnvironment(environment)
        let model = BacklogReviewTranscriber(text: Self.regression, governor: governor)
        let inference = BackgroundTranscriptionService(service: model, governor: governor)
        let automaticReader: AutomaticAudioReviewReader = { reader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (true, false) })

        let initialPending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(initialPending, Self.quietCount + Self.unclassifiedCount)
        let since = now.addingTimeInterval(-15 * 60)
        let selected = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: since,
            before: nil, excluding: [], requireNearbyContext: false)
        guard case .candidate(let initial) = selected else { return XCTFail("Finished draft is missing from quality review") }
        XCTAssertEqual(initial.path, recording.relativePath)
        let input = try await reader.automaticRecordingForRefinement(batchAudioPath: initial.path, inputPass: initial.inputPass)
        XCTAssertEqual(input?.inputText, Self.original)

        let fresh = try await governor.tryAcquire(.freshTranscription)
        let priority = try await runTurn(priority: AudioReviewPriority(), governor: governor, quality: quality,
            context: context, now: now, after: XCTUnwrap(fresh))
        let first = try await reader.getRetainedFirstPassEntry(id: recording.rawBatchID)
        XCTAssertEqual(first?.text, Self.original)
        XCTAssertEqual(reviewFlags(first), [AudioPreparationMetadata.nativeFirstPassPending,
            AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested])
        let contextCandidate = try await reader.selectAutomaticRefinement(inputPass: 2, recentSince: since,
            before: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let checked) = contextCandidate else { return XCTFail("Quality disagreement must enter context review") }
        XCTAssertEqual(checked.path, recording.relativePath)
        XCTAssertEqual(checked.inputPass, 1, "Context should read the retained draft without inventing a pass-two revision")

        // Advance through the real governor's cooldown without sleeping a full review interval.
        clock.advance(60)
        await governor.updateEnvironment(environment)
        _ = try await runTurn(priority: priority, governor: governor, quality: quality, context: context, now: now)

        let found = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(found.map(\.id), [recording.rawBatchID])
        XCTAssertEqual(found.map(\.text), [Self.original])
        XCTAssertEqual(found.map(\.transcriptionPass), [1])
        XCTAssertEqual(found.map(\.transcriptStatus), ["needs_review"])
        XCTAssertEqual(reviewFlags(found.first), reviewFlags(first).union([AudioPreparationMetadata.contextReview]))
        let rejected = try await queries.searchTranscriptions(query: "revised")
        XCTAssertTrue(rejected.isEmpty)
        for pass in [1, 2] {
            let next = try await reader.selectAutomaticRefinement(inputPass: pass, recentSince: since,
                before: nil, excluding: [], requireNearbyContext: pass == 2)
            guard case .exhausted = next else { return XCTFail("Checked draft was eligible again for pass \(pass + 1)") }
        }
        let calls = await model.calls
        XCTAssertEqual(calls.map(\.prompt), [nil, Self.neighbour])
        XCTAssertTrue(calls.allSatisfy { $0.pcm == decoded.data && $0.automaticallyAdmitted })
        XCTAssertTrue(try Data(contentsOf: recording.fileURL) == originalAAC)
        let finalPending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(finalPending, initialPending)

        // The two recent turns above leave both passes empty in the newest 15 minutes.
        // Start a new rotation so the reserved history turn does not interrupt this pair.
        let historical = try await reader.selectAutomaticRefinement(inputPass: 1, scope: .oldestBefore(since),
            cursor: nil, excluding: [], requireNearbyContext: false)
        guard case .candidate(let historicalCandidate) = historical else {
            return XCTFail("The older recording must be a real quality candidate")
        }
        XCTAssertEqual(historicalCandidate.path, older.relativePath)

        // The short follow-up is only available at normal power. Low Power Mode
        // needs a new grant at the ordinary pace, even after a fast comparison.
        let missedContextManager = AudioContextualRefinementManager(transcriptionService: inference,
            transcriptionQueries: queries, audioWriter: writer, storageRoot: root,
            mediaReader: mediaReader, automaticReader: automaticReader, power: { (true, lowPowerDuringCatchUp) })
        func quiet(_ uptime: Double) -> BackgroundProcessingEnvironment {
            .init(idleSeconds: 600, lowPowerMode: lowPowerDuringCatchUp, resourceUsage: .init(observedAt: now, sampleUptime: uptime,
                cpuPercent: 12, systemFiveSecondCPUPercent: 25, oneMinute: sample.oneMinute, isCurrent: true))
        }
        clock.advance(60)
        grant.grant()
        await governor.updateEnvironment(quiet(clock.now))
        let missedPriority = try await runTurn(priority: AudioReviewPriority(), governor: governor, quality: quality,
            context: missedContextManager, now: now, expectedRest: .seconds(lowPowerDuringCatchUp ? 15 : 3))
        let missedAfterQuality = try await reader.getRetainedFirstPassEntry(id: missed.rawBatchID)
        guard reviewFlags(missedAfterQuality).contains(AudioPreparationMetadata.wordReview) else {
            return XCTFail("Pass 2 should review the \(missedHours)-hour-old draft before the historical quality candidate")
        }
        XCTAssertEqual(missedAfterQuality?.text, Self.missedDraft)
        XCTAssertEqual(reviewFlags(missedAfterQuality), reviewFlags(first))

        let missedScope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: now.addingTimeInterval(-7 * 86_400), before: since)
        let missedContext = try await reader.selectAutomaticRefinement(inputPass: 2,
            scope: missedScope, cursor: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let eligible) = missedContext else {
            return XCTFail("The reviewed \(missedHours)-hour-old draft should be eligible for Pass 3")
        }
        XCTAssertEqual(eligible.path, missed.relativePath)

        clock.advance(3)
        await governor.updateEnvironment(quiet(clock.now))
        if lowPowerDuringCatchUp {
            let early = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(early)
            clock.advance(12)
            grant.grant()
            await governor.updateEnvironment(quiet(clock.now))
        }
        _ = try await runTurn(priority: missedPriority, governor: governor, quality: quality, context: missedContextManager, now: now)
        XCTAssertTrue(grant.allowsProcessing)
        let missedSearchResults = try await queries.searchTranscriptions(query: "catalogue")
        XCTAssertEqual(missedSearchResults.map(\.id), [missed.rawBatchID])
        XCTAssertEqual(missedSearchResults.map(\.text), [Self.missedDraft])
        XCTAssertEqual(reviewFlags(missedSearchResults.first),
            reviewFlags(missedAfterQuality).union([AudioPreparationMetadata.contextReview]))
        let olderSearchResults = try await queries.searchTranscriptions(query: "archive")
        XCTAssertEqual(olderSearchResults.map(\.id), [older.rawBatchID])
        XCTAssertEqual(olderSearchResults.map(\.text), [Self.olderDraft])
        XCTAssertEqual(reviewFlags(olderSearchResults.first), [AudioPreparationMetadata.nativeFirstPassPending])
        let reviewedStart = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: missedStart, before: missedStart.addingTimeInterval(1))
        for pass in [1, 2] {
            let next = try await reader.selectAutomaticRefinement(inputPass: pass, scope: reviewedStart,
                cursor: nil, excluding: [], requireNearbyContext: pass == 2)
            guard case .exhausted = next else {
                return XCTFail("The missed draft was eligible again for Pass \(pass + 1)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: missed.fileURL), missedAAC)
        let missedPCM = try AudioFileDecoder.decodeVerified(missedAAC, expectedFrames: missedManifest.frameCount).data
        let missedCalls = await model.calls.dropFirst(calls.count)
        XCTAssertEqual(missedCalls.map(\.prompt), [nil, Self.neighbour])
        XCTAssertTrue(missedCalls.allSatisfy { $0.pcm == missedPCM && $0.automaticallyAdmitted })
        let pendingAfterMissedReview = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pendingAfterMissedReview, initialPending)
    }

    private func inode(at file: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }

    private func verifiedMediaReader(
        markers: TimelineMarkerService, media: MarkerAudioMediaService, changedPath: String? = nil,
        replaceOnMissingManifest: (path: String, original: URL, staged: URL)? = nil,
        decodeFailure: OneReviewDecodeFailure? = nil,
        privacy: AudioPrivacyOutput? = nil,
        observe: (@Sendable (ReviewMediaRead) async -> Void)? = nil
    ) -> AudioRefinementMediaReader {
        AudioRefinementMediaReader(privacyPermit: { try privacy?.permit() }) { path, source in
            await observe?(.lookup(path))
            guard let selected = try await markers.audioManifest(relativePath: path, recordMetrics: false) else {
                if let replacement = replaceOnMissingManifest, replacement.path == path,
                   Darwin.rename(replacement.staged.path, replacement.original.path) != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                throw AudioRefinementMediaError.missingManifest(NativeMutationFence())
            }
            let bytes = try await ServiceContainer.verifiedReviewBytes(for: selected, source: source, reader: media)
            await observe?(.verified(path))
            guard path != changedPath else { throw AudioRefinementMediaError.changed }
            try await decodeFailure?.failOnce(path: path)
            return (selected, bytes)
        }
    }

    private func seedBacklog(_ db: SQLiteConnection, now: Date) throws {
        let old = Schema.dateToTimestamp(now.addingTimeInterval(-5 * 86_400))
        let unclassified = Schema.dateToTimestamp(now.addingTimeInterval(-4 * 3_600))
        try db.execute(sql: """
            WITH RECURSIVE rows(n) AS (VALUES(0) UNION ALL SELECT n + 1 FROM rows WHERE n + 1 < \(Self.quietCount))
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(old)+n*1000,\(old)+n*1000+10000,'microphone','audio/batch_authored_quiet_'||n||'.m4a',
                   'pending','pending_low_energy_v1' FROM rows
            """)
        try db.execute(sql: """
            WITH RECURSIVE rows(n) AS (VALUES(0) UNION ALL SELECT n + 1 FROM rows WHERE n + 1 < \(Self.unclassifiedCount))
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status)
            SELECT '',\(unclassified)+n*1000,\(unclassified)+n*1000+10000,'microphone',
                   'audio/batch_authored_unclassified_'||n||'.m4a','pending' FROM rows
            """)
    }

    private func saveFinishedDraft(start: Date, writer: AudioSegmentWriter, queries: AudioTranscriptionQueries,
                                   root: URL, text: String = AutomaticReviewBacklogTests.original,
                                   frames: Int64 = 48_000) async throws -> PersistedAudioBatchReceipt {
        let end = start.addingTimeInterval(Double(frames) / 16_000)
        let encoded = try await writer.writeFullBatch(audioData: signal(frames: Int(frames)), timestamp: start, source: .microphone)
        let id = try await queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
            audioPath: encoded.filePath, audioSize: encoded.fileSize)
        try await preserveReviewDraft(id: id, text: text, queries: queries)
        return .init(rawBatchID: id, relativePath: encoded.filePath, fileURL: root.appendingPathComponent(encoded.filePath),
            fileSize: encoded.fileSize, frameCount: frames, sampleRate: 16_000, channels: 1, source: .microphone,
            startTimestamp: start, endTimestamp: end, sourceRanges: [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                    sampleCount: frames, sampleRate: 16_000, approximateOrigin: start), batchStartSample: 0)
            ])
    }

    private func preserveReviewDraft(id: Int64, text: String, queries: AudioTranscriptionQueries,
                                     reader: LiveAudioContextReader? = nil,
                                     media: UntranscribedBatch.VerifiedMedia? = nil) async throws {
        try await queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_repair",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.nativeFirstPassPending
                + "," + AudioPreparationMetadata.firstPassRepairPending)
        let queue: any PendingAudioQueueReading = reader ?? queries
        let pending = try await queue.selectPendingAudio(.oldestRepair(after: nil))
        let row = try XCTUnwrap(pending)
        XCTAssertEqual(row.id, id)
        let finished = try await preserveFirstPassDraft(row, queries: queries, media: media)
        XCTAssertTrue(finished)
    }

    private func saveContext(start: Date, writer: AudioSegmentWriter, queries: AudioTranscriptionQueries) async throws {
        let encoded = try await writer.writeFullBatch(audioData: signal(frames: 16_000), timestamp: start, source: .microphone)
        for pass in [1, 3] {
            _ = try await queries.insertTranscription(sessionID: nil, text: Self.neighbour,
                startTime: start, endTime: start.addingTimeInterval(1), source: .microphone, confidence: nil, words: [],
                audioPath: encoded.filePath, transcriptionPass: pass, batchAudioPath: encoded.filePath)
        }
    }

    private func runTurn(priority: AudioReviewPriority, governor: BackgroundProcessingGovernor,
                         quality: AudioRefinementManager, context: AudioContextualRefinementManager, now: Date,
                         authority: LocalReviewAuthority = .init(.standalone),
                         after fresh: BackgroundProcessingPermit? = nil,
                         expectedRest: Duration = .seconds(15),
                         timeout: Duration = .seconds(5)) async throws -> AudioReviewPriority {
        try await withThrowingTaskGroup(of: AudioReviewPriority.self) { group in
            group.addTask {
                var next = priority
                let rest = await AppCoordinator.runLocalAudioRefinementTurn(priority: &next, governor: governor,
                    quality: quality, context: context, now: { now },
                    authority: authority, stillEnabled: { true })
                XCTAssertEqual(rest, expectedRest)
                return next
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ReviewTimeout()
            }
            defer { group.cancelAll() }
            if let fresh {
                let deadline = ContinuousClock.now + .seconds(2)
                while await governor.automaticReviewStatus() != .waiting(.admission), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                let waiting = await governor.automaticReviewStatus()
                await governor.release(fresh)
                XCTAssertEqual(waiting, .waiting(.admission))
            }
            let completed = try await group.next()
            return try XCTUnwrap(completed)
        }
    }

    private func reviewFlags(_ row: AudioTranscription?) -> Set<String> {
        Set((row?.qualityFlags ?? "").split(separator: ",").map(String.init))
    }

    private func signal(frames: Int) -> Data {
        let samples = (0..<frames).map { Int16(6_000 * sin(Double($0) * 0.09)) }
        return samples.withUnsafeBytes { Data($0) }
    }

    private struct ReviewTimeout: Error {}
}

private enum ReviewMediaRead: Equatable, Sendable {
    case lookup(String)
    case verified(String)
}

/// No sockets or external worker. The controller still owns real enrolment.
private struct OfflineReviewTransport: CompanionTransport {
    func publishObject(sha256: String, data: Data) async throws { throw CompanionError.unavailable }
    func publishJob(id: String, data: Data) async throws { throw CompanionError.unavailable }
    func result(id: String) async throws -> Data? { throw CompanionError.unavailable }
    func acknowledge(id: String, resultSHA256: String) async throws { throw CompanionError.unavailable }
    func close() async {}
}

private actor RecoveryReviewMediaReads {
    private(set) var events: [ReviewMediaRead] = []

    func append(_ event: ReviewMediaRead) { events.append(event) }
}

private actor OneReviewDecodeFailure {
    private let error: ExactAudioDecodeError
    init(_ error: ExactAudioDecodeError) { self.error = error }

    private var target: String?
    private(set) var failedPaths: [String] = []

    func arm(path: String) { target = path }

    func failOnce(path: String) throws {
        guard target == path else { return }
        target = nil
        failedPaths.append(path)
        throw error
    }
}

private struct PairedReviewRecordingReader: AutomaticAudioReviewReading {
    let reader: LiveAudioContextReader
    let reads: PairedReviewRecordingReads

    func selectAutomaticRefinement(inputPass: Int, scope: AudioTranscriptionQueries.AutomaticRefinementScope,
        cursor: AudioTranscriptionQueries.AutomaticRefinementCandidate?, excluding: [String],
        requireNearbyContext: Bool) async throws -> AudioTranscriptionQueries.AutomaticRefinementSelection {
        try await reader.selectAutomaticRefinement(inputPass: inputPass, scope: scope, cursor: cursor,
            excluding: excluding, requireNearbyContext: requireNearbyContext)
    }

    func automaticRecordingForRefinement(batchAudioPath: String, inputPass: Int) async throws
        -> AudioTranscriptionQueries.RefinementRecording? {
        let recording = try await reader.automaticRecordingForRefinement(batchAudioPath: batchAudioPath, inputPass: inputPass)
        if recording != nil, let target = AudioTranscriptionQueries.earlierReview,
           target.candidate.path == batchAudioPath, let permit = BackgroundProcessingContext.permit {
            await reads.record(path: batchAudioPath, pass: target.pass, permit: permit)
        }
        return recording
    }

    func automaticRefinementContext(forBatchPath path: String, recording: AudioTranscriptionQueries.RefinementRecording)
        async throws -> AudioTranscriptionQueries.RefinementContext? {
        try await reads.checkContextRead()
        return try await reader.automaticRefinementContext(forBatchPath: path, recording: recording)
    }
}

private actor PairedReviewRecordingReads {
    private var failContext = false
    private var didFailContext = false

    // A lock can outlast a grant. The historical lane is allowed a
    // second lookup in the same grant if no model has run yet.
    func beginContention() { failContext = true }
    func endContention() -> Bool {
        failContext = false
        return didFailContext
    }

    func checkContextRead() throws {
        if failContext {
            didFailContext = true
            throw AudioContextReadError.budgetExceeded
        }
    }

    struct Entry: Sendable {
        let path: String
        let pass: Int
        let permitID: UUID
    }

    private let revokeOnFirstRead: Bool
    private(set) var entries: [Entry] = []

    init(revokeOnFirstRead: Bool) { self.revokeOnFirstRead = revokeOnFirstRead }

    func record(path: String, pass: Int, permit: BackgroundProcessingPermit) {
        if revokeOnFirstRead && entries.isEmpty { permit.cancellation.cancel() }
        entries.append(.init(path: path, pass: pass, permitID: permit.id))
    }
}

private actor RevokeBeforeReviewInference: TranscriptionProtocol {
    let service: BackgroundTranscriptionService
    private(set) var revokedPermitID: UUID?

    init(service: BackgroundTranscriptionService) { self.service = service }

    func initialize() async throws { try await service.initialize() }
    func cleanup() async { await service.cleanup() }
    func transcribe(_ data: Data) async throws -> TranscriptionResult { try await service.transcribe(data) }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?,
                                  languageHint: String?) async throws -> DetailedTranscriptionResult {
        if revokedPermitID == nil, let permit = BackgroundProcessingContext.permit {
            revokedPermitID = permit.id
            permit.cancellation.cancel()
        }
        return try await service.transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt,
            languageHint: languageHint)
    }
}

private final class PairedReviewMains: @unchecked Sendable {
    private let lock = NSLock()
    private var connected = true
    private var didDisconnect = false

    var onAC: Bool { lock.withLock { connected } }

    func disconnectOnce() {
        lock.withLock {
            guard !didDisconnect else { return }
            connected = false
            didDisconnect = true
        }
    }

    func restore() { lock.withLock { connected = true } }
}

private actor ObservedWhisperReviews: TranscriptionProtocol {
    struct Read: Sendable {
        let pcm: Data
        let prompt: String?
        let threadCount: Int?
        let result: DetailedTranscriptionResult
    }

    let wrapper: BackgroundTranscriptionService
    private(set) var reads: [Read] = []

    init(_ wrapper: BackgroundTranscriptionService) { self.wrapper = wrapper }

    func initialize() async throws { try await wrapper.initialize() }
    func cleanup() async { await wrapper.cleanup() }
    func transcribe(_ data: Data) async throws -> TranscriptionResult { try await wrapper.transcribe(data) }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool,
                                  initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?,
                                  languageHint: String?) async throws -> DetailedTranscriptionResult {
        XCTAssertTrue(wordLevel)
        XCTAssertNil(languageHint)
        let result = try await wrapper.transcribeWithTimestamps(data, wordLevel: wordLevel,
            initialPrompt: initialPrompt, languageHint: languageHint)
        reads.append(.init(pcm: data, prompt: initialPrompt,
            threadCount: BackgroundProcessingContext.permit?.threadCount, result: result))
        return result
    }
}

private actor BacklogReviewTranscriber: TranscriptionProtocol {
    struct Call: Sendable {
        let pcm: Data
        let prompt: String?
        let automaticallyAdmitted: Bool
    }

    let text: String
    let governor: BackgroundProcessingGovernor
    private(set) var calls: [Call] = []
    private var resultGate: AsyncStream<Void>?
    private var confirmedReading: String?
    private var scores: [Int: Double] = [:]
    private var turbo = false
    func returnConfidentReading(_ value: String, scores: [Int: Double] = [:], turbo: Bool = false) {
        self.turbo = turbo
        confirmedReading = value
        self.scores = scores
    }

    init(text: String, governor: BackgroundProcessingGovernor) {
        self.text = text
        self.governor = governor
    }

    func holdNextResult(until gate: AsyncStream<Void>) { resultGate = gate }

    func initialize() {}
    func cleanup() {}
    func transcribe(_ data: Data) -> TranscriptionResult { .init(text: text) }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async -> DetailedTranscriptionResult {
        let admission = await governor.automaticReviewStatus()
        calls.append(.init(pcm: data, prompt: initialPrompt, automaticallyAdmitted: admission == .admitted
            && BackgroundProcessingContext.permit != nil && !BackgroundProcessingContext.explicitRequest))
        if let gate = resultGate {
            resultGate = nil
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
        }
        if let value = confirmedReading {
            let result = value.split(separator: " ").enumerated().map { index, token in
                let start = Double(index) * 0.3
                return TranscriptionWord(word: String(token), start: start, end: start + 0.24, confidence: scores[index] ?? 0.96)
            }
            return .init(text: value, words: result, language: "en", duration: Double(data.count) / 32_000,
                         wordTimingCoverage: .complete, whisperArchitecture: turbo ? .largeV3Turbo : nil)
        }
        let words = text.split(separator: " ").map {
            TranscriptionWord(word: String($0), start: 0.1, end: 0.35, confidence: 0.95)
        }
        return .init(text: text, words: words, language: "en", duration: Double(data.count) / 32_000,
            wordTimingCoverage: .partial)
    }
}
#endif
