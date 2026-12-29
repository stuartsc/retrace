import Foundation
import XCTest
import Shared
@testable import App

final class LiveTranscriptionControllerTests: XCTestCase {
    func testDisabledCandidateStartsNoRecognizerAndSystemPacketsAreIgnored() async throws {
        let recognizer = DraftFixtureRecognizer()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { recognizer })
        await owner.setRecording(true)
        let starts = await recognizer.starts
        XCTAssertEqual(starts, 0)
        await owner.setEnabled(true)
        try await wait { await owner.snapshot().state == .listening }
        owner.input.offer(packet(source: .system))
        try await Task.sleep(for: .milliseconds(20))
        let empty = await owner.snapshot()
        XCTAssertTrue(empty.spans.isEmpty)
        owner.input.offer(packet())
        try await wait { await owner.snapshot().text == "corrected draft" }
        let snapshot = await owner.snapshot()
        XCTAssertEqual(snapshot.spans.count, 1)
        XCTAssertTrue(snapshot.spans[0].isFinal)
        XCTAssertNil(snapshot.firstUpdateMilliseconds, "Packets without hardware timing cannot measure first-word latency")
        await owner.close()
        let closed = await owner.snapshot()
        XCTAssertEqual(closed.state, .stopped)
        XCTAssertTrue(closed.spans.isEmpty)
    }

    func testMissingAssetsLeavesRecordingPipelineIndependentAndReportsFallback() async throws {
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { MissingDraftRecognizer() })
        await owner.setRecording(true); await owner.setEnabled(true)
        try await wait { await owner.snapshot().state == .missingAssets }
        owner.input.offer(packet()) // No recorder/SQLite call exists on the preview owner.
        let value = await owner.snapshot()
        XCTAssertTrue(value.enabled)
        XCTAssertTrue(value.text.isEmpty)
        await owner.close()
    }

    /// Preparing assets re-applies the enabled state; the draft must retry at once,
    /// not wait out the 30-second back-off that followed the missing-assets failure.
    func testReenableAfterMissingAssetsRetriesImmediately() async throws {
        let attempts = DraftAttemptCounter()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: {
            attempts.next() == 1 ? MissingDraftRecognizer() as any VoiceRecognitionProtocol : DraftFixtureRecognizer()
        })
        await owner.setRecording(true); await owner.setEnabled(true)
        try await wait { await owner.snapshot().state == .missingAssets }
        await owner.setEnabled(true)
        try await wait { await owner.snapshot().state == .listening }
        XCTAssertEqual(attempts.count, 2)
        await owner.close()
    }

    func testPacketBetweenStopAndWakeRegistrationTriggersRecovery() async throws {
        let input = LiveDraftPacketQueue(source: .microphone)
        let stoppedAt = input.stop(watch: true)
        let upcoming = packet()
        input.offer(upcoming)
        let wakes = DraftAttemptCounter()
        input.wakeAfter(stoppedAt) { _ = wakes.next() }
        XCTAssertEqual(wakes.count, 1)
        let stream = input.install()
        input.stop()
        var received: [UUID] = []
        for await packet in stream {
            if let id = packet.sampleIdentity { received.append(id.continuityID) }
        }
        XCTAssertEqual(received, [try XCTUnwrap(upcoming.sampleIdentity).continuityID])
    }

    func testInvalidNativeInputRestartsWithNextValidPacketAndItsLookback() async throws {
        let attempts = DraftAttemptCounter()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: {
            attempts.next() == 1 ? InvalidDraftRecognizer() as any VoiceRecognitionProtocol : DraftFixtureRecognizer()
        })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await wait { await owner.snapshot().state == .interrupted }
        await owner.checkConditions()
        XCTAssertEqual(attempts.count, 1, "Wait for new audio before restarting")
        owner.input.offer(packet())
        try await wait { await owner.snapshot().text == "corrected draft" }
        XCTAssertEqual(attempts.count, 2)
        await owner.close()
    }

    func testPersistentInvalidNativeInputCannotRestartOnEveryPacket() async throws {
        let attempts = DraftAttemptCounter()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: {
            _ = attempts.next()
            return InvalidDraftRecognizer()
        })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await wait { await owner.snapshot().state == .interrupted }
        owner.input.offer(packet())
        try await wait { await owner.snapshot().state == .interrupted && attempts.count == 2 }
        for _ in 0..<10 { owner.input.offer(packet()) }
        await owner.checkConditions()
        await owner.close()
        XCTAssertEqual(attempts.count, 2)
    }

    func testRepeatedRetryIntoSameFailureLogsOnce() {
        var lastKey: String?, lastLogged: TimeInterval?, logged: [TimeInterval] = []
        for cycle in 0...40 {
            let now = TimeInterval(cycle * 30)
            for state in [LiveTranscriptionState.preparing, .missingAssets] {
                let key = state.rawValue
                if LiveTranscriptionController.shouldLogState(state, key: key, lastKey: lastKey, lastLogged: lastLogged, now: now) {
                    lastKey = key; lastLogged = now; logged.append(now)
                }
            }
        }
        XCTAssertEqual(logged, [0, 600, 1200]) // 41 retries, 30 s apart, over 20 minutes
        XCTAssertTrue(LiveTranscriptionController.shouldLogState(.listening, key: "listening",
            lastKey: "missingAssets", lastLogged: 1200, now: 1201))
    }

    func testFailureKindNamesErrorWithoutContent() {
        XCTAssertEqual(LiveTranscriptionController.failureKind(VoiceRecognitionError.missingAssets), "missingAssets")
        XCTAssertEqual(LiveTranscriptionController.failureKind(CancellationError()), "cancelled")
        XCTAssertEqual(LiveTranscriptionController.failureKind(NSError(domain: "secret text", code: 1)), "NSError")
    }

    func testPauseJoinsRecognizerAndClearsPreview() async throws {
        let recognizer = DraftFixtureRecognizer()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { recognizer })
        await owner.setEnabled(true); await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        owner.input.offer(packet())
        try await wait { await owner.snapshot().spans.count == 1 }
        await owner.setRecording(false)
        let stopped = await owner.snapshot(), running = await recognizer.running
        XCTAssertFalse(running)
        XCTAssertEqual(stopped.state, .waitingForMicrophone)
        XCTAssertTrue(stopped.spans.isEmpty)
        await owner.close()
    }

    func testNativeTracksSurviveBriefHostLoadAndStopOnSustainedLoadOrHeat() async throws {
        let mic = DraftFixtureRecognizer(), mac = DraftFixtureRecognizer()
        let pressure = DraftPressureFixture()
        let owner = LiveTranscriptionController(underPressure: { await pressure.hot },
            cpuUsage: { await pressure.usage }, sourceIdleTimeout: .seconds(30), changed: {},
            makeSystemRecognizer: { mac }, makeRecognizer: { mic })

        await owner.setSystemAudioEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await wait { await owner.snapshot().sources.values.allSatisfy { $0.state == .listening } }
        owner.input.offer(packet())
        owner.input.offer(packet(source: .system))
        try await wait { await owner.snapshot().sources.values.allSatisfy { $0.spans.map(\.text) == ["corrected draft"] } }

        for time in 1...6 {
            await pressure.update(time: Double(time), busy: true)
            // Reads by each lane can observe the same sample. Its age does not
            // increase until the resource monitor returns a new timestamp.
            for _ in 0..<3 { await owner.checkConditions() }
        }
        let brief = await owner.snapshot()
        XCTAssertTrue(brief.sources.values.allSatisfy { $0.state == .listening && $0.spans.map(\.text) == ["corrected draft"] })
        await pressure.update(time: 7, busy: false)
        await owner.checkConditions()

        for time in 8...17 {
            await pressure.update(time: Double(time), busy: true)
            await owner.checkConditions()
        }
        let beforeThreshold = await owner.snapshot()
        XCTAssertTrue(beforeThreshold.sources.values.allSatisfy { $0.state == .listening })
        await pressure.update(time: 18, busy: true)
        await owner.checkConditions()
        let sustained = await owner.snapshot()
        XCTAssertTrue(sustained.sources.values.allSatisfy { $0.state == .resourcePressure && $0.spans.isEmpty })
        let micRunning = await mic.running, macRunning = await mac.running
        XCTAssertFalse(micRunning || macRunning)

        await pressure.update(time: 19, busy: false)
        await owner.checkConditions()
        try await wait { await owner.snapshot().sources.values.allSatisfy { $0.state == .listening } }
        await pressure.update(time: 20, busy: false, hot: true)
        await owner.checkConditions()
        let heated = await owner.snapshot()
        XCTAssertTrue(heated.sources.values.allSatisfy { $0.state == .resourcePressure })
        await owner.close()
    }

    func testSourceContinuityChangeClearsDraftInsteadOfCombiningDifferentRecordings() async throws {
        let recognizer = DraftFixtureRecognizer()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { recognizer })
        await owner.setEnabled(true); await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        owner.input.offer(packet())
        try await wait { await owner.snapshot().spans.count == 1 }
        owner.input.offer(packet()) // A different generation and continuity UUID.
        try await wait { await owner.snapshot().state == .interrupted }
        let state = await owner.snapshot()
        XCTAssertTrue(state.spans.isEmpty)
        await owner.close()
    }

    func testBoundedInputOverflowTerminatesCoverageInsteadOfJoiningDistantSamples() async {
        let input = LiveDraftPacketQueue(source: .microphone)
        let stream = input.install()
        for _ in 0..<(LiveDraftPacketQueue.packetLimit + 2) { input.offer(packet()) }
        XCTAssertTrue(input.didDrop)
        var count = 0
        for await _ in stream { count += 1 }
        XCTAssertEqual(count, LiveDraftPacketQueue.packetLimit)
    }

    func testPreviewSubscriptionPreservesOneSecondBurstInOrder() async {
        let input = LiveDraftPacketQueue(source: .microphone)
        let stream = input.install()
        let generation = UUID(), continuity = UUID(), origin = Date()
        let starts = (0..<100).map { Int64($0) * 160 }
        for start in starts {
            let identity = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                startSample: start, sampleCount: 160, sampleRate: 16_000, approximateOrigin: origin)
            input.offer(CapturedAudio(timestamp: origin.addingTimeInterval(Double(start) / 16_000),
                audioData: Data(repeating: 1, count: 320), duration: 0.01, source: .microphone, sampleIdentity: identity))
        }
        XCTAssertFalse(input.didDrop)
        input.stop()
        var seen: [Int64] = []
        for await packet in stream {
            if let id = packet.sampleIdentity { seen.append(id.startSample) }
        }
        XCTAssertEqual(seen, starts)
    }

    private func wait(_ check: @escaping () async -> Bool) async throws {
        for _ in 0..<200 {
            if await check() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Draft state did not settle")
    }

    private func packet(source: AudioSource = .microphone) -> CapturedAudio {
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 160, sampleRate: 16_000, approximateOrigin: Date())
        // Authored Int16 PCM; the lifecycle fixture never invokes a microphone/model.
        return CapturedAudio(timestamp: identity.approximateOrigin, audioData: Data(repeating: 1, count: 320),
            duration: 0.01, source: source, sampleIdentity: identity,
            systemAudioAdmission: source == .system ? NativeMutationFence() : nil)
    }
}

private actor DraftPressureFixture {
    var usage = ResourceUsageSnapshot.unavailable
    var hot = false

    func update(time: Double, busy: Bool, hot: Bool = false) {
        self.hot = hot
        usage = .init(sampleUptime: time, systemFiveSecondCPUPercent: busy ? 90 : 65, isCurrent: true)
    }
}

private actor DraftFixtureRecognizer: VoiceRecognitionProtocol {
    var starts = 0
    var running = false
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        starts += 1; running = true
        defer { running = false }
        try await receive(.ready)
        for await audio in input {
            try Task.checkCancellation()
            guard let source = audio.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            try await receive(.update(.init(source: source, startSample: 0, endSample: 160,
                text: "earlier guess", tokens: [], isFinal: false)))
            try await receive(.update(.init(source: source, startSample: 0, endSample: 160,
                text: "corrected draft", tokens: [], isFinal: true)))
        }
    }
}

private final class DraftAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func next() -> Int { lock.withLock { value += 1; return value } }
}

private actor InvalidDraftRecognizer: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await receive(.ready)
        throw VoiceRecognitionError.invalidInput
    }
}

private actor MissingDraftRecognizer: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        throw VoiceRecognitionError.missingAssets
    }
}
