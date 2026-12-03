import XCTest
import Shared
@testable import Capture

final class AudioStreamBufferingPolicyTests: XCTestCase {
    func testCapturedAudioStreamKeepsNewestSamplesWhenConsumerFallsBehind() async {
        let (stream, continuation) = AudioStreamBufferingPolicy.makeStream(limit: 2)

        for index in 0..<5 {
            continuation.yield(CapturedAudio(
                timestamp: Date(timeIntervalSince1970: Double(index)),
                audioData: Data([UInt8(index)]),
                duration: Double(index),
                source: .microphone
            ))
        }
        continuation.finish()

        var receivedDurations: [TimeInterval] = []
        for await audio in stream {
            receivedDurations.append(audio.duration)
        }

        XCTAssertEqual(receivedDurations, [3, 4])
    }

    func testQueueOverflowRetainsExactEvictedRangeAndBoundsDiagnostics() {
        let (stream, continuation) = AudioStreamBufferingPolicy.makeStream(limit: 1)
        let ledger = AudioCaptureLossLog(stage: .sourceQueue)
        let generation = UUID(), continuity = UUID(), date = Date()
        for index in 0..<40 {
            let packet = CapturedAudio(timestamp: date, audioData: Data([0, 0]), duration: 1.0 / 16_000,
                source: .system, sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: Int64(index), sampleCount: 1, sampleRate: 16_000, approximateOrigin: date))
            ledger.record(continuation.yield(packet))
        }
        withExtendedLifetime(stream) {
            let totals = ledger.snapshot()
            XCTAssertEqual(totals.droppedPackets, 39)
            XCTAssertEqual(totals.recent.count, 32)
            XCTAssertEqual(totals.recent.last?.evictedSamples?.startSample, 38)
            XCTAssertEqual(totals.recent.last?.source, .system)
            XCTAssertEqual(totals.recent.last?.evictedSamples?.continuityID, continuity)
        }
        continuation.finish()
    }

    func testSystemAudioCaptureUsesSerializedSampleQueueInsteadOfPerSampleTasks() {
        XCTAssertEqual(SystemAudioCaptureConcurrencyPolicy.sampleHandlerQueueLabel, "io.retrace.system-audio-capture")
        XCTAssertFalse(SystemAudioCaptureConcurrencyPolicy.usesPerSampleTasks)
    }
}
