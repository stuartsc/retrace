import Foundation
import Shared
import XCTest
@testable import App

final class LocalWindowedPreviewAdmissionTests: XCTestCase {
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

    private func packet(_ offset: Int64, value: Int16, ids: (UUID, UUID, Date)) -> CapturedAudio {
        let samples = [Int16](repeating: value, count: 16_000)
        return .init(timestamp: ids.2, audioData: samples.withUnsafeBytes { Data($0) }, duration: 1, source: .system,
            sampleIdentity: .init(recordingGeneration: ids.0, continuityID: ids.1, startSample: offset,
                                  sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: ids.2))
    }
}

private actor RecordingWindowModel: TranscriptionProtocol {
    struct Input: Sendable { let pcm: Data; let threads: Int? }
    var windows: [Input] = []
    func initialize() {}
    func cleanup() {}
    func transcribe(_ audioData: Data) throws -> TranscriptionResult { throw VoiceRecognitionError.invalidInput }
    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?) -> DetailedTranscriptionResult {
        windows.append(.init(pcm: pcm, threads: BackgroundProcessingContext.permit?.threadCount))
        return .init(text: "Authored preview", words: [])
    }
}
