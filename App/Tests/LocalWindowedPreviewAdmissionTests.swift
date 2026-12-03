import Foundation
import Shared
import XCTest
@testable import App

final class LocalWindowedPreviewAdmissionTests: XCTestCase {
    private let fixtureAdmission = NativeMutationFence()
    func testRoomToneSkipsInferenceAndFourHundredMillisecondsReturnAtSpeechOnset() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, lowPowerMode: true, systemAllowsProcessing: false))
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, windowFrames: 16_000)
        let identity = (UUID(), UUID(), Date())
        let quiet = packet(0, value: 14, ids: identity)
        let loud = packet(16_000, value: 7_500, ids: identity)
        let sourceBytes = quiet.audioData + loud.audioData
        let stream = AsyncStream<CapturedAudio> { $0.yield(quiet); $0.yield(loud); $0.finish() }
        try await recognizer.run(input: stream) { _ in }
        let inputs = await model.windows
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs.first?.pcm, quiet.audioData.suffix(6_400 * 2) + loud.audioData)
        XCTAssertEqual(inputs.first?.threads, 1, "The actual Low Power fresh governor grant allows one thread")
        XCTAssertEqual(quiet.audioData + loud.audioData, sourceBytes)
        let completed = await governor.snapshot()
        XCTAssertNil(completed.activeKind)
        await governor.close()
    }

    func testBusyGovernorDropsLateEphemeralWindowAndKeepsNextFreshWindowEligible() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let held = try await governor.acquire(.freshTranscription)
        let model = RecordingWindowModel(), identity = (UUID(), UUID(), Date())
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, windowFrames: 16_000,
                                                       admissionTimeout: .milliseconds(30))
        let pair = AsyncStream<CapturedAudio>.makeStream()
        pair.continuation.yield(packet(0, value: 5_000, ids: identity))
        pair.continuation.finish()
        try await recognizer.run(input: pair.stream) { _ in }
        let deferred = await model.windows
        XCTAssertTrue(deferred.isEmpty)
        let status = await governor.snapshot()
        XCTAssertEqual(status.activeKind, .freshTranscription)
        await governor.release(held)
        let next = AsyncStream<CapturedAudio> { $0.yield(packet(16_000, value: 5_000, ids: identity)); $0.finish() }
        try await recognizer.run(input: next) { _ in }
        let processed = await model.windows
        XCTAssertEqual(processed.count, 1)
        let drained = await governor.snapshot()
        XCTAssertNil(drained.activeKind)
        await governor.close()
    }

    func testLookbackKeepsNativeCallbackForTheExactFirstReplayedSample() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let recognizer = LocalWindowedPreviewRecognizer(service: RecordingWindowModel(), governor: governor,
                                                       windowFrames: 16_000)
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let id = (UUID(), UUID(), Date())
        let origin: UInt64 = 1_000_000_000
        for start in stride(from: 0, to: 32_000, by: 800) {
            let samples = [Int16](repeating: start < 16_000 ? 2 : 6_000, count: 800)
            pair.continuation.yield(.init(timestamp: id.2, audioData: samples.withUnsafeBytes { Data($0) },
                duration: 0.05, source: .system, sampleIdentity: .init(recordingGeneration: id.0, continuityID: id.1,
                    startSample: Int64(start), sampleCount: 800, sampleRate: 16_000, approximateOrigin: id.2),
                clockAnchor: .init(sampleContinuousNanos: origin + UInt64(start) * 62_500,
                    callbackContinuousNanos: origin + UInt64(start + 800) * 62_500, uncertaintyNanos: 0,
                    nativePresentationValue: Int64(start), nativePresentationTimescale: 16_000,
                    nativeSampleRate: 16_000, nativeFrameCount: 800), systemAudioAdmission: fixtureAdmission))
        }
        pair.continuation.finish()
        let updates = AsyncStream<VoiceRecognitionUpdate>.makeStream()
        try await recognizer.run(input: pair.stream) { event in
            if case .update(let update) = event { updates.continuation.yield(update) }
        }
        updates.continuation.finish()
        var iterator = updates.stream.makeAsyncIterator()
        let value = await iterator.next()
        XCTAssertEqual(value?.startSample, 9_600)
        XCTAssertEqual(value?.timing?.tapContinuousNanos, origin + 9_600 * 62_500)
        XCTAssertEqual(value?.timing?.callbackContinuousNanos, origin + 10_400 * 62_500)
        await governor.close()
    }

    func testSlowColdModelKeepsDrainingCaptureAndOnlyNewestTwoWaitingSpeechWindows() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let gate = AsyncStream<Void>.makeStream()
        let model = RecordingWindowModel {
            for await _ in gate.stream { break }
        }
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, windowFrames: 16_000)
        let packets = AsyncStream<CapturedAudio>.makeStream()
        let identity = (UUID(), UUID(), Date())
        let inference = Task { try await recognizer.run(input: packets.stream) { _ in } }
        packets.continuation.yield(packet(0, value: 1_000, ids: identity))
        let firstDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await model.windows.isEmpty, ContinuousClock.now < firstDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await model.windows.count
        XCTAssertEqual(started, 1)
        for i in 1...4 {
            packets.continuation.yield(packet(Int64(i * 16_000), value: Int16((i + 1) * 1_000), ids: identity))
        }
        packets.continuation.finish()
        let assemblyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await recognizer.metrics.speechLikeWindows < 5, ContinuousClock.now < assemblyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        gate.continuation.finish()
        try await inference.value
        let firstSamples = await model.windows.compactMap { $0.pcm.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) } }
        XCTAssertEqual(firstSamples, [1_000, 4_000, 5_000])
        let metrics = await recognizer.metrics
        XCTAssertEqual(metrics.speechLikeWindows, 5)
        XCTAssertEqual(metrics.supersededPendingWindows, 2)
        XCTAssertEqual(metrics.submittedResults, 3)
        await governor.close()
    }

    private func packet(_ offset: Int64, value: Int16, ids: (UUID, UUID, Date)) -> CapturedAudio {
        let samples = [Int16](repeating: value, count: 16_000)
        return .init(timestamp: ids.2, audioData: samples.withUnsafeBytes { Data($0) }, duration: 1, source: .system,
            sampleIdentity: .init(recordingGeneration: ids.0, continuityID: ids.1, startSample: offset,
                                  sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: ids.2),
            systemAudioAdmission: fixtureAdmission)
    }
}

private actor RecordingWindowModel: TranscriptionProtocol {
    struct Input: Sendable { let pcm: Data; let threads: Int? }
    var windows: [Input] = []
    let firstInference: (@Sendable () async -> Void)?
    init(firstInference: (@Sendable () async -> Void)? = nil) { self.firstInference = firstInference }
    func initialize() {}
    func cleanup() {}
    func transcribe(_ audioData: Data) throws -> TranscriptionResult { throw VoiceRecognitionError.invalidInput }
    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?) async -> DetailedTranscriptionResult {
        windows.append(.init(pcm: pcm, threads: BackgroundProcessingContext.permit?.threadCount))
        if windows.count == 1 { await firstInference?() }
        return .init(text: "Authored preview", words: [])
    }
}
