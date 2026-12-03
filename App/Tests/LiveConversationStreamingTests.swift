import Foundation
import XCTest
import Shared
@testable import App

final class LiveConversationStreamingTests: XCTestCase {
    func testBothTracksPublishIndependentlyAndMacRevocationClearsOnlyMac() async throws {
        let mic = PreviewProbe(), mac = PreviewProbe()
        let owner = LiveTranscriptionController(changed: {}, makeSystemRecognizer: { mac }, makeRecognizer: { mic })
        let feed = await owner.updates()
        var iterator = feed.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial?.enabled, false)
        await owner.setSystemAudioEnabled(true)
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { await owner.snapshot().sources[.system]?.state == .listening }
        let ids = (UUID(), UUID(), Date())
        owner.input.offer(packet(.microphone, 0, 160, ids: ids))
        let admission = NativeMutationFence()
        owner.input.offer(packet(.system, 0, 160, ids: ids, admission: admission))
        try await until {
            let s = await owner.snapshot()
            return s.sources[.microphone]?.spans.last?.text == "microphone" && s.sources[.system]?.spans.last?.text == "system"
        }
        let update = await iterator.next()
        let micID = try XCTUnwrap(update?.sources[.microphone]?.spans.first?.previewTraceID)
        let macID = try XCTUnwrap(update?.sources[.system]?.spans.first?.previewTraceID)
        XCTAssertNotEqual(micID, macID)
        admission.invalidate()
        let revoked = await owner.snapshot()
        XCTAssertTrue(revoked.sources[.system]?.spans.isEmpty == true)
        XCTAssertEqual(revoked.spans.first?.previewTraceID, micID)
        await owner.setSystemAudioEnabled(false)
        let left = await owner.snapshot()
        XCTAssertTrue(left.sources[.system]?.spans.isEmpty == true)
        XCTAssertEqual(left.spans.first?.previewTraceID, micID)
        await owner.close()
        let terminal = await iterator.next()
        XCTAssertEqual(terminal?.state, .stopped)
        let end = await iterator.next()
        XCTAssertNil(end)
    }

    func testInsufficientAppleResourcesSwitchesOnlyMacToLocalWindowedRecognizer() async throws {
        let mic = PreviewProbe(), short = PreviewProbe()
        let attempts = PreviewAttempts()
        let owner = LiveTranscriptionController(changed: {}, makeSystemRecognizer: {
            attempts.increment()
            return RefusedPreview()
        }, makeWindowedRecognizer: { short }, makeRecognizer: { mic })
        await owner.setSystemAudioEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await until { await owner.snapshot().sources[.system]?.state == .windowedPreview }
        owner.input.offer(packet(.system, 0, 160))
        owner.input.offer(packet(.microphone, 0, 160))
        try await until { let s = await owner.snapshot(); return s.sources.values.allSatisfy { $0.spans.count == 1 } }
        let state = await owner.snapshot()
        let starts = await mic.starts
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(state.state, .listening)
        XCTAssertEqual(state.sources[.system]?.spans.first?.text, "system")
        await owner.close()
    }

    func testPaintMeasuresActualPresentationOnceAcrossMultiplePartials() async throws {
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { TimedPreviewFixture() })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { await owner.snapshot().state == .listening }
        owner.input.offer(packet(.microphone, 0, 160))
        try await until { await owner.snapshot().spans.first?.isFinal == true }
        let before = await owner.measuredTraces()
        let first = try XCTUnwrap(before.first)
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(first.run, .cold)
        XCTAssertNil(first.drawContinuousNanos)
        XCTAssertEqual(first.timing?.partialContinuousNanos, 3_000)
        await owner.didPaint(first.id, continuousNanos: 2_000) // Impossible delivery order.
        await owner.didPaint(first.id, continuousNanos: 8_000)
        await owner.didPaint(first.id, continuousNanos: 9_000)
        let after = await owner.measuredTraces()
        XCTAssertEqual(after.first?.drawContinuousNanos, 8_000)
        await owner.close()
    }

    func testFourHundredMillisecondLookbackIsClippedAndDeliveredExactlyOnce() async throws {
        let q = LiveDraftPacketQueue(source: .microphone)
        let ids = (UUID(), UUID(), Date())
        q.watch()
        for start in stride(from: 0, to: 8_000, by: 2_000) {
            q.offer(packet(.microphone, Int64(start), 2_000, ids: ids))
        }
        var iterator = q.install().makeAsyncIterator()
        q.offer(packet(.microphone, 8_000, 200, ids: ids))
        let prefix = await iterator.next(), next = await iterator.next()
        XCTAssertEqual(prefix?.sampleIdentity?.startSample, 1_600)
        XCTAssertEqual(prefix?.sampleIdentity?.sampleCount, 6_400)
        XCTAssertEqual(prefix?.clockAnchor?.sampleContinuousNanos, 1_100_000_000)
        let expected = (1_600..<8_000).map(Int16.init)
        XCTAssertEqual(prefix?.audioData, expected.withUnsafeBytes { Data($0) })
        XCTAssertEqual(next?.sampleIdentity?.startSample, 8_000)
        q.stop()
        let end = await iterator.next()
        XCTAssertNil(end)
    }

    func testPausedOrReplacedContinuityDoesNotReplayItsEarlierPCM() async throws {
        let q = LiveDraftPacketQueue(source: .system)
        q.watch(); q.offer(packet(.system, 0, 3_200))
        let fresh = packet(.system, 0, 160)
        q.offer(fresh)
        var first = q.install().makeAsyncIterator()
        let value = await first.next()
        XCTAssertEqual(value?.sampleIdentity, fresh.sampleIdentity)
        q.stop()
        q.offer(packet(.system, 160, 160))
        var next = q.install().makeAsyncIterator()
        q.stop()
        let inactive = await next.next()
        XCTAssertNil(inactive)
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !((await condition())) {
            guard ContinuousClock.now < deadline else { XCTFail("Live source did not reach the expected state"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func packet(_ track: AudioSource, _ start: Int64, _ length: Int64,
                        ids: (UUID, UUID, Date) = (UUID(), UUID(), Date()),
                        admission: NativeMutationFence = NativeMutationFence()) -> CapturedAudio {
        let identity = LiveAudioSampleIdentity(recordingGeneration: ids.0, continuityID: ids.1,
            startSample: start, sampleCount: length, sampleRate: 16_000, approximateOrigin: ids.2)
        let pcm = (start..<(start + length)).map(Int16.init)
        let time = 1_000_000_000 + UInt64(start) * 62_500
        return CapturedAudio(timestamp: ids.2.addingTimeInterval(Double(start) / 16_000),
            audioData: pcm.withUnsafeBytes { Data($0) }, duration: Double(length) / 16_000, source: track,
            sampleIdentity: identity, clockAnchor: .init(sampleContinuousNanos: time, callbackContinuousNanos: time + 9_000,
                uncertaintyNanos: 100, nativePresentationValue: start, nativePresentationTimescale: 16_000,
                nativeSampleRate: 16_000, nativeFrameCount: Int(length)),
            systemAudioAdmission: track == .system ? admission : nil)
    }
}

private actor TimedPreviewFixture: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await receive(.ready)
        for await packet in input {
            guard let identity = packet.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            for (text, final, partial) in [("early", false, UInt64(3_000)), ("settled", true, UInt64(5_000))] {
                let timing = LivePreviewRecognitionTiming(tapContinuousNanos: 1_000, callbackContinuousNanos: 1_500,
                    appendContinuousNanos: 2_000, partialContinuousNanos: partial, uncertaintyNanos: 10)
                try await receive(.update(.init(source: identity, startSample: 0, endSample: identity.sampleCount,
                    text: text, tokens: [], isFinal: final, timing: timing)))
            }
        }
    }
}

private actor PreviewProbe: VoiceRecognitionProtocol {
    private(set) var starts = 0
    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        starts += 1
        try await receive(.ready)
        for await audio in input {
            try Task.checkCancellation()
            guard let id = audio.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            try await receive(.update(.init(source: id, startSample: id.startSample, endSample: id.startSample + id.sampleCount,
                                            text: audio.source.rawValue, tokens: [], isFinal: false)))
        }
    }
}

private final class PreviewAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

private actor RefusedPreview: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) throws {
        throw VoiceRecognitionError.insufficientResources
    }
}
