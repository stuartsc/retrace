import Foundation
import Processing
import Shared
import XCTest
@testable import App

final class LivePreviewDecoderSelectionTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suiteName = "io.retrace.validation.decoder." + UUID().uuidString
    private var defaults: UserDefaults!
    private var configured: URL { directory.appendingPathComponent("configured.bin") }
    private var alternate: URL { directory.appendingPathComponent("preview.bin") }

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        // Only model selection runs here. Real native decoding has separate authored-audio coverage.
        for file in [configured, alternate] { try Data([0x6c, 0x6d, 0x67, 0x67]).write(to: file) }
        defaults.set(alternate.path, forKey: LivePreviewDecoderSelection.localModelKey)
    }

    override func tearDownWithError() throws {
        defaults?.removePersistentDomain(forName: suiteName)
        try FileManager.default.removeItem(at: directory)
    }

    func testExistingAlternativeWithoutMetalStillUsesConfiguredCPU() {
        let value = selection()
        XCTAssertFalse(value.requestsMetal)
        XCTAssertEqual(value.modelURL, configured)
        XCTAssertFalse(value.selectedFileUnavailable)
        XCTAssertTrue(value.modelIsReadable)
    }

    func testUnchangedPreferencesUseTheIncludedModelWithoutOverridingExistingChoices() throws {
        typealias Selection = LivePreviewDecoderSelection
        func current() -> Selection {
            Selection.read(from: defaults, configuredPath: configured.path, includedModel: alternate)
        }
        defaults.removeObject(forKey: Selection.localModelKey)
        XCTAssertTrue(current().requestsMetal)
        XCTAssertEqual(current().modelURL, alternate)
        XCTAssertEqual(current().modelChoice, Selection.includedModelChoice)
        XCTAssertNil(defaults.object(forKey: Selection.metalTrialKey))
        XCTAssertNil(defaults.object(forKey: Selection.localModelKey))

        defaults.set(false, forKey: Selection.metalTrialKey)
        XCTAssertFalse(current().requestsMetal)
        XCTAssertEqual(current().modelURL, configured)
        defaults.set(true, forKey: Selection.metalTrialKey)
        XCTAssertEqual(current().modelURL, configured, "Respect an existing Metal selection with the configured model")
        defaults.removeObject(forKey: Selection.metalTrialKey)
        defaults.set("", forKey: Selection.localModelKey)
        XCTAssertEqual(current().modelURL, configured)
        XCTAssertFalse(current().requestsMetal)

        defaults.removeObject(forKey: Selection.localModelKey)
        try FileManager.default.removeItem(at: alternate)
        XCTAssertFalse(current().requestsMetal)
        XCTAssertEqual(current().modelURL, configured)
    }

    func testOptInUsesSelectedFileAndFallsBackWhenItDisappears() throws {
        defaults.set(true, forKey: LivePreviewDecoderSelection.metalTrialKey)
        let active = selection()
        XCTAssertTrue(active.requestsMetal)
        XCTAssertEqual(active.modelURL, alternate)
        XCTAssertTrue(active.modelIsReadable)
        try FileManager.default.removeItem(at: alternate)
        let fallback = selection()
        XCTAssertTrue(fallback.requestsMetal)
        XCTAssertEqual(fallback.modelURL, configured)
        XCTAssertTrue(fallback.selectedFileUnavailable)
        XCTAssertTrue(fallback.modelIsReadable)
        try FileManager.default.removeItem(at: configured)
        XCTAssertFalse(selection().modelIsReadable)
    }

    func testIncludedPreviewFollowsTheAppAndPreservesAnExplicitCPUChoice() throws {
        defaults.set(LivePreviewDecoderSelection.includedModelChoice, forKey: LivePreviewDecoderSelection.localModelKey)
        func current(_ model: URL?) -> LivePreviewDecoderSelection {
            LivePreviewDecoderSelection.read(from: defaults, configuredPath: configured.path, includedModel: model)
        }
        XCTAssertEqual(current(alternate).modelURL, configured)
        defaults.set(true, forKey: LivePreviewDecoderSelection.metalTrialKey)
        XCTAssertEqual(current(alternate).modelURL, alternate)
        let moved = directory.appendingPathComponent("moved.bin")
        try FileManager.default.moveItem(at: alternate, to: moved)
        XCTAssertEqual(current(moved).selectedURL, moved)
        XCTAssertTrue(current(nil).selectedFileUnavailable)
        XCTAssertEqual(current(nil).modelURL, configured)
    }

    func testInvalidLocalFileIsRejectedAndClearingSelectionRestoresConfiguredModel() throws {
        defaults.set(true, forKey: LivePreviewDecoderSelection.metalTrialKey)
        try Data("invalid".utf8).write(to: alternate)
        XCTAssertFalse(LivePreviewDecoderSelection.isLocalModel(alternate))
        XCTAssertEqual(selection().modelURL, configured)
        XCTAssertTrue(selection().selectedFileUnavailable)
        defaults.removeObject(forKey: LivePreviewDecoderSelection.localModelKey)
        XCTAssertEqual(selection().modelURL, configured)
        XCTAssertFalse(selection().selectedFileUnavailable)
    }

    func testDisappearingModelRetriesOnceUnderTheSamePermitAndBothSourcesKeepTheConfiguredDecoder() async throws {
        defaults.set(true, forKey: LivePreviewDecoderSelection.metalTrialKey)
        let selected = selection(), custom = TestPreviewDecoder(file: alternate), backup = TestPreviewDecoder(file: configured)
        let shared = LocalWindowedPreviewModel(selection: { selected }, makeDecoder: { url, _ in
            url == selected.modelURL ? custom : backup
        })
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let mic = LocalWindowedPreviewRecognizer(model: shared, governor: governor, source: .microphone, windowFrames: 16_000)
        let mac = LocalWindowedPreviewRecognizer(model: shared, governor: governor, source: .system, windowFrames: 16_000)
        let micInput = AsyncStream<CapturedAudio>.makeStream(), macInput = AsyncStream<CapturedAudio>.makeStream()
        let ready = expectation(description: "Both fallback lanes share the selected model")
        ready.expectedFulfillmentCount = 2
        let first = expectation(description: "The selected decoder returned words before its file disappeared")
        let micRun = Task { try await mic.run(input: micInput.stream) { event in
            if case .ready = event { ready.fulfill() }
            if case .update(let words) = event, words.startSample == 0, words.endSample == 16_000 {
                first.fulfill()
            }
        } }
        let macRun = Task { try await mac.run(input: macInput.stream) { if case .ready = $0 { ready.fulfill() } } }
        await fulfillment(of: [ready], timeout: 3)
        let generation = UUID(), continuity = UUID(), origin = Date()
        func packet(_ source: AudioSource, start: Int64) -> CapturedAudio {
            let pcm = [Int16](repeating: 5_000, count: 16_000).withUnsafeBytes { Data($0) }
            return CapturedAudio(timestamp: origin, audioData: pcm, duration: 1, source: source,
                sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity, startSample: start,
                                      sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: origin),
                systemAudioAdmission: source == .system ? NativeMutationFence() : nil)
        }
        micInput.continuation.yield(packet(.microphone, start: 0))
        await fulfillment(of: [first], timeout: 3)
        try FileManager.default.removeItem(at: alternate)
        micInput.continuation.yield(packet(.microphone, start: 16_000))
        macInput.continuation.yield(packet(.system, start: 0))
        micInput.continuation.finish()
        macInput.continuation.finish()
        try await micRun.value
        try await macRun.value
        let original = await custom.permits, replacement = await backup.permits
        XCTAssertEqual(original.count, 2)
        XCTAssertEqual(replacement.count, 2)
        XCTAssertNotNil(original.last ?? nil)
        XCTAssertEqual(original.last, replacement.first)
        let effective = await shared.status
        XCTAssertEqual(effective?.modelURL, configured)
        XCTAssertEqual(effective?.replacedModelURL, alternate)
        XCTAssertEqual(effective?.state, .decoded)
        await governor.close()
    }

    func testMetalOutageKeepsTheSelectedModelAndSamePermitForBothLanes() async throws {
        defaults.set(true, forKey: LivePreviewDecoderSelection.metalTrialKey)
        let selected = selection()
        let gpu = TestPreviewDecoder(file: alternate, failure: WhisperCppTranscriptionService.metalUnavailable)
        let cpu = TestPreviewDecoder(file: alternate)
        let shared = LocalWindowedPreviewModel(selection: { selected }, makeDecoder: { url, metal in
            XCTAssertEqual(url, selected.modelURL)
            return metal ? gpu : cpu
        })
        try await shared.acquire()
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        for source in [AudioSource.microphone, .system] {
            _ = try await shared.withTurn(for: source) {
                try await BackgroundProcessingContext.run(governor: governor, kind: .livePreview) {
                    _ = try await shared.transcribe(Data(), admission: NativeMutationFence())
                }
                return nil
            }
        }
        let gpuAttempts = await gpu.permits, cpuAttempts = await cpu.permits
        XCTAssertEqual(gpuAttempts.count, 1)
        XCTAssertEqual(cpuAttempts.count, 2)
        XCTAssertEqual(gpuAttempts.first, cpuAttempts.first)
        XCTAssertNotNil(cpuAttempts.first ?? nil)
        let status = await shared.status
        XCTAssertEqual(status?.state, .decoded)
        XCTAssertEqual(status?.modelURL, alternate)
        XCTAssertFalse(status?.requestsMetal ?? true)
        XCTAssertNil(status?.replacedModelURL)
        await shared.release()
        await governor.close()
    }

    func testCPUFallbackNeedsAnActivePermitAndStillPermittedAudio() async throws {
        defaults.set(true, forKey: LivePreviewDecoderSelection.metalTrialKey)
        let selected = selection()
        for withPermit in [false, true] {
            let fence = NativeMutationFence()
            let gpu = TestPreviewDecoder(file: alternate, failure: WhisperCppTranscriptionService.metalUnavailable,
                onCleanup: { fence.invalidate() })
            let cpu = TestPreviewDecoder(file: alternate)
            let shared = LocalWindowedPreviewModel(selection: { selected }, makeDecoder: { _, metal in metal ? gpu : cpu })
            try await shared.acquire()
            do {
                _ = try await BackgroundProcessingContext.$permit.withValue(withPermit ? .init(threadCount: 1) : nil) {
                    try await shared.transcribe(Data(), admission: fence)
                }
                XCTFail("An ungoverned or revoked retry must never run")
            } catch is CancellationError {
                XCTAssertTrue(withPermit)
            } catch let error as TranscriptionError {
                XCTAssertFalse(withPermit)
                XCTAssertTrue(WhisperCppTranscriptionService.isMetalUnavailable(error))
            }
            let attempts = await cpu.permits
            XCTAssertTrue(attempts.isEmpty)
            await shared.release()
        }
    }

    func testInferenceErrorIsNotRetriedAndBrokenConfiguredModelHasNoFurtherFallback() async throws {
        defaults.set(true, forKey: LivePreviewDecoderSelection.metalTrialKey)
        let selected = selection()
        for failure in [TranscriptionError.transcriptionFailed, TranscriptionError.modelLoadFailed("authored")] {
            let custom = TestPreviewDecoder(file: alternate, failure: failure)
            let backup = TestPreviewDecoder(file: configured, failure: .modelLoadFailed("authored"))
            let shared = LocalWindowedPreviewModel(selection: { selected }, makeDecoder: { url, _ in
                url == selected.modelURL ? custom : backup
            })
            try await shared.acquire()
            do {
                _ = try await shared.withTurn(for: .microphone) {
                    _ = try await shared.transcribe(Data(), admission: nil)
                    return nil
                }
                XCTFail("A failed decoder unexpectedly returned words")
            } catch is TranscriptionError {}
            let chosenAttempts = await custom.permits.count, backupAttempts = await backup.permits.count
            XCTAssertEqual(chosenAttempts, 1)
            let status = await shared.status
            if case .modelLoadFailed = failure {
                XCTAssertEqual(backupAttempts, 1)
                XCTAssertEqual(status?.state, .unavailable)
                XCTAssertEqual(status?.modelURL, configured)
            } else {
                XCTAssertEqual(backupAttempts, 0)
                XCTAssertEqual(status?.modelURL, alternate)
            }
            await shared.release()
        }
    }

    private func selection() -> LivePreviewDecoderSelection {
        LivePreviewDecoderSelection.read(from: defaults, configuredPath: configured.path)
    }
}

private actor TestPreviewDecoder: TranscriptionProtocol {
    private let file: URL
    private let failure: TranscriptionError?
    private(set) var permits: [UUID?] = []
    private let onCleanup: @Sendable () -> Void
    init(file: URL, failure: TranscriptionError? = nil, onCleanup: @escaping @Sendable () -> Void = {}) {
        self.file = file; self.failure = failure; self.onCleanup = onCleanup
    }
    func initialize() {}
    func cleanup() { onCleanup() }
    func transcribe(_ pcm: Data) throws -> TranscriptionResult { throw TranscriptionError.notImplemented("fixture") }
    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?) throws -> DetailedTranscriptionResult {
        permits.append(BackgroundProcessingContext.permit?.id)
        if let failure { throw failure }
        guard FileManager.default.fileExists(atPath: file.path) else { throw TranscriptionError.modelLoadFailed("fixture") }
        return DetailedTranscriptionResult(text: "Authored words", words: [])
    }
}
