import Foundation
import XCTest
import Shared
@testable import App
@testable import Database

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

    func testLastPacketDuringNativeOverflowShutdownWakesNextSessionOnce() async throws {
        let held = OverflowShutdownRecognizer()
        let attempts = DraftAttemptCounter()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: {
            attempts.next() == 1 ? held as any VoiceRecognitionProtocol : DraftFixtureRecognizer()
        })
        let route = NativeMutationFence()
        let first = packet(route: route)
        let identity = try XCTUnwrap(first.sampleIdentity)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        do {
            try await wait { await owner.snapshot().state == .listening }
            owner.input.offer(first)
            try await wait { await held.started }
            // Three seconds fit exactly. The next packet overflows the
            // native inbox. Keep the old recogniser in its cancellation path.
            for i in 0..<4 {
                let start = Int64(i) * 16_000 + 160
                let source = LiveAudioSampleIdentity(recordingGeneration: identity.recordingGeneration,
                    continuityID: identity.continuityID, startSample: start, sampleCount: 16_000,
                    sampleRate: 16_000, approximateOrigin: identity.approximateOrigin)
                owner.input.offer(CapturedAudio(timestamp: identity.approximateOrigin.addingTimeInterval(Double(start) / 16_000),
                    audioData: Data(repeating: 1, count: 32_000), duration: 1,
                    source: .microphone, sampleIdentity: source, microphoneRouteAdmission: route))
            }
            try await wait { await held.cancelling }
            XCTAssertFalse(owner.input.microphone.didDrop)
            let last = packet(start: 64_160, continuing: identity, route: route)
            owner.input.offer(last)
            XCTAssertEqual(attempts.count, 1)
            await held.release()
            try await wait { await owner.snapshot().spans.last?.endSample == 64_320 }
            let recovered = await owner.snapshot()
            XCTAssertEqual(recovered.spans.count, 1)
            XCTAssertEqual(recovered.spans.first?.startSample, 64_320 - LiveDraftLookback.frameLimit)
            XCTAssertEqual(recovered.spans.first?.source.continuityID, identity.continuityID)
            XCTAssertEqual(attempts.count, 2)
        } catch {
            await held.release()
            await owner.close()
            throw error
        }
        await owner.close()
    }

    func testOuterOverflowKeepsWakeForOnePacketDuringShutdown() throws {
        let input = LiveDraftPacketQueue(source: .microphone)
        let stream = input.install()
        defer { withExtendedLifetime(stream) {} }
        let first = packet()
        let identity = try XCTUnwrap(first.sampleIdentity)
        input.offer(first)
        for i in 1...LiveDraftPacketQueue.packetLimit {
            input.offer(packet(start: Int64(i) * 160, continuing: identity))
        }
        XCTAssertTrue(input.didDrop)
        input.offer(packet(start: Int64(LiveDraftPacketQueue.packetLimit + 1) * 160, continuing: identity))
        let stoppedAt = input.stop(watch: true)
        let wakes = DraftAttemptCounter()
        input.wakeAfter(stoppedAt) { _ = wakes.next() }
        XCTAssertEqual(wakes.count, 1)
        input.stop()
    }

    func testInterruptedWakeRejectsRevokedLookbackOnBothRoutes() throws {
        for source in [AudioSource.microphone, .system] {
            let route = NativeMutationFence()
            let input = LiveDraftPacketQueue(source: source)
            let first = packet(source: source, route: route)
            let opening = try XCTUnwrap(first.sampleIdentity)
            input.watch()
            input.offer(first)
            input.offer(packet(source: source, start: 160, continuing: opening, route: route))
            let stopped = input.stop(watch: true)
            route.invalidate()
            let wakes = DraftAttemptCounter()
            input.wakeAfter(stopped, overflowedAt: opening) { _ = wakes.next() }
            XCTAssertEqual(wakes.count, 0, "A new analyser should not start for a closed route")
            input.offer(packet(source: source, route: NativeMutationFence()))
            XCTAssertEqual(wakes.count, 1)
            input.stop()
        }
    }

    func testExpiredOuterOverflowPacketDoesNotRetryUntilFreshInput() async throws {
        let input = LiveDraftPacketQueue(source: .microphone, sourceIdleTimeout: .milliseconds(40))
        let stream = input.install()
        defer { withExtendedLifetime(stream) {} }
        for _ in 0..<(LiveDraftPacketQueue.packetLimit + 2) { input.offer(packet()) }
        XCTAssertTrue(input.didDrop)
        try await Task.sleep(for: .milliseconds(65))
        let stoppedAt = input.stop(watch: true)
        let wakes = DraftAttemptCounter()
        input.wakeAfter(stoppedAt) { _ = wakes.next() }
        XCTAssertEqual(wakes.count, 0)
        input.offer(packet())
        XCTAssertEqual(wakes.count, 1)
        input.stop()
    }

    func testWakeRechecksRouteAfterPressureReadAndTimerWaitsForNextInput() async throws {
        let attempts = DraftAttemptCounter()
        let pressure = RouteClosingPressureProbe()
        let owner = LiveTranscriptionController(underPressure: { await pressure.check() }, changed: {}, makeRecognizer: {
            attempts.next() == 1 ? InvalidDraftRecognizer() as any VoiceRecognitionProtocol : DraftFixtureRecognizer()
        })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await wait { await owner.snapshot().state == .interrupted }
        let route = NativeMutationFence()
        await pressure.arm(route)
        owner.input.offer(packet(route: route))
        try await wait { await pressure.closed }
        try await wait { await owner.snapshot().state == .waitingForMicrophone || attempts.count > 1 }
        await owner.checkConditions()
        XCTAssertEqual(attempts.count, 1)
        owner.input.offer(packet(route: NativeMutationFence()))
        try await wait { await owner.snapshot().text == "corrected draft" }
        XCTAssertEqual(attempts.count, 2)
        await owner.close()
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

    func testNativeMicrophoneAndMacSpeechDeferDashboardRefresh() async throws {
        for source in [AudioSource.microphone, .system] {
            let governor = await makeSpeechPriorityGovernor()
            let admission = try await dashboardTurn(governor)
            let refresh = try XCTUnwrap(admission)
            let owner = LiveTranscriptionController(previewGovernor: governor,
                changed: {}, makeSystemRecognizer: { DraftFixtureRecognizer() },
                makeRecognizer: { DraftFixtureRecognizer() })
            addTeardownBlock {
                await owner.close()
                await governor.release(refresh)
                await governor.close()
            }
            await owner.setSystemAudioEnabled(source == .system)
            await owner.setEnabled(true)
            await owner.setRecording(true)
            try await wait { await owner.snapshot().sources[source]?.state == .listening }
            XCTAssertFalse(refresh.cancellation.isCancelled, "\(source) readiness is not speech")

            owner.input.offer(packet(source: source))
            try await wait { await owner.snapshot().sources[source]?.spans.map(\.text) == ["corrected draft"] }
            try await wait { refresh.cancellation.isCancelled }
            await governor.release(refresh)
            let followUp = try await dashboardTurn(governor)
            if let followUp { await governor.release(followUp) }
            XCTAssertNil(followUp, "\(source) speech must defer new refreshes during the quiet interval")
        }
    }

    func testNativeSpeechPreemptsSavedAudio() async throws {
        let governor = await makeSpeechPriorityGovernor()
        let admission = try await governor.tryAcquire(.recentTranscription)
        let savedAudio = try XCTUnwrap(admission)
        let owner = LiveTranscriptionController(previewGovernor: governor, changed: {},
            makeRecognizer: { DraftFixtureRecognizer() })
        addTeardownBlock {
            await owner.close()
            await governor.release(savedAudio)
            await governor.close()
        }
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        XCTAssertFalse(savedAudio.cancellation.isCancelled)

        owner.input.offer(packet())
        try await wait { await owner.snapshot().text == "corrected draft" }
        try await wait { savedAudio.cancellation.isCancelled }
    }

    func testNativeSignalRevokedBeforeGovernorAdmissionDoesNotCancelOrDelayRefresh() async throws {
        let governor = await makeSpeechPriorityGovernor()
        let permit = try await dashboardTurn(governor)
        let refresh = try XCTUnwrap(permit)
        addTeardownBlock {
            await governor.release(refresh)
            await governor.close()
        }
        let route = NativeMutationFence()
        let pending = NativeMutationFence(requiring: route)
        route.invalidate()
        await governor.livePreviewSpeechWindowArrived(requiring: pending)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await governor.livePreviewSpeechWindowArrived(requiring: NativeMutationFence())
        }
        await cancelled.value
        XCTAssertFalse(refresh.cancellation.isCancelled)
        await governor.release(refresh)
        let resumed = try await dashboardTurn(governor)
        if let resumed { await governor.release(resumed) }
        XCTAssertNotNil(resumed)
    }

    func testNativeRevisionsDoNotRepeatedlyInterruptSavedAudio() async throws {
        let clock = QuietGrantClock()
        clock.advance(1)
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
            monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let recognizer = FirstPassFinalizationFixture(.alwaysPending)
        let owner = LiveTranscriptionController(previewGovernor: governor, changed: {}, makeRecognizer: { recognizer })
        let initial = try await dashboardTurn(governor)
        let first = try XCTUnwrap(initial)
        addTeardownBlock {
            await owner.close()
            await governor.release(first)
            await governor.close()
        }
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        let audio = packet()
        let identity = try XCTUnwrap(audio.sampleIdentity)
        owner.input.offer(audio)
        try await wait { await recognizer.queuedInput == identity }
        try await recognizer.emitUpdate("first words")
        try await wait { first.cancellation.isCancelled }
        await governor.release(first)
        clock.advance(10)
        let resumed = try await dashboardTurn(governor)
        let second = try XCTUnwrap(resumed)
        addTeardownBlock { await governor.release(second) }

        try await recognizer.emitUpdate("revised words")
        // An ordered second revision proves the first has returned from the scheduler.
        try await recognizer.emitUpdate("settled words")
        try await wait { await owner.snapshot().text == "settled words" }
        XCTAssertFalse(second.cancellation.isCancelled)

        let more = packet(start: 160, continuing: identity)
        owner.input.offer(more)
        try await wait { await recognizer.queuedInput == more.sampleIdentity }
        try await recognizer.emitUpdate("more words")
        try await wait { second.cancellation.isCancelled }
    }

    func testNativeReadinessCueAndRevokedMicrophoneDoNotPreemptSavedAudio() async throws {
        let governor = await makeSpeechPriorityGovernor()
        let admission = try await governor.tryAcquire(.recentTranscription)
        let savedAudio = try XCTUnwrap(admission)
        let recognizer = FirstPassFinalizationFixture(.alwaysPending)
        let processedCues = DraftAttemptCounter()
        let owner = LiveTranscriptionController(previewGovernor: governor, changed: {}, microphoneEvent: { event in
            if case .update(let update) = event, update.text == "[music]" { _ = processedCues.next() }
        }, makeRecognizer: { recognizer })
        addTeardownBlock {
            await owner.close()
            await governor.release(savedAudio)
            await governor.close()
        }
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        XCTAssertFalse(savedAudio.cancellation.isCancelled, "Readiness is not speech")

        let route = NativeMutationFence()
        let audio = packet(route: route)
        let identity = try XCTUnwrap(audio.sampleIdentity)
        owner.input.offer(audio)
        try await wait { await recognizer.queuedInput == identity }
        try await recognizer.emitUpdate("[music]")
        // The marker callback only runs after the owner handles the update.
        try await wait { processedCues.count == 1 }
        XCTAssertFalse(savedAudio.cancellation.isCancelled, "A standalone sound cue is not speech")

        route.invalidate()
        try await recognizer.emitUpdate("Revoked draft")
        try await wait { await owner.snapshot().state == .interrupted }
        XCTAssertFalse(savedAudio.cancellation.isCancelled, "Revoked microphone input cannot claim priority")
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

    func testFirstPassRetriesPendingInputAndReturnsEachAcknowledgedTrackOnce() async throws {
        let mic = FirstPassFinalizationFixture(.pendingOnce, text: "Microphone draft")
        let mac = FirstPassFinalizationFixture(.pendingOnce, text: "Playback draft")
        let owner = await startFirstPassOwner(microphone: mic, system: mac)
        let microphone = packet()
        // Equal sample identities still belong to independent capture tracks.
        let playback = packet(source: .system, continuing: try XCTUnwrap(microphone.sampleIdentity))
        let micBatch = try await queueFirstPassPacket(microphone, rowID: 1, on: owner, recognizer: mic)
        let macBatch = try await queueFirstPassPacket(playback, rowID: 2, on: owner, recognizer: mac)

        async let micResult = owner.firstPass(for: micBatch)
        async let macResult = owner.firstPass(for: macBatch)
        let (micDraft, macDraft) = try await (micResult, macResult)
        for (batch, draft, expected) in [(micBatch, micDraft, "Microphone draft"), (macBatch, macDraft, "Playback draft")] {
            let draft = try XCTUnwrap(draft)
            XCTAssertEqual(draft.batch, batch)
            XCTAssertEqual(draft.text, expected)
            XCTAssertEqual(draft.recognisedRanges, [0..<160])
            XCTAssertTrue(try XCTUnwrap(draft.publicationGrant).withPublicationAdmission { true })
            let reused = try await owner.firstPass(for: batch)
            XCTAssertEqual(reused?.text, expected)
            XCTAssertTrue(reused?.publicationFence === draft.publicationFence)
        }
        XCTAssertFalse(micDraft?.publicationFence === macDraft?.publicationFence)
        for recognizer in [mic, mac] {
            let requested = await recognizer.requestedSamples
            let acknowledged = await recognizer.acknowledgedSamples
            XCTAssertEqual(requested, [160, 160])
            XCTAssertEqual(acknowledged, [160], "Reusing settled coverage must not request another native acknowledgement")
        }
    }

    func testFirstPassCancellationStopsPendingInputRetry() async throws {
        let recognizer = FirstPassFinalizationFixture(.alwaysPending, onPending: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        let request = Task { try await owner.firstPass(for: batch) }
        do {
            _ = try await request.value
            XCTFail("A cancellation during native finalization must reach the caller")
        } catch is CancellationError {}
        let requested = await recognizer.requestedSamples
        XCTAssertEqual(requested, [160])
    }

    func testFirstPassRevokedRouteStopsPendingInputRetry() async throws {
        for source in [AudioSource.microphone, .system] {
            let route = NativeMutationFence()
            let recognizer = FirstPassFinalizationFixture(.alwaysPending, onPending: { route.invalidate() })
            let owner = await startFirstPassOwner(
                microphone: source == .microphone ? recognizer : DraftFixtureRecognizer(),
                system: source == .system ? recognizer : nil)
            let batch = try await queueFirstPassPacket(packet(source: source, route: route),
                rowID: 1, on: owner, recognizer: recognizer)
            let result = try await owner.firstPass(for: batch)
            let requested = await recognizer.requestedSamples
            XCTAssertNil(result, "Revoked \(source) input cannot publish a draft")
            XCTAssertEqual(requested, [160], "Revoked \(source) input cannot request finalization again")
        }
    }

    func testFirstPassDoesNotRetryInvalidInput() async throws {
        let recognizer = FirstPassFinalizationFixture(.invalidInput)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        let result = try await owner.firstPassLookup(for: batch)
        let requested = await recognizer.requestedSamples
        XCTAssertNil(result.text)
        XCTAssertEqual(result.outcome, .requestFailed)
        XCTAssertEqual(requested, [160])
    }

    func testLateRefusalCannotExtendFirstPassBudgetEvenWithNaturalCoverage() async throws {
        let recognizer = FirstPassFinalizationFixture(.lateRefusal)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        let late = try await owner.firstPass(for: batch)
        XCTAssertNil(late, "An expired request cannot return words even when a boundary settled meanwhile")
        let settled = try await owner.firstPass(for: batch)
        let requested = await recognizer.requestedSamples
        XCTAssertEqual(settled?.text, "Native draft")
        XCTAssertEqual(requested, [160])
    }

    func testAcceptedFinalisationWithoutOrderedAcknowledgementIsSeparateFromNoInput() async throws {
        let recognizer = FirstPassFinalizationFixture(.acceptWithoutAcknowledging)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let first = packet()
        let batch = try await queueFirstPassPacket(first, rowID: 1, on: owner, recognizer: recognizer)
        let identity = try XCTUnwrap(first.sampleIdentity)
        try await recognizer.emitUpdate("Live words are still provisional")
        let pending = Task { try await owner.firstPassLookup(for: batch) }
        try await wait { await recognizer.requestedSamples == [160] }
        for i in 1...4 {
            try await Task.sleep(for: .milliseconds(80))
            owner.input.offer(packet(start: Int64(160 * i), continuing: identity))
        }
        let lookup = try await pending.value
        let requested = await recognizer.requestedSamples
        XCTAssertEqual(requested, [160])
        XCTAssertNil(lookup.text)
        XCTAssertEqual(lookup.outcome, .ackTimeout)
        let snapshot = await owner.snapshot()
        XCTAssertEqual(snapshot.state, .listening)
    }

    func testLateFirstPassOnlyDeliversAnExactOrderedAcknowledgementOnce() async throws {
        let recognizer = FirstPassFinalizationFixture(.acceptWithoutAcknowledging)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        guard case .pending(let stream) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("An accepted request without an acknowledgement should briefly await Apple")
        }
        var iterator = stream.makeAsyncIterator()
        try await recognizer.emitUpdate("Late native words")
        try await recognizer.emitAcknowledgement(through: 80)
        try await recognizer.emitAcknowledgement(through: 160)
        try await recognizer.emitAcknowledgement(through: 160)
        let received = await iterator.next()
        let draft = try XCTUnwrap(received)
        XCTAssertEqual(draft.batch, batch)
        XCTAssertEqual(draft.text, "Late native words")
        XCTAssertEqual(draft.recognisedRanges, [0..<160])
        XCTAssertTrue(try XCTUnwrap(draft.publicationGrant).withPublicationAdmission { true })
        let duplicate = await iterator.next()
        XCTAssertNil(duplicate)
        let requested = await recognizer.requestedSamples
        XCTAssertEqual(requested, [160], "A late acknowledgement must use the original request")
    }

    func testSettledSpeechCrossingTheRecordingBoundaryDoesNotRequestTheSameAudioAgain() async throws {
        let recognizer = FirstPassFinalizationFixture(.acceptWithoutAcknowledging)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let whole = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        let source = whole.range.source
        let suffix = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, startSample: 80, sampleCount: 80,
            sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin)
        let cut = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 2, relativePath: "audio/suffix.m4a",
            encodedSHA256: String(repeating: "b", count: 64), frameCount: suffix.sampleCount,
            source: .microphone, sampleRate: 16_000, channels: 1,
            ranges: [.init(source: suffix, batchStartSample: 0)], mappingIncomplete: false))
        try await recognizer.emitUpdate("Do not approve this change.")
        try await recognizer.emitAcknowledgement(through: 160)
        // Enqueuing the acknowledgement is asynchronous. A successful full
        // read proves that the controller has consumed it before the cut.
        let complete = try await owner.firstPass(for: whole)
        XCTAssertEqual(complete?.text, "Do not approve this change.")
        let initialRequests = await recognizer.requestedSamples
        let result = try await owner.firstPassLookup(for: cut)
        XCTAssertNil(result.text)
        XCTAssertEqual(result.outcome, .unsliceable)
        // A following recording overlaps that same settled phrase, but
        // the recogniser has not finalised its own tail yet.
        _ = try await queueFirstPassPacket(packet(start: 160, continuing: source),
            rowID: 3, on: owner, recognizer: recognizer)
        let overlap = try firstPassBatch(packet(start: 80, continuing: source), rowID: 4)
        let early = try await owner.firstPassLookup(for: overlap)
        XCTAssertNil(early.text)
        XCTAssertEqual(early.outcome, .unsliceable)
        let intact = try await owner.firstPass(for: whole)
        XCTAssertEqual(intact?.text, "Do not approve this change.")
        let requested = await recognizer.requestedSamples
        XCTAssertEqual(requested, initialRequests, "The settled edge cannot change. Hand it to recovery immediately.")
    }

    func testLateFirstPassDeliversNaturalFinalizationAfterInputTimeout() async throws {
        let recognizer = FirstPassFinalizationFixture(.alwaysPending)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        let started = ContinuousClock.now
        guard case .pending(let stream) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("Still-pending input should leave time for a natural finalization")
        }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(900))
        let initialRequests = await recognizer.requestedSamples
        XCTAssertGreaterThan(initialRequests.count, 1)
        XCTAssertTrue(initialRequests.allSatisfy { $0 == 160 })

        // Give any continuing active retries several chances to run before native speech arrives.
        try await Task.sleep(for: .milliseconds(80))
        try await recognizer.emitUpdate("Naturally finalized words")
        try await recognizer.emitAcknowledgement(through: 160)
        try await recognizer.emitAcknowledgement(through: 160)

        var iterator = stream.makeAsyncIterator()
        let received = await iterator.next()
        let draft = try XCTUnwrap(received)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertEqual(draft.batch, batch)
        XCTAssertEqual(draft.text, "Naturally finalized words")
        XCTAssertEqual(draft.recognisedRanges, [0..<160])
        XCTAssertTrue(try XCTUnwrap(draft.publicationGrant).withPublicationAdmission { true })
        let duplicate = await iterator.next()
        XCTAssertNil(duplicate)
        let finalRequests = await recognizer.requestedSamples
        XCTAssertEqual(finalRequests, initialRequests, "After input timeout the reply may only listen for native events")
    }

    func testLateFirstPassInputTimeoutReplyClosesOnRouteRevocationOrRecordingStop() async throws {
        for stopRecording in [false, true] {
            let route = NativeMutationFence()
            let recognizer = FirstPassFinalizationFixture(.alwaysPending)
            let owner = await startFirstPassOwner(microphone: DraftFixtureRecognizer(), system: recognizer)
            let batch = try await queueFirstPassPacket(packet(source: .system, route: route),
                rowID: 1, on: owner, recognizer: recognizer)
            guard case .pending(let stream) = try await owner.firstPassReply(for: batch) else {
                return XCTFail("The active route should admit a reply after input timeout")
            }
            let initialRequests = await recognizer.requestedSamples
            if stopRecording {
                try await recognizer.emitUpdate("Recording stopped before finalization")
                await owner.setRecording(false)
            } else {
                route.invalidate()
                try await recognizer.emitUpdate("Words from the revoked route")
                try await recognizer.emitAcknowledgement(through: 160)
            }
            var iterator = stream.makeAsyncIterator()
            let received = await iterator.next()
            XCTAssertNil(received)
            let finalRequests = await recognizer.requestedSamples
            XCTAssertEqual(finalRequests, initialRequests)
        }
    }

    func testLateFirstPassDoesNotReserveAReplyForIncompatibleNativeInput() async throws {
        let recognizer = FirstPassFinalizationFixture(.invalidInput)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        guard case .immediate(let draft) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("Native input refusal must not reserve a reply")
        }
        XCTAssertNil(draft)
        let requested = await recognizer.requestedSamples
        XCTAssertEqual(requested, [160])
    }

    func testLateFirstPassEndsWhenPlaybackRouteIsRevoked() async throws {
        let route = NativeMutationFence()
        let recognizer = FirstPassFinalizationFixture(.acceptWithoutAcknowledging)
        let owner = await startFirstPassOwner(microphone: DraftFixtureRecognizer(), system: recognizer)
        let batch = try await queueFirstPassPacket(packet(source: .system, route: route),
            rowID: 1, on: owner, recognizer: recognizer)
        try await recognizer.emitUpdate("Private playback")
        guard case .pending(let stream) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("The active playback route should admit a bounded wait")
        }
        route.invalidate()
        try await recognizer.emitAcknowledgement(through: 160)
        var iterator = stream.makeAsyncIterator()
        let received = await iterator.next()
        XCTAssertNil(received)
    }

    func testLateFirstPassExpiryClosesTheStreamBeforeLaterAcknowledgement() async throws {
        let recognizer = FirstPassFinalizationFixture(.acceptWithoutAcknowledging)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        try await recognizer.emitUpdate("Too late")
        guard case .pending(let stream) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("A successfully requested boundary should admit one bounded wait")
        }
        let closed = expectation(description: "Late first-pass stream expired")
        let reader = Task {
            defer { closed.fulfill() }
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        await fulfillment(of: [closed], timeout: 6)
        reader.cancel()
        let received = await reader.value
        XCTAssertNil(received)
        try await recognizer.emitAcknowledgement(through: 160)
        var iterator = stream.makeAsyncIterator()
        let expired = await iterator.next()
        XCTAssertNil(expired)
        let requested = await recognizer.requestedSamples
        XCTAssertEqual(requested, [160])
    }

    func testLateFirstPassCancelledConsumerReleasesTheLane() async throws {
        let recognizer = FirstPassFinalizationFixture(.acceptWithoutAcknowledging)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        try await recognizer.emitUpdate("Replacement reader")
        guard case .pending(let stream) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("Expected a pending native reply")
        }
        let reader = Task {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        reader.cancel()
        let cancelled = await reader.value
        XCTAssertNil(cancelled)

        guard case .pending(let replacement) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("Cancellation should free the pending slot")
        }
        await owner.setRecording(false)
        var iterator = replacement.makeAsyncIterator()
        let stopped = await iterator.next()
        XCTAssertNil(stopped)
    }

    func testLateFirstPassEndsWhenAcknowledgedWordsHaveNoSpeechTiming() async throws {
        let recognizer = FirstPassFinalizationFixture(.acceptWithoutAcknowledging)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        try await recognizer.emitUpdate("[music] Untimed words")
        guard case .pending(let stream) = try await owner.firstPassReply(for: batch) else {
            return XCTFail("The acknowledgement should adjudicate the late result")
        }
        try await recognizer.emitAcknowledgement(through: 160)
        var iterator = stream.makeAsyncIterator()
        let received = await iterator.next()
        XCTAssertNil(received)
        let ordinary = try await owner.firstPass(for: batch)
        XCTAssertEqual(ordinary?.text, "[music] Untimed words")
    }

    func testLookupDistinguishesEmptyWordsFromCoveredSpeechAndDisabledReuse() async throws {
        for text in ["Approved tomorrow", "[music]"] {
            let recognizer = FirstPassFinalizationFixture(.pendingOnce, text: text)
            let owner = await startFirstPassOwner(microphone: recognizer)
            let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
            let lookup = try await owner.firstPassLookup(for: batch)
            XCTAssertEqual(lookup.outcome, text == "[music]" ? .empty : .covered)
            XCTAssertEqual(lookup.text?.text, text == "[music]" ? "" : text)
            await owner.setNativeFirstPassEnabled(false)
            let disabled = try await owner.firstPassLookup(for: batch)
            XCTAssertNil(disabled.text)
            XCTAssertEqual(disabled.outcome, .disabled)
        }
    }

    func testFirstPassNeverReadyInputExhaustsTheOneSecondBudget() async throws {
        let recognizer = FirstPassFinalizationFixture(.alwaysPending)
        let owner = await startFirstPassOwner(microphone: recognizer)
        let batch = try await queueFirstPassPacket(packet(), rowID: 1, on: owner, recognizer: recognizer)
        let completed = expectation(description: "First pass returns without a native acknowledgement")
        let start = ContinuousClock.now
        let request = Task {
            defer { completed.fulfill() }
            let result = try await owner.firstPassLookup(for: batch)
            XCTAssertEqual(result.outcome, .inputTimeout)
            return (result.text, ContinuousClock.now - start)
        }
        await fulfillment(of: [completed], timeout: 3)
        request.cancel()
        let (result, elapsed) = try await request.value
        let requested = await recognizer.requestedSamples
        XCTAssertNil(result)
        XCTAssertGreaterThan(requested.count, 1)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(900))
        XCTAssertLessThan(elapsed, .seconds(2), "A still-open source must not extend the one-second wait")
    }

    func testAcknowledgedMicrophoneWindowSurvivesThermalAndSustainedHostPressure() async throws {
        for hot in [true, false] {
            let pressure = DraftPressureFixture(), recognizer = DraftFixtureRecognizer(finalizesFirstPacket: true)
            let owner = LiveTranscriptionController(underPressure: { await pressure.hot },
                cpuUsage: { await pressure.usage }, sourceIdleTimeout: .seconds(30), changed: {}, makeRecognizer: { recognizer })
            await owner.setNativeFirstPassEnabled(true)
            await owner.setEnabled(true)
            await owner.setRecording(true)
            let (identity, batch, unacknowledged) = try await offerFirstPassPackets(to: owner)
            let before = try await owner.firstPass(for: batch)
            XCTAssertEqual(before?.text, "corrected draft")

            for time in 1...11 {
                await pressure.update(time: Double(time), busy: !hot, hot: hot)
                await owner.checkConditions()
            }
            let suspended = await owner.snapshot()
            let running = await recognizer.running
            XCTAssertEqual(suspended.state, .resourcePressure)
            XCTAssertTrue(suspended.spans.isEmpty)
            XCTAssertFalse(running)
            XCTAssertTrue(owner.input.needsPackets)
            owner.input.offer(packet(start: 320, continuing: identity))
            let retained = try await owner.firstPass(for: batch)
            XCTAssertEqual(retained?.text, "corrected draft")
            XCTAssertEqual(retained?.recognisedRanges, [0..<160])
            XCTAssertTrue(retained?.publicationFence === before?.publicationFence)
            let partial = try await owner.firstPass(for: unacknowledged)
            let requests = await recognizer.finalizationRequests
            XCTAssertNil(partial)
            XCTAssertEqual(requests, 0)

            await pressure.update(time: 12, busy: false)
            await owner.checkConditions()
            try await wait { await owner.snapshot().state == .listening }
            XCTAssertTrue(owner.input.needsPackets)
            let restored = try await owner.firstPass(for: batch)
            XCTAssertEqual(restored?.text, "corrected draft")
            await owner.setRecording(false)
            let paused = try await owner.firstPass(for: batch)
            XCTAssertNil(paused)
            let fence = try XCTUnwrap(restored?.publicationFence)
            XCTAssertThrowsError(try fence.withAdmission { true })
            await owner.close()
        }
    }

    func testPlaybackPermissionAndOptOutRevokeDraftEvenAfterLookup() async throws {
        for revokeOutput in [true, false] {
            let permission = NativeMutationFence()
            let recognizer = DraftFixtureRecognizer(finalizesFirstPacket: true)
            let live = LiveTranscriptionController(sourceIdleTimeout: .seconds(30), changed: {},
                makeSystemRecognizer: { recognizer }, makeRecognizer: { DraftFixtureRecognizer() })
            await live.setNativeFirstPassEnabled(true)
            await live.setSystemAudioEnabled(true)
            await live.setEnabled(true)
            await live.setRecording(true)
            try await wait { await live.snapshot().sources[.system]?.state == .listening }
            let first = packet(source: .system, route: permission)
            let identity = try XCTUnwrap(first.sampleIdentity)
            live.input.offer(first)
            live.input.offer(packet(source: .system, start: 160, continuing: identity, route: permission))
            try await wait { await live.snapshot().sources[.system]?.spans.contains { $0.startSample == 160 } == true }
            let batch = try firstPassBatch(first, rowID: 2)
            let result = try await live.firstPass(for: batch)
            let grant = try XCTUnwrap(result?.publicationGrant)
            XCTAssertEqual(result?.text, "corrected draft")
            XCTAssertTrue(try grant.withPublicationAdmission { true })
            if revokeOutput { permission.invalidate() }
            else { await live.setNativeFirstPassEnabled(false) }
            XCTAssertThrowsError(try grant.withPublicationAdmission { true })
            let after = try await live.firstPass(for: batch)
            XCTAssertNil(after)
            let mic = await live.snapshot().sources[.microphone]?.state
            XCTAssertEqual(mic, .listening)
            await live.close()
        }
    }

    func testResumingBeforeNextIdleCheckCannotReviveOldInputOrLookback() async throws {
        for subscribed in [false, true] {
            let input = LiveDraftPacketQueue(source: .microphone, sourceIdleTimeout: .milliseconds(30))
            input.watch()
            let subscription = subscribed ? input.install() : nil
            let first = packet(), identity = try XCTUnwrap(first.sampleIdentity)
            input.offer(first)
            let previous = try XCTUnwrap(input.firstPassAdmission(for: identity))
            try await Task.sleep(for: .milliseconds(60))
            let resumed = packet(start: 160, continuing: identity)
            let resumedRange = try XCTUnwrap(resumed.sampleIdentity)
            input.offer(resumed)
            XCTAssertThrowsError(try previous.withAdmission { true })
            XCTAssertNil(input.firstPassAdmission(for: identity))
            XCTAssertEqual(input.didDrop, subscribed)
            withExtendedLifetime(subscription) {}
            var successor = input.install().makeAsyncIterator()
            input.stop(watch: true, preservingFirstPass: true)
            let prefix = await successor.next()
            XCTAssertEqual(prefix?.sampleIdentity, resumedRange)
            XCTAssertNil(input.firstPassAdmission(for: identity))
            XCTAssertNotNil(input.firstPassAdmission(for: resumedRange))
            input.stop()
        }
    }

    func testInitialDigitalSilenceCannotFillTheNativeQueueOrClipAQuietOpening() async throws {
        // No consumer until the whole burst has arrived. This also exercises a
        // cold subscription with silence in the ring before native preparation.
        for source in [AudioSource.microphone, .system] {
            let input = LiveDraftPacketQueue(source: source)
            let route = NativeMutationFence()
            let first = try XCTUnwrap(packet(source: source, route: route).sampleIdentity)
            input.watch()
            for tick in 0..<50 { input.offer(zeroPacket(source, tick, first, route)) }
            let stream = input.install()
            for tick in 50..<600 { input.offer(zeroPacket(source, tick, first, route)) }
            let onset = zeroPacket(source, 600, first, route, signal: 1, proven: false)
            let trailing = zeroPacket(source, 601, first, route)
            input.offer(onset)
            input.offer(trailing)
            XCTAssertFalse(input.didDrop)
            input.stop()
            var received: [CapturedAudio] = []
            for await next in stream { received.append(next) }
            let prefix = try XCTUnwrap(received.first)
            XCTAssertEqual(received.count, 3)
            XCTAssertEqual(prefix.sampleIdentity?.startSample, 89_600)
            XCTAssertEqual(prefix.sampleIdentity?.sampleCount, 6_400)
            XCTAssertEqual(prefix.clockAnchor?.sampleContinuousNanos, 5_600_000_000)
            XCTAssertEqual(prefix.audioData, Data(count: 12_800))
            XCTAssertTrue((source == .system ? prefix.systemAudioAdmission : prefix.microphoneRouteAdmission) === route)
            XCTAssertEqual(received.dropFirst().map(\.id), [onset.id, trailing.id])
            XCTAssertEqual(received.dropFirst().first?.audioData.first, 1)
        }
    }

    func testSilentStartKeepsNativePeerLiveAndWakesWithoutWaitingForAnotherPacket() async throws {
        let mic = DraftFixtureRecognizer(), mac = DraftFixtureRecognizer()
        let owner = LiveTranscriptionController(sourceIdleTimeout: .seconds(30), changed: {},
            makeSystemRecognizer: { mac }, makeRecognizer: { mic })
        await owner.setSystemAudioEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await wait { await owner.snapshot().sources.values.allSatisfy { $0.state == .listening } }
        let route = NativeMutationFence()
        let first = try XCTUnwrap(packet(route: route).sampleIdentity)
        for tick in 500..<1_100 {
            owner.input.offer(zeroPacket(.microphone, tick, first, route))
            if tick == 800 { owner.input.offer(packet(source: .system)) }
        }
        try await wait { await owner.snapshot().sources[.system]?.spans.last?.endSample == 160 }
        let before = await owner.snapshot()
        XCTAssertEqual(before.sources[.microphone]?.spans.count, 0)
        XCTAssertFalse(owner.input.microphone.didDrop)
        owner.input.offer(zeroPacket(.microphone, 1_100, first, route, signal: 1, proven: false))
        try await wait { await owner.snapshot().sources[.microphone]?.spans.last?.endSample == 176_160 }
        let after = await owner.snapshot()
        XCTAssertEqual(after.sources[.microphone]?.spans.last?.source.startSample, 169_600)
        XCTAssertEqual(after.sources[.system]?.spans, before.sources[.system]?.spans)
        await owner.close()
    }

    func testWindowedFallbackStillReceivesInitialSilence() async throws {
        let input = LiveDraftPacketQueue(source: .microphone)
        let route = NativeMutationFence()
        let first = try XCTUnwrap(packet(route: route).sampleIdentity)
        let stream = input.install(nativeStreaming: false)
        let original = zeroPacket(.microphone, 0, first, route)
        input.offer(original)
        input.stop()
        var received = [UUID]()
        for await next in stream { received.append(next.id) }
        XCTAssertEqual(received, [original.id])
    }

    func testInitialSilenceRequiresOriginalProofAndExactPCMAndStopsAtFirstUncertainPacket() async throws {
        for unproven in [true, false] {
            let route = NativeMutationFence()
            let first = try XCTUnwrap(packet(route: route).sampleIdentity)
            let input = LiveDraftPacketQueue(source: .microphone)
            let stream = input.install()
            let opening = zeroPacket(.microphone, 0, first, route, signal: unproven ? 0 : 1, proven: !unproven)
            let rest = (1...60).map { zeroPacket(.microphone, $0, first, route) }
            for part in [opening] + rest { input.offer(part) }
            input.stop()
            var ids: [UUID] = []
            for await next in stream { ids.append(next.id) }
            XCTAssertEqual(ids, ([opening] + rest).map(\.id))
        }
    }

    func testInitialSilenceNeverCrossesAnAdmissionOrContinuityBoundary() async throws {
        for replacingRoute in [false, true] {
            let route = NativeMutationFence()
            let first = try XCTUnwrap(packet(source: .system, route: route).sampleIdentity)
            let input = LiveDraftPacketQueue(source: .system)
            let stream = input.install()
            for tick in 0..<60 { input.offer(zeroPacket(.system, tick, first, route)) }
            let newOrigin = replacingRoute ? first : try XCTUnwrap(packet(source: .system, route: route).sampleIdentity)
            let opening = zeroPacket(.system, 60, newOrigin, replacingRoute ? NativeMutationFence() : route,
                                     signal: 1, proven: false)
            input.offer(opening)
            input.stop()
            var ids: [UUID] = []
            for await next in stream { ids.append(next.id) }
            XCTAssertEqual(ids, [opening.id])
        }
    }

    private func zeroPacket(_ source: AudioSource, _ tick: Int, _ first: LiveAudioSampleIdentity,
                            _ route: NativeMutationFence, signal: UInt8 = 0, proven: Bool = true) -> CapturedAudio {
        let position = Int64(tick) * 160
        var pcm = Data(count: 320)
        pcm[0] = signal
        let nanos = UInt64(tick) * 10_000_000
        return CapturedAudio(timestamp: first.approximateOrigin.addingTimeInterval(Double(tick) / 100),
            audioData: pcm, duration: 0.01, source: source,
            sampleIdentity: .init(recordingGeneration: first.recordingGeneration, continuityID: first.continuityID,
                startSample: position, sampleCount: 160, sampleRate: 16_000, approximateOrigin: first.approximateOrigin),
            clockAnchor: .init(sampleContinuousNanos: nanos, callbackContinuousNanos: nanos + 800,
                uncertaintyNanos: 800, nativePresentationValue: position, nativePresentationTimescale: 16_000,
                nativeSampleRate: 16_000, nativeFrameCount: 160),
            systemAudioAdmission: source == .system ? route : nil, microphoneRouteAdmission: source == .microphone ? route : nil,
            originalZeroFormat: proven ? .init(sampleRate: 16_000, channels: 1) : nil)
    }

    func testIdleSubscriberDoesNotReplayExpiredLookbackOrDropFreshInput() async throws {
        let input = LiveDraftPacketQueue(source: .system, sourceIdleTimeout: .milliseconds(30))
        input.watch()
        let permission = NativeMutationFence()
        let first = packet(source: .system, route: permission)
        let old = try XCTUnwrap(first.sampleIdentity)
        input.offer(first)
        let grant = try XCTUnwrap(input.firstPassAdmission(for: old))
        try await Task.sleep(for: .milliseconds(60))
        let stream = input.install()
        XCTAssertThrowsError(try grant.withAdmission { true })
        let fresh = packet(source: .system, start: 160, continuing: old, route: permission)
        input.offer(fresh)
        XCTAssertFalse(input.didDrop)
        input.stop()
        var received: [LiveAudioSampleIdentity] = []
        for await value in stream {
            received.append(try XCTUnwrap(value.sampleIdentity))
        }
        XCTAssertEqual(received, [try XCTUnwrap(fresh.sampleIdentity)])
    }

    func testOnePacketAfterIdleRestartsAnalyserWithoutWaitingForAnotherPacket() async throws {
        let recognizer = DraftFixtureRecognizer()
        let owner = LiveTranscriptionController(sourceIdleTimeout: .milliseconds(160), changed: {},
            makeRecognizer: { recognizer })
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        let first = packet(), identity = try XCTUnwrap(first.sampleIdentity)
        owner.input.offer(first)
        try await wait { await owner.snapshot().spans.first?.startSample == 0 }
        try await Task.sleep(for: .milliseconds(200))
        owner.input.offer(packet(start: 160, continuing: identity))
        try await wait { await owner.snapshot().spans.map(\.startSample) == [160] }
        let starts = await recognizer.starts
        XCTAssertEqual(starts, 2)
        await owner.close()
    }

    func testPhysicalDetachWithoutAnotherPacketClosesTheIssuedMicrophoneGrant() async throws {
        let route = NativeMutationFence()
        let recognizer = DraftFixtureRecognizer(finalizesFirstPacket: true)
        let live = LiveTranscriptionController(changed: {}, makeRecognizer: { recognizer })
        await live.setNativeFirstPassEnabled(true)
        await live.setEnabled(true)
        await live.setRecording(true)
        let (_, proof, _) = try await offerFirstPassPackets(to: live, route: route)
        let candidate = try await live.firstPass(for: proof)
        let grant = try XCTUnwrap(candidate?.publicationGrant)
        XCTAssertTrue(try grant.withPublicationAdmission { true })
        route.invalidate()
        XCTAssertThrowsError(try grant.withPublicationAdmission { true })
        let later = try await live.firstPass(for: proof)
        XCTAssertNil(later)
        await live.close()
    }

    #if DEBUG
    func testSessionPauseRevokesHeldDraftBeforeDrainingOriginalAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = ContextDatabase(databasePath: directory.appendingPathComponent("context.db").path, nativeStoreID: UUID())
        try await settings.initialize()
        let database = DatabaseManager(databasePath: directory.appendingPathComponent("native.db").path)
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let recognizer = DraftFixtureRecognizer(finalizesFirstPacket: true)
        let live = LiveTranscriptionController(sourceIdleTimeout: .seconds(30), changed: {}, makeRecognizer: { recognizer })
        await live.setNativeFirstPassEnabled(true)
        await live.setEnabled(true)
        let drain = DispatchSemaphore(value: 0)
        let session = AudioSessionOwner(store: settings, baseConfig: .init(microphoneEnabled: true, systemAudioEnabled: false),
            pipeline: .init(start: { _ in await live.setRecording(true) },
                stopAndDrain: { drain.signal() },
                runtime: { .init(microphone: .init(.paused), systemAudio: .init(.disabled)) },
                revokeMarkers: { await ServiceContainer.pauseAudioRecognition(live: live, markers: nil) },
                setMicrophoneAllowed: { _ in }))
        try await session.setRecordingRequested(true)
        XCTAssertEqual(drain.wait(timeout: .now()), .success, "Initial session setup drains any previous input")
        let (_, batch, _) = try await offerFirstPassPackets(to: live)
        let captured = try await live.firstPass(for: batch)
        let grant = try XCTUnwrap(captured?.publicationGrant)
        let start = batch.range.source.approximateOrigin
        let id = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(0.01),
            source: .microphone, audioPath: batch.relativePath, audioSize: 320)
        XCTAssertEqual(id, batch.rawBatchID)
        let value = try await queries.getOldestUntranscribedBatch()
        let row = try XCTUnwrap(value)
        let staged = expectation(description: "The pending draft has reached SQLite before commit")
        await queries.setPendingTransactionWillCommitForTesting {
            staged.fulfill()
            XCTAssertEqual(drain.wait(timeout: .now() + 5), .success)
        }
        let update = Task {
            try await queries.updatePendingRawBatchOutcome(row, text: "Heldnative draft", transcriptStatus: "needs_repair",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.nativeFirstPassPending,
                nativePublicationGrant: grant)
        }
        await fulfillment(of: [staged], timeout: 5)
        try await session.setRecordingRequested(false)
        do {
            _ = try await update.value
            XCTFail("An already paused recording must not publish the draft")
        } catch is CancellationError {}
        let pending = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(pending?.id, id)
        let matches = try await queries.searchTranscriptions(query: "Heldnative")
        XCTAssertTrue(matches.isEmpty)
        try await session.close()
        await live.close()
        try await database.close()
        try await settings.close()
    }
    #endif

    func testThermalPauseRevokesAcknowledgedMicrophoneCoverageOnGapOrRouteChange() async throws {
        for changesRoute in [false, true] {
            let pressure = DraftPressureFixture(), recognizer = DraftFixtureRecognizer(finalizesFirstPacket: true)
            let owner = LiveTranscriptionController(underPressure: { await pressure.hot },
                sourceIdleTimeout: .seconds(30), changed: {}, makeRecognizer: { recognizer })
            await owner.setNativeFirstPassEnabled(true)
            await owner.setEnabled(true)
            await owner.setRecording(true)
            let (identity, batch, _) = try await offerFirstPassPackets(to: owner)
            await pressure.update(time: 1, busy: false, hot: true)
            await owner.checkConditions()
            let retained = try await owner.firstPass(for: batch)
            let fence = try XCTUnwrap(retained?.publicationFence)
            owner.input.offer(changesRoute ? packet() : packet(start: 480, continuing: identity))
            let revoked = try await owner.firstPass(for: batch)
            XCTAssertNil(revoked)
            XCTAssertThrowsError(try fence.withAdmission { true })
            await owner.checkConditions()
            XCTAssertFalse(owner.input.needsPackets)
            await owner.close()
        }
    }

    func testThermalPauseExpiresAcknowledgedMicrophoneCoverageWhenInputStops() async throws {
        let pressure = DraftPressureFixture(), recognizer = DraftFixtureRecognizer(finalizesFirstPacket: true)
        let owner = LiveTranscriptionController(underPressure: { await pressure.hot }, sourceIdleTimeout: .seconds(1),
            changed: {}, makeRecognizer: { recognizer })
        await owner.setNativeFirstPassEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        let (_, batch, _) = try await offerFirstPassPackets(to: owner)
        await pressure.update(time: 1, busy: false, hot: true)
        await owner.checkConditions()
        let retained = try await owner.firstPass(for: batch)
        let fence = try XCTUnwrap(retained?.publicationFence)
        let grant = try XCTUnwrap(retained?.publicationGrant)
        XCTAssertTrue(try grant.withPublicationAdmission { true })
        try await Task.sleep(for: .seconds(1))
        XCTAssertThrowsError(try grant.withPublicationAdmission { true })
        let expired = try await owner.firstPass(for: batch)
        XCTAssertNil(expired)
        XCTAssertThrowsError(try fence.withAdmission { true })
        XCTAssertFalse(owner.input.needsPackets)
        await owner.close()
    }

    func testFirstPassOptOutAndMicrophonePrivacyRevokeAlreadyReturnedCoverage() async throws {
        for changesPrivacy in [false, true] {
            let pressure = DraftPressureFixture(), recognizer = DraftFixtureRecognizer(finalizesFirstPacket: true)
            let owner = LiveTranscriptionController(underPressure: { await pressure.hot },
                sourceIdleTimeout: .seconds(30), changed: {}, makeRecognizer: { recognizer })
            await owner.setNativeFirstPassEnabled(true)
            await owner.setEnabled(true)
            await owner.setRecording(true)
            let (_, batch, _) = try await offerFirstPassPackets(to: owner)
            await pressure.update(time: 1, busy: false, hot: true)
            await owner.checkConditions()
            let retained = try await owner.firstPass(for: batch)
            let fence = try XCTUnwrap(retained?.publicationFence)
            if changesPrivacy { await owner.setMicrophoneEnabled(false) }
            else { await owner.setNativeFirstPassEnabled(false) }
            let revoked = try await owner.firstPass(for: batch)
            XCTAssertNil(revoked)
            XCTAssertThrowsError(try fence.withAdmission { true })
            XCTAssertFalse(owner.input.needsPackets)
            await pressure.update(time: 2, busy: false)
            if changesPrivacy { await owner.setMicrophoneEnabled(true) }
            else { await owner.setNativeFirstPassEnabled(true) }
            let (_, fresh, _) = try await offerFirstPassPackets(to: owner)
            let restored = try await owner.firstPass(for: fresh)
            XCTAssertEqual(restored?.text, "corrected draft")
            let old = try await owner.firstPass(for: batch)
            XCTAssertNil(old)
            await owner.close()
        }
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

    func testBoundedInputOverflowRevokesAlreadyReturnedMicrophoneGrant() async throws {
        let input = LiveDraftPacketQueue(source: .microphone)
        let stream = input.install()
        let first = packet(), identity = try XCTUnwrap(first.sampleIdentity)
        input.offer(first)
        let fence = try XCTUnwrap(input.firstPassAdmission(for: identity))
        for i in 1...LiveDraftPacketQueue.packetLimit {
            input.offer(packet(start: Int64(i) * 160, continuing: identity))
        }
        XCTAssertTrue(input.didDrop)
        XCTAssertNil(input.firstPassAdmission(for: identity))
        XCTAssertThrowsError(try fence.withAdmission { true })
        for await _ in stream {}
    }

    func testRouteChangeDoesNotWaitForCommitButConcurrentLifecycleStopsJoinIt() async throws {
        try await assertConcurrentStop(windowed: false)
    }

    func testWindowedRouteChangeDoesNotBlockPacketsOnAnAdmittedCommit() async throws {
        try await assertConcurrentStop(windowed: true)
    }

    func testLiveDisableClosesBothSavedChecksBeforeWaitingForMicrophoneCommit() async throws {
        let ledger = WindowedRecordingExcerpts(storeID: UUID())
        let owner = LiveTranscriptionController(savedWindows: ledger, changed: {}, makeRecognizer: { MissingDraftRecognizer() })
        await owner.setEnabled(true)
        await owner.setSystemAudioEnabled(true)
        let mic = owner.input.microphone, mac = owner.input.system
        let subscriptions = [mic.install(savesWindows: true), mac.install(savesWindows: true)]
        defer { withExtendedLifetime(subscriptions) {} }
        func saved(_ source: AudioSource, input: LiveDraftPacketQueue) throws -> WindowedRecordingExcerpt {
            let first = packet(source: source, route: NativeMutationFence())
            let identity = try XCTUnwrap(first.sampleIdentity)
            input.offer(first)
            let lane = try XCTUnwrap(input.windowAdmission(identity, samples: 0..<160,
                                                          output: first.systemAudioAdmission))
            let commit = try XCTUnwrap(ledger.submit(identity: identity, samples: 0..<160, pcm: first.audioData,
                source: source, lane: lane, output: first.systemAudioAdmission))
            commit(.init(source: identity, startSample: 0, endSample: 160,
                         text: "only these words", tokens: [], isFinal: false))
            let batch = try firstPassBatch(first, rowID: source == .microphone ? 1 : 2)
            return try XCTUnwrap(ledger.take(for: batch, originalPCM: first.audioData))
        }
        let first = try saved(.microphone, input: mic)
        let second = try saved(.system, input: mac)
        XCTAssertTrue(first.conversationGrant.allowsEndingCheck)
        XCTAssertTrue(second.conversationGrant.allowsEndingCheck)
        let held = expectation(description: "Live publication has database admission")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let committing = Task.detached {
            try first.withPublicationAdmission {
                held.fulfill()
                return release.wait(timeout: .now() + 5) == .success
            }
        }
        await fulfillment(of: [held], timeout: 1)
        let disabling = Task { await owner.setEnabled(false) }
        try await wait { !mic.needsPackets }
        XCTAssertFalse(first.conversationGrant.allowsEndingCheck)
        XCTAssertFalse(second.conversationGrant.allowsEndingCheck)
        release.signal()
        let finished = try await committing.value
        XCTAssertTrue(finished)
        await disabling.value
        await owner.close()
    }

    func testSavedComparisonSurvivesOnlyTheCaptureDrainAndHonoursEachExplicitRevocation() async throws {
        for source in [AudioSource.microphone, .system] {
            for end in ["live", "feature", "track", "close", "output"] {
                let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { MissingDraftRecognizer() })
                let ledger = WindowedRecordingExcerpts(storeID: UUID())
                await owner.useSavedWindows(ledger)
                await owner.setEnabled(true)
                await owner.setSystemAudioEnabled(true)
                await owner.setMicrophoneEnabled(true)
                let input = LiveDraftPacketQueue(source: source)
                let route = NativeMutationFence()
                let stream = input.install(savesWindows: true)
                defer { input.stop(); withExtendedLifetime(stream) {} }
                let first = packet(source: source, route: route)
                let clock = try XCTUnwrap(first.sampleIdentity)
                input.offer(first)
                let lane = try XCTUnwrap(input.windowAdmission(clock, samples: 0..<160, output: first.systemAudioAdmission))
                let complete = try XCTUnwrap(ledger.submit(identity: clock, samples: 0..<160, pcm: first.audioData,
                    source: source, lane: lane, output: first.systemAudioAdmission))
                complete(.init(source: clock, startSample: 0, endSample: 160, text: "keep these closing words",
                               tokens: [], isFinal: false))
                let batch = try firstPassBatch(first, rowID: 1)
                let saved = try XCTUnwrap(ledger.take(for: batch, originalPCM: first.audioData))
                XCTAssertTrue(try saved.withPublicationAdmission { true })
                input.stop()
                ledger.discardWindows(source: source)
                XCTAssertThrowsError(try saved.withPublicationAdmission { true })
                XCTAssertTrue(saved.conversationGrant.allowsEndingCheck, end)
                switch end {
                case "live":
                    await owner.setEnabled(false)
                    await owner.setEnabled(true)
                case "feature":
                    ledger.setEnabled(false)
                    ledger.setEnabled(true)
                case "track":
                    if source == .microphone { await owner.setMicrophoneEnabled(false) }
                    else { await owner.setSystemAudioEnabled(false) }
                case "output":
                    route.invalidate()
                    if source == .microphone {
                        // A saved microphone file no longer consumes the closed input.
                        XCTAssertTrue(saved.conversationGrant.allowsEndingCheck)
                        await owner.close()
                    }
                default:
                    await owner.close()
                }
                XCTAssertFalse(saved.conversationGrant.allowsEndingCheck, end)
                XCTAssertThrowsError(try saved.withPublicationAdmission { true })
                await owner.close()
            }
        }
    }

    func testLateWindowAndMicrophonePreviewCannotSurvivePhysicalDetachment() throws {
        let input = LiveDraftPacketQueue(source: .microphone)
        let route = NativeMutationFence()
        let stream = input.install(savesWindows: true)
        defer { input.stop(); withExtendedLifetime(stream) {} }
        let first = packet(route: route), id = try XCTUnwrap(first.sampleIdentity)
        input.offer(first)
        let lane = try XCTUnwrap(input.windowAdmission(id, samples: 0..<160, output: nil))
        XCTAssertTrue(input.mayPublish(generation: id.recordingGeneration, continuity: id.continuityID))
        XCTAssertTrue(try lane.withJoinedAdmission { true })
        route.invalidate()
        XCTAssertFalse(input.mayPublish(generation: id.recordingGeneration, continuity: id.continuityID))
        XCTAssertThrowsError(try lane.withJoinedAdmission { true })
        XCTAssertNil(input.windowAdmission(id, samples: 0..<160, output: nil))
    }

    private func assertConcurrentStop(windowed: Bool) async throws {
        let input = LiveDraftPacketQueue(source: .microphone)
        let stream = input.install(savesWindows: windowed)
        defer { withExtendedLifetime(stream) {} }
        let first = packet(), identity = try XCTUnwrap(first.sampleIdentity)
        input.offer(first)
        let fence = try XCTUnwrap(windowed
            ? input.windowAdmission(identity, samples: 0..<160, output: nil)
            : input.firstPassAdmission(for: identity))
        let entered = expectation(description: "Publication reserved before input changes")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let publishing = Task.detached {
            try fence.withJoinedAdmission {
                entered.fulfill()
                return release.wait(timeout: .now() + 3) == .success
            }
        }
        await fulfillment(of: [entered], timeout: 1)

        let next = packet(), nextIdentity = try XCTUnwrap(next.sampleIdentity), finished = DraftAttemptCounter()
        let replaceRoute = Task.detached {
            input.offer(next)
            _ = finished.next()
        }
        try await wait { finished.count == 1 }
        XCTAssertThrowsError(try fence.withJoinedAdmission { true })
        XCTAssertNil(input.firstPassAdmission(for: identity))
        XCTAssertNotNil(input.firstPassAdmission(for: nextIdentity))

        let stopped = DraftAttemptCounter(), stopping = DraftAttemptCounter()
        let stop = Task.detached {
            _ = stopping.next()
            input.stop()
            _ = stopped.next()
        }
        let alsoStop = Task.detached {
            _ = stopping.next()
            input.stop()
            _ = stopped.next()
        }
        try await wait { stopping.count == 2 && !input.needsPackets }
        XCTAssertEqual(stopped.count, 0, "The lifecycle stops must join the already admitted commit")
        XCTAssertNil(input.firstPassAdmission(for: nextIdentity))
        release.signal()
        let joined = try await publishing.value
        XCTAssertTrue(joined)
        await replaceRoute.value
        await stop.value
        await alsoStop.value
        XCTAssertEqual(stopped.count, 2)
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

    private func makeSpeechPriorityGovernor() async -> BackgroundProcessingGovernor {
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { 1 })
        await governor.updateEnvironment(.init(idleSeconds: 0))
        return governor
    }

    private func dashboardTurn(_ governor: BackgroundProcessingGovernor) async throws -> BackgroundProcessingPermit? {
        try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.tryAcquire(.dashboardRefresh)
        }
    }

    private func startFirstPassOwner(microphone: any VoiceRecognitionProtocol,
                                     system: FirstPassFinalizationFixture? = nil) async -> LiveTranscriptionController {
        let owner = LiveTranscriptionController(sourceIdleTimeout: .seconds(30), changed: {},
            makeSystemRecognizer: {
                if let system { return system }
                return DraftFixtureRecognizer()
            }, makeRecognizer: { microphone })
        addTeardownBlock { await owner.close() }
        await owner.setNativeFirstPassEnabled(true)
        await owner.setSystemAudioEnabled(system != nil)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        return owner
    }

    private func queueFirstPassPacket(_ audio: CapturedAudio, rowID: Int64, on owner: LiveTranscriptionController,
                                      recognizer: FirstPassFinalizationFixture) async throws -> NativeFirstPassBatch {
        let batch = try firstPassBatch(audio, rowID: rowID)
        try await wait { await owner.snapshot().sources[audio.source]?.state == .listening }
        owner.input.offer(audio)
        try await wait { await recognizer.queuedInput == batch.range.source }
        return batch
    }

    private func offerFirstPassPackets(to owner: LiveTranscriptionController, route: NativeMutationFence? = nil) async throws
        -> (LiveAudioSampleIdentity, NativeFirstPassBatch, NativeFirstPassBatch) {
        try await wait { await owner.snapshot().state == .listening }
        let first = packet(route: route), identity = try XCTUnwrap(first.sampleIdentity)
        let second = packet(start: 160, continuing: identity, route: route)
        owner.input.offer(first)
        owner.input.offer(second)
        // The second update is observed after the ordered acknowledgement of the first.
        try await wait { await owner.snapshot().spans.contains { $0.startSample == 160 } }
        return (identity, try firstPassBatch(first, rowID: 1), try firstPassBatch(second, rowID: 2))
    }

    private func firstPassBatch(_ audio: CapturedAudio, rowID: Int64) throws -> NativeFirstPassBatch {
        let identity = try XCTUnwrap(audio.sampleIdentity)
        return try XCTUnwrap(.init(rawBatchID: rowID, relativePath: "audio/batch_fixture.m4a",
            encodedSHA256: String(repeating: "a", count: 64), frameCount: identity.sampleCount, source: audio.source,
            sampleRate: 16_000, channels: 1, ranges: [.init(source: identity, batchStartSample: 0)], mappingIncomplete: false))
    }

    private func packet(source: AudioSource = .microphone, start: Int64 = 0,
                        continuing previous: LiveAudioSampleIdentity? = nil, route: NativeMutationFence? = nil) -> CapturedAudio {
        let identity = LiveAudioSampleIdentity(recordingGeneration: previous?.recordingGeneration ?? UUID(),
            continuityID: previous?.continuityID ?? UUID(), startSample: start, sampleCount: 160,
            sampleRate: 16_000, approximateOrigin: previous?.approximateOrigin ?? Date())
        // Authored Int16 PCM; the lifecycle fixture never invokes a microphone/model.
        return CapturedAudio(timestamp: identity.approximateOrigin.addingTimeInterval(Double(start) / 16_000),
            audioData: Data(repeating: 1, count: 320),
            duration: 0.01, source: source, sampleIdentity: identity,
            systemAudioAdmission: source == .system ? (route ?? NativeMutationFence()) : nil,
            microphoneRouteAdmission: source == .microphone ? route : nil)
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

/// Block the first analyser's join after cancellation so a final
/// microphone packet can arrive during shutdown, without a timing race.
private actor OverflowShutdownRecognizer: VoiceRecognitionProtocol {
    private(set) var started = false
    private(set) var cancelling = false
    private var released = false
    private var join: CheckedContinuation<Void, Never>?

    func release() {
        released = true
        join?.resume()
        join = nil
    }

    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await receive(.ready)
        var packets = input.makeAsyncIterator()
        guard await packets.next() != nil else { return }
        started = true
        do {
            try await Task.sleep(for: .seconds(5))
        } catch is CancellationError {
            cancelling = true
            if !released { await withCheckedContinuation { join = $0 } }
            throw CancellationError()
        }
    }
}

private actor RouteClosingPressureProbe {
    private var route: NativeMutationFence?
    private(set) var closed = false
    func arm(_ route: NativeMutationFence) { self.route = route }
    func check() -> Bool {
        if let route {
            route.invalidate()
            closed = true
            self.route = nil
        }
        return false
    }
}

private actor DraftFixtureRecognizer: VoiceRecognitionProtocol {
    private let finalizesFirstPacket: Bool
    var starts = 0
    var running = false
    var finalizationRequests = 0
    init(finalizesFirstPacket: Bool = false) { self.finalizesFirstPacket = finalizesFirstPacket }
    func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) { finalizationRequests += 1 }
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        starts += 1; running = true
        defer { running = false }
        try await receive(.ready)
        var origin: LiveAudioSampleIdentity?
        for await audio in input {
            try Task.checkCancellation()
            guard let source = audio.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            // Apple's native analyser keeps the first identity for the whole subscription.
            let anchor = origin ?? source
            origin = anchor
            let end = source.startSample + source.sampleCount
            try await receive(.update(.init(source: anchor, startSample: source.startSample, endSample: end,
                text: "earlier guess", tokens: [], isFinal: false)))
            try await receive(.update(.init(source: anchor, startSample: source.startSample, endSample: end,
                text: "corrected draft", tokens: [], isFinal: true)))
            if finalizesFirstPacket && source.startSample == 0 {
                try await receive(.finalized(recordingGeneration: source.recordingGeneration,
                    continuityID: source.continuityID, throughSample: end))
            }
        }
    }
}

actor FirstPassFinalizationFixture: VoiceRecognitionProtocol {
    enum Response: Equatable {
        case pendingOnce, alwaysPending, invalidInput, lateRefusal, acceptWithoutAcknowledging
    }

    private let response: Response
    private let text: String
    private let onPending: @Sendable () -> Void
    private var receive: (@Sendable (VoiceRecognitionEvent) async throws -> Void)?
    private var consumed = false
    private(set) var queuedInput: LiveAudioSampleIdentity?
    private(set) var requestedSamples: [Int64] = []
    private(set) var acknowledgedSamples: [Int64] = []

    init(_ response: Response, text: String = "Native draft", onPending: @escaping @Sendable () -> Void = {}) {
        self.response = response
        self.text = text
        self.onPending = onPending
    }

    func emitUpdate(_ text: String) async throws {
        let source = try XCTUnwrap(queuedInput)
        let receive = try XCTUnwrap(self.receive)
        try await receive(.update(.init(source: source, startSample: source.startSample,
            endSample: source.startSample + source.sampleCount, text: text, tokens: [], isFinal: true)))
    }

    func emitAcknowledgement(through sample: Int64) async throws {
        let source = try XCTUnwrap(queuedInput)
        let receive = try XCTUnwrap(self.receive)
        try await receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: sample))
    }

    func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) async throws {
        try Task.checkCancellation()
        requestedSamples.append(throughSample)
        if response == .acceptWithoutAcknowledging { return }
        guard response != .invalidInput, let receive, let queuedInput,
              source.recordingGeneration == queuedInput.recordingGeneration,
              source.continuityID == queuedInput.continuityID, source.approximateOrigin == queuedInput.approximateOrigin,
              throughSample == queuedInput.startSample + queuedInput.sampleCount,
              throughSample == source.startSample + source.sampleCount else { throw VoiceRecognitionError.invalidInput }
        if !consumed {
            onPending()
            // The native input is held until the first request sees it as pending.
            // Publish its text before releasing the refusal so retry timing is deterministic.
            if response == .pendingOnce || response == .lateRefusal {
                try await receive(.update(.init(source: source, startSample: source.startSample,
                    endSample: throughSample, text: text, tokens: [], isFinal: true)))
                consumed = true
                if response == .lateRefusal {
                    try await receive(.finalized(recordingGeneration: source.recordingGeneration,
                        continuityID: source.continuityID, throughSample: throughSample))
                    try await Task.sleep(for: .milliseconds(1_100))
                    throw VoiceRecognitionError.invalidInput
                }
            }
            throw VoiceRecognitionError.inputPending
        }
        try await receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: throughSample))
        acknowledgedSamples.append(throughSample)
    }

    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        self.receive = receive
        defer { self.receive = nil }
        try await receive(.ready)
        for await audio in input {
            try Task.checkCancellation()
            queuedInput = audio.sampleIdentity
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
