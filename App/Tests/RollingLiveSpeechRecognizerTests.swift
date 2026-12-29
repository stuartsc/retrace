import Foundation
import XCTest
import Shared
@testable import App

final class RollingLiveSpeechRecognizerTests: XCTestCase {
    func testHeldNativePreparationPreservesSmallPacketsAndTheirClocks() async throws {
        let release = AsyncStream<Void>.makeStream()
        let native = WarmupRecognizer(release: release.stream)
        let recognizer = RollingLiveSpeechRecognizer(warmup: LiveSpeechWarmupGate(), makeRecognizer: { native })
        let generation = UUID(), continuity = UUID(), origin = Date(), grant = NativeMutationFence()
        let frames: Int64 = 171
        let packets: [CapturedAudio] = (0..<250).map { index in
            let start = Int64(index) * frames
            let nanos = UInt64(start) * 62_500
            return .init(timestamp: origin.addingTimeInterval(Double(start) / 16_000),
                audioData: Data(repeating: UInt8(index), count: Int(frames) * 2), duration: Double(frames) / 16_000,
                source: .system, sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: start, sampleCount: frames, sampleRate: 16_000, approximateOrigin: origin),
                clockAnchor: .init(sampleContinuousNanos: nanos, callbackContinuousNanos: nanos + 500,
                    uncertaintyNanos: 500, nativePresentationValue: start, nativePresentationTimescale: 16_000,
                    nativeSampleRate: 16_000, nativeFrameCount: Int(frames)), systemAudioAdmission: grant)
        }
        let feed = WarmupAudioFeed(packets)
        let input = AsyncStream(unfolding: { await feed.next() })
        let run = Task { try await recognizer.run(input: input) { _ in } }
        defer { release.continuation.finish(); run.cancel() }
        try await wait { await feed.exhausted }
        release.continuation.finish()
        try await run.value

        let received = await native.packets
        XCTAssertEqual(received.map(\.id), packets.map(\.id))
        XCTAssertEqual(received.map(\.sampleIdentity), packets.map(\.sampleIdentity))
        XCTAssertEqual(received.map(\.clockAnchor), packets.map(\.clockAnchor))
        XCTAssertTrue(received.allSatisfy { $0.systemAudioAdmission === grant })
    }

    func testInboxRejectsOversizedBacklogAndDiscardsOnShutdown() async {
        let inbox = LiveSpeechInbox()
        let ids = (UUID(), UUID(), Date())
        for index in 0..<300 {
            let frame = packet(Int64(index * 160), ids: ids)
            XCTAssertTrue(inbox.offer(frame, frames: 160))
        }
        XCTAssertFalse(inbox.offer(packet(48_000, ids: ids), frames: 160))
        inbox.finish(discard: true)
        var iterator = inbox.stream().makeAsyncIterator()
        let afterShutdown = await iterator.next()
        XCTAssertNil(afterShutdown)
    }

    func testForcedRolloverPublishesEachSampleRangeOnceAndRecoversSharedWarmSlot() async throws {
        let engines = HandoffEngines()
        let gate = LiveSpeechWarmupGate()
        let recognizer = RollingLiveSpeechRecognizer(warmup: gate, intervalFrames: 320,
            makeRecognizer: { engines.next() })
        let recorder = HandoffReceipt()
        let source = (UUID(), UUID(), Date())
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: pair.stream) { await recorder.record($0) } }
        defer { pair.continuation.finish(); run.cancel() }
        try await wait { await recorder.ready }
        pair.continuation.yield(packet(0, ids: source))
        try await wait { await recorder.values.count == 1 }
        pair.continuation.yield(packet(160, ids: source))
        try await wait { engines.count == 2 && engines.firstStopped }
        pair.continuation.yield(packet(320, ids: source))
        try await wait { await recorder.values.count == 3 }
        pair.continuation.finish()
        try await run.value
        let values = await recorder.values
        XCTAssertEqual(values.map(\.startSample), [0, 160, 320])
        XCTAssertEqual(values.map(\.text), ["engine 1", "engine 1", "engine 2"])
        XCTAssertNotNil(gate.acquire(), "Closing the overlapped session must release the global warm slot")
    }

    func testGlobalWarmSlotLeavesPrimaryStreamingWhenAnotherTrackIsWarming() async throws {
        let engines = HandoffEngines()
        let gate = LiveSpeechWarmupGate(), held = UUID()
        let lease = try XCTUnwrap(gate.acquire())
        gate.release(held)
        let recognizer = RollingLiveSpeechRecognizer(warmup: gate, intervalFrames: 160, makeRecognizer: { engines.next() })
        let recorder = HandoffReceipt(), source = (UUID(), UUID(), Date())
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: pair.stream) { await recorder.record($0) } }
        defer { pair.continuation.finish(); run.cancel(); gate.release(lease) }
        try await wait { await recorder.ready }
        pair.continuation.yield(packet(0, ids: source))
        pair.continuation.yield(packet(160, ids: source))
        try await wait { await recorder.values.count == 2 }
        XCTAssertEqual(engines.count, 1)
        pair.continuation.finish()
        try await run.value
    }

    func testWordBoundaryNeverCutsUntimedOrRepeatedWord() throws {
        let id = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 480, sampleRate: 16_000, approximateOrigin: Date())
        let update = VoiceRecognitionUpdate(source: id, startSample: 0, endSample: 480, text: "go go go",
            tokens: [VoiceTimedToken(text: "go", startSample: 0, endSample: 160, hasStartBoundary: true, hasEndBoundary: true),
                     VoiceTimedToken(text: " go", startSample: 160, endSample: 320, hasStartBoundary: true, hasEndBoundary: true),
                     VoiceTimedToken(text: " go", startSample: 320, endSample: 480, hasStartBoundary: true, hasEndBoundary: true)],
            isFinal: true)
        XCTAssertEqual(try RollingLiveSpeechRecognizer.suffix(update, from: 160)?.text, " go go")
        XCTAssertThrowsError(try RollingLiveSpeechRecognizer.suffix(update, from: 170))
        XCTAssertNil(try? RollingLiveSpeechRecognizer.suffix(update, from: 480))
    }
    private func wait(_ check: () async -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await check()) {
            guard ContinuousClock.now < until else { XCTFail("Handoff state did not settle"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private func packet(_ start: Int64, ids: (UUID, UUID, Date)) -> CapturedAudio {
        let id = LiveAudioSampleIdentity(recordingGeneration: ids.0, continuityID: ids.1, startSample: start,
            sampleCount: 160, sampleRate: 16_000, approximateOrigin: ids.2)
        return .init(timestamp: ids.2, audioData: Data(repeating: 1, count: 320), duration: 0.01,
                     source: .microphone, sampleIdentity: id)
    }
}

private actor WarmupAudioFeed {
    private let packets: [CapturedAudio]
    private var index = 0
    private(set) var exhausted = false

    init(_ packets: [CapturedAudio]) { self.packets = packets }

    func next() -> CapturedAudio? {
        guard index < packets.count else { exhausted = true; return nil }
        defer { index += 1 }
        return packets[index]
    }
}

private actor WarmupRecognizer: VoiceRecognitionProtocol {
    let release: AsyncStream<Void>
    private(set) var packets: [CapturedAudio] = []

    init(release: AsyncStream<Void>) { self.release = release }

    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        for await _ in release {}
        try Task.checkCancellation()
        try await receive(.ready)
        for await packet in input { packets.append(packet) }
    }
}

private final class HandoffEngines: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0
    private var stoppedPrimary = false
    var count: Int { lock.withLock { made } }
    var firstStopped: Bool { lock.withLock { stoppedPrimary } }
    func next() -> HandoffRecognizer {
        let index = lock.withLock { made += 1; return made }
        return HandoffRecognizer(label: "engine \(index)", stopped: { [self] in
            if index == 1 { lock.withLock { stoppedPrimary = true } }
        })
    }
}

private actor HandoffRecognizer: VoiceRecognitionProtocol {
    let label: String
    let stopped: @Sendable () -> Void
    private var last: LiveAudioSampleIdentity?
    private var deliver: (@Sendable (VoiceRecognitionEvent) async throws -> Void)?
    init(label: String, stopped: @escaping @Sendable () -> Void) { self.label = label; self.stopped = stopped }
    func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) async throws {
        guard let last, last.startSample + last.sampleCount >= throughSample else { throw VoiceRecognitionError.invalidInput }
        try await deliver?(.finalized(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
                                      throughSample: throughSample))
    }
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        deliver = receive
        defer { stopped() }
        try await receive(.ready)
        for await frame in input {
            try Task.checkCancellation()
            guard let id = frame.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            try await receive(.update(.init(source: id, startSample: id.startSample, endSample: id.startSample + id.sampleCount,
                                            text: label, tokens: [], isFinal: true)))
            last = id
        }
    }
}

private actor HandoffReceipt {
    var values: [VoiceRecognitionUpdate] = []
    var ready = false
    func record(_ event: VoiceRecognitionEvent) {
        switch event {
        case .update(let update): values.append(update)
        case .ready: ready = true
        default: break
        }
    }
}
