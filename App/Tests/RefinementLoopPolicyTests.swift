import XCTest
import Metal
import os
import Processing
import Shared
@testable import App

final class RefinementLoopPolicyTests: XCTestCase {
    func testFirstDraftsUseMetalOnlyWhenChosenAndNeverReplaceTheMock() throws {
        let suite = "io.retrace.tests.first-pass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cpu = WhisperCppTranscriptionService(modelPath: "/nonexistent/model.bin")
        func service(_ base: any TranscriptionProtocol) -> any TranscriptionProtocol {
            ServiceContainer.firstPassService(cpu: base, modelPath: "/nonexistent/model.bin", defaults: defaults)
        }
        XCTAssertTrue(service(cpu) is WhisperCppTranscriptionService)
        defaults.set(true, forKey: "firstPassMetalTrialEnabled")
        if MTLCreateSystemDefaultDevice() != nil { XCTAssertTrue(service(cpu) is LocalQualityBackend) }
        XCTAssertTrue(service(MockTranscriptionService()) is MockTranscriptionService)
    }

    func testQualityBackendRetiresFaultyAcceleratorAndKeepsLanguageAndContext() async throws {
        let accelerator = RefinementBackendProbe(failure: .modelLoadFailed("fixture"))
        let cpu = RefinementBackendProbe()
        let service = LocalQualityBackend(accelerator: accelerator, cpu: cpu)
        for _ in 0..<2 {
            let result = try await service.transcribeWithTimestamps(Data([0, 1]), wordLevel: true,
                                                                   initialPrompt: "River", languageHint: "en")
            XCTAssertEqual(result.text, "River en")
        }
        let gpuEvents = await accelerator.events
        let cpuEvents = await cpu.events
        XCTAssertEqual(gpuEvents, ["infer", "release"])
        XCTAssertEqual(cpuEvents, ["infer", "infer"])
    }

    func testAFailedGraphicsTranscriptionIsRetriedOnTheCPUAndStaysThere() async throws {
        let accelerator = RefinementBackendProbe(failure: .transcriptionFailed)
        let cpu = RefinementBackendProbe()
        let service = LocalQualityBackend(accelerator: accelerator, cpu: cpu)
        for _ in 0..<2 {
            let result = try await service.transcribeWithTimestamps(Data([0, 1]), wordLevel: true,
                                                                   initialPrompt: "River", languageHint: "en")
            XCTAssertEqual(result.text, "River en")
        }
        let gpuEvents = await accelerator.events
        let cpuEvents = await cpu.events
        XCTAssertEqual(gpuEvents, ["infer", "release"])
        XCTAssertEqual(cpuEvents, ["infer", "infer"])
    }

    func testRevokedQualityPermitDoesNotRetryOnTheCPU() async throws {
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let accelerator = RefinementBackendProbe(failure: .transcriptionFailed, cancel: permit.cancellation)
        let cpu = RefinementBackendProbe()
        let service = LocalQualityBackend(accelerator: accelerator, cpu: cpu)
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await service.transcribeWithTimestamps(Data([0, 1]), wordLevel: true, initialPrompt: nil)
            }
            XCTFail("A withdrawn permit cannot publish a result")
        } catch is CancellationError {}
        let gpuEvents = await accelerator.events
        let cpuEvents = await cpu.events
        XCTAssertEqual(gpuEvents, ["infer"])
        XCTAssertTrue(cpuEvents.isEmpty)
    }

    private func readinessTurn(manual: Bool = false, clock: QuietGrantClock = QuietGrantClock(),
                               atClockRead: @escaping @Sendable () -> Void = {}) async throws
        -> (BackgroundProcessingGovernor, BackgroundProcessingPermit) {
        clock.advance(1)
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: {
            atClockRead()
            return clock.now
        })
        let sample = ResourceUsageSnapshot(observedAt: Date(), sampleUptime: 1, cpuPercent: 12,
            systemCPUPercent: 25, systemFiveSecondCPUPercent: 25, logicalCoreCount: 10,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)
        await governor.updateEnvironment(.init(idleSeconds: 600, resourceUsage: sample))
        if manual { await governor.setProcessNow(true) }
        let admitted = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(admitted)
        addTeardownBlock {
            await governor.release(permit)
            await governor.close()
        }
        return (governor, permit)
    }

    private func readQuality(_ worker: BackgroundTranscriptionService, on permit: BackgroundProcessingPermit,
                             wordLevel: Bool = true, prompt: String? = nil) async throws {
        _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
            try await worker.transcribeWithTimestamps(Data(), wordLevel: wordLevel, initialPrompt: prompt)
        }
    }

    func testManualAndSlowTurnsCannotProveAutomaticQualityReadiness() async throws {
        let model = try readinessModelFile()
        let backend = QualityReadinessBackend()
        let (manual, grant) = try await readinessTurn(manual: true)
        let manualWorker = BackgroundTranscriptionService(service: backend, governor: manual, qualityModelURL: model)
        try await readQuality(manualWorker, on: grant)
        await assertReadiness(manualWorker, false)

        let clock = QuietGrantClock()
        let (automatic, permit) = try await readinessTurn(clock: clock)
        let worker = BackgroundTranscriptionService(service: backend, governor: automatic, qualityModelURL: model)
        try await readQuality(worker, on: grant)
        await assertReadiness(worker, false)
        try await readQuality(worker, on: permit)
        await assertReadiness(worker, true)
        clock.advance(15)
        try await readQuality(worker, on: permit)
        await assertReadiness(worker, false)
    }

    func testTurboReadinessRequiresRecentUnpromptedTimedSpeechFromThisService() async throws {
        let model = try readinessModelFile()
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let backend = QualityReadinessBackend()
        let (governor, turn) = try await readinessTurn()
        let worker = BackgroundTranscriptionService(service: backend, governor: governor,
            qualityModelURL: model, now: { clock.withLock { $0 } })
        let other = BackgroundTranscriptionService(service: QualityReadinessBackend(), governor: governor,
            qualityModelURL: model)
        try await worker.initialize()
        await assertReadiness(worker, false)
        try await readQuality(worker, on: turn, prompt: "A previous sentence")
        try await readQuality(worker, on: turn, wordLevel: false)
        await backend.setReply(.blank)
        try await readQuality(worker, on: turn)
        await backend.setReply(.partial)
        try await readQuality(worker, on: turn)
        await backend.setReply(.untimed)
        try await readQuality(worker, on: turn)
        await assertReadiness(worker, false)
        await backend.setReply(.speech)
        try await readQuality(worker, on: turn)
        await assertReadiness(worker, true)
        await assertReadiness(other, false)
        clock.withLock { $0 = $0.advanced(by: .seconds(900)) }
        await assertReadiness(worker, false)
    }

    func testTurboReadinessClearsAfterBackendFailureAndCleanupAndRejectsCancelledEvidence() async throws {
        let model = try readinessModelFile()
        let backend = QualityReadinessBackend()
        let (governor, turn) = try await readinessTurn()
        let worker = BackgroundTranscriptionService(service: backend, governor: governor,
            qualityModelURL: model)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        await backend.setReply(.cancel(permit.cancellation))
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await worker.transcribeWithTimestamps(Data(), wordLevel: true, initialPrompt: nil)
            }
            XCTFail("A revoked permit produced a result")
        } catch is CancellationError {}
        await assertReadiness(worker, false)

        await backend.setReply(.speech)
        try await readQuality(worker, on: turn)
        await assertReadiness(worker, true)
        await backend.setReply(.invalidAudio)
        do {
            try await readQuality(worker, on: turn)
            XCTFail("Expected a recording format error")
        } catch TranscriptionError.audioFormatError {}
        await assertReadiness(worker, true)
        await backend.setReply(.failure)
        do {
            try await readQuality(worker, on: turn, prompt: "A previous sentence")
            XCTFail("Expected a backend failure")
        } catch TranscriptionError.transcriptionFailed {}
        await assertReadiness(worker, false)

        await backend.setReply(.speech)
        try await readQuality(worker, on: turn)
        await assertReadiness(worker, true)
        await worker.cleanup()
        await assertReadiness(worker, false)
    }

    func testLocalReviewFailureRemainsVisibleUntilAnActualReadingSucceeds() async throws {
        let (governor, turn) = try await readinessTurn()
        let backend = QualityReadinessBackend()
        let worker = BackgroundTranscriptionService(service: backend, governor: governor,
            qualityModelURL: try readinessModelFile())
        func check(_ expected: BackgroundTranscriptionService.ReviewFault?,
                   file: StaticString = #filePath, line: UInt = #line) async {
            let status = await worker.reviewFault
            XCTAssertEqual(status, expected, file: file, line: line)
        }
        await check(nil)
        await backend.setReply(.missingModel)
        do {
            try await readQuality(worker, on: turn)
            XCTFail("A missing model cannot check the recording")
        } catch TranscriptionError.modelLoadFailed {}
        await check(.model)
        try await worker.initialize()
        await check(.model)
        await backend.setReply(.invalidAudio)
        do {
            try await readQuality(worker, on: turn)
            XCTFail("Invalid audio cannot check the model")
        } catch TranscriptionError.audioFormatError {}
        await check(.model)

        let interrupted = BackgroundProcessingPermit(threadCount: 1)
        await backend.setReply(.cancel(interrupted.cancellation))
        do {
            try await readQuality(worker, on: interrupted)
            XCTFail("A cancelled attempt cannot clear the fault")
        } catch is CancellationError {}
        await check(.model)
        await backend.setReply(.blank)
        try await readQuality(worker, on: turn)
        await check(nil)
        await assertReadiness(worker, false)
        await backend.setReply(.failure)
        do {
            try await readQuality(worker, on: turn, prompt: "Earlier sentence")
            XCTFail("A failed contextual pass must be visible too")
        } catch TranscriptionError.transcriptionFailed {}
        await check(.recognition)
        await worker.cleanup()
        await check(nil)
    }

    func testLosingTheModelBeforeAReadingReportsTheFirstFailure() async throws {
        let (governor, turn) = try await readinessTurn()
        let model = try readinessModelFile()
        let backend = QualityReadinessBackend()
        let worker = BackgroundTranscriptionService(service: backend, governor: governor, qualityModelURL: model)
        try FileManager.default.removeItem(at: model)
        await backend.setReply(.missingModel)
        do {
            try await readQuality(worker, on: turn)
            XCTFail("A failed first attempt must be visible")
        } catch TranscriptionError.modelLoadFailed {}
        let fault = await worker.reviewFault
        XCTAssertEqual(fault, .model)
    }

    func testRetryCancelledAtTheGovernorRecheckDoesNotClearThePreviousFailure() async throws {
        let revoke = OSAllocatedUnfairLock(initialState: Optional<BackgroundProcessingCancellation>.none)
        let (governor, turn) = try await readinessTurn(atClockRead: {
            let cancellation = revoke.withLock { $0 }
            cancellation?.cancel()
        })
        let model = try readinessModelFile()
        let backend = QualityReadinessBackend()
        let worker = BackgroundTranscriptionService(service: backend, governor: governor, qualityModelURL: model)
        await backend.setReply(.failure)
        do {
            try await readQuality(worker, on: turn)
            XCTFail("Expected the initial failure")
        } catch TranscriptionError.transcriptionFailed {}
        await backend.setReply(.speech)
        revoke.withLock { $0 = turn.cancellation }
        do {
            try await readQuality(worker, on: turn)
            XCTFail("The final governor check revoked this reading")
        } catch is CancellationError {}
        let fault = await worker.reviewFault
        XCTAssertEqual(fault, .recognition)
        await assertReadiness(worker, false)
    }

    func testSuccessfulCPUFallbackDoesNotReportAWorkerOutage() async throws {
        let (governor, turn) = try await readinessTurn()
        let accelerator = RefinementBackendProbe(failure: .modelLoadFailed("authored"))
        let cpu = RefinementBackendProbe()
        let backend = LocalQualityBackend(accelerator: accelerator, cpu: cpu)
        let worker = BackgroundTranscriptionService(service: backend, governor: governor,
            qualityModelURL: try readinessModelFile())
        try await readQuality(worker, on: turn)
        let calls = await cpu.events
        XCTAssertEqual(calls, ["infer"])
        let fault = await worker.reviewFault
        XCTAssertNil(fault)
    }

    func testTurboReadinessRejectsReplacementBeforeAndDuringInference() async throws {
        for replaceDuringInference in [false, true] {
            let model = try readinessModelFile()
            let backend = QualityReadinessBackend()
            let (governor, turn) = try await readinessTurn()
            let worker = BackgroundTranscriptionService(service: backend, governor: governor,
                qualityModelURL: model)
            if replaceDuringInference {
                await backend.setReply(.replaceFile(model))
            }
            try await readQuality(worker, on: turn)
            if !replaceDuringInference {
                await assertReadiness(worker, true)
                try Data([1, 2, 3]).write(to: model, options: .atomic)
            }
            await assertReadiness(worker, false)
            await backend.setReply(.speech)
            try await readQuality(worker, on: turn)
            await assertReadiness(worker, false)
        }
    }

    private func readinessModelFile() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let model = folder.appendingPathComponent("model.bin")
        try Data([1, 2, 3]).write(to: model)
        return model
    }

    private func assertReadiness(_ worker: BackgroundTranscriptionService, _ expected: Bool,
                                 file: StaticString = #filePath, line: UInt = #line) async {
        let actual = await worker.hasRecentUsableQualityResult()
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    func testCompanionStateKeepsRecoveryOnThisMacWithoutTakingOverOtherAudio() throws {
        func manifest(_ name: String, successor: Bool = false) -> AudioMediaManifest {
            .init(nativeStoreID: UUID(), relativePath: "audio/2026/12/31/" + name, sha256: String(repeating: "b", count: 64),
                  frameCount: 240_000, sourceRanges: [], recoveryPCMSuccessor: successor)
        }
        let recorded = manifest("batch_1800000000000_microphone_12345678-1234-1234-1234-123456789abc_recovery.wav")
        let registered = manifest("batch_1800000000000_microphone_A3_11111111.m4a")
        let successor = manifest("12345678-1234-1234-1234-123456789abc.m4a", successor: true)
        let ordinaryReplacement = manifest("12345678-1234-1234-1234-123456789abc.m4a")
        for route in [LocalReviewRoute.standalone, .recoveryOnly] {
            XCTAssertTrue(route.allows(recorded))
            XCTAssertTrue(route.allows(successor))
            let standalone = route == .standalone
            XCTAssertEqual(route.allows(registered), standalone)
            XCTAssertEqual(route.allows(ordinaryReplacement), standalone)
            XCTAssertEqual(route.allows(manifest("foreign_recovery.wav")), standalone)
        }
    }

    func testAutomaticLocalRefinementLoopIsEnabledByDefault() {
        XCTAssertTrue(AppCoordinator.shouldStartAutomaticRefinementLoop(
            defaultsValue: nil,
            environmentValue: nil
        ))
    }

    func testAutomaticLocalRefinementRespectsBothExplicitOptOuts() {
        XCTAssertFalse(AppCoordinator.shouldStartAutomaticRefinementLoop(
            defaultsValue: false,
            environmentValue: nil
        ))
        XCTAssertFalse(AppCoordinator.shouldStartAutomaticRefinementLoop(
            defaultsValue: true,
            environmentValue: "false"
        ))
    }

    func testHighResolutionSegmentsFinalizeBeforeRawWALBecomesHuge() {
        XCTAssertEqual(
            VideoSegmentSizingPolicy.maxFramesPerSegment(width: 1280, height: 720),
            VideoSegmentSizingPolicy.defaultMaxFramesPerSegment
        )

        let fiveKLimit = VideoSegmentSizingPolicy.maxFramesPerSegment(width: 5120, height: 2880)
        XCTAssertLessThan(fiveKLimit, VideoSegmentSizingPolicy.defaultMaxFramesPerSegment)
        XCTAssertGreaterThanOrEqual(fiveKLimit, VideoSegmentSizingPolicy.minimumMaxFramesPerSegment)
        XCTAssertLessThanOrEqual(
            VideoSegmentSizingPolicy.estimatedRawBytes(width: 5120, height: 2880, frames: fiveKLimit),
            VideoSegmentSizingPolicy.activeWALBudgetBytes + VideoSegmentSizingPolicy.estimatedRawBytes(width: 5120, height: 2880, frames: 1)
        )
    }

    func testFramesWithDurableWALMappingsBecomeReadableBeforeVideoFlush() {
        XCTAssertTrue(FrameReadinessPolicy.shouldMarkReadableAfterWALRegistration(true))
        XCTAssertFalse(FrameReadinessPolicy.shouldBufferUntilVideoFlush(didRegisterWALMapping: true))

        XCTAssertFalse(FrameReadinessPolicy.shouldMarkReadableAfterWALRegistration(false))
        XCTAssertTrue(FrameReadinessPolicy.shouldBufferUntilVideoFlush(didRegisterWALMapping: false))
    }

    func testDashboardFrameReadsUseBothBackingsAcrossFinalizationRaces() {
        XCTAssertEqual(
            LiveFrameReadPolicy.orderedSources(frameSource: .native, isVideoFinalized: false),
            [.activeWAL, .video]
        )
        XCTAssertEqual(
            LiveFrameReadPolicy.orderedSources(frameSource: .native, isVideoFinalized: true),
            [.video, .activeWAL]
        )
        XCTAssertEqual(
            LiveFrameReadPolicy.orderedSources(frameSource: .rewind, isVideoFinalized: true),
            [.video]
        )
    }
}

private actor QualityReadinessBackend: TranscriptionProtocol {
    enum Reply: Sendable {
        case speech, blank, partial, untimed, invalidAudio, missingModel, failure, cancel(BackgroundProcessingCancellation), replaceFile(URL)
    }
    private var reply: Reply = .speech

    func setReply(_ reply: Reply) { self.reply = reply }
    func initialize() async throws {}
    func cleanup() async {}
    func transcribe(_ data: Data) async throws -> TranscriptionResult { .init(text: "Delivery") }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        switch reply {
        case .speech: break
        case .blank: return .init(text: "", words: [])
        case .partial: return .init(text: "Early delivery", words: [.init(word: "Early", start: 0, end: 0.2)], wordTimingCoverage: .partial)
        case .untimed: return .init(text: "Delivery", words: [.init(word: "Delivery", start: 0, end: 0)])
        case .invalidAudio: throw TranscriptionError.audioFormatError
        case .missingModel: throw TranscriptionError.modelLoadFailed("Private path must stay out of health")
        case .failure: throw TranscriptionError.transcriptionFailed
        case .cancel(let permit): permit.cancel()
        case .replaceFile(let path): try Data([1, 2, 3]).write(to: path, options: .atomic)
        }
        return .init(text: "Delivery", words: [.init(word: "Delivery", start: 0, end: 0.2)])
    }
}

/// Fault injection for the retry boundary. Real decoding is exercised with the authored AAC fixture.
private actor RefinementBackendProbe: TranscriptionProtocol {
    private let failure: TranscriptionError?
    private let cancel: BackgroundProcessingCancellation?
    private(set) var events: [String] = []

    init(failure: TranscriptionError? = nil, cancel: BackgroundProcessingCancellation? = nil) {
        self.failure = failure
        self.cancel = cancel
    }
    func initialize() async throws {}
    func cleanup() async { events.append("release") }
    func transcribe(_ data: Data) async throws -> TranscriptionResult { throw TranscriptionError.invalidResponse }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?, languageHint: String?) async throws -> DetailedTranscriptionResult {
        events.append("infer")
        cancel?.cancel()
        if let failure { throw failure }
        return .init(text: (initialPrompt ?? "") + " " + (languageHint ?? ""), words: [])
    }
}
