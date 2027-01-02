import AVFoundation
import CoreMedia
import Foundation
import Shared
import XCTest
@testable import Processing

final class NativeStreamingSpeechServiceTests: XCTestCase {
    func testInputWaitIsDistinctFromInvalidIdentityAndAcknowledgement() throws {
        let stream = VoiceStreamIdentity()
        let source = sampleIdentity(start: 1_600, count: 320)
        func expect(_ error: VoiceRecognitionError, for id: LiveAudioSampleIdentity, through end: Int64) {
            XCTAssertThrowsError(try stream.requireInput(id, through: end)) {
                XCTAssertEqual($0 as? VoiceRecognitionError, error)
            }
        }
        expect(.invalidInput, for: source, through: 1_600)
        expect(.inputPending, for: source, through: 1_920)
        stream.set(source)
        stream.setEnd(1_919)
        expect(.inputPending, for: source, through: 1_920)
        expect(.invalidInput, for: sampleIdentity(start: 1_600, count: 320), through: 1_920)
        stream.setEnd(1_920)
        try stream.requireInput(source, through: 1_920)
        XCTAssertNil(stream.completedThrough())
        expect(.invalidInput, for: sampleIdentity(start: 1_600, count: 320), through: 1_920)
    }

    func testAnalyzerPullsWholeStartupBurstInSampleOrder() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Requires the macOS 26 speech input type") }
        let burstCount = 32
        let packetFrames = 160
        let input = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(burstCount))
        let first = sampleIdentity(start: 8_000, count: packetFrames)
        for index in 0..<burstCount {
            let source = sampleIdentity(start: first.startSample + Int64(index * packetFrames),
                                        count: packetFrames, first: first)
            guard case .enqueued = input.continuation.yield(packet(source, byte: UInt8(index + 1))) else {
                return XCTFail("The upstream queue must accept the whole burst")
            }
        }
        input.continuation.finish()

        let identity = VoiceStreamIdentity()
        let sequence = LiveSpeechAnalyzerInput(input: input.stream, format: try outputFormat(),
                                                audioSource: .microphone, identity: identity,
                                                timing: LiveSpeechTimingLedger())
        XCTAssertNil(identity.get(), "PCM is not consumed ahead of analyzer demand")

        var nextStart = first.startSample
        var samples: [Float] = []
        for try await value in sequence {
            let start = try XCTUnwrap(value.bufferStartTime)
            XCTAssertEqual(CMTimeConvertScale(start, timescale: 16_000, method: .roundHalfAwayFromZero).value,
                           nextStart)
            let count = Int(value.buffer.frameLength)
            let channel = try XCTUnwrap(value.buffer.floatChannelData?[0])
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
            nextStart += Int64(count)
        }
        XCTAssertEqual(samples.count, burstCount * packetFrames)
        XCTAssertEqual(identity.get(), first)
        XCTAssertEqual(identity.lastEnd(), first.startSample + Int64(burstCount * packetFrames))
        var expected: [Float] = []
        for index in 1...burstCount {
            expected.append(contentsOf: repeatElement(Float(index * 257) / 32_768, count: packetFrames))
        }
        XCTAssertTrue(zip(samples, expected).allSatisfy { actual, expected in abs(actual - expected) < 0.0001 },
                      "Analyzer input must preserve every packet's PCM in order")
    }

    func testAnalyzerInputStillRejectsGaps() async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Requires the macOS 26 speech input type") }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let first = sampleIdentity(start: 0, count: 160)
        input.continuation.yield(packet(first, byte: 1))
        input.continuation.yield(packet(sampleIdentity(start: 320, count: 160, first: first), byte: 2))
        input.continuation.finish()
        let identity = VoiceStreamIdentity()
        let sequence = LiveSpeechAnalyzerInput(input: input.stream, format: try outputFormat(),
                                                audioSource: .microphone, identity: identity,
                                                timing: LiveSpeechTimingLedger())

        do {
            for try await _ in sequence {}
            XCTFail("A lost packet must interrupt preview")
        } catch VoiceRecognitionError.discontinuity {
            XCTAssertEqual(identity.lastEnd(), 160)
        }
    }

    private func outputFormat() throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                    interleaved: false))
    }

    private func sampleIdentity(start: Int64, count: Int,
                                first: LiveAudioSampleIdentity? = nil) -> LiveAudioSampleIdentity {
        .init(recordingGeneration: first?.recordingGeneration ?? UUID(), continuityID: first?.continuityID ?? UUID(),
              startSample: start, sampleCount: Int64(count), sampleRate: 16_000,
              approximateOrigin: first?.approximateOrigin ?? Date())
    }

    private func packet(_ source: LiveAudioSampleIdentity, byte: UInt8) -> CapturedAudio {
        .init(timestamp: source.approximateOrigin.addingTimeInterval(Double(source.startSample) / 16_000),
              audioData: Data(repeating: byte, count: Int(source.sampleCount) * 2),
              duration: Double(source.sampleCount) / 16_000, source: .microphone, sampleIdentity: source)
    }
}
