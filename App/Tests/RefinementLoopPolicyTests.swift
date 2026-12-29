import XCTest
import Metal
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
