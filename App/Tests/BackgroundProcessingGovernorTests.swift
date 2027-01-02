import Database
import Foundation
import XCTest
import Processing
import Shared
@testable import App

final class BackgroundProcessingGovernorTests: XCTestCase {
    private func quietReviewEnvironment(_ stamp: Double, idle: Double = 600, app: Double = 12,
                                        host: Double = 25, lowPower: Bool = false) -> BackgroundProcessingEnvironment {
        .init(idleSeconds: idle, lowPowerMode: lowPower, resourceUsage: cpuSample(cpu: app, system: host, uptime: stamp))
    }

    func testQuietGrantAllowsOneEarlyFollowUpWithNewMeasurementsAndKeepsTheOrdinaryDeadline() async throws {
        let clock = QuietGrantClock()
        clock.advance(1)
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
        await governor.updateEnvironment(quietReviewEnvironment(1))
        let first = try await governor.acquire(.localAudioRefinement)
        clock.advance(2)
        await governor.noteRecentReviewCommitted(first)
        let rest = await governor.finishAutomaticReview(first)
        XCTAssertEqual(rest, .seconds(3))
        clock.advance(3)
        let stale = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(stale, "A pre-decode CPU reading cannot authorise the next job")
        await governor.updateEnvironment(quietReviewEnvironment(6))
        let followUp = try await governor.tryAcquire(.localAudioRefinement)
        let second = try XCTUnwrap(followUp)
        await governor.noteRecentReviewCommitted(second)
        let nextRest = await governor.finishAutomaticReview(second)
        XCTAssertEqual(nextRest, .seconds(15))
        clock.advance(3)
        await governor.updateEnvironment(quietReviewEnvironment(9))
        let third = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(third)
        clock.advance(12)
        await governor.updateEnvironment(quietReviewEnvironment(21))
        XCTAssertFalse(grant.allowsProcessing)
        grant.grant()
        await governor.updateEnvironment(quietReviewEnvironment(22))
        let regular = try await governor.tryAcquire(.localAudioRefinement)
        await governor.release(try XCTUnwrap(regular))
        await governor.close()
    }

    func testUnplugRevokesLowPowerContextEvenWhenMacOSKeepsItsGrant() async throws {
        let unplugged = BackgroundProcessingCancellation()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { 1 },
                                                     reviewOnMains: { !unplugged.isCancelled })
        await governor.updateEnvironment(quietReviewEnvironment(1, lowPower: true))
        let active = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(active)
        let id = await governor.idleLowPowerContextPermitID(permit)
        XCTAssertEqual(id, permit.id)
        unplugged.cancel()
        await governor.updateEnvironment(quietReviewEnvironment(2, lowPower: true))
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.close()
    }

    func testLowPowerContextRequiresTheActivePluggedInQuietReview() async throws {
        for pluggedIn in [true, false] {
            let grant = ConsumableBackgroundGrant()
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { 1 },
                                                         reviewOnMains: { pluggedIn })
            await governor.updateEnvironment(quietReviewEnvironment(1, idle: 299, lowPower: true))
            let early = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(early)
            grant.grant()
            await governor.updateEnvironment(quietReviewEnvironment(1, idle: 300, lowPower: true))
            let admitted = try await governor.tryAcquire(.localAudioRefinement)
            let permit = try XCTUnwrap(admitted)
            let id = await governor.idleLowPowerContextPermitID(permit)
            XCTAssertEqual(id, pluggedIn ? permit.id : nil)
            let unrelated = await governor.idleLowPowerContextPermitID(.init(threadCount: 1))
            XCTAssertNil(unrelated)
            await governor.livePreviewSpeechWindowArrived()
            let revoked = await governor.idleLowPowerContextPermitID(permit)
            XCTAssertNil(revoked)
            await governor.release(permit)
            let stale = await governor.idleLowPowerContextPermitID(permit)
            XCTAssertNil(stale)
            await governor.close()
        }
    }

    func testOrdinaryRestSurvivesNoProgressSlowChecksBatteryAndActiveUse() async throws {
        enum Scenario: CaseIterable { case empty, cancelled, slow, battery, shortPause, lowPower, busy, noCoverage, historyDue }
        for scenario in Scenario.allCases {
            let clock = QuietGrantClock()
            clock.advance(1)
            let grant = ConsumableBackgroundGrant()
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now },
                reviewOnMains: { scenario != .battery })
            let initial = scenario == .noCoverage ? BackgroundProcessingEnvironment(idleSeconds: 600) :
                quietReviewEnvironment(1, idle: scenario == .shortPause ? 10 : 600,
                    app: scenario == .busy ? 30 : 12, lowPower: scenario == .lowPower)
            await governor.updateEnvironment(initial)
            let first = try await governor.acquire(.localAudioRefinement)
            if scenario != .empty { await governor.noteRecentReviewCommitted(first) }
            if scenario == .slow { clock.advance(5.01) }
            if scenario == .cancelled { first.cancellation.cancel() }
            let delay = await governor.finishAutomaticReview(first, reservingHistory: scenario == .historyDue)
            XCTAssertEqual(delay, .seconds(15), "\(scenario)")
            clock.advance(3)
            grant.grant()
            await governor.updateEnvironment(quietReviewEnvironment(4))
            let early = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(early, "\(scenario)")
            if let early { await governor.release(early) }
            await governor.close()
        }
    }

    func testQuietFollowUpRequiresTheSameGrantAndCurrentHeadroom() async throws {
        enum Interruption: CaseIterable { case input, grantEnded, sleep, host, app, heat, live, dictation, lowPower, firstPass }
        for cause in Interruption.allCases {
            let clock = QuietGrantClock()
            clock.advance(1)
            let grant = ConsumableBackgroundGrant()
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now },
                reviewSampleTime: { clock.now + (cause == .sleep && clock.now > 1 ? 3600 : 0) })
            await governor.updateEnvironment(quietReviewEnvironment(1))
            let first = try await governor.acquire(.localAudioRefinement)
            await governor.noteRecentReviewCommitted(first)
            let delay = await governor.finishAutomaticReview(first)
            XCTAssertEqual(delay, .seconds(3))
            var next = quietReviewEnvironment(4)
            switch cause {
            case .input: next = quietReviewEnvironment(4, idle: 8)
            case .grantEnded:
                await governor.updateEnvironment(.init(idleSeconds: 600, systemAllowsProcessing: false))
                grant.grant()
            case .sleep: next = quietReviewEnvironment(3_604)
            case .host: next = quietReviewEnvironment(4, host: 50)
            case .app: next = quietReviewEnvironment(4, app: 20)
            case .heat: next = .init(idleSeconds: 600, resourceUsage: next.resourceUsage, heldBackByHeat: true)
            case .live: await governor.livePreviewSpeechWindowArrived()
            case .dictation: await governor.yieldToDictation()
            case .lowPower: next = quietReviewEnvironment(4, lowPower: true)
            case .firstPass:
                let saved = try await governor.acquire(.freshTranscription)
                await governor.release(saved)
            }
            clock.advance(3)
            await governor.updateEnvironment(next)
            let early = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(early, "\(cause)")
            if let early { await governor.release(early) }
            await governor.close()
        }
    }

    func testDelayedObserverCannotUseStaleOrPreCommitCPUForTheShortRest() async throws {
        for observed in [1.9, 2.0, 2.5] {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(1))
            let first = try await governor.acquire(.localAudioRefinement)
            clock.advance(1)
            await governor.noteRecentReviewCommitted(first)
            let delay = await governor.finishAutomaticReview(first)
            XCTAssertEqual(delay, .seconds(3))
            clock.advance(observed > 2 ? 4 : 3)
            await governor.updateEnvironment(quietReviewEnvironment(observed))
            let early = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(early, "A late observer delivered stale evidence at \(observed)")
            if let early { await governor.release(early) }
            await governor.close()
        }
    }

    func testEarlyReviewYieldsImmediatelyToNewSavedSpeech() async throws {
        for kind in [BackgroundProcessingKind.freshTranscription, .recentTranscription, .overdueTranscription] {
            try await assertEarlyReviewYields(to: kind)
        }
    }

    private func assertEarlyReviewYields(to kind: BackgroundProcessingKind) async throws {
        let clock = QuietGrantClock()
        clock.advance(1)
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(quietReviewEnvironment(1))
        let first = try await governor.acquire(.localAudioRefinement)
        await governor.noteRecentReviewCommitted(first)
        await governor.release(first)
        clock.advance(3)
        await governor.updateEnvironment(quietReviewEnvironment(4))
        let followUp = try await governor.tryAcquire(.localAudioRefinement)
        let second = try XCTUnwrap(followUp)
        let pending = Task { try await governor.acquire(kind) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !second.cancellation.isCancelled, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(second.cancellation.isCancelled)
        await governor.release(second)
        let saved = try await pending.value
        await governor.release(saved)
        await governor.close()
    }

    func testAutomaticReviewStatusShowsTheGateForAWaitingRequest() async throws {
        typealias Reason = BackgroundProcessingGovernor.AutomaticReviewWaitReason
        let cases: [(BackgroundProcessingEnvironment, Reason, String)] = [
            (.init(idleSeconds: 10, resourceUsage: cpuSample(cpu: 20, system: 96)),
             .cpuLoad, "the Mac’s CPU load to ease"),
            (.init(idleSeconds: 10, resourceUsage: .unavailable), .measurements, "current CPU measurements"),
            (.init(idleSeconds: 10, heldBackByHeat: true), .temperature, "the Mac to cool down"),
            (.init(idleSeconds: 10, pressureAllowsProcessing: false, seriousThermalPressure: true),
             .temperature, "the Mac to cool down"),
            (.init(idleSeconds: 10, pressureAllowsProcessing: false, memoryUnderPressure: true),
             .memory, "memory pressure to ease"),
            (.init(idleSeconds: 10, pressureAllowsProcessing: false),
             .resourcePressure, "memory or temperature to recover"),
            (.init(idleSeconds: 2), .activeInput, "a pause in Mac activity"),
            (.init(idleSeconds: .infinity), .activityMeasurement, "macOS to report activity"),
            (.init(idleSeconds: 10, lowPowerMode: true), .lowPowerMode, "a longer idle period in Low Power Mode"),
            (.init(idleSeconds: 310, systemAllowsProcessing: false), .macOS, "macOS background time")
        ]
        for (environment, reason, condition) in cases {
            let governor = BackgroundProcessingGovernor(observeSystem: false)
            await governor.updateEnvironment(environment)
            let idle = await governor.automaticReviewStatus()
            XCTAssertEqual(idle, .idle)

            let request = Task { try await governor.acquire(.localAudioRefinement) }
            try await waitForQueue(governor, count: 1)
            let waiting = await governor.automaticReviewStatus()
            XCTAssertEqual(waiting, .waiting(reason))
            XCTAssertEqual(ServiceContainer.localAudioReviewNotice(waiting),
                           "Local transcript review is waiting for \(condition).")

            request.cancel()
            if let permit = try? await request.value { await governor.release(permit) }
            let cancelled = await governor.automaticReviewStatus()
            XCTAssertEqual(cancelled, .idle)
            await governor.close()
        }
    }

    func testAutomaticReviewStatusIgnoresManualAndUnrelatedWork() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 10, pressureAllowsProcessing: false,
                                               memoryUnderPressure: true))
        let historical = Task { try await governor.acquire(.historicalOCR) }
        let manual = Task {
            try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                try await governor.acquire(.localAudioRefinement)
            }
        }
        try await waitForQueue(governor, count: 2)
        let waiting = await governor.automaticReviewStatus()
        XCTAssertEqual(waiting, .idle)
        await governor.updateEnvironment(.init(idleSeconds: 10))
        let permit = try await manual.value
        let running = await governor.automaticReviewStatus()
        XCTAssertEqual(running, .idle)
        historical.cancel()
        if let historicalPermit = try? await historical.value { await governor.release(historicalPermit) }
        await governor.release(permit)
        await governor.close()
    }

    func testAutomaticReviewStatusFollowsAdmissionSpeechAndCooldown() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let pause = BackgroundProcessingEnvironment(idleSeconds: 10, resourceUsage: cpuSample(cpu: 75))
        await governor.updateEnvironment(pause)
        let saved = try await governor.acquire(.freshTranscription)
        let first = Task { try await governor.acquire(.localAudioRefinement) }
        try await waitForQueue(governor, count: 1)
        let waiting = await governor.automaticReviewStatus()
        XCTAssertEqual(waiting, .waiting(.admission))
        await governor.release(saved)
        let permit = try await first.value
        let running = await governor.automaticReviewStatus()
        XCTAssertEqual(running, .admitted)

        for _ in 0..<3 {
            let probe = try await governor.tryAcquireQuietPreview()
            XCTAssertNil(probe)
            XCTAssertFalse(permit.cancellation.isCancelled)
        }
        let stillRunning = await governor.automaticReviewStatus()
        XCTAssertEqual(stillRunning, .admitted)
        await governor.livePreviewSpeechWindowArrived()
        let revoked = await governor.automaticReviewStatus()
        XCTAssertEqual(revoked, .idle)
        await governor.release(permit)
        let second = Task { try await governor.acquire(.localAudioRefinement) }
        try await waitForQueue(governor, count: 1)
        let speech = await governor.automaticReviewStatus()
        XCTAssertEqual(speech, .waiting(.liveSpeech))
        clock.advance(3)
        await governor.updateEnvironment(pause)
        let cooldown = await governor.automaticReviewStatus()
        XCTAssertEqual(cooldown, .waiting(.cooldown))
        clock.advance(57)
        await governor.updateEnvironment(pause)
        let resumed = await governor.automaticReviewStatus()
        XCTAssertEqual(resumed, .admitted)
        if resumed != .admitted { second.cancel() }
        if let nextPermit = try? await second.value { await governor.release(nextPermit) }
        await governor.close()
    }

    func testAutomaticReviewStatusDistinguishesCaptureStorageAndMissingMacOSGrant() async throws {
        let scheduler = ConsumableBackgroundGrant()
        scheduler.finish(deferred: true)
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        await governor.updateEnvironment(.init(idleSeconds: 310))
        let request = Task { try await governor.acquire(.localAudioRefinement) }
        try await waitForQueue(governor, count: 1)
        let deferred = await governor.automaticReviewStatus()
        XCTAssertEqual(deferred, .waiting(.macOS))

        await governor.setOriginalSpoolPressure(true)
        scheduler.grant()
        await governor.updateEnvironment(.init(idleSeconds: 310))
        let storage = await governor.automaticReviewStatus()
        XCTAssertEqual(storage, .waiting(.captureStorage))

        request.cancel()
        if let permit = try? await request.value { await governor.release(permit) }
        await governor.close()
    }

    func testOriginalSpoolPressureKeepsItsExtractionTurnWithLiveAndReviewQueued() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 310, pressureAllowsProcessing: false))
        await governor.setOriginalSpoolPressure(true)
        let review = Task { try await governor.acquire(.localAudioRefinement) }
        let live = Task { try await governor.acquire(.livePreview) }
        let extract = Task { try await governor.acquire(.historicalOCR) }
        try await waitForQueue(governor, count: 3)
        await governor.updateEnvironment(.init(idleSeconds: 310))
        let first = await governor.snapshot()
        XCTAssertEqual(first.activeKind, .historicalOCR)
        review.cancel()
        if first.activeKind == .livePreview { await governor.release(try await live.value) }
        await governor.release(try await extract.value)
        if first.activeKind != .livePreview { await governor.release(try await live.value) }
        _ = try? await review.value
        await governor.close()
    }

    func testQueuedReviewGetsThePauseBetweenCaptureJobsAndStillYieldsToSpeech() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let pause = BackgroundProcessingEnvironment(idleSeconds: 7, resourceUsage: cpuSample(cpu: 65))
        await governor.updateEnvironment(pause)
        let first = try await governor.acquire(.freshTranscription)
        let review = Task { try await governor.acquire(.localAudioRefinement) }
        try await waitForQueue(governor, count: 1)
        await governor.release(first)
        let state = await governor.snapshot()
        guard state.activeKind == .localAudioRefinement else {
            review.cancel()
            await governor.close()
            return XCTFail("A review with its own CPU allowance was blocked by the historical work gate")
        }
        let permit = try await review.value
        XCTAssertEqual(permit.threadCount, 1)
        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        XCTAssertFalse(permit.cancellation.isCancelled, "Persisting a file is not a new live utterance")
        await governor.livePreviewSpeechWindowArrived()
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        let live = try await governor.acquire(.livePreview)
        await governor.release(live)
        clock.advance(3)
        await governor.updateEnvironment(pause)
        await governor.release(try await saved.value)
        await governor.close()
    }

    func testOnlyTheNativeHoldLetsFreshSpeechOvertakeAPacedReservation() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 0))
        let route = NativeMutationFence()
        await governor.livePreviewSpeechWindowArrived()
        let sharedPreview = await governor.isRestingPacedTranscription(.overdueTranscription)
        XCTAssertFalse(sharedPreview)
        await governor.livePreviewSpeechWindowArrived(requiring: route)
        for kind in [BackgroundProcessingKind.overdueTranscription, .recentTranscription] {
            let blocked = await governor.isRestingPacedTranscription(kind)
            XCTAssertTrue(blocked, "The worker must be free to request a fresh turn instead")
        }
        let fresh = await governor.isRestingPacedTranscription(.freshTranscription)
        XCTAssertFalse(fresh)
        route.invalidate()
        let stale = await governor.isRestingPacedTranscription(.recentTranscription)
        XCTAssertFalse(stale)
        let next = NativeMutationFence()
        await governor.livePreviewSpeechWindowArrived(requiring: next)
        clock.advance(BackgroundProcessingGovernor.liveSpeechQuietSeconds)
        let resumed = await governor.isRestingPacedTranscription(.recentTranscription)
        XCTAssertFalse(resumed, "Oldest-turn debt can now be served")
        await governor.close()
    }

    func testSustainedNativeSpeechLetsOneFreshRecordingRunAndStillYieldsToLocalPreview() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let route = NativeMutationFence()
        clock.advance(1)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 0))
        await governor.livePreviewSpeechWindowArrived(requiring: route)
        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)

        for _ in 0..<30 {
            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 0))
            await governor.livePreviewSpeechWindowArrived(requiring: route)
        }
        let early = await governor.snapshot()
        XCTAssertNil(early.activeKind)

        clock.advance(1)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 0))
        await governor.livePreviewSpeechWindowArrived(requiring: route)
        let admitted = await governor.snapshot()
        guard admitted.activeKind == .freshTranscription else {
            saved.cancel()
            await governor.close()
            return XCTFail("Continuously deferred saved speech never got a turn")
        }
        let permit = try await saved.value
        XCTAssertEqual(permit.threadCount, 1)
        clock.advance(1)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 0))
        await governor.livePreviewSpeechWindowArrived(requiring: route)
        XCTAssertFalse(permit.cancellation.isCancelled)
        await governor.livePreviewSpeechWindowArrived()
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.close()
    }

    func testNativeSpeechReliefExpiresAndOnlyFreshSpeechCanUseItAgainAfterRest() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let route = NativeMutationFence()
        await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
        let firstRequest = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        await advanceNativeSpeech(31, clock: clock, governor: governor, route: route)
        let firstAdmission = await governor.snapshot()
        guard firstAdmission.activeKind == .freshTranscription else {
            await governor.close()
            return XCTFail("Saved speech did not get its first turn")
        }
        let first = try await firstRequest.value
        let pendingKinds: [BackgroundProcessingKind] = [.overdueTranscription, .recentTranscription, .localAudioRefinement]
        let olderRequests = pendingKinds.map { kind in Task { try await governor.acquire(kind) } }
        let secondRequest = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 4)

        await advanceNativeSpeech(19, clock: clock, governor: governor, route: route, appCPU: 120)
        XCTAssertFalse(first.cancellation.isCancelled, "The decoder's own CPU burst must not undo its turn")
        await governor.setProcessNow(true)
        await governor.setProcessNow(false)
        clock.advance(1)
        XCTAssertTrue(first.cancellation.isCancelled, "The native token expires without a resource refresh")
        await governor.release(first)
        await advanceNativeSpeech(89, clock: clock, governor: governor, route: route)
        let resting = await governor.snapshot()
        XCTAssertNil(resting.activeKind)
        XCTAssertEqual(resting.waitingCount, 4)
        let dashboard = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.tryAcquire(.dashboardRefresh)
        }
        XCTAssertNil(dashboard)
        if let dashboard { await governor.release(dashboard) }

        await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
        let resumed = await governor.snapshot()
        guard resumed.activeKind == .freshTranscription else {
            secondRequest.cancel()
            olderRequests.forEach { $0.cancel() }
            if let kind = resumed.activeKind, let index = pendingKinds.firstIndex(of: kind),
               let unexpected = try? await olderRequests[index].value {
                await governor.release(unexpected)
            }
            await governor.close()
            return XCTFail("The next turn did not admit the recent recording after its full rest")
        }
        olderRequests.forEach { $0.cancel() }
        await governor.release(try await secondRequest.value)
        await governor.close()
        for request in olderRequests {
            do { _ = try await request.value; XCTFail("Older audio or review used a fresh recording's turn") }
            catch is CancellationError {}
        }
    }

    func testDeferralNeedsWaitingFreshSpeechAndContinuousAuthorisedNativeEvents() async throws {
        let clock = QuietGrantClock(), continuous = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now },
                                                     reviewSampleTime: { continuous.now })
        let firstRoute = NativeMutationFence()
        await advanceNativeSpeech(35, clock: clock, continuous: continuous, governor: governor, route: firstRoute)
        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        await advanceNativeSpeech(29, clock: clock, continuous: continuous, governor: governor, route: firstRoute)
        let afterLateDemand = await governor.snapshot()
        XCTAssertNil(afterLateDemand.activeKind, "Native speech without a waiting row earns no time")

        firstRoute.invalidate()
        let secondRoute = NativeMutationFence()
        await advanceNativeSpeech(1, clock: clock, continuous: continuous, governor: governor, route: secondRoute)
        await advanceNativeSpeech(28, clock: clock, continuous: continuous, governor: governor, route: secondRoute)
        await governor.livePreviewSpeechWindowArrived(requiring: firstRoute)
        let afterRevokedRoute = await governor.snapshot()
        XCTAssertNil(afterRevokedRoute.activeKind, "Revoked routes cannot carry time into a new stream")

        // Native uptime can advance during sleep while the governor's other
        // clock and its ordinary saved-audio hold have barely advanced.
        continuous.advance(60)
        await advanceNativeSpeech(1, clock: clock, continuous: continuous, governor: governor, route: secondRoute)
        let afterSleep = await governor.snapshot()
        XCTAssertNil(afterSleep.activeKind, "A silent gap cannot qualify the next native event")
        saved.cancel()
        if (await governor.snapshot()).activeKind == .freshTranscription, let permit = try? await saved.value {
            await governor.release(permit)
        }
        await governor.close()
    }

    func testNativeSpeechReliefStartsOnlyWithMeasuredCPUAndHostHeadroom() async throws {
        for (appCPU, hostCPU) in [(100.0, 25.0), (12.0, 70.0)] {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            let route = NativeMutationFence()
            await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
            let saved = Task { try await governor.acquire(.freshTranscription) }
            try await waitForQueue(governor, count: 1)
            await advanceNativeSpeech(35, clock: clock, governor: governor, route: route, appCPU: appCPU, hostCPU: hostCPU)
            let busy = await governor.snapshot()
            guard busy.activeKind == nil else {
                await governor.release(try await saved.value)
                await governor.close()
                return XCTFail("Native speech relief started at application CPU \(appCPU) and host CPU \(hostCPU)")
            }
            await advanceNativeSpeech(30, clock: clock, governor: governor, route: route)
            let early = await governor.snapshot()
            XCTAssertNil(early.activeKind, "Native speech during load cannot bank eligibility for later")
            await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
            let recovered = await governor.snapshot()
            guard recovered.activeKind == .freshTranscription else {
                await governor.close()
                return XCTFail("The recording stayed deferred after CPU and host load recovered")
            }
            await governor.release(try await saved.value)
            await governor.close()
        }
    }

    func testNativeSpeechReliefYieldsToDictationAndUnsafeResources() async throws {
        enum Interruption: CaseIterable { case dictation, heat, thermal, memory, host, measurement, spool }
        for interruption in Interruption.allCases {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            let route = NativeMutationFence()
            await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
            let saved = Task { try await governor.acquire(.freshTranscription) }
            try await waitForQueue(governor, count: 1)
            await advanceNativeSpeech(31, clock: clock, governor: governor, route: route)
            let state = await governor.snapshot()
            guard state.activeKind == .freshTranscription else {
                await governor.close()
                return XCTFail("The fixture could not admit a fresh turn for \(interruption)")
            }
            let permit = try await saved.value
            switch interruption {
            case .dictation: await governor.yieldToDictation()
            case .spool: await governor.setOriginalSpoolPressure(true)
            case .measurement: await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: .unavailable))
            case .host: await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 0, app: 60, host: 90))
            case .heat, .thermal, .memory:
                await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 12, uptime: clock.now),
                    heldBackByHeat: interruption == .heat, seriousThermalPressure: interruption == .thermal,
                    memoryUnderPressure: interruption == .memory))
            }
            XCTAssertTrue(permit.cancellation.isCancelled, "\(interruption)")
            await governor.release(permit)
            await governor.close()
        }
    }

    func testForegroundPreviewRequiresProtectedSavedTurnAndItsAuthorisedSpeechRoute() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let route = NativeMutationFence()
        await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
        let withoutSavedTurn = try await governor.tryAcquireForegroundPreview(requiring: route)
        XCTAssertNil(withoutSavedTurn)
        if let withoutSavedTurn { await governor.release(withoutSavedTurn) }

        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        await advanceNativeSpeech(30, clock: clock, governor: governor, route: route)
        let beforeThreshold = try await governor.tryAcquireForegroundPreview(requiring: route)
        XCTAssertNil(beforeThreshold)
        if let beforeThreshold { await governor.release(beforeThreshold) }
        await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
        guard (await governor.snapshot()).activeKind == .freshTranscription else {
            await governor.close()
            return XCTFail("Protected saved speech fixture did not admit")
        }
        let permit = try await saved.value
        let otherRoute = try await governor.tryAcquireForegroundPreview(requiring: NativeMutationFence())
        XCTAssertNil(otherRoute)
        if let otherRoute { await governor.release(otherRoute) }
        let preview = try await governor.tryAcquireForegroundPreview(requiring: route)
        XCTAssertNotNil(preview)
        if let preview { await governor.release(preview) }
        route.invalidate()
        let closedRoute = try await governor.tryAcquireForegroundPreview(requiring: route)
        XCTAssertNil(closedRoute)
        if let closedRoute { await governor.release(closedRoute) }
        await governor.release(permit)
        await governor.close()
    }

    func testForegroundPreviewJoinsBothReleaseOrdersAndHasAOneAndAHalfSecondDeadline() async throws {
        for savedFinishesFirst in [true, false] {
            let (governor, clock, route, saved) = try await foregroundPreviewFixture()
            let preview = try await governor.tryAcquireForegroundPreview(requiring: route)
            guard let preview else {
                await governor.release(saved)
                await governor.close()
                return XCTFail("Protected saved speech did not admit one foreground preview")
            }
            XCTAssertEqual(preview.threadCount, 1)
            XCTAssertFalse(saved.cancellation.isCancelled)
            let repeated = try await governor.tryAcquireForegroundPreview(requiring: route)
            XCTAssertNil(repeated)
            if let repeated { await governor.release(repeated) }

            await governor.release(savedFinishesFirst ? saved : preview)
            let solo = await governor.snapshot()
            XCTAssertTrue(solo.isRunning)
            XCTAssertEqual(solo.activeKind, savedFinishesFirst ? .livePreview : .freshTranscription)
            let freshOCR = try await governor.tryAcquire(.freshOCR)
            XCTAssertNil(freshOCR)
            if let freshOCR { await governor.release(freshOCR) }
            if savedFinishesFirst {
                clock.advance(1)
                XCTAssertFalse(preview.cancellation.isCancelled)
                clock.advance(0.5)
                XCTAssertTrue(preview.cancellation.isCancelled)
                let stillJoining = await governor.snapshot()
                XCTAssertTrue(stillJoining.isRunning)
            } else {
                XCTAssertFalse(saved.cancellation.isCancelled)
            }
            await governor.release(savedFinishesFirst ? preview : saved)
            let idle = await governor.snapshot()
            XCTAssertFalse(idle.isRunning)
            await governor.close()
        }
    }

    func testForegroundPreviewRequiresMeasuredHeadroomMainsAndARecentNativeSignal() async throws {
        let mains = QuietGrantClock()
        let (governor, clock, route, saved) = try await foregroundPreviewFixture(reviewOnMains: { mains.now > 0 })
        let onBattery = try await governor.tryAcquireForegroundPreview(requiring: route)
        XCTAssertNil(onBattery)
        if let onBattery { await governor.release(onBattery) }
        mains.advance(1)
        for (app, host) in [(100.0, 25.0), (12.0, 50.0)] {
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10, app: app, host: host))
            let withoutHeadroom = try await governor.tryAcquireForegroundPreview(requiring: route)
            XCTAssertNil(withoutHeadroom)
            if let withoutHeadroom { await governor.release(withoutHeadroom) }
        }
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        let withHeadroom = try await governor.tryAcquireForegroundPreview(requiring: route)
        XCTAssertNotNil(withHeadroom)
        if let withHeadroom { await governor.release(withHeadroom) }
        clock.advance(BackgroundProcessingGovernor.liveSpeechQuietSeconds + 0.1)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        let staleSignal = try await governor.tryAcquireForegroundPreview(requiring: route)
        XCTAssertNil(staleSignal)
        if let staleSignal { await governor.release(staleSignal) }
        await governor.release(saved)
        await governor.close()
    }

    func testForegroundPreviewCancelsForUnsafePressureOrDictationBeforeReleasing() async throws {
        enum Interruption: CaseIterable { case dictation, input, spool, host, unknown, battery, thermal, lowPower, route }
        let mains = QuietGrantClock()
        for interruption in Interruption.allCases {
            let onMainsUntil = mains.now + 1
            let (governor, clock, route, saved) = try await foregroundPreviewFixture(
                reviewOnMains: { mains.now < onMainsUntil }
            )
            let preview = try await governor.tryAcquireForegroundPreview(requiring: route)
            guard let preview else {
                await governor.release(saved)
                await governor.close()
                return XCTFail("Foreground preview fixture did not admit for \(interruption)")
            }
            switch interruption {
            case .dictation: await governor.yieldToDictation()
            case .input: await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 4.9))
            case .spool: await governor.setOriginalSpoolPressure(true)
            case .host: await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10, app: 60, host: 80))
            case .unknown: await governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: .unavailable))
            case .route:
                route.invalidate()
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            case .battery:
                mains.advance(1)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            case .thermal, .lowPower:
                await governor.updateEnvironment(.init(idleSeconds: 10, lowPowerMode: interruption == .lowPower,
                    resourceUsage: cpuSample(cpu: 12, uptime: clock.now), seriousThermalPressure: interruption == .thermal))
            }
            XCTAssertTrue(preview.cancellation.isCancelled, "\(interruption)")
            let replacement = try await governor.tryAcquireForegroundPreview(requiring: route)
            XCTAssertNil(replacement)
            if let replacement { await governor.release(replacement) }
            await governor.release(saved)
            let joining = await governor.snapshot()
            XCTAssertTrue(joining.isRunning)
            await governor.release(preview)
            await governor.close()
        }
    }

    func testForegroundPreviewProtectsInterleavedMicrophoneAndSystemSpeechUntilARouteChanges() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let mic = NativeMutationFence(), system = NativeMutationFence()
        await advanceLocalSpeech(clock, governor: governor, route: mic, source: .microphone)
        await advanceLocalSpeech(clock, governor: governor, route: system, source: .system)
        let request = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        for _ in 0..<30 {
            await advanceLocalSpeech(clock, governor: governor, route: mic, source: .microphone)
            await advanceLocalSpeech(clock, governor: governor, route: system, source: .system)
        }
        await advanceLocalSpeech(clock, governor: governor, route: mic, source: .microphone)
        guard !(await governor.snapshot()).isRunning else {
            await governor.release(try await request.value)
            await governor.close()
            return XCTFail("A qualified microphone cannot lend time to system speech")
        }

        await advanceLocalSpeech(clock, governor: governor, route: system, source: .system)
        guard (await governor.snapshot()).activeKind == .freshTranscription else {
            await governor.close()
            return XCTFail("Both independent local routes should have qualified")
        }
        let saved = try await request.value
        let wrongSource = try await governor.tryAcquireForegroundPreview(requiring: mic, source: .system)
        XCTAssertNil(wrongSource)
        if let wrongSource { await governor.release(wrongSource) }
        let micPreview = try await governor.tryAcquireForegroundPreview(requiring: mic, source: .microphone)
        guard let micPreview else {
            await governor.release(saved)
            await governor.close()
            return XCTFail("Qualified microphone did not get a preview permit")
        }
        await advanceLocalSpeech(clock, governor: governor, route: mic, source: .microphone)
        await advanceLocalSpeech(clock, governor: governor, route: system, source: .system)
        XCTAssertFalse(saved.cancellation.isCancelled)
        XCTAssertFalse(micPreview.cancellation.isCancelled)
        await governor.release(micPreview)

        let systemPreview = try await governor.tryAcquireForegroundPreview(requiring: system, source: .system)
        guard let systemPreview else {
            await governor.release(saved)
            await governor.close()
            return XCTFail("Qualified system did not get a preview permit")
        }
        let replacement = NativeMutationFence()
        await advanceLocalSpeech(clock, governor: governor, route: replacement, source: .system)
        XCTAssertTrue(saved.cancellation.isCancelled)
        XCTAssertTrue(systemPreview.cancellation.isCancelled)
        for route in [system, replacement] {
            let preview = try await governor.tryAcquireForegroundPreview(requiring: route, source: .system)
            XCTAssertNil(preview)
            if let preview { await governor.release(preview) }
        }
        await governor.release(saved)
        await governor.release(systemPreview)
        await governor.close()
    }

    private func advanceLocalSpeech(_ clock: QuietGrantClock, governor: BackgroundProcessingGovernor,
                                    route: NativeMutationFence, source: AudioSource, interval: Double = 0.5) async {
        clock.advance(interval)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        await governor.localPreviewSpeechWindowArrived(requiring: route, source: source)
    }

    func testForegroundPreviewShedsSavedWorkBeforeLiveWhenHostReachesSixtyPercent() async throws {
        let (governor, clock, route, saved) = try await foregroundPreviewFixture(local: true)
        let preview = try await governor.tryAcquireForegroundPreview(requiring: route)
        guard let preview else {
            await governor.release(saved)
            await governor.close()
            return XCTFail("Foreground preview fixture did not admit")
        }
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 5, app: 120, host: 59.9))
        await governor.localPreviewSpeechWindowArrived(requiring: route)
        XCTAssertFalse(saved.cancellation.isCancelled)
        XCTAssertFalse(preview.cancellation.isCancelled)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 5, app: 120, host: 60))
        await governor.localPreviewSpeechWindowArrived(requiring: route)
        XCTAssertTrue(saved.cancellation.isCancelled)
        XCTAssertFalse(preview.cancellation.isCancelled)
        await governor.release(saved)
        XCTAssertFalse(preview.cancellation.isCancelled)
        let remaining = await governor.snapshot()
        XCTAssertEqual(remaining.activeKind, .livePreview)
        await governor.release(preview)
        await governor.close()
    }

    func testForegroundPreviewLocalSignalsDoNotBankAReliefTurnWithoutStartingHeadroom() async throws {
        for (idle, app, host) in [(4.9, 12.0, 25.0), (10.0, 100.0, 25.0), (10.0, 12.0, 55.0)] {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            let route = NativeMutationFence()
            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: idle, app: app, host: host))
            await governor.localPreviewSpeechWindowArrived(requiring: route)
            let saved = Task { try await governor.acquire(.freshTranscription) }
            try await waitForQueue(governor, count: 1)
            for _ in 0..<35 {
                clock.advance(1)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: idle, app: app, host: host))
                await governor.localPreviewSpeechWindowArrived(requiring: route)
            }
            let state = await governor.snapshot()
            guard !state.isRunning else {
                if let permit = try? await saved.value { await governor.release(permit) }
                await governor.close()
                return XCTFail("Ineligible local preview opened a protected saved turn")
            }

            let serialPreview = try await governor.acquire(.livePreview)
            await governor.release(serialPreview)
            for _ in 0..<30 {
                clock.advance(1)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
                await governor.localPreviewSpeechWindowArrived(requiring: route)
            }
            let stillWaiting = await governor.snapshot()
            guard !stillWaiting.isRunning else {
                if let permit = try? await saved.value { await governor.release(permit) }
                await governor.close()
                return XCTFail("Ineligible local signals banked time towards a protected turn")
            }
            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            await governor.localPreviewSpeechWindowArrived(requiring: route)
            guard (await governor.snapshot()).activeKind == .freshTranscription else {
                await governor.close()
                return XCTFail("A full eligible local deferral did not admit saved speech")
            }
            await governor.release(try await saved.value)
            await governor.close()
        }
    }

    func testForegroundPreviewYieldsBothPermitsToAnExplicitWaiter() async throws {
        let (governor, _, route, saved) = try await foregroundPreviewFixture()
        let preview = try await governor.tryAcquireForegroundPreview(requiring: route)
        guard let preview else {
            await governor.release(saved)
            await governor.close()
            return XCTFail("Foreground preview fixture did not admit")
        }
        let manual = Task {
            try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                try await governor.acquire(.freshOCR)
            }
        }
        try await waitForQueue(governor, count: 1)
        XCTAssertTrue(saved.cancellation.isCancelled)
        XCTAssertTrue(preview.cancellation.isCancelled)
        await governor.release(preview)
        let stillJoining = await governor.snapshot()
        XCTAssertEqual(stillJoining.activeKind, .freshTranscription)
        XCTAssertEqual(stillJoining.waitingCount, 1)
        await governor.release(saved)
        await governor.release(try await manual.value)
        await governor.close()
    }

    func testForegroundPreviewLetsGenericPreviewPreemptAndShutdownJoinsBoth() async throws {
        let (governor, _, route, saved) = try await foregroundPreviewFixture()
        let preview = try await governor.tryAcquireForegroundPreview(requiring: route)
        guard let preview else {
            await governor.release(saved)
            await governor.close()
            return XCTFail("Foreground preview fixture did not admit")
        }
        let generic = Task { try await governor.acquire(.livePreview) }
        try await waitForQueue(governor, count: 1)
        XCTAssertTrue(saved.cancellation.isCancelled)
        XCTAssertTrue(preview.cancellation.isCancelled)
        await governor.release(saved)
        let joining = await governor.snapshot()
        XCTAssertEqual(joining.activeKind, .livePreview)
        XCTAssertEqual(joining.waitingCount, 1)
        await governor.release(preview)
        await governor.release(try await generic.value)
        await governor.close()

        let (closingGovernor, _, closingRoute, closingSaved) = try await foregroundPreviewFixture()
        let closingPreview = try await closingGovernor.tryAcquireForegroundPreview(requiring: closingRoute)
        guard let closingPreview else {
            await closingGovernor.release(closingSaved)
            await closingGovernor.close()
            return XCTFail("Foreground preview fixture did not admit")
        }
        let close = Task { await closingGovernor.close() }
        for _ in 0..<100 {
            if closingSaved.cancellation.isCancelled { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(closingSaved.cancellation.isCancelled)
        XCTAssertTrue(closingPreview.cancellation.isCancelled)
        await closingGovernor.release(closingSaved)
        do {
            try await closingGovernor.reopenAfterJoinedClose()
            XCTFail("Close returned while a cancelled preview still held its permit")
        } catch BackgroundProcessingAdmissionError.closeIncomplete {}
        await closingGovernor.release(closingPreview)
        await close.value
        try await closingGovernor.reopenAfterJoinedClose()
    }

    private func foregroundPreviewFixture(local: Bool = false,
                                          reviewOnMains: @escaping @Sendable () -> Bool = { true }) async throws
        -> (BackgroundProcessingGovernor, QuietGrantClock, NativeMutationFence, BackgroundProcessingPermit) {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now },
                                                     reviewOnMains: reviewOnMains)
        let route = NativeMutationFence()
        await advanceNativeSpeech(1, clock: clock, governor: governor, route: route)
        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        if local {
            for _ in 0..<31 {
                await advanceLocalSpeech(clock, governor: governor, route: route, source: .microphone, interval: 1)
            }
        } else {
            await advanceNativeSpeech(31, clock: clock, governor: governor, route: route)
        }
        let snapshot = await governor.snapshot()
        guard snapshot.activeKind == .freshTranscription else {
            await governor.close()
            return try XCTUnwrap(nil, "Protected saved speech fixture did not admit")
        }
        return (governor, clock, route, try await saved.value)
    }

    private func advanceNativeSpeech(_ seconds: Int, clock: QuietGrantClock, continuous: QuietGrantClock? = nil,
                                     governor: BackgroundProcessingGovernor, route: NativeMutationFence,
                                     appCPU: Double = 12, hostCPU: Double = 25) async {
        for _ in 0..<seconds {
            clock.advance(1)
            continuous?.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(continuous?.now ?? clock.now, idle: 10,
                                                                     app: appCPU, host: hostCPU))
            await governor.livePreviewSpeechWindowArrived(requiring: route)
        }
    }

    func testSavedRecordingLetsColdReviewFinishAndRetainsItsCPUCooldown() async throws {
        let clock = QuietGrantClock()
        let events = AutomaticReviewEvents()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now },
                                                     reviewLog: { events.append($0) })
        let pause = BackgroundProcessingEnvironment(idleSeconds: 12, resourceUsage: cpuSample(cpu: 75))
        await governor.updateEnvironment(pause)
        let review = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(review)
        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        clock.advance(11)
        await governor.updateEnvironment(pause)
        XCTAssertFalse(permit.cancellation.isCancelled, "A cold review has time to finish")
        await governor.release(permit)
        let next = await governor.snapshot()
        XCTAssertEqual(next.activeKind, .freshTranscription)
        await governor.release(try await saved.value)
        clock.advance(59)
        let cooling = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(cooling)
        clock.advance(1)
        let resumed = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertEqual(events.values, [.started, .released(elapsedMs: 11_000), .started])
        await governor.release(try XCTUnwrap(resumed))
        await governor.close()
    }

    func testRepeatedSavedRequestsCannotExtendTheReviewDeadline() async throws {
        let clock = QuietGrantClock()
        let events = AutomaticReviewEvents()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now },
                                                     reviewLog: { events.append($0) })
        let quiet = BackgroundProcessingEnvironment(idleSeconds: 600)
        await governor.updateEnvironment(quiet)
        let permit = try await governor.acquire(.localAudioRefinement)
        clock.advance(9)
        let first = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        first.cancel()
        do { _ = try await first.value; XCTFail("Cancelled saved request returned a permit") } catch is CancellationError {}
        clock.advance(2)
        let second = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        clock.advance(3)
        await governor.updateEnvironment(quiet)
        XCTAssertFalse(permit.cancellation.isCancelled)
        clock.advance(1)
        await governor.updateEnvironment(quiet)
        XCTAssertTrue(permit.cancellation.isCancelled)
        XCTAssertEqual(events.values, [.started, .revoked(reason: .timeout, elapsedMs: 15_000)])
        clock.advance(2)
        await governor.setOriginalSpoolPressure(true)
        await governor.release(permit)
        XCTAssertEqual(events.values, [.started, .revoked(reason: .timeout, elapsedMs: 15_000),
                                       .released(elapsedMs: 17_000)])
        await governor.release(try await second.value)
        await governor.close()
    }

    func testSavedRecordingArrivingAfterReviewBudgetRevokesImmediately() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let permit = try await governor.acquire(.localAudioRefinement)
        clock.advance(16)
        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.release(try await saved.value)
        await governor.close()
    }

    func testLostQuietTurnCanFinishOneSlowReviewAfterServingFreshSpeech() async throws {
        enum Change: CaseIterable {
            case uninterrupted, live, user, macOS, unplug, pressure, lowPower, dictation
            case freshCancelled, expired, sleep, noMainsAtStart, hostBusy, spool, processNow
            case staleRelease, wrongPermit, waiterLeaves
        }
        for change in Change.allCases {
            let clock = QuietGrantClock()
            let grant = ConsumableBackgroundGrant()
            let unplugged = BackgroundProcessingCancellation()
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now },
                reviewSampleTime: { clock.now + (change == .sleep && clock.now > 20 ? 3_600 : 0) },
                reviewOnMains: { !unplugged.isCancelled })
            let lowPower = change == .lowPower
            func sample(idle: Double = 600, host: Double = 25) -> BackgroundProcessingEnvironment {
                quietReviewEnvironment(clock.now, idle: idle, host: host, lowPower: lowPower)
            }
            clock.advance(1)
            await governor.updateEnvironment(sample())
            let ordinary = try await governor.acquire(.localAudioRefinement)
            clock.advance(10)
            let saved = Task { try await governor.acquire(.freshTranscription) }
            try await waitForQueue(governor, count: 1)
            clock.advance(5)
            await governor.updateEnvironment(sample())
            XCTAssertTrue(ordinary.cancellation.isCancelled)
            await governor.release(ordinary)
            let speech = try await saved.value
            clock.advance(1)
            if change == .wrongPermit {
                await governor.noteFreshTranscriptionCommitted(.init(id: speech.id, threadCount: 1))
            } else if change != .staleRelease {
                await governor.noteFreshTranscriptionCommitted(speech)
            }
            if change == .freshCancelled { speech.cancellation.cancel() }
            await governor.release(speech)
            clock.advance(change == .expired ? 301 : 15)
            grant.grant()
            if change == .noMainsAtStart { unplugged.cancel() }
            await governor.updateEnvironment(sample())
            let turn = try await governor.tryAcquire(.localAudioRefinement)
            let retry = try XCTUnwrap(turn, "\(change)")
            clock.advance(10)
            let next = Task { try await governor.acquire(.freshTranscription) }
            try await waitForQueue(governor, count: 1)
            clock.advance(40)
            await governor.updateEnvironment(sample())
            let normal = [Change.freshCancelled, .staleRelease, .wrongPermit, .expired, .sleep, .noMainsAtStart].contains(change)
            XCTAssertEqual(retry.cancellation.isCancelled, normal, "\(change)")
            let ready = await governor.canVouchForShortReview(retry)
            XCTAssertFalse(ready, "A slow result never authorises a short pause")
            switch change {
            case .uninterrupted, .lowPower, .waiterLeaves:
                if change == .waiterLeaves {
                    next.cancel()
                    _ = try? await next.value
                }
                clock.advance(10)
                await governor.updateEnvironment(sample())
            case .user: await governor.updateEnvironment(sample(idle: 0))
            case .live: await governor.livePreviewSpeechWindowArrived()
            case .macOS:
                grant.finish(deferred: true)
                await governor.updateEnvironment(sample())
            case .unplug:
                unplugged.cancel()
                await governor.updateEnvironment(sample())
            case .dictation: await governor.yieldToDictation()
            case .processNow: await governor.setProcessNow(true)
            case .pressure: await governor.updateEnvironment(.init(idleSeconds: 600,
                pressureAllowsProcessing: false, memoryUnderPressure: true))
            case .spool: await governor.setOriginalSpoolPressure(true)
            case .hostBusy: await governor.updateEnvironment(sample(host: 99))
            case .expired, .sleep, .freshCancelled, .staleRelease, .wrongPermit, .noMainsAtStart: break
            }
            XCTAssertTrue(retry.cancellation.isCancelled, "\(change)")
            if change == .uninterrupted {
                await governor.release(retry)
                let another = try await next.value
                await governor.noteFreshTranscriptionCommitted(another)
                await governor.release(another)
                clock.advance(15)
                grant.grant()
                await governor.updateEnvironment(sample())
                let regular = try await governor.tryAcquire(.localAudioRefinement)
                let third = try XCTUnwrap(regular)
                let waiting = Task { try await governor.acquire(.freshTranscription) }
                try await waitForQueue(governor, count: 1)
                clock.advance(15)
                await governor.updateEnvironment(sample())
                XCTAssertTrue(third.cancellation.isCancelled, "Recovery must not buy a second long turn")
                await governor.release(third)
                await governor.release(try await waiting.value)
            } else {
                next.cancel()
                _ = try? await next.value
                await governor.release(retry)
            }
            await governor.close()
        }
    }


    func testQuietRecoveryRejectsLateResultsWithoutASamplerTick() async throws {
        let database = DatabaseManager()
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))

        for sleep in [false, true] {
            let start = Date(timeIntervalSince1970: 1_767_225_600)
            let path = "audio/2026/01/01/batch_1767225600000_microphone_\(UUID()).m4a"
            _ = try await queries.insertTranscription(sessionID: nil, text: "Keep this original draft.",
                startTime: start, endTime: start.addingTimeInterval(2), source: .microphone, confidence: nil,
                words: [], audioPath: path, batchAudioPath: path)
            let original = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
            let recording = try XCTUnwrap(original)

            let awake = QuietGrantClock(), asleep = QuietGrantClock()
            let grant = ConsumableBackgroundGrant()
            let events = AutomaticReviewEvents()
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { awake.now },
                reviewSampleTime: { awake.now + asleep.now }, reviewLog: { events.append($0) })
            awake.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(awake.now, lowPower: true))
            let ordinary = try await governor.acquire(.localAudioRefinement)
            let firstFresh = Task { try await governor.acquire(.freshTranscription) }
            defer { firstFresh.cancel() }
            try await waitForQueue(governor, count: 1)
            awake.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(awake.now, lowPower: true))
            XCTAssertTrue(ordinary.cancellation.isCancelled)
            await governor.release(ordinary)
            let saved = try await firstFresh.value
            await governor.noteFreshTranscriptionCommitted(saved)
            await governor.release(saved)

            awake.advance(15)
            grant.grant()
            await governor.updateEnvironment(quietReviewEnvironment(awake.now, lowPower: true))
            let offer = try await governor.tryAcquire(.localAudioRefinement)
            let retry = try XCTUnwrap(offer)
            let contextPermit = await governor.idleLowPowerContextPermitID(retry)
            XCTAssertEqual(contextPermit, retry.id)
            await governor.noteAutomaticReviewSubmitted(retry)

            awake.advance(10)
            let nextFresh = Task { try await governor.acquire(.freshTranscription) }
            defer { nextFresh.cancel() }
            try await waitForQueue(governor, count: 1)
            awake.advance(16)
            await governor.updateEnvironment(quietReviewEnvironment(awake.now, lowPower: true))
            XCTAssertFalse(retry.cancellation.isCancelled, "The quiet retry can continue at 26 seconds")

            let deadlineClock = sleep ? asleep : awake
            deadlineClock.advance(33)
            XCTAssertFalse(retry.cancellation.isCancelled)
            deadlineClock.advance(1)
            // SQLite is the first work to resume at the deadline. The governor has not sampled again.
            let committed = try await BackgroundProcessingContext.$permit.withValue(retry) {
                try await queries.markWordingReviewed(batchAudioPath: path, expected: recording,
                    mediaIsCurrent: { true })
            }
            XCTAssertFalse(committed, "An expired quiet retry cannot publish a review")
            XCTAssertTrue(retry.cancellation.isCancelled)
            let after = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
            XCTAssertEqual(after, recording)
            let held = await governor.snapshot()
            XCTAssertEqual(held.activeKind, .localAudioRefinement)
            XCTAssertEqual(held.waitingCount, 1, "The native slot remains owned until release")

            let rest = await governor.finishAutomaticReview(retry)
            XCTAssertEqual(rest, .seconds(15))
            let elapsed = sleep ? 26_000 : 60_000
            XCTAssertEqual(Array(events.values.suffix(2)),
                [.revoked(reason: .timeout, elapsedMs: elapsed), .released(elapsedMs: elapsed)])
            await governor.release(try await nextFresh.value)
            await governor.close()
        }
    }

    func testOnlyAnUnusedQuietRetrySurvivesAnEmptyScan() async throws {
        enum Scan: CaseIterable { case empty, preparationFailure, noLookup, submitted, heldPastBudget, callerCancelled, speechResumed }
        for scan in Scan.allCases {
            let clock = QuietGrantClock()
            let grant = ConsumableBackgroundGrant()
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now },
                reviewSampleTime: { clock.now }, reviewOnMains: { true })
            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now))
            let initial = try await governor.acquire(.localAudioRefinement)
            let fresh = Task { try await governor.acquire(.freshTranscription) }
            try await waitForQueue(governor, count: 1)
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now))
            XCTAssertTrue(initial.cancellation.isCancelled)
            await governor.noteAutomaticReviewSubmitted(initial)
            await governor.release(initial)
            let saved = try await fresh.value
            await governor.noteFreshTranscriptionCommitted(saved)
            await governor.release(saved)

            clock.advance(15)
            grant.grant()
            await governor.updateEnvironment(quietReviewEnvironment(clock.now))
            let lookup = try await governor.tryAcquire(.localAudioRefinement)
            let empty = try XCTUnwrap(lookup)
            if scan != .noLookup { await governor.noteAutomaticReviewLookup(empty, empty: true) }
            switch scan {
            case .noLookup: break
            case .preparationFailure:
                await governor.noteAutomaticReviewLookup(empty, empty: false)
                await governor.noteAutomaticReviewLookup(empty, empty: true)
            case .empty:
                await governor.noteAutomaticReviewSubmitted(.init(id: empty.id, threadCount: 1))
            case .submitted:
                await governor.noteAutomaticReviewSubmitted(empty)
            case .heldPastBudget:
                clock.advance(15)
            case .callerCancelled:
                empty.cancellation.cancel()
            case .speechResumed:
                await governor.livePreviewSpeechWindowArrived()
            }
            _ = await governor.finishAutomaticReview(empty)

            clock.advance(15)
            // Let the idle observer close any expired 20-second grant
            // before simulating the next macOS wake.
            await governor.updateEnvironment(quietReviewEnvironment(clock.now))
            grant.grant()
            let next = try await governor.tryAcquire(.localAudioRefinement)
            let retry = try XCTUnwrap(next, "\(scan)")
            let waiter = Task { try await governor.acquire(.freshTranscription) }
            try await waitForQueue(governor, count: 1)
            clock.advance(52)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now))
            XCTAssertEqual(retry.cancellation.isCancelled, scan != .empty, "\(scan)")
            await governor.noteAutomaticReviewSubmitted(retry)
            await governor.release(retry)
            await governor.release(try await waiter.value)
            await governor.close()
        }
    }

    func testTurningOnProcessNowDuringReviewKeepsPressureProtection() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 6))
        let permit = try await governor.acquire(.localAudioRefinement)
        await governor.setProcessNow(true)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        XCTAssertFalse(permit.cancellation.isCancelled)
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.close()
    }

    func testProcessNowReviewStillYieldsToWaitingSavedAudio() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.setProcessNow(true)
        let permit = try await governor.acquire(.localAudioRefinement)
        let saved = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        clock.advance(14)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: .unavailable))
        XCTAssertFalse(permit.cancellation.isCancelled, "Process Now still bypasses soft admission limits")
        clock.advance(1)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: .unavailable))
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.release(try await saved.value)
        await governor.close()
    }

    func testShortPauseReviewCrossesQuietBoundaryWithoutBorrowingAGrant() async throws {
        let scheduler = ConsumableBackgroundGrant()
        scheduler.finish(deferred: true)
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 299, systemAllowsProcessing: false))
        let permit = try await governor.acquire(.localAudioRefinement)
        clock.advance(1)
        await governor.updateEnvironment(.init(idleSeconds: 300, systemAllowsProcessing: false))
        XCTAssertFalse(permit.cancellation.isCancelled)
        scheduler.grant()
        clock.advance(14)
        await governor.updateEnvironment(.init(idleSeconds: 314))
        XCTAssertTrue(permit.cancellation.isCancelled, "A new grant cannot extend a short-pause turn")
        await governor.release(permit)
        XCTAssertTrue(scheduler.allowsProcessing, "The short-pause turn did not use the new grant")
        scheduler.finish(deferred: true)
        clock.advance(15)
        await governor.updateEnvironment(.init(idleSeconds: 329, systemAllowsProcessing: false))
        let blocked = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(blocked)
        scheduler.grant()
        await governor.updateEnvironment(.init(idleSeconds: 329))
        let resumed = try await governor.tryAcquire(.localAudioRefinement)
        await governor.release(try XCTUnwrap(resumed))
        await governor.close()
    }

    func testRepeatedSubmittedShortReviewTimeoutsPreserveOrdinaryRestAndAllowAQuietGrantOrProcessNow() async throws {
        for processNow in [false, true] {
            let clock = QuietGrantClock()
            let grant = ConsumableBackgroundGrant()
            grant.finish(deferred: true)
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
            _ = try await timeOutSubmittedShortReview(governor, clock: clock)
            clock.advance(15)
            _ = try await timeOutSubmittedShortReview(governor, clock: clock)

            clock.advance(14)
            grant.grant()
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 300))
            let coolingDown = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(coolingDown, "A quiet grant still respects the ordinary rest")

            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            let shortPause = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(shortPause, "Two submitted timeouts defer short pauses beyond the ordinary rest")

            if processNow {
                await governor.setProcessNow(true)
            } else {
                grant.finish(deferred: true)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 300))
                let noGrant = try await governor.tryAcquire(.localAudioRefinement)
                XCTAssertNil(noGrant, "Five minutes of idle time still requires a macOS grant")
                grant.grant()
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 300))
            }
            let admitted = try await governor.tryAcquire(.localAudioRefinement)
            await governor.release(try XCTUnwrap(admitted, processNow ? "Process Now" : "300-second quiet grant"))
            await governor.close()
        }
    }

    func testShortReviewProbeReturnsAfterFiveContinuousMinutesWithoutASuccess() async throws {
        let clock = QuietGrantClock()
        let continuousTime = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                     monotonicNow: { clock.now },
                                                     reviewSampleTime: { clock.now + continuousTime.now })
        _ = try await timeOutSubmittedShortReview(governor, clock: clock)
        clock.advance(15)
        _ = try await timeOutSubmittedShortReview(governor, clock: clock)

        clock.advance(15)
        continuousTime.advance(284)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now + continuousTime.now, idle: 10))
        let stillDeferred = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(stillDeferred, "A short probe still waits 299 continuous seconds after the second timeout")

        continuousTime.advance(1)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now + continuousTime.now, idle: 10))
        let probe = try await governor.tryAcquire(.localAudioRefinement)
        await governor.release(try XCTUnwrap(probe, "The probe can run after 300 continuous seconds"))
        await governor.close()
    }

    func testTimeoutClockUsesTheFirstRevocationEvenWhenTheWorkerJoinsLate() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                     monotonicNow: { clock.now })
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        let admission = try await governor.tryAcquire(.localAudioRefinement)
        let first = try XCTUnwrap(admission)
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        XCTAssertTrue(first.cancellation.isCancelled)
        clock.advance(280)
        await governor.noteAutomaticReviewSubmitted(first)
        _ = await governor.finishAutomaticReview(first)
        clock.advance(15)
        _ = try await timeOutSubmittedShortReview(governor, clock: clock)
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        let allowed = try await governor.tryAcquire(.localAudioRefinement)
        await governor.release(try XCTUnwrap(allowed))
        await governor.close()
    }

    func testSubmittedShortReviewTimeoutsOutsideFiveMinutesDoNotDeferShortPauses() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                     monotonicNow: { clock.now })
        _ = try await timeOutSubmittedShortReview(governor, clock: clock)
        clock.advance(286)
        _ = try await timeOutSubmittedShortReview(governor, clock: clock)

        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        let admitted = try await governor.tryAcquire(.localAudioRefinement)
        await governor.release(try XCTUnwrap(admitted, "The first timeout was 301 seconds before the second"))
        await governor.close()
    }

    func testQuickSubmittedRecentReviewClearsShortTimeoutHistory() async throws {
        for submitted in [false, true] {
            let clock = QuietGrantClock()
            let grant = ConsumableBackgroundGrant()
            let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
            _ = try await timeOutSubmittedShortReview(governor, clock: clock)
            clock.advance(15)
            _ = try await timeOutSubmittedShortReview(governor, clock: clock)

            clock.advance(15)
            grant.grant()
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 300))
            let quiet = try await governor.tryAcquire(.localAudioRefinement)
            let permit = try XCTUnwrap(quiet)
            clock.advance(2)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 302))
            XCTAssertFalse(permit.cancellation.isCancelled)
            if submitted { await governor.noteAutomaticReviewSubmitted(permit) }
            await governor.noteRecentReviewCommitted(permit)
            let rest = await governor.finishAutomaticReview(permit, reservingHistory: true)
            XCTAssertEqual(rest, .seconds(15))

            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            let probe = try await governor.tryAcquire(.localAudioRefinement)
            if submitted {
                await governor.release(try XCTUnwrap(probe, "A submitted, committed quick check restores short pauses"))
                clock.advance(15)
                _ = try await timeOutSubmittedShortReview(governor, clock: clock)
                clock.advance(15)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
                let afterOneTimeout = try await governor.tryAcquire(.localAudioRefinement)
                await governor.release(try XCTUnwrap(afterOneTimeout, "A success clears both earlier timeouts"))
            } else {
                XCTAssertNil(probe, "A check without a native submission cannot clear timeout history")
                if let probe { await governor.release(probe) }
            }
            await governor.close()
        }
    }

    func testWarmUpInputCallerCancellationAndStaleReportsDoNotCountAsSubmittedShortTimeouts() async throws {
        enum Outcome: CaseIterable { case warmUpOnly, renewedInput, callerCancelled, staleReports }
        for outcome in Outcome.allCases {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                         monotonicNow: { clock.now })
            let oldPermit = try await timeOutSubmittedShortReview(governor, clock: clock)
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            let next = try await governor.tryAcquire(.localAudioRefinement)
            let permit = try XCTUnwrap(next, "One submitted timeout leaves the next short pause available")
            clock.advance(3)
            switch outcome {
            case .warmUpOnly: break
            case .renewedInput:
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 0))
            case .callerCancelled:
                permit.cancellation.cancel()
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            case .staleReports: break
            }
            clock.advance(12)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            XCTAssertTrue(permit.cancellation.isCancelled, "\(outcome)")
            switch outcome {
            case .warmUpOnly: break
            case .renewedInput, .callerCancelled:
                await governor.noteAutomaticReviewSubmitted(permit)
                await governor.noteRecentReviewCommitted(permit)
            case .staleReports:
                await governor.noteAutomaticReviewSubmitted(oldPermit)
                let wrongPermit = BackgroundProcessingPermit(id: permit.id, threadCount: permit.threadCount)
                await governor.noteAutomaticReviewSubmitted(wrongPermit)
            }
            _ = await governor.finishAutomaticReview(permit)

            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
            let admitted = try await governor.tryAcquire(.localAudioRefinement)
            await governor.release(try XCTUnwrap(admitted, "\(outcome) must leave short pauses available"))
            await governor.close()
        }
    }

    func testMissedRetryTracksOnlyTwoPassesForOneStandaloneOwner() {
        let origin = ContinuousClock.now
        let owner = LocalReviewAuthority(.standalone)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let different = BackgroundProcessingPermit(id: permit.id, threadCount: 1)
        XCTAssertTrue(owner.begin(permit))
        func remember(_ lane: AudioReviewPriority.Lane) {
            owner.recordMissedCheck(lane, permit: permit, committed: false, shortDeadline: true, now: origin)
        }
        remember(.recentContext)
        owner.recordMissedCheck(.missedQuality, permit: different, committed: false, shortDeadline: true)
        XCTAssertNil(owner.missedRetry(for: permit, now: origin))
        remember(.missedQuality)
        remember(.missedContext)
        remember(.missedContext)
        XCTAssertEqual(owner.missedRetry(for: permit, now: origin), .missedQuality)
        XCTAssertNil(owner.missedRetry(for: different, now: origin))
        owner.recordMissedCheck(.missedQuality, permit: permit, committed: false, shortDeadline: false, now: origin)
        XCTAssertEqual(owner.missedRetry(for: permit, now: origin), .missedContext)
        owner.recordMissedCheck(.missedContext, permit: permit, committed: true, shortDeadline: false, now: origin)
        XCTAssertEqual(owner.missedRetry(for: permit, now: origin), .missedQuality)
        owner.finish(permit)
        XCTAssertNil(owner.missedRetry(for: permit, now: origin))
        let next = BackgroundProcessingPermit(threadCount: 1)
        XCTAssertTrue(owner.begin(next))
        XCTAssertEqual(owner.missedRetry(for: next, now: origin.advanced(by: .seconds(1799))), .missedQuality)
        XCTAssertNil(owner.missedRetry(for: next, now: origin.advanced(by: .seconds(1800))))
        owner.recordMissedCheck(.missedQuality, permit: next, committed: false, shortDeadline: true)
        owner.recordMissedCheck(.missedQuality, permit: next, committed: false, shortDeadline: false, retrySubmitted: true)
        XCTAssertNil(owner.missedRetry(for: next), "A failed but submitted retry must not monopolise future grants")
        owner.recordMissedCheck(.missedQuality, permit: next, committed: false, shortDeadline: true)
        owner.retire()
        XCTAssertNil(owner.missedRetry(for: next))

        let paired = LocalReviewAuthority(.recoveryOnly)
        let other = BackgroundProcessingPermit(threadCount: 1)
        XCTAssertTrue(paired.begin(other))
        paired.recordMissedCheck(.missedQuality, permit: other, committed: false, shortDeadline: true)
        XCTAssertNil(paired.missedRetry(for: other))
        paired.retire()
    }

    func testShortReviewRecoveryWaitsForRestAndIdleThenLetsFiftySecondReviewFinish() async throws {
        let clock = QuietGrantClock()
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
        try await deferSubmittedShortReviews(governor, clock: clock)
        grant.finish(deferred: true)

        clock.advance(14)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
        let resting = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(resting, "Recovery keeps the ordinary rest")
        clock.advance(1)
        for idle in [10.0, 59.0] {
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: idle))
            let tooSoon = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(tooSoon, "Recovery waits for sixty seconds of input idle")
        }
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
        let admission = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(admission, "Healthy idle can admit recovery without a macOS grant")
        XCTAssertEqual(permit.threadCount, 1)
        await governor.noteAutomaticReviewSubmitted(permit)

        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 75))
        XCTAssertFalse(permit.cancellation.isCancelled)
        clock.advance(35)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 110))
        XCTAssertFalse(permit.cancellation.isCancelled)
        let timely = await governor.canVouchForShortReview(permit)
        XCTAssertFalse(timely, "A long result cannot prove the short-turn speed")
        await governor.noteRecentReviewCommitted(permit)
        let rest = await governor.finishAutomaticReview(permit)
        XCTAssertEqual(rest, .seconds(15))
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 125))
        let consumed = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(consumed, "The long success uses the one recovery")
        await governor.close()
    }

    func testShortReviewRecoveryRequiresCurrentHeadroomMainsAndNoPressure() async throws {
        enum Block: CaseIterable {
            case battery, lowPower, heat, hardPressure, spool, appLoad, hostLoad, stale, missing
        }
        for block in Block.allCases {
            let clock = QuietGrantClock()
            let unplugged = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                         monotonicNow: { clock.now },
                                                         reviewOnMains: { unplugged.now == 0 })
            try await deferSubmittedShortReviews(governor, clock: clock)
            clock.advance(15)
            if block == .battery { unplugged.advance(1) }
            if block == .spool { await governor.setOriginalSpoolPressure(true) }
            let sample = block == .missing ? ResourceUsageSnapshot.unavailable :
                cpuSample(cpu: block == .appLoad ? 20 : 12, system: block == .hostLoad ? 50 : 25,
                          uptime: clock.now - (block == .stale ? 4 : 0))
            await governor.updateEnvironment(.init(idleSeconds: 60, lowPowerMode: block == .lowPower,
                                                   pressureAllowsProcessing: block != .hardPressure,
                                                   resourceUsage: sample, heldBackByHeat: block == .heat))
            let blocked = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(blocked, "\(block) must block recovery")
            if block == .battery { unplugged.advance(-1) }
            if block == .spool { await governor.setOriginalSpoolPressure(false) }
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
            let ready = try await governor.tryAcquire(.localAudioRefinement)
            await governor.release(try XCTUnwrap(ready, "Denied probes cannot consume recovery"))
            await governor.close()
        }
    }

    func testShortReviewRecoveryOnlyStartsWithTheFullMinuteLeftInTheDeferral() async throws {
        for elapsed in [240.0, 241.0] {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                         monotonicNow: { clock.now })
            try await deferSubmittedShortReviews(governor, clock: clock)
            clock.advance(elapsed)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
            let admission = try await governor.tryAcquire(.localAudioRefinement)
            if elapsed == 240 {
                let permit = try XCTUnwrap(admission)
                clock.advance(60)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 120))
                XCTAssertTrue(permit.cancellation.isCancelled)
                await governor.release(permit)
            } else {
                XCTAssertNil(admission)
                clock.advance(300 - elapsed)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 119))
                let probe = try await governor.tryAcquire(.localAudioRefinement)
                let ordinary = try XCTUnwrap(probe, "The ordinary short turn returns when deferral ends")
                clock.advance(15)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 134))
                XCTAssertTrue(ordinary.cancellation.isCancelled)
                await governor.release(ordinary)
            }
            await governor.close()
        }
    }

    func testShortReviewRecoveryFinishesWithOverdueBacklogButReleasesToIt() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                    monotonicNow: { clock.now })
        try await deferSubmittedShortReviews(governor, clock: clock)
        // The first-pass worker queues the next saved batch even during its 30 s rest.
        let first = try await governor.acquire(.overdueTranscription)
        await governor.release(first)
        let backlog = Task { try await governor.acquire(.overdueTranscription) }
        defer { backlog.cancel() }
        try await waitForQueue(governor, count: 1)
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 65))
        let offer = try await governor.tryAcquire(.localAudioRefinement)
        let recovery = try XCTUnwrap(offer, "An old batch in its pacing rest cannot monopolise the queue")
        await governor.noteAutomaticReviewSubmitted(recovery)
        clock.advance(50)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 115))
        XCTAssertFalse(recovery.cancellation.isCancelled)
        let rest = await governor.finishAutomaticReview(recovery)
        XCTAssertEqual(rest, .seconds(15))
        let next = await governor.snapshot()
        XCTAssertEqual(next.activeKind, .overdueTranscription)
        XCTAssertEqual(next.waitingCount, 0)
        if next.activeKind == .overdueTranscription {
            let permit = try await backlog.value
            await governor.release(permit)
        }
        await governor.close()
    }

    func testShortReviewRecoveryWaitsBehindQueuedFirstPassEvenDuringItsPacingRest() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                     monotonicNow: { clock.now })
        try await deferSubmittedShortReviews(governor, clock: clock)
        let first = try await governor.acquire(.recentTranscription)
        await governor.release(first)
        let waiting = Task { try await governor.acquire(.recentTranscription) }
        try await waitForQueue(governor, count: 1)
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
        let blocked = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(blocked)
        waiting.cancel()
        do { _ = try await waiting.value; XCTFail("The first pass is still resting") } catch is CancellationError {}
        let recovery = try await governor.tryAcquire(.localAudioRefinement)
        await governor.release(try XCTUnwrap(recovery, "Pending priority work did not consume the recovery"))
        await governor.close()
    }

    func testShortReviewRecoveryWaitsBehindFreshOCRAlreadyInTheQueue() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                     monotonicNow: { clock.now })
        try await deferSubmittedShortReviews(governor, clock: clock)
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
        for _ in 0..<2 {
            let ocr = try await governor.acquire(.freshOCR)
            await governor.release(ocr)
        }
        let held = try await governor.acquire(.freshOCR)
        let review = Task { try await governor.acquire(.localAudioRefinement) }
        defer { review.cancel() }
        try await waitForQueue(governor, count: 1)
        let freshOCR = Task { try await governor.acquire(.freshOCR) }
        defer { freshOCR.cancel() }
        try await waitForQueue(governor, count: 2)
        await governor.release(held)

        let next = await governor.snapshot()
        XCTAssertEqual(next.activeKind, .freshOCR, "Queued fresh OCR stays ahead of a recovery that has not started")
        if next.activeKind == .freshOCR {
            let ocr = try await freshOCR.value
            await governor.release(ocr)
        }
        let afterOCR = await governor.snapshot()
        XCTAssertEqual(afterOCR.activeKind, .localAudioRefinement)
        if afterOCR.activeKind == .localAudioRefinement {
            let recovery = try await review.value
            await governor.release(recovery)
        }
        await governor.close()
    }

    func testFreshOCRWaitsForAdmittedShortReviewRecoveryWithinItsOriginalBudget() async throws {
        for completed in [true, false] {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                         monotonicNow: { clock.now })
            try await deferSubmittedShortReviews(governor, clock: clock)
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
            let offer = try await governor.tryAcquire(.localAudioRefinement)
            let recovery = try XCTUnwrap(offer)

            let freshOCR = Task { try await governor.acquire(.freshOCR) }
            defer { freshOCR.cancel() }
            try await waitForQueue(governor, count: 1)
            XCTAssertFalse(recovery.cancellation.isCancelled, "Fresh OCR must leave the admitted review time to submit")
            await governor.noteAutomaticReviewSubmitted(recovery)

            let elapsed = completed ? 23.0 : 29.0
            clock.advance(elapsed)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60 + elapsed))
            XCTAssertFalse(recovery.cancellation.isCancelled, "A later resource sample must let recovery continue")
            let waiting = await governor.snapshot()
            XCTAssertEqual(waiting.activeKind, .localAudioRefinement)
            XCTAssertEqual(waiting.waitingCount, 1)
            if completed {
                await governor.noteDurableReviewCommitted(recovery)
            } else {
                clock.advance(1)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 90))
                XCTAssertTrue(recovery.cancellation.isCancelled, "Return the slot while a new frame is still current")
            }
            _ = await governor.finishAutomaticReview(recovery)

            let next = await governor.snapshot()
            XCTAssertEqual(next.activeKind, .freshOCR)
            XCTAssertEqual(next.waitingCount, 0)
            if next.activeKind == .freshOCR {
                let ocr = try await freshOCR.value
                await governor.release(ocr)
            }
            await governor.close()
        }
    }

    func testShortReviewRecoveryFencesNativeAndSQLiteChecksAcrossSleepWithoutASamplerTick() async throws {
        let awake = QuietGrantClock(), asleep = QuietGrantClock()
        let events = AutomaticReviewEvents()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
            monotonicNow: { awake.now }, reviewSampleTime: { awake.now + asleep.now },
            reviewLog: { events.append($0) })
        try await deferSubmittedShortReviews(governor, clock: awake)
        awake.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(awake.now, idle: 60))
        let offer = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(offer)
        await governor.noteAutomaticReviewSubmitted(permit)
        awake.advance(4)
        XCTAssertFalse(permit.cancellation.isCancelled)
        asleep.advance(57)
        // Neither a resumed task nor a resumed SQLite writer can assume the sampler ran first.
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        XCTAssertTrue(events.values.contains(.revoked(reason: .timeout, elapsedMs: 4_000)))
        await governor.close()
    }

    func testShortReviewRecoverySurvivesItsOwnAppCPUThenExpiresAtSixtySeconds() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                     monotonicNow: { clock.now })
        try await deferSubmittedShortReviews(governor, clock: clock)
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
        let admission = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(admission)
        await governor.noteAutomaticReviewSubmitted(permit)
        clock.advance(59)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 119, app: 70, host: 55))
        XCTAssertFalse(permit.cancellation.isCancelled, "App CPU alone does not revoke its bounded turn")
        clock.advance(1)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 120, app: 70))
        XCTAssertTrue(permit.cancellation.isCancelled, "The deadline applies without a waiting first pass")
        _ = await governor.finishAutomaticReview(permit)
        for elapsed in 1...60 {
            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 120 + Double(elapsed)))
        }
        let retry = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(retry, "A timeout cannot rearm recovery")
        await governor.close()
    }

    func testShortReviewRecoveryImmediatelyYieldsToNewWorkAndUnsafeConditions() async throws {
        enum Interruption: CaseIterable {
            case quietPreview, live, dictation, fresh, explicitOCR, recent, urgent, manual, input, heat, battery
            case lowPower, hardPressure, spool, hostPressure, stale, missing
        }
        for interruption in Interruption.allCases {
            let clock = QuietGrantClock()
            let unplugged = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                         monotonicNow: { clock.now },
                                                         reviewOnMains: { unplugged.now == 0 })
            try await deferSubmittedShortReviews(governor, clock: clock)
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
            let admission = try await governor.tryAcquire(.localAudioRefinement)
            let permit = try XCTUnwrap(admission)
            let queued: Task<BackgroundProcessingPermit, Error>?
            clock.advance(1)
            switch interruption {
            case .fresh: queued = Task { try await governor.acquire(.freshTranscription) }
            case .explicitOCR: queued = Task {
                try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                    try await governor.acquire(.freshOCR)
                }
            }
            case .recent: queued = Task { try await governor.acquire(.recentTranscription) }
            case .urgent: queued = Task { try await governor.acquire(.conversationOverlap) }
            case .manual: queued = Task {
                try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                    try await governor.acquire(.refinement)
                }
            }
            default: queued = nil
            }
            if let queued {
                try await waitForQueue(governor, count: 1)
                queued.cancel()
                do { _ = try await queued.value; XCTFail("Recovery still owns the slot") } catch is CancellationError {}
            } else {
                if interruption == .battery { unplugged.advance(1) }
                if interruption == .quietPreview {
                    let quiet = try await governor.tryAcquireQuietPreview()
                    XCTAssertNil(quiet)
                    XCTAssertFalse(permit.cancellation.isCancelled, "Unconfirmed speech cannot revoke recovery")
                    await governor.livePreviewSpeechWindowArrived()
                }
                if interruption == .live { await governor.livePreviewSpeechWindowArrived() }
                if interruption == .dictation { await governor.yieldToDictation() }
                if interruption == .spool { await governor.setOriginalSpoolPressure(true) }
                let sample = interruption == .missing ? nil :
                    cpuSample(cpu: 12, system: interruption == .hostPressure ? 90 : 25,
                              uptime: clock.now - (interruption == .stale ? 4 : 0))
                await governor.updateEnvironment(.init(idleSeconds: interruption == .input ? 0 : 61,
                                                       lowPowerMode: interruption == .lowPower,
                                                       pressureAllowsProcessing: interruption != .hardPressure,
                                                       resourceUsage: sample, heldBackByHeat: interruption == .heat))
            }
            XCTAssertTrue(permit.cancellation.isCancelled, "\(interruption) must revoke recovery immediately")
            await governor.release(permit)
            if interruption == .battery { unplugged.advance(-1) }
            if interruption == .spool { await governor.setOriginalSpoolPressure(false) }
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 76))
            let retry = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(retry, "Cancellation must not rearm recovery")
            await governor.close()
        }
    }

    func testCommittedRecoveryCanEarnOneBoundedFollowUpAtEitherDurationBoundary() async throws {
        enum FollowUpEnd: CaseIterable { case deadline, committed, quickRecent, firstPass }
        for end in FollowUpEnd.allCases {
            let duration = end == .deadline ? 15.0 : 30.0
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                monotonicNow: { clock.now }, reviewSampleTime: { clock.now }, reviewOnMains: { true })
            let owner = LocalReviewAuthority(.standalone)
            try await deferSubmittedShortReviews(governor, clock: clock)
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
            let first = try await beginOwnedReview(owner, governor: governor)
            await governor.noteAutomaticReviewSubmitted(first)
            clock.advance(duration)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60 + duration))
            await governor.noteDurableReviewCommitted(first)
            owner.finish(first)
            let rest = await governor.finishAutomaticReview(first)
            XCTAssertEqual(rest, .seconds(15))

            clock.advance(14)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 74 + duration))
            try await assertOwnedReviewBlocked(owner, governor: governor, "Follow-up must wait for the full rest")
            clock.advance(1)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 75 + duration))
            let followUp = try await beginOwnedReview(owner, governor: governor)
            XCTAssertEqual(followUp.threadCount, 1)
            await governor.noteAutomaticReviewSubmitted(followUp)
            var firstPass: Task<BackgroundProcessingPermit, Error>?
            switch end {
            case .deadline:
                clock.advance(29)
                XCTAssertFalse(followUp.cancellation.isCancelled)
                clock.advance(1)
                XCTAssertTrue(followUp.cancellation.isCancelled, "The follow-up expires without another sampler tick")
            case .committed, .quickRecent:
                let secondDuration = end == .quickRecent ? 4.0 : 20.0
                clock.advance(secondDuration)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 105 + secondDuration))
                await governor.noteDurableReviewCommitted(followUp)
                if end == .quickRecent { await governor.noteRecentReviewCommitted(followUp) }
                XCTAssertFalse(followUp.cancellation.isCancelled)
            case .firstPass:
                firstPass = Task { try await governor.acquire(.recentTranscription) }
                try await waitForQueue(governor, count: 1)
                XCTAssertTrue(followUp.cancellation.isCancelled, "Recent speech must interrupt the follow-up")
            }
            owner.finish(followUp)
            _ = await governor.finishAutomaticReview(followUp)
            if let firstPass { await governor.release(try await firstPass.value) }
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 155))
            try await assertOwnedReviewBlocked(owner, governor: governor, "A follow-up cannot earn another turn")
            await governor.close()
        }
    }

    func testRecoveryFollowUpRequiresThirtySecondsInTheOriginalWindowAndTheSameOwner() async throws {
        for delay in [15.0, 16.0] {
            let clock = QuietGrantClock(), unplugged = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                monotonicNow: { clock.now }, reviewSampleTime: { clock.now }, reviewOnMains: { unplugged.now == 0 })
            let owner = LocalReviewAuthority(.standalone)
            try await deferSubmittedShortReviews(governor, clock: clock)
            clock.advance(240)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
            let first = try await beginOwnedReview(owner, governor: governor)
            await governor.noteAutomaticReviewSubmitted(first)
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 75))
            await governor.noteDurableReviewCommitted(first)
            owner.finish(first)
            _ = await governor.finishAutomaticReview(first)

            clock.advance(delay)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 75 + delay))
            if delay == 15 {
                try await assertOwnedReviewBlocked(LocalReviewAuthority(.standalone), governor: governor,
                                                   "A replacement owner cannot use the follow-up")
                try await assertOwnedReviewBlocked(LocalReviewAuthority(.recoveryOnly), governor: governor,
                                                   "A paired review cannot use the follow-up")
                unplugged.advance(1)
                try await assertOwnedReviewBlocked(owner, governor: governor, "The follow-up requires mains power")
                unplugged.advance(-1)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 59))
                try await assertOwnedReviewBlocked(owner, governor: governor, "The follow-up requires sixty seconds idle")
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 90, app: 20))
                try await assertOwnedReviewBlocked(owner, governor: governor, "The follow-up requires available CPU headroom")
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 90))
                let followUp = try await beginOwnedReview(owner, governor: governor)
                clock.advance(29)
                XCTAssertFalse(followUp.cancellation.isCancelled)
                clock.advance(1)
                XCTAssertTrue(followUp.cancellation.isCancelled, "The original window ends at exactly 300 seconds")
                owner.finish(followUp)
                _ = await governor.finishAutomaticReview(followUp)
            } else {
                try await assertOwnedReviewBlocked(owner, governor: governor, "The original window has only 29 seconds left")
                clock.advance(29)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 120))
                let ordinary = try await beginOwnedReview(owner, governor: governor)
                clock.advance(15)
                await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 135))
                XCTAssertTrue(ordinary.cancellation.isCancelled, "Ordinary short turns return after the window")
                owner.finish(ordinary)
                _ = await governor.finishAutomaticReview(ordinary)
            }
            await governor.close()
        }
    }

    func testUnqualifiedRecoveryCannotEarnAFollowUp() async throws {
        enum Outcome: CaseIterable { case tooShort, tooLong, notSubmitted, notCommitted, sleep, firstPass }
        for outcome in Outcome.allCases {
            let clock = QuietGrantClock(), sleep = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                monotonicNow: { clock.now }, reviewSampleTime: { clock.now + sleep.now }, reviewOnMains: { true })
            let owner = LocalReviewAuthority(.standalone)
            try await deferSubmittedShortReviews(governor, clock: clock)
            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 60))
            let first = try await beginOwnedReview(owner, governor: governor)
            if outcome != .notSubmitted { await governor.noteAutomaticReviewSubmitted(first) }

            let duration = outcome == .tooShort ? 14.0 : outcome == .tooLong ? 31.0 : 20.0
            clock.advance(duration)
            if outcome == .sleep { sleep.advance(1) }
            await governor.updateEnvironment(quietReviewEnvironment(clock.now + sleep.now, idle: 60 + duration))
            var firstPass: Task<BackgroundProcessingPermit, Error>?
            if outcome == .firstPass {
                firstPass = Task { try await governor.acquire(.recentTranscription) }
                try await waitForQueue(governor, count: 1)
                XCTAssertTrue(first.cancellation.isCancelled)
            }
            if outcome != .notCommitted { await governor.noteDurableReviewCommitted(first) }
            owner.finish(first)
            _ = await governor.finishAutomaticReview(first)
            if let firstPass { await governor.release(try await firstPass.value) }

            clock.advance(15)
            await governor.updateEnvironment(quietReviewEnvironment(clock.now + sleep.now, idle: 100))
            try await assertOwnedReviewBlocked(owner, governor: governor, "\(outcome) must not earn a follow-up")
            await governor.close()
        }
    }

    private func beginOwnedReview(_ owner: LocalReviewAuthority, governor: BackgroundProcessingGovernor) async throws
        -> BackgroundProcessingPermit {
        let permit = try await sampleOwnedReviewAdmission(owner, governor: governor)
        let admitted = try XCTUnwrap(permit)
        XCTAssertTrue(owner.begin(admitted))
        return admitted
    }

    private func assertOwnedReviewBlocked(_ owner: LocalReviewAuthority, governor: BackgroundProcessingGovernor,
                                          _ message: String) async throws {
        if let admitted = try await sampleOwnedReviewAdmission(owner, governor: governor) {
            await governor.release(admitted)
            XCTFail(message)
        }
    }

    private func sampleOwnedReviewAdmission(_ owner: LocalReviewAuthority, governor: BackgroundProcessingGovernor) async throws
        -> BackgroundProcessingPermit? {
        let request = Task { try await owner.acquire(from: governor) }
        for _ in 0..<100 {
            let state = await governor.snapshot()
            if state.activeKind == .localAudioRefinement { return try await request.value }
            if state.waitingCount == 1 {
                request.cancel()
                do { return try await request.value } catch is CancellationError { return nil }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        request.cancel()
        XCTFail("Owned review was neither admitted nor queued")
        do { return try await request.value } catch is CancellationError { return nil }
    }

    private func deferSubmittedShortReviews(_ governor: BackgroundProcessingGovernor,
                                            clock: QuietGrantClock) async throws {
        _ = try await timeOutSubmittedShortReview(governor, clock: clock)
        clock.advance(15)
        _ = try await timeOutSubmittedShortReview(governor, clock: clock)
    }

    private func timeOutSubmittedShortReview(_ governor: BackgroundProcessingGovernor,
                                             clock: QuietGrantClock) async throws -> BackgroundProcessingPermit {
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        let admitted = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(admitted)
        clock.advance(15)
        await governor.updateEnvironment(quietReviewEnvironment(clock.now, idle: 10))
        XCTAssertTrue(permit.cancellation.isCancelled, "A short turn times out after 15 seconds")
        await governor.noteAutomaticReviewSubmitted(permit)
        let rest = await governor.finishAutomaticReview(permit)
        XCTAssertEqual(rest, .seconds(15))
        return permit
    }

    func testAutomaticReviewLogsTheFirstRevocationOnce() async throws {
        let cases: [(BackgroundProcessingGovernor.AutomaticReviewEndReason,
                     (BackgroundProcessingGovernor, ConsumableBackgroundGrant, BackgroundProcessingPermit) async -> Void)] = [
            (.liveSpeech, { governor, _, _ in await governor.livePreviewSpeechWindowArrived() }),
            (.input, { governor, _, _ in await governor.updateEnvironment(.init(idleSeconds: 0)) }),
            (.thermalOrMemory, { governor, _, _ in
                await governor.updateEnvironment(.init(idleSeconds: 600, pressureAllowsProcessing: false))
            }),
            (.measurement, { governor, _, _ in
                await governor.updateEnvironment(.init(idleSeconds: 600, resourceUsage: .unavailable))
            }),
            (.systemBusy, { governor, _, _ in
                await governor.updateEnvironment(.init(idleSeconds: 600, resourceUsage: self.cpuSample(cpu: 30, system: 90)))
            }),
            (.spool, { governor, _, _ in await governor.setOriginalSpoolPressure(true) }),
            (.deferral, { governor, scheduler, _ in
                scheduler.finish(deferred: true)
                await governor.updateEnvironment(.init(idleSeconds: 600))
            }),
            (.shutdown, { governor, _, _ in await governor.cancelAutomaticWork() }),
            (.caller, { governor, _, permit in
                permit.cancellation.cancel()
                await governor.updateEnvironment(.init(idleSeconds: 600))
            })
        ]
        for (reason, revoke) in cases {
            let clock = QuietGrantClock()
            let events = AutomaticReviewEvents()
            let scheduler = ConsumableBackgroundGrant()
            let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now },
                                                         reviewLog: { events.append($0) })
            await governor.updateEnvironment(.init(idleSeconds: 600))
            let permit = try await governor.acquire(.localAudioRefinement)
            clock.advance(3)
            await revoke(governor, scheduler, permit)
            XCTAssertTrue(permit.cancellation.isCancelled, "\(reason)")
            XCTAssertEqual(events.values, [.started, .revoked(reason: reason, elapsedMs: 3_000)])
            clock.advance(1)
            await governor.cancelAutomaticWork()
            await governor.release(permit)
            XCTAssertEqual(events.values, [.started, .revoked(reason: reason, elapsedMs: 3_000),
                                           .released(elapsedMs: 4_000)])
            await governor.close()
        }
    }

    func testExplicitRequestRevokesReviewAndGetsTheNextTurn() async throws {
        let clock = QuietGrantClock()
        let events = AutomaticReviewEvents()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now },
                                                     reviewLog: { events.append($0) })
        await governor.updateEnvironment(.init(idleSeconds: 7))
        let permit = try await governor.acquire(.localAudioRefinement)
        let recording = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        clock.advance(2)
        let explicit = Task {
            try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                try await governor.acquire(.localAudioRefinement)
            }
        }
        try await waitForQueue(governor, count: 2)
        XCTAssertTrue(permit.cancellation.isCancelled)
        XCTAssertEqual(events.values, [.started, .revoked(reason: .explicit, elapsedMs: 2_000)])
        await governor.release(permit)
        let next = await governor.snapshot()
        XCTAssertEqual(next.activeKind, .localAudioRefinement)
        await governor.release(try await explicit.value)
        await governor.release(try await recording.value)
        XCTAssertEqual(events.values, [.started, .revoked(reason: .explicit, elapsedMs: 2_000),
                                       .released(elapsedMs: 2_000)])
        await governor.close()
    }

    func testQueuedReviewSurvivesLongIdleDeferralAndCanBeCancelledWhileParked() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        await governor.updateEnvironment(.init(idleSeconds: 301, systemAllowsProcessing: false))
        let review = Task { try await governor.acquire(.localAudioRefinement) }
        try await waitForQueue(governor, count: 1)
        await governor.setOriginalSpoolPressure(true)
        scheduler.grant()
        await governor.updateEnvironment(.init(idleSeconds: 301))
        let blocked = await governor.snapshot()
        XCTAssertFalse(blocked.isRunning)
        await governor.setOriginalSpoolPressure(false)
        let permit = try await review.value
        XCTAssertEqual(permit.threadCount, 1)
        await governor.release(permit)
        let next = Task { try await governor.acquire(.localAudioRefinement) }
        try await waitForQueue(governor, count: 1)
        next.cancel()
        do { _ = try await next.value; XCTFail("Cancelled review ran") } catch is CancellationError {}
        await governor.close()
    }

    func testLocalQualityWaitsForInputPauseAndYieldsToLiveSpeech() async throws {
        let clock = QuietGrantClock()
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        let busy = cpuSample(cpu: 76)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: busy))
        let typing = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(typing)
        await governor.updateEnvironment(.init(idleSeconds: 6, resourceUsage: busy))
        let first = try await governor.tryAcquire(.localAudioRefinement)
        let quality = try XCTUnwrap(first)
        XCTAssertEqual(quality.threadCount, 1)
        let ocr = Task { try await governor.acquire(.freshOCR) }
        try await waitForQueue(governor, count: 1)
        XCTAssertFalse(quality.cancellation.isCancelled, "Periodic OCR must not restart the same model")
        await governor.livePreviewSpeechWindowArrived()
        XCTAssertTrue(quality.cancellation.isCancelled)
        await governor.release(quality)
        await governor.release(try await ocr.value)
        clock.advance(59)
        let early = try await governor.tryAcquire(.localAudioRefinement)
        XCTAssertNil(early)
        clock.advance(1)
        let resumed = try await governor.tryAcquire(.localAudioRefinement)
        let permit = try XCTUnwrap(resumed)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: busy))
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.close()
    }

    func testLocalQualityRespectsHostPressureAndQuietGrants() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        for blocked in [BackgroundProcessingEnvironment(idleSeconds: 10, lowPowerMode: true),
                        .init(idleSeconds: 10, pressureAllowsProcessing: false),
                        .init(idleSeconds: 301, systemAllowsProcessing: false),
                        .init(idleSeconds: 10, resourceUsage: .unavailable)] {
            await governor.updateEnvironment(blocked)
            let permit = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(permit)
        }
        scheduler.grant()
        await governor.updateEnvironment(.init(idleSeconds: 301, resourceUsage: cpuSample(cpu: 10)))
        let grant = try await governor.tryAcquire(.localAudioRefinement)
        let quality = try XCTUnwrap(grant)
        XCTAssertEqual(quality.threadCount, 1)
        await governor.updateEnvironment(.init(idleSeconds: 301, resourceUsage: cpuSample(cpu: 20, system: 96)))
        XCTAssertTrue(quality.cancellation.isCancelled)
        await governor.release(quality)
        await governor.close()
    }

    func testHeavySustainedLoadSpacesOCRWithoutBlockingPreviewOrIgnoringSpoolPressure() async throws {
        for (load, spacing, pressure) in [(76.0, 5.0, false), (115.0, 8.0, false), (115.0, 2.0, true)] {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            await governor.updateEnvironment(.init(idleSeconds: 1, resourceUsage: cpuSample(cpu: load)))
            await governor.setOriginalSpoolPressure(pressure)
            let first = try await governor.tryAcquire(.freshOCR)
            await governor.release(try XCTUnwrap(first))
            clock.advance(spacing - 1)
            let early = try await governor.tryAcquire(.freshOCR)
            XCTAssertNil(early)
            let preview = try await governor.tryAcquire(.livePreview)
            await governor.release(try XCTUnwrap(preview))
            clock.advance(1)
            let next = try await governor.tryAcquire(.freshOCR)
            await governor.release(try XCTUnwrap(next))
            await governor.close()
        }
    }

    func testFreshTranscriptionRunsDuringInputAndKeepsNativeSchedulerGrant() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        await governor.updateEnvironment(.init(idleSeconds: 0, lowPowerMode: true,
                                               systemAllowsProcessing: false))
        scheduler.grant()
        let admitted = try await governor.tryAcquire(.freshTranscription)
        let permit = try XCTUnwrap(admitted)
        XCTAssertEqual(permit.threadCount, 1)
        await governor.updateEnvironment(.init(idleSeconds: 0, systemAllowsProcessing: false))
        await governor.setProcessNow(false)
        XCTAssertFalse(permit.cancellation.isCancelled, "Typing and cancelling catch-up do not cancel fresh text")
        await governor.release(permit)
        XCTAssertTrue(scheduler.allowsProcessing)
        let history = try await governor.tryAcquire(.ambientSpeech)
        XCTAssertNil(history, "Historical audio still waits for quiet time")
        await governor.close()
    }

    func testAutomaticSpeechNeverAsksForHelperThreadsEvenOnAnIdleMac() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        scheduler.grant()
        await governor.updateEnvironment(.init(idleSeconds: 600))
        for kind in [BackgroundProcessingKind.livePreview, .freshTranscription, .overdueTranscription, .ambientSpeech] {
            let admission = try await governor.tryAcquire(kind)
            let permit = try XCTUnwrap(admission, kind.rawValue)
            XCTAssertEqual(permit.threadCount, 1, kind.rawValue)
            await governor.release(permit)
        }
        await governor.close()
    }

    func testHeatDefersWorkThatCanWaitEvenWhenTheMacIsQuiet() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 600, heldBackByHeat: true))
        for kind in [BackgroundProcessingKind.localAudioRefinement, .refinement, .historicalOCR, .ambientSpeech,
                     .ambientSilence, .conversationOverlap, .indexing, .localSummary] {
            let refused = try await governor.tryAcquire(kind)
            XCTAssertNil(refused, "\(kind) can wait for the Mac to cool")
            if let refused { await governor.release(refused) }
        }
        // Waiting is not losing: the parked job runs as soon as the Mac cools.
        let parked = Task { try await governor.acquire(.historicalOCR) }
        try await waitForQueue(governor, count: 1)
        let snapshot = await governor.snapshot()
        XCTAssertEqual(snapshot.waitReason, .resourcePressure)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let permit = try await parked.value
        await governor.release(permit)
        await governor.close()
    }

    func testHeatStopsAReviewAlreadyRunning() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let admitted = try await governor.tryAcquire(.localAudioRefinement)
        let review = try XCTUnwrap(admitted)
        await governor.updateEnvironment(.init(idleSeconds: 600, heldBackByHeat: true))
        XCTAssertTrue(review.cancellation.isCancelled)
        await governor.release(review)
        await governor.close()
    }

    func testHeatKeepsLivePreviewAndSpacesSingleThreadFirstPasses() async throws {
        let clock = QuietGrantClock(), scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        let hot = BackgroundProcessingEnvironment(idleSeconds: 0, heldBackByHeat: true)
        await governor.updateEnvironment(hot)
        let firstAdmission = try await governor.tryAcquire(.freshTranscription)
        let first = try XCTUnwrap(firstAdmission)
        XCTAssertEqual(first.threadCount, 1)
        await governor.updateEnvironment(hot)
        XCTAssertFalse(first.cancellation.isCancelled, "A running first pass finishes instead of being redone")
        clock.advance(20)
        await governor.release(first)

        for kind in [BackgroundProcessingKind.freshTranscription, .overdueTranscription] {
            let tooSoon = try await governor.tryAcquire(kind)
            XCTAssertNil(tooSoon)
        }
        let previewAdmission = try await governor.tryAcquire(.livePreview)
        let preview = try XCTUnwrap(previewAdmission)
        await governor.release(preview)

        clock.advance(39)
        let early = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(early)
        clock.advance(1)
        let laterAdmission = try await governor.tryAcquire(.freshTranscription)
        let later = try XCTUnwrap(laterAdmission)
        clock.advance(20)
        await governor.release(later)

        // Nobody is working, so saved audio may catch up without gaps.
        await governor.updateEnvironment(.init(idleSeconds: 600, heldBackByHeat: true))
        let awayAdmission = try await governor.tryAcquire(.freshTranscription)
        let away = try XCTUnwrap(awayAdmission)
        XCTAssertEqual(away.threadCount, 1)
        await governor.release(away)
        await governor.close()
    }

    func testRestInHeatIsTwiceTheJobAndNeverOverAMinute() async throws {
        for (job, rest) in [(0.0, 0.0), (4.0, 8.0), (30.0, 60.0), (300.0, 60.0)] {
            let clock = QuietGrantClock(), scheduler = ConsumableBackgroundGrant()
            let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
            await governor.updateEnvironment(.init(idleSeconds: 0, heldBackByHeat: true))
            let admission = try await governor.tryAcquire(.freshTranscription)
            clock.advance(job)
            await governor.release(try XCTUnwrap(admission))
            if rest > 0 {
                clock.advance(rest - 1)
                let early = try await governor.tryAcquire(.freshTranscription)
                XCTAssertNil(early, "after a job of \(job) s")
                clock.advance(1)
            }
            let next = try await governor.tryAcquire(.freshTranscription)
            XCTAssertNotNil(next, "after a job of \(job) s")
            if let next { await governor.release(next) }
            await governor.close()
        }
    }

    func testACancelledFirstPassEarnsNoRestInHeat() async throws {
        let clock = QuietGrantClock(), scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, heldBackByHeat: true))
        let admission = try await governor.tryAcquire(.freshTranscription)
        let interrupted = try XCTUnwrap(admission)
        clock.advance(20)
        await governor.yieldToDictation()
        XCTAssertTrue(interrupted.cancellation.isCancelled)
        await governor.release(interrupted)

        clock.advance(BackgroundProcessingGovernor.liveSpeechQuietSeconds)
        let retry = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNotNil(retry, "Only dictation's own pause holds the retry back")
        if let retry { await governor.release(retry) }
        await governor.close()
    }

    func testHeatSpacesCurrentScreenText() async throws {
        let clock = QuietGrantClock(), scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, heldBackByHeat: true))
        let firstAdmission = try await governor.tryAcquire(.freshOCR)
        let first = try XCTUnwrap(firstAdmission)
        await governor.updateEnvironment(.init(idleSeconds: 0, heldBackByHeat: true))
        XCTAssertFalse(first.cancellation.isCancelled)
        await governor.release(first)
        clock.advance(7)
        let early = try await governor.tryAcquire(.freshOCR)
        XCTAssertNil(early)
        clock.advance(1)
        let laterAdmission = try await governor.tryAcquire(.freshOCR)
        let later = try XCTUnwrap(laterAdmission)
        await governor.release(later)
        await governor.close()
    }

    func testExplicitWorkStillRunsWhileHeldBackByHeat() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, heldBackByHeat: true))
        let admission = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.tryAcquire(.refinement)
        }
        let permit = try XCTUnwrap(admission)
        await governor.release(permit)
        await governor.setProcessNow(true)
        let overrideAdmission = try await governor.tryAcquire(.historicalOCR)
        let override = try XCTUnwrap(overrideAdmission)
        await governor.release(override)
        await governor.close()
    }

    func testDictationTakesTheSharedModelFromSavedAudioThenSavedAudioResumes() async throws {
        let clock = QuietGrantClock(), scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let savedAdmission = try await governor.tryAcquire(.freshTranscription)
        let saved = try XCTUnwrap(savedAdmission)
        await governor.yieldToDictation()
        XCTAssertTrue(saved.cancellation.isCancelled)
        await governor.release(saved)
        let blocked = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(blocked, "Saved audio must not take the model back before dictation reaches it")
        clock.advance(2.4)
        let resumedAdmission = try await governor.tryAcquire(.freshTranscription)
        let resumed = try XCTUnwrap(resumedAdmission)
        await governor.release(resumed)

        let explicitAdmission = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.tryAcquire(.freshTranscription)
        }
        let explicit = try XCTUnwrap(explicitAdmission)
        await governor.yieldToDictation()
        XCTAssertFalse(explicit.cancellation.isCancelled)
        await governor.release(explicit)
        await governor.close()
    }

    func testFreshTranscriptionPreemptsHistoryButJoinsItsNativeExit() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let history = try await governor.acquire(.indexing)
        let fresh = Task { try await governor.acquire(.freshTranscription) }
        try await waitForQueue(governor, count: 1)
        XCTAssertTrue(history.cancellation.isCancelled)
        let beforeRelease = await governor.snapshot()
        XCTAssertEqual(beforeRelease.activeKind, .indexing)
        await governor.release(history)
        let permit = try await fresh.value
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        XCTAssertTrue(permit.cancellation.isCancelled, "Native pressure still revokes fresh work")
        await governor.release(permit)
        await governor.close()
    }

    func testAlternatingFreshAndSpeechCannotResetTheHistoricalFairnessBudget() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 600, pressureAllowsProcessing: false))
        let history = Task { try await governor.acquire(.historicalOCR) }
        try await waitForQueue(governor, count: 1)
        let firstFresh = Task { try await governor.acquire(.freshOCR) }
        try await waitForQueue(governor, count: 2)
        let firstSpeech = Task { try await governor.acquire(.ambientSpeech) }
        try await waitForQueue(governor, count: 3)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        await governor.release(try await firstFresh.value)
        let nextFresh = Task { try await governor.acquire(.freshOCR) }
        try await waitForQueue(governor, count: 2)
        await governor.release(try await firstSpeech.value)
        let nextSpeech = Task { try await governor.acquire(.ambientSpeech) }
        try await waitForQueue(governor, count: 2)
        await governor.release(try await nextFresh.value)
        let snapshot = await governor.snapshot()
        XCTAssertEqual(snapshot.activeKind, .historicalOCR)
        if snapshot.activeKind != .historicalOCR { await governor.release(try await nextSpeech.value) }
        await governor.release(try await history.value)
        if snapshot.activeKind == .historicalOCR { await governor.release(try await nextSpeech.value) }
        await governor.close()
    }

    func testQueuedOCRGetsATurnAgainstContinuousSpeechAndFreshWork() async throws {
        for kind in [BackgroundProcessingKind.ambientSpeech, .freshOCR] {
            let governor = BackgroundProcessingGovernor(observeSystem: false)
            await governor.updateEnvironment(.init(idleSeconds: 600, pressureAllowsProcessing: false))
            var work: [Task<BackgroundProcessingPermit, Error>] = []
            for count in 1...4 {
                work.append(Task { try await governor.acquire(kind) })
                try await waitForQueue(governor, count: count)
            }
            let history = Task { try await governor.acquire(.historicalOCR) }
            try await waitForQueue(governor, count: 5)
            await governor.updateEnvironment(.init(idleSeconds: 600))
            for request in work.prefix(3) { await governor.release(try await request.value) }
            let next = await governor.snapshot()
            XCTAssertEqual(next.activeKind, .historicalOCR)
            if next.activeKind != .historicalOCR { await governor.release(try await work[3].value) }
            await governor.release(try await history.value)
            if next.activeKind == .historicalOCR { await governor.release(try await work[3].value) }
            await governor.close()
        }
    }

    func testEmptyManualAndFreshProbesPreserveHistoricalSchedulerGrant() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        await governor.updateEnvironment(.init(idleSeconds: 600, systemAllowsProcessing: scheduler.allowsProcessing))
        let manual = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.tryAcquire(.historicalOCR)
        }
        await governor.release(try XCTUnwrap(manual))
        XCTAssertTrue(scheduler.allowsProcessing, "Empty manual probing does not own macOS background time")
        let fresh = try await governor.tryAcquire(.freshOCR)
        await governor.release(try XCTUnwrap(fresh))
        XCTAssertTrue(scheduler.allowsProcessing, "Fresh OCR does not consume the history window")
        await governor.updateEnvironment(.init(idleSeconds: 600, systemAllowsProcessing: scheduler.allowsProcessing))
        let historical = try await governor.tryAcquire(.historicalOCR)
        await governor.release(try XCTUnwrap(historical))
        XCTAssertTrue(scheduler.allowsProcessing, "A completed job leaves the bounded quiet-time grant available for more work")
        await governor.close()
    }

    /// Each old frame takes under a second; giving the turn back after every one left 26,000 waiting.
    func testOldScreenTextKeepsItsQuietTurnForTenSecondsUnlessSomethingLiveArrives() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 600))
        func turn() async throws -> BackgroundProcessingPermit {
            scheduler.grant()
            let optional = try await governor.tryAcquire(.historicalOCR)
            return try XCTUnwrap(optional)
        }

        var permit = try await turn()
        clock.advance(9)
        var continues = await governor.mayContinue(permit)
        XCTAssertTrue(continues)
        let speech = Task { try await governor.acquire(.overdueTranscription) }
        try await waitForQueue(governor, count: 1)
        continues = await governor.mayContinue(permit)
        XCTAssertTrue(continues, "Saved speech waits for the rest of a short turn")
        clock.advance(1)
        continues = await governor.mayContinue(permit)
        XCTAssertFalse(continues, "Then saved speech gets its own")
        await governor.release(permit)
        continues = await governor.mayContinue(permit)
        XCTAssertFalse(continues, "A released turn is over")
        await governor.release(try await speech.value)

        permit = try await turn()
        await governor.livePreviewSpeechWindowArrived()
        continues = await governor.mayContinue(permit)
        XCTAssertFalse(continues, "Somebody is speaking")
        await governor.release(permit)
        clock.advance(3)

        permit = try await turn()
        await governor.updateEnvironment(.init(idleSeconds: 0))
        continues = await governor.mayContinue(permit)
        XCTAssertFalse(continues, "Somebody is back at the Mac")
        await governor.release(permit)
        await governor.close()
    }

    func testOnlyOldScreenTextInAQuietWindowKeepsItsTurn() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        for kind in [BackgroundProcessingKind.freshOCR, .overdueTranscription, .refinement] {
            let optional = try await governor.tryAcquire(kind)
            let permit = try XCTUnwrap(optional)
            let continues = await governor.mayContinue(permit)
            XCTAssertFalse(continues, "\(kind)")
            await governor.release(permit)
        }
        let requested = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.tryAcquire(.historicalOCR)
        }
        let permit = try XCTUnwrap(requested)
        let continues = await governor.mayContinue(permit)
        XCTAssertFalse(continues, "A request made by hand is one frame")
        await governor.release(permit)
        await governor.close()
    }

    func testQuietGrantProcessesMultipleJobsThenEndsAtBudgetWithoutAbortingInference() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 600))
        for _ in 0..<3 {
            let optional = try await governor.tryAcquire(.refinement)
            await governor.release(try XCTUnwrap(optional))
            XCTAssertTrue(scheduler.allowsProcessing, "Multiple jobs must fit in one native grant")
        }
        let optional = try await governor.tryAcquire(.refinement)
        let finishing = try XCTUnwrap(optional)
        clock.advance(21)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        XCTAssertFalse(finishing.cancellation.isCancelled, "Budget ends new admission, not a bounded inference already in flight")
        await governor.release(finishing)
        XCTAssertFalse(scheduler.allowsProcessing)
        let denied = try await governor.tryAcquire(.refinement)
        XCTAssertNil(denied, "Cached environment cannot reuse a finished native grant")
        scheduler.grant()
        let next = try await governor.tryAcquire(.refinement)
        await governor.release(try XCTUnwrap(next))
        XCTAssertTrue(scheduler.allowsProcessing, "A new native grant starts a new budget")
        await governor.close()
    }

    func testQuietGrantDefersOnRenewedInputAndJoinsRunningInference() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let optional = try await governor.tryAcquire(.refinement)
        let permit = try XCTUnwrap(optional)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        XCTAssertTrue(permit.cancellation.isCancelled)
        XCTAssertTrue(scheduler.allowsProcessing, "The native callback remains owned until the active inference exits")
        await governor.release(permit)
        XCTAssertFalse(scheduler.allowsProcessing)
        await governor.close()
    }

    func testFreshAudioRestScalesWithCostAndHasBoundedDeadlines() async throws {
        let cases: [(cpu: Double, run: TimeInterval, rest: TimeInterval)] = [
            (40, 0, 0), (75, 0.2, 0), (40, 0.25, 0.5), (40, 4, 8), (49, 12, 20), (50, 4, 16), (75, 40, 30)
        ]
        for (cpu, run, rest) in cases {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            let working = BackgroundProcessingEnvironment(idleSeconds: 0, lowPowerMode: true, resourceUsage: cpuSample(cpu: cpu))
            await governor.updateEnvironment(working)
            let admitted = try await governor.tryAcquire(.freshTranscription)
            let first = try XCTUnwrap(admitted)
            clock.advance(run)
            await governor.updateEnvironment(working)
            XCTAssertFalse(first.cancellation.isCancelled)
            await governor.release(first)

            if rest > 0 {
                clock.advance(rest - 0.125)
                let early = try await governor.tryAcquire(.freshTranscription)
                XCTAssertNil(early, "CPU \(cpu), job \(run), expected rest \(rest)")
                if let early { await governor.release(early) }
                clock.advance(0.125)
            }
            let ready = try await governor.tryAcquire(.freshTranscription)
            await governor.release(try XCTUnwrap(ready))
            await governor.close()
        }
    }

    func testFreshAudioRestQueuesSavedSpeechAndLetsUnrelatedWorkRun() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let working = BackgroundProcessingEnvironment(idleSeconds: 10, resourceUsage: cpuSample(cpu: 65))
        await governor.updateEnvironment(working)
        let fresh = try await governor.acquire(.freshTranscription)
        let queued = Task { try await governor.acquire(.recentTranscription) }
        try await waitForQueue(governor, count: 1)
        clock.advance(4)
        await governor.release(fresh)
        let parked = await governor.snapshot()
        XCTAssertFalse(parked.isRunning)
        XCTAssertTrue(parked.isWaitingForQuietMoment)
        XCTAssertEqual(parked.waitReason, .audioPacing)
        if parked.isRunning {
            await governor.release(try await queued.value)
            await governor.close()
            return
        }

        for kind in [BackgroundProcessingKind.freshTranscription, .overdueTranscription, .recentTranscription] {
            let blocked = try await governor.tryAcquire(kind)
            XCTAssertNil(blocked, "The fresh turn also paces \(kind)")
            if let blocked { await governor.release(blocked) }
        }
        for kind in [BackgroundProcessingKind.livePreview, .freshOCR, .localAudioRefinement] {
            let unrelated = try await governor.tryAcquire(kind)
            await governor.release(try XCTUnwrap(unrelated, "Fresh audio pacing leaves \(kind) eligible"))
        }
        clock.advance(15)
        await governor.updateEnvironment(working)
        let early = await governor.snapshot()
        XCTAssertFalse(early.isRunning)
        clock.advance(1)
        await governor.updateEnvironment(working)
        let ready = await governor.snapshot()
        XCTAssertEqual(ready.activeKind, .recentTranscription)
        if !ready.isRunning { queued.cancel() }
        if let permit = try? await queued.value { await governor.release(permit) }
        await governor.close()
    }

    func testFreshAudioRestCountsACompletedTurnBeforeTheFirstHighCPUSample() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let normal = BackgroundProcessingEnvironment(idleSeconds: 0, resourceUsage: cpuSample(cpu: 15))
        await governor.updateEnvironment(normal)
        let first = try await governor.acquire(.freshTranscription)
        clock.advance(4)
        await governor.release(first)

        let rapid = try await governor.tryAcquire(.livePreview)
        await governor.release(try XCTUnwrap(rapid))
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 55, uptime: 5)))
        let early = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(early)
        if let early { await governor.release(early) }

        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        let pressured = await governor.snapshot()
        XCTAssertEqual(pressured.waitReason, .resourcePressure)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        clock.advance(15)
        let stillResting = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(stillResting, "Pressure recovery retains the completed turn without restarting its rest")
        if let stillResting { await governor.release(stillResting) }
        clock.advance(1)
        let ready = try await governor.tryAcquire(.freshTranscription)
        await governor.release(try XCTUnwrap(ready))
        await governor.close()
    }

    func testFreshAudioRestExcludesCancelledAndManualTurns() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let working = BackgroundProcessingEnvironment(idleSeconds: 0, resourceUsage: cpuSample(cpu: 75))
        await governor.updateEnvironment(working)
        let cancelled = try await governor.acquire(.freshTranscription)
        clock.advance(10)
        await governor.yieldToDictation()
        XCTAssertTrue(cancelled.cancellation.isCancelled)
        await governor.release(cancelled)
        clock.advance(BackgroundProcessingGovernor.liveSpeechQuietSeconds)
        let automatic = try await governor.tryAcquire(.freshTranscription)
        clock.advance(4)
        await governor.release(try XCTUnwrap(automatic, "The cancelled turn added no rest"))

        let explicit = Task {
            try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                try await governor.acquire(.freshTranscription)
            }
        }
        let explicitPermit = try await explicit.value
        clock.advance(1)
        await governor.release(explicitPermit)
        await governor.setProcessNow(true)
        let manual = try await governor.tryAcquire(.freshTranscription)
        await governor.setProcessNow(false)
        clock.advance(1)
        await governor.release(try XCTUnwrap(manual))

        clock.advance(13)
        let early = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(early, "Manual turns preserve the original automatic deadline")
        if let early { await governor.release(early) }
        clock.advance(1)
        let ready = try await governor.tryAcquire(.freshTranscription)
        await governor.release(try XCTUnwrap(ready))
        await governor.close()
    }

    func testFreshAudioRestExcludesReleaseFromACancelledCallerWithAnUncancelledPermit() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 75)))
        let admitted = try await governor.tryAcquire(.freshTranscription)
        let permit = try XCTUnwrap(admitted)
        clock.advance(10)
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await governor.release(permit)
        }.value
        XCTAssertFalse(permit.cancellation.isCancelled)
        let ready = try await governor.tryAcquire(.freshTranscription)
        await governor.release(try XCTUnwrap(ready, "An already-cancelled caller adds no rest"))
        await governor.close()
    }

    func testFreshAudioRestAllowsWorkAfterCPURecoveryAndDuringLongIdle() async throws {
        let clock = QuietGrantClock(), scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 75)))
        let first = try await governor.acquire(.freshTranscription)
        clock.advance(10)
        await governor.release(first)

        for second in 11...26 {
            await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 10, uptime: Double(second))))
            if second < 26 { clock.advance(1) }
        }
        let recovered = try await governor.tryAcquire(.freshTranscription)
        let recoveredPermit = try XCTUnwrap(recovered, "The deadline only applies while the CPU budget is exceeded")
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 75, uptime: 27)))
        XCTAssertFalse(recoveredPermit.cancellation.isCancelled, "A higher sample does not interrupt an admitted turn")
        clock.advance(10)
        await governor.release(recoveredPermit)

        scheduler.grant()
        await governor.updateEnvironment(.init(idleSeconds: 300, lowPowerMode: true, resourceUsage: cpuSample(cpu: 75, uptime: 37)))
        let idle = try await governor.tryAcquire(.recentTranscription)
        await governor.release(try XCTUnwrap(idle, "A quiet Mac with a grant can continue immediately"))
        await governor.close()
    }

    func testFreshAudioRestIsClearedOnReopeningTheGovernor() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let working = BackgroundProcessingEnvironment(idleSeconds: 0, resourceUsage: cpuSample(cpu: 75))
        await governor.updateEnvironment(working)
        let first = try await governor.acquire(.freshTranscription)
        clock.advance(10)
        await governor.release(first)
        let early = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(early)
        if let early { await governor.release(early) }
        await governor.close()
        try await governor.reopenAfterJoinedClose()
        await governor.updateEnvironment(working)
        let reopened = try await governor.tryAcquire(.freshTranscription)
        await governor.release(try XCTUnwrap(reopened))
        await governor.close()
    }

    func testPacedOverdueFirstPassCannotBlockFreshSpeechAndEventuallyProgresses() async throws {
        let scheduler = ConsumableBackgroundGrant()
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        let sample = ResourceUsageSnapshot(observedAt: Date(), sampleUptime: 1, cpuPercent: 40,
            systemCPUPercent: 50, systemFiveSecondCPUPercent: 50, logicalCoreCount: 10,
            oneMinute: .init(cpuPercent: 40, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample))
        let optional = try await governor.tryAcquire(.overdueTranscription)
        let first = try XCTUnwrap(optional, "Old audio can progress above the app-only soft target")
        XCTAssertEqual(first.threadCount, 1)
        clock.advance(10)
        await governor.release(first)
        let old = Task { try await governor.acquire(.overdueTranscription) }
        try await waitForQueue(governor, count: 1)
        let waiting = await governor.snapshot()
        XCTAssertEqual(waiting.waitReason, .audioPacing)
        let scheduling: any BackgroundProcessingProtocol = governor
        let resting = await scheduling.isRestingPacedTranscription(.overdueTranscription)
        let freshResting = await scheduling.isRestingPacedTranscription(.freshTranscription)
        XCTAssertTrue(resting)
        XCTAssertFalse(freshResting)
        let freshOptional = try await governor.tryAcquire(.freshTranscription)
        await governor.release(try XCTUnwrap(freshOptional, "Fresh speech bypasses old-audio pacing"))
        let live = try await governor.tryAcquire(.livePreview)
        await governor.release(try XCTUnwrap(live, "Live preview bypasses old-audio pacing"))
        clock.advance(30)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample))
        let originalPace = await governor.snapshot()
        let overdueStillResting = await scheduling.isRestingPacedTranscription(.overdueTranscription)
        let recentStillResting = await scheduling.isRestingPacedTranscription(.recentTranscription)
        XCTAssertTrue(overdueStillResting)
        XCTAssertFalse(recentStillResting)
        XCTAssertFalse(originalPace.isRunning, "Ten seconds of work needs more than the ordinary thirty seconds of rest")
        clock.advance(59)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample))
        let before = await governor.snapshot()
        XCTAssertFalse(before.isRunning, "A ten-second single-thread turn gets ninety seconds of rest under load")
        clock.advance(1)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample))
        let after = await governor.snapshot()
        XCTAssertEqual(after.activeKind, .overdueTranscription)
        let caughtUp = await scheduling.isRestingPacedTranscription(.overdueTranscription)
        XCTAssertFalse(caughtUp)
        await governor.release(try await old.value)
        await governor.close()
    }

    func testSavedAudioRestScalesWithCostOnlyForOlderFirstPasses() async throws {
        let cases: [(BackgroundProcessingKind, TimeInterval, TimeInterval)] = [
            (.overdueTranscription, 2, 30), (.overdueTranscription, 5, 45),
            (.overdueTranscription, 25, 90), (.recentTranscription, 10, 30)
        ]
        for (kind, run, rest) in cases {
            let clock = QuietGrantClock()
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
            let first = try await governor.tryAcquire(kind)
            clock.advance(run)
            await governor.release(try XCTUnwrap(first))
            clock.advance(rest - 1)
            let early = try await governor.tryAcquire(kind)
            XCTAssertNil(early, "\(kind) after \(run) seconds of work")
            clock.advance(1)
            let next = try await governor.tryAcquire(kind)
            await governor.release(try XCTUnwrap(next, "\(kind) allowed at \(rest) seconds of rest"))
            await governor.close()
        }
    }

    func testRecentSpeechAndDraftRepairBypassOnlyTheAdditionalOldAudioRest() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: cpuSample(cpu: 40)))
        let first = try await governor.tryAcquire(.overdueTranscription)
        clock.advance(10)
        await governor.release(try XCTUnwrap(first))
        let review = try await governor.tryAcquire(.localAudioRefinement)
        await governor.release(try XCTUnwrap(review, "Local quality review keeps its own short-pause policy"))
        clock.advance(29)
        let early = try await governor.tryAcquire(.recentTranscription)
        XCTAssertNil(early)
        clock.advance(1)
        let recent = try await governor.tryAcquire(.recentTranscription)
        clock.advance(10)
        await governor.release(try XCTUnwrap(recent, "Recent audio retains the ordinary thirty-second rest"))
        clock.advance(49)
        let old = try await governor.tryAcquire(.overdueTranscription)
        XCTAssertNil(old, "Recent audio does not erase the still-running older first-pass deadline")
        clock.advance(1)
        let ready = try await governor.tryAcquire(.overdueTranscription)
        await governor.release(try XCTUnwrap(ready))
        await governor.close()
    }

    func testOldAudioResumesAtNormalPaceAfterRecoveryAndSurvivesRenewedCPUPressure() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let first = try await governor.tryAcquire(.overdueTranscription)
        clock.advance(10)
        await governor.release(try XCTUnwrap(first))
        clock.advance(30)
        let waiting = try await governor.tryAcquire(.overdueTranscription)
        XCTAssertNil(waiting)
        for uptime in 40...55 {
            await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 10, uptime: Double(uptime))))
            if uptime < 55 { clock.advance(1) }
        }
        let resumed = try await governor.tryAcquire(.overdueTranscription)
        let permit = try XCTUnwrap(resumed)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40, uptime: 56)))
        XCTAssertFalse(permit.cancellation.isCancelled, "The longer deadline is checked only at admission")
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        XCTAssertTrue(permit.cancellation.isCancelled, "Hard resource pressure still stops an admitted turn")
        await governor.release(permit)
        clock.advance(45)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40, uptime: 100)))
        let next = try await governor.tryAcquire(.overdueTranscription)
        await governor.release(try XCTUnwrap(next))
        await governor.close()
    }

    func testQuietExplicitAndProcessNowBypassOlderAudioRestWithoutAddingToIt() async throws {
        let clock = QuietGrantClock()
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        let busy = BackgroundProcessingEnvironment(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40))
        await governor.updateEnvironment(busy)
        let first = try await governor.tryAcquire(.overdueTranscription)
        clock.advance(10)
        await governor.release(try XCTUnwrap(first))

        let requested = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.tryAcquire(.overdueTranscription)
        }
        clock.advance(10)
        await governor.release(try XCTUnwrap(requested, "Explicit requests bypass older audio rest"))
        await governor.setProcessNow(true)
        let processNow = try await governor.tryAcquire(.overdueTranscription)
        clock.advance(10)
        await governor.release(try XCTUnwrap(processNow, "Process Now starts immediately"))
        await governor.setProcessNow(false)
        scheduler.grant()
        await governor.updateEnvironment(.init(idleSeconds: 600, resourceUsage: cpuSample(cpu: 40)))
        let quiet = try await governor.tryAcquire(.overdueTranscription)
        clock.advance(10)
        await governor.release(try XCTUnwrap(quiet, "A quiet macOS grant can process older audio immediately"))

        await governor.updateEnvironment(busy)
        clock.advance(59)
        let early = try await governor.tryAcquire(.overdueTranscription)
        XCTAssertNil(early)
        clock.advance(1)
        let next = try await governor.tryAcquire(.overdueTranscription)
        await governor.release(try XCTUnwrap(next, "The initial automatic rest ends on time"))
        await governor.close()
    }

    func testCancelledOrBackwardsTimedOldAudioEarnsOnlyTheOrdinaryRest() async throws {
        for cancelled in [false, true] {
            let clock = QuietGrantClock()
            clock.advance(20)
            let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
            await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
            let first = try await governor.tryAcquire(.overdueTranscription)
            let permit = try XCTUnwrap(first)
            clock.advance(cancelled ? 10 : -10)
            if cancelled { permit.cancellation.cancel() }
            await governor.release(permit)
            clock.advance(29)
            let early = try await governor.tryAcquire(.overdueTranscription)
            XCTAssertNil(early)
            clock.advance(1)
            let next = try await governor.tryAcquire(.overdueTranscription)
            await governor.release(try XCTUnwrap(next))
            await governor.close()
        }
    }

    func testFreshOCRProgressesOverCPUBudgetPacedToOnePerTwoSeconds() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let first = try await governor.tryAcquire(.freshOCR)
        await governor.release(try XCTUnwrap(first, "Fresh OCR proceeds when only the CPU budget is exceeded"))
        let second = Task { try await governor.acquire(.freshOCR) }
        try await waitForQueue(governor, count: 1)
        let waiting = await governor.snapshot()
        XCTAssertNil(waiting.waitReason, "Progressing fresh OCR must not report waiting for CPU")
        clock.advance(1)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let early = await governor.snapshot()
        XCTAssertFalse(early.isRunning, "Second admission inside the 2 s pace waits")
        clock.advance(1)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let after = await governor.snapshot()
        XCTAssertEqual(after.activeKind, .freshOCR)
        await governor.release(try await second.value)
        await governor.close()
    }

    func testFreshOCRStillBlockedBySystemBusyAndResourcePressure() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40, system: 85)))
        let busy = try await governor.tryAcquire(.freshOCR)
        XCTAssertNil(busy)
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false,
                                               resourceUsage: cpuSample(cpu: 40)))
        let pressure = try await governor.tryAcquire(.freshOCR)
        XCTAssertNil(pressure)
        await governor.close()
    }

    func testHistoricalOCRAndRefinementStillBlockedByCPUBudget() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let historical = try await governor.tryAcquire(.historicalOCR)
        XCTAssertNil(historical)
        let refinement = try await governor.tryAcquire(.refinement)
        XCTAssertNil(refinement)
        await governor.close()
    }

    func testFreshOCRIsUnpacedWhenCPUBudgetIsNotExceeded() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 10)))
        for _ in 0..<3 {
            let optional = try await governor.tryAcquire(.freshOCR)
            await governor.release(try XCTUnwrap(optional, "No reason set: fresh OCR is not paced"))
        }
        await governor.close()
    }

    func testWaitReasonShowsCPUBudgetForBlockedHistoryWhileFreshOCRProgresses() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let history = Task { try await governor.acquire(.historicalOCR) }
        try await waitForQueue(governor, count: 1)
        let fresh = try await governor.tryAcquire(.freshOCR)
        let permit = try XCTUnwrap(fresh)
        let snapshot = await governor.snapshot()
        XCTAssertEqual(snapshot.waitReason, .cpuBudget)
        await governor.release(permit)
        history.cancel()
        do { _ = try await history.value; XCTFail("History admitted") } catch is CancellationError {}
        await governor.close()
    }

    func testFreshOCRHeldOnlyByPaceReportsNoCPUBudgetReason() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let first = try await governor.tryAcquire(.freshOCR)
        await governor.release(try XCTUnwrap(first))
        let waiting = Task { try await governor.acquire(.freshOCR) }
        try await waitForQueue(governor, count: 1)
        let snapshot = await governor.snapshot()
        XCTAssertNil(snapshot.waitReason)
        clock.advance(2)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        await governor.release(try await waiting.value)
        await governor.close()
    }

    func testDenialLogDecision() {
        typealias G = BackgroundProcessingGovernor
        XCTAssertFalse(G.shouldLogDenial(reason: nil, lastReason: nil, lastLogged: nil, now: 0))
        XCTAssertTrue(G.shouldLogDenial(reason: .cpuBudget, lastReason: nil, lastLogged: nil, now: 0))
        XCTAssertFalse(G.shouldLogDenial(reason: .cpuBudget, lastReason: .cpuBudget, lastLogged: 0, now: 599))
        XCTAssertTrue(G.shouldLogDenial(reason: .cpuBudget, lastReason: .cpuBudget, lastLogged: 0, now: 600))
        XCTAssertTrue(G.shouldLogDenial(reason: .systemBusy, lastReason: .cpuBudget, lastLogged: 0, now: 5))
    }

    private func cpuSample(cpu: Double, system: Double = 50, uptime: Double = 1) -> ResourceUsageSnapshot {
        .init(observedAt: Date(), sampleUptime: uptime, cpuPercent: cpu,
              systemCPUPercent: system, systemFiveSecondCPUPercent: system, logicalCoreCount: 10,
              oneMinute: .init(cpuPercent: cpu, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)
    }

    private func dashboardTurn(_ governor: BackgroundProcessingGovernor) async throws -> BackgroundProcessingPermit {
        try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.acquire(.dashboardRefresh)
        }
    }

    private func expectDashboardDeferral(_ governor: BackgroundProcessingGovernor) async throws {
        do {
            let turn = try await dashboardTurn(governor)
            await governor.release(turn)
            XCTFail("A manual refresh must leave capacity for speech and respect pressure")
        } catch ManualAudioWorkError.busy {}
    }

    func testDashboardYieldsToActualSpeechButNotAQuietProbeAndJoinsBeforeReuse() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let refresh = try await dashboardTurn(governor)
        let probe = try await governor.tryAcquireQuietPreview()
        XCTAssertNil(probe)
        XCTAssertFalse(refresh.cancellation.isCancelled)
        let next = Task { try await governor.acquire(.livePreview) }
        try await waitForQueue(governor, count: 1)
        XCTAssertTrue(refresh.cancellation.isCancelled)
        let blocked = await governor.snapshot()
        XCTAssertEqual(blocked.activeKind, .dashboardRefresh)
        await governor.release(refresh)
        let speech = try await next.value
        try await expectDashboardDeferral(governor)
        XCTAssertFalse(speech.cancellation.isCancelled)
        await governor.release(speech)
        try await expectDashboardDeferral(governor)
        clock.advance(3)
        let second = try await dashboardTurn(governor)
        await governor.yieldToDictation()
        XCTAssertTrue(second.cancellation.isCancelled)
        await governor.release(second)
        try await expectDashboardDeferral(governor)
        await governor.close()
    }

    func testDashboardCannotDisplaceLiveEvenWithProcessNowOrSpendPastOneMinute() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0))
        await governor.setProcessNow(true)
        let speech = try await governor.acquire(.livePreview)
        try await expectDashboardDeferral(governor)
        XCTAssertFalse(speech.cancellation.isCancelled)
        await governor.release(speech)
        let refresh = try await dashboardTurn(governor)
        clock.advance(59)
        XCTAssertFalse(refresh.cancellation.isCancelled)
        clock.advance(1)
        XCTAssertTrue(refresh.cancellation.isCancelled)
        await governor.release(refresh)
        let again = try await dashboardTurn(governor)
        await governor.livePreviewSpeechWindowArrived()
        XCTAssertTrue(again.cancellation.isCancelled)
        await governor.release(again)
        clock.advance(3)
        await governor.livePreviewSpeechWindowArrived()
        // Voice detection precedes the first eligible packet even with Process now.
        try await expectDashboardDeferral(governor)
        clock.advance(3)
        let afterPause = try await dashboardTurn(governor)
        await governor.release(afterPause)
        await governor.close()
    }

    func testDashboardDefersDuringThermalOrHostPressureAndWithdrawsWaitingRequest() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, heldBackByHeat: true))
        try await expectDashboardDeferral(governor)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40)))
        let refresh = try await dashboardTurn(governor)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: cpuSample(cpu: 40, system: 90, uptime: 2)))
        XCTAssertTrue(refresh.cancellation.isCancelled)
        await governor.release(refresh)
        try await expectDashboardDeferral(governor)
        await governor.close()

        let other = BackgroundProcessingGovernor(observeSystem: false)
        let held = try await other.acquire(.freshOCR)
        let queued = Task { try await self.dashboardTurn(other) }
        try await waitForQueue(other, count: 1)
        await other.livePreviewSpeechWindowArrived()
        do {
            _ = try await queued.value
            XCTFail("A queued refresh cannot interrupt speech")
        } catch ManualAudioWorkError.busy {}
        let state = await other.snapshot()
        XCTAssertEqual(state.waitingCount, 0)
        XCTAssertEqual(state.activeKind, .freshOCR)
        await other.release(held)
        await other.close()
    }

    func testExplicitRequestRunsDuringInteractionAndCancellationReleasesSharedSlot() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, systemAllowsProcessing: false))
        let entered = expectation(description: "Explicit request entered shared slot")
        let request = Task {
            try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                try await BackgroundProcessingContext.run(governor: governor, kind: .refinement) {
                    entered.fulfill()
                    try await Task.sleep(for: .seconds(60))
                }
            }
        }
        await fulfillment(of: [entered], timeout: 1)
        let automatic = Task { try await governor.acquire(.ambientSpeech) }
        try await waitForQueue(governor, count: 1)
        let running = await governor.snapshot()
        XCTAssertEqual(running.activeKind, .refinement)
        XCTAssertFalse(running.processNow)
        request.cancel()
        do { try await request.value; XCTFail("Explicit request ignored task cancellation") } catch is CancellationError {}
        let stopped = await governor.snapshot()
        XCTAssertFalse(stopped.isRunning)
        XCTAssertEqual(stopped.waitingCount, 1)
        automatic.cancel()
        do { _ = try await automatic.value; XCTFail("Automatic work admitted during input") } catch is CancellationError {}
        await governor.close()
    }

    func testExplicitRequestCannotBypassPressureAndKeepsItsRequestScope() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        let request = Task {
            try await BackgroundProcessingContext.$explicitRequest.withValue(true) { try await governor.acquire(.refinement) }
        }
        try await waitForQueue(governor, count: 1)
        let optional = try await BackgroundProcessingContext.$explicitRequest.withValue(true) { try await governor.tryAcquire(.refinement) }
        XCTAssertNil(optional)
        await governor.updateEnvironment(.init(idleSeconds: 0, systemAllowsProcessing: false))
        let permit = try await request.value
        await governor.updateEnvironment(.init(idleSeconds: 0, systemAllowsProcessing: false))
        await governor.setProcessNow(false)
        XCTAssertFalse(permit.cancellation.isCancelled, "Input and global override cancellation cannot cancel a separate explicit request")
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.close()
    }

    func testExplicitRequestPreemptsAutomaticWorkWithoutChangingGlobalOverride() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.setProcessNow(true)
        let automatic = try await governor.acquire(.indexing)
        let queuedAutomatic = Task { try await governor.acquire(.ambientSpeech) }
        try await waitForQueue(governor, count: 1)
        let explicit = Task {
            try await BackgroundProcessingContext.$explicitRequest.withValue(true) { try await governor.acquire(.refinement) }
        }
        try await waitForQueue(governor, count: 2)
        XCTAssertTrue(automatic.cancellation.isCancelled)
        let preempting = await governor.snapshot()
        XCTAssertTrue(preempting.processNow)
        await governor.release(automatic)
        let permit = try await explicit.value
        let admitted = await governor.snapshot()
        XCTAssertEqual(admitted.activeKind, .refinement)
        XCTAssertEqual(admitted.waitingCount, 1)
        await governor.setProcessNow(false)
        XCTAssertFalse(permit.cancellation.isCancelled)
        await governor.release(permit)
        queuedAutomatic.cancel()
        do { _ = try await queuedAutomatic.value; XCTFail("Override unexpectedly persisted") } catch is CancellationError {}
        let optional = try await BackgroundProcessingContext.$explicitRequest.withValue(true) { try await governor.tryAcquire(.refinement) }
        await governor.release(try XCTUnwrap(optional))
        await governor.close()
    }

    private func waitForQueue(_ governor: BackgroundProcessingGovernor, count: Int) async throws {
        for _ in 0..<100 {
            if await governor.snapshot().waitingCount == count { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Waiter did not enter queue")
    }

    func testIdleBoundaryAndLowPowerPermitThenInteractionCancelsNativeToken() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 299, lowPowerMode: true))
        let request = Task { try await governor.acquire(.ambientSpeech) }
        try await waitForQueue(governor, count: 1)
        await governor.updateEnvironment(.init(idleSeconds: 300, lowPowerMode: true))
        let permit = try await request.value
        XCTAssertEqual(permit.threadCount, 1)
        XCTAssertFalse(permit.cancellation.isCancelled)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.close()
    }

    func testSingleFlightWaiterCancellationAndShutdownJoin() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let first = try await governor.acquire(.ambientSpeech)
        XCTAssertEqual(first.threadCount, 1)
        let second = Task { try await governor.acquire(.indexing) }
        try await waitForQueue(governor, count: 1)
        second.cancel()
        do { _ = try await second.value; XCTFail("Cancelled waiter admitted") } catch is CancellationError {}
        let closing = Task { await governor.close() }
        for _ in 0..<100 {
            if first.cancellation.isCancelled { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(first.cancellation.isCancelled)
        let beforeRelease = await governor.snapshot()
        XCTAssertTrue(beforeRelease.isRunning)
        await governor.release(first)
        await closing.value
        do { _ = try await governor.acquire(.ambientSpeech); XCTFail("Closed governor admitted work") } catch is CancellationError {}
    }

    func testOverrideCancellationAndPressureCannotBeBypassed() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        await governor.setProcessNow(true)
        let request = Task { try await governor.acquire(.refinement) }
        try await waitForQueue(governor, count: 1)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let permit = try await request.value
        await governor.setProcessNow(false)
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        await governor.close()
    }

    func testSpeechPriorityStillEventuallyAdmitsSilence() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        var speech: [Task<BackgroundProcessingPermit, Error>] = []
        for count in 1...4 {
            speech.append(Task { try await governor.acquire(.ambientSpeech) })
            try await waitForQueue(governor, count: count)
        }
        let silence = Task { try await governor.acquire(.ambientSilence) }
        try await waitForQueue(governor, count: 5)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        for job in speech.prefix(3) { await governor.release(try await job.value) }
        let fourth = await governor.snapshot()
        XCTAssertEqual(fourth.activeKind, .ambientSilence)
        // Make a fairness failure terminate rather than leaving the test hung on its waiter.
        if fourth.activeKind != .ambientSilence { await governor.release(try await speech[3].value) }
        let silencePermit = try await silence.value
        XCTAssertFalse(silencePermit.cancellation.isCancelled)
        await governor.release(silencePermit)
        await governor.release(try await speech[3].value)
        await governor.close()
    }

    func testStartupRollbackCanReopenOnlyAfterJoinedClose() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        try await governor.reopenAfterJoinedClose() // An unused/open governor remains inert.
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let permit = try await governor.acquire(.indexing)
        let running = await governor.snapshot()
        XCTAssertEqual(running.activeKind, .indexing)
        await governor.cancelAutomaticWork()
        do { try await governor.reopenAfterJoinedClose(); XCTFail("Reopened before close") }
        catch BackgroundProcessingAdmissionError.closeIncomplete {}
        let closing = Task { await governor.close() }
        do { try await governor.reopenAfterJoinedClose(); XCTFail("Reopened with native work") }
        catch BackgroundProcessingAdmissionError.closeIncomplete {}
        await governor.release(permit)
        await closing.value
        try await governor.reopenAfterJoinedClose()
        let fresh = await governor.snapshot()
        XCTAssertFalse(fresh.isClosed)
        XCTAssertNil(fresh.activeKind)
        let staleIdle = try await governor.tryAcquire(.localSummary)
        XCTAssertNil(staleIdle, "Reopen must discard the previous idle observation")
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let resumed = try await governor.acquire(.ambientSpeech)
        XCTAssertFalse(resumed.cancellation.isCancelled)
        await governor.release(resumed)
        await governor.close()
    }

    func testQueueBoundAndCancelledOwnerDoesNotReleaseNextOwner() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        var requests: [Task<BackgroundProcessingPermit, Error>] = []
        for count in 1...64 {
            requests.append(Task { try await governor.acquire(.indexing) })
            try await waitForQueue(governor, count: count)
        }
        do {
            _ = try await governor.acquire(.ambientSpeech)
            XCTFail("Unbounded admission")
        } catch BackgroundProcessingAdmissionError.queueFull {}
        requests.forEach { $0.cancel() }
        for request in requests {
            do { _ = try await request.value; XCTFail("Cancelled request admitted") } catch is CancellationError {}
        }
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let old = try await governor.acquire(.indexing)
        await governor.release(old)
        let current = try await governor.acquire(.indexing)
        await governor.release(old)
        let snapshot = await governor.snapshot()
        XCTAssertTrue(snapshot.isRunning)
        await governor.release(current)
        await governor.close()
    }

    func testSystemDeferralAndInvalidIdleFailClosed() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: .nan))
        let request = Task { try await governor.acquire(.historicalOCR) }
        try await waitForQueue(governor, count: 1)
        await governor.updateEnvironment(.init(idleSeconds: 600, systemAllowsProcessing: false))
        let deferred = await governor.snapshot()
        XCTAssertFalse(deferred.isRunning)
        request.cancel()
        do { _ = try await request.value; XCTFail("Cancelled waiter admitted") } catch is CancellationError {}
        await governor.close()
    }

    func testOriginalPressurePrioritizesExtractionWithoutBypassingInteraction() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let speech = Task { try await governor.acquire(.ambientSpeech) }
        try await waitForQueue(governor, count: 1)
        let extraction = Task { try await governor.acquire(.historicalOCR) }
        try await waitForQueue(governor, count: 2)
        await governor.setOriginalSpoolPressure(true)
        let waiting = await governor.snapshot()
        XCTAssertTrue(waiting.originalSpoolUnderPressure)
        XCTAssertFalse(waiting.isRunning)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        await governor.release(try await extraction.value)
        await governor.release(try await speech.value)
        await governor.close()
    }

    func testNativeObserverLifecycleAndTerminalAdmissionFence() async throws {
        // Uses real CGEventSource, load/thermal readings and native scheduler/pressure sources.
        // No inference or capture is started and no user preference is changed.
        for _ in 0..<3 {
            let governor = BackgroundProcessingGovernor()
            let request = Task { try await governor.acquire(.indexing) }
            try await waitForQueue(governor, count: 1)
            await governor.cancelAutomaticWork()
            do { _ = try await request.value; XCTFail("Fenced work admitted") } catch is CancellationError {}
            do { _ = try await governor.acquire(.indexing); XCTFail("Terminal fence reopened") } catch is CancellationError {}
            async let firstClose: Void = governor.close()
            async let secondClose: Void = governor.close()
            _ = await (firstClose, secondClose)
            try await governor.reopenAfterJoinedClose()
            await governor.close()
        }
    }

    func testLateAdmissionReadCannotReplaceANewerObservation() async throws {
        let resources = HeldMonitorGovernorResources()
        let governor = BackgroundProcessingGovernor(resourceUsage: resources, monitorDelayInterval: .seconds(60))
        if let permit = try await governor.tryAcquire(.indexing) { await governor.release(permit) }
        let held = resources.holdNextRead()
        defer { held.release() }
        let older = Task { try await governor.tryAcquire(.indexing) }
        await fulfillment(of: [held.entered], timeout: 3)
        guard held.wasEntered else {
            held.release()
            _ = try await older.value
            await governor.close()
            return
        }
        if let permit = try await governor.tryAcquire(.indexing) { await governor.release(permit) }
        let latest = await governor.snapshot().resourceUsage.sampleUptime
        held.release()
        let oldPermit = try await older.value
        let after = await governor.snapshot().resourceUsage.sampleUptime
        XCTAssertNotNil(latest)
        XCTAssertEqual(after, latest, "An older read could spuriously revoke a newer review permit")
        if let oldPermit { await governor.release(oldPermit) }
        await governor.close()
    }

    func testMonitorWaitsForHeldResourceRefreshBeforeRearmingNativeDelay() async throws {
        let resources = HeldMonitorGovernorResources()
        let checkpoints = MonitorDelayCheckpoints()
        let governor = BackgroundProcessingGovernor(resourceUsage: resources,
            monitorDelayInterval: .milliseconds(20), monitorDelayCheckpoint: checkpoints.record)
        if let permit = try await governor.tryAcquire(.indexing) {
            await governor.release(permit) // Admission probe only; no indexed work is executed.
        }
        resources.resetMaximumConcurrentReads()
        let heldRead = resources.holdNextRead()
        defer { heldRead.release() }
        await fulfillment(of: [heldRead.entered], timeout: 3)
        guard heldRead.wasEntered else {
            heldRead.release()
            await joinMonitorGovernorClose(governor)
            return
        }
        let heldCounts = resources.counts
        let heldTimerCounts = checkpoints.counts

        // Six nominal timer intervals pass while the actual monitor read is held.
        await monitorDelayTestPace(.milliseconds(120))
        XCTAssertEqual(resources.counts.calls, heldCounts.calls, "A suspended refresh cannot launch another monitor read")
        XCTAssertEqual(resources.counts.active, 1)
        XCTAssertEqual(resources.counts.maximumActive, 1)
        XCTAssertEqual(checkpoints.counts, heldTimerCounts, "The next one-shot must not be armed before refresh returns")

        let followingRead = resources.holdNextRead()
        defer { followingRead.release() }
        heldRead.release()
        await fulfillment(of: [followingRead.entered], timeout: 3)
        guard followingRead.wasEntered else {
            followingRead.release()
            await joinMonitorGovernorClose(governor)
            return
        }
        XCTAssertEqual(resources.counts.calls, heldCounts.calls + 1)
        XCTAssertEqual(resources.counts.maximumActive, 1)
        XCTAssertEqual(checkpoints.counts.armed, heldTimerCounts.armed + 1)
        followingRead.release()
        await joinMonitorGovernorClose(governor)
        XCTAssertEqual(resources.counts.active, 0)
        XCTAssertEqual(checkpoints.counts.armed, checkpoints.counts.cancellations,
                       "Joined close must drain every native one-shot source")
    }

    func testConcurrentCloseJoinsHeldMonitorReadAndFencesReopenUntilRestartIsSafe() async throws {
        let resources = HeldMonitorGovernorResources()
        let checkpoints = MonitorDelayCheckpoints()
        let governor = BackgroundProcessingGovernor(resourceUsage: resources,
            monitorDelayInterval: .milliseconds(20), monitorDelayCheckpoint: checkpoints.record)
        if let permit = try await governor.tryAcquire(.indexing) {
            await governor.release(permit)
        }
        let heldRead = resources.holdNextRead()
        defer { heldRead.release() }
        await fulfillment(of: [heldRead.entered], timeout: 3)
        guard heldRead.wasEntered else {
            heldRead.release()
            await joinMonitorGovernorClose(governor)
            return
        }
        let readsBeforeClose = resources.counts.calls
        let timersBeforeClose = checkpoints.counts

        await governor.cancelAutomaticWork()
        let firstCompletion = MonitorDelayCompletion()
        let secondCompletion = MonitorDelayCompletion()
        let firstClose = Task { await firstCompletion.run { await governor.close() } }
        let secondClose = Task { await secondCompletion.run { await governor.close() } }
        defer { firstClose.cancel(); secondClose.cancel() }
        await monitorDelayTestPace(.milliseconds(120))

        XCTAssertEqual(firstCompletion.outcome, .pending, "Close must join the suspended monitor reader")
        XCTAssertEqual(secondCompletion.outcome, .pending, "Concurrent close must join the same reader")
        XCTAssertEqual(resources.counts.calls, readsBeforeClose)
        XCTAssertEqual(checkpoints.counts, timersBeforeClose)
        do {
            try await governor.reopenAfterJoinedClose()
            XCTFail("Reopen admitted a second observer before the held monitor read returned")
        } catch BackgroundProcessingAdmissionError.closeIncomplete { }
        do {
            if let permit = try await governor.tryAcquire(.indexing) { await governor.release(permit) }
            XCTFail("Closed governor admitted an observation request")
        } catch is CancellationError { }

        heldRead.release()
        await fulfillment(of: [firstCompletion.finished, secondCompletion.finished], timeout: 3)
        if firstCompletion.outcome != .pending { await firstClose.value }
        if secondCompletion.outcome != .pending { await secondClose.value }
        XCTAssertEqual(firstCompletion.outcome, .succeeded)
        XCTAssertEqual(secondCompletion.outcome, .succeeded)
        XCTAssertEqual(firstCompletion.finishCount, 1)
        XCTAssertEqual(secondCompletion.finishCount, 1)
        XCTAssertEqual(resources.counts.active, 0)
        XCTAssertEqual(checkpoints.counts.armed, checkpoints.counts.cancellations)
        guard firstCompletion.outcome == .succeeded, secondCompletion.outcome == .succeeded else { return }

        try await governor.reopenAfterJoinedClose()
        let reopened = await governor.snapshot()
        XCTAssertFalse(reopened.isClosed)
        XCTAssertFalse(reopened.isRunning)
        XCTAssertEqual(reopened.waitingCount, 0)
        XCTAssertNil(reopened.resourceUsage.sampleUptime, "Reopen must discard the previous observation")
        let countsAfterReopen = resources.counts.calls
        let timersAfterReopen = checkpoints.counts
        await monitorDelayTestPace(.milliseconds(120))
        XCTAssertEqual(resources.counts.calls, countsAfterReopen, "Reopen itself must not start an observer")
        XCTAssertEqual(checkpoints.counts, timersAfterReopen)

        if let permit = try await governor.tryAcquire(.indexing) { await governor.release(permit) }
        let restartedRead = resources.holdNextRead()
        defer { restartedRead.release() }
        await fulfillment(of: [restartedRead.entered], timeout: 3)
        XCTAssertGreaterThan(resources.counts.calls, countsAfterReopen)
        XCTAssertGreaterThan(checkpoints.counts.events, timersAfterReopen.events,
                             "Restart must receive a new actual native timer event")
        restartedRead.release()
        await joinMonitorGovernorClose(governor)
        XCTAssertEqual(resources.counts.active, 0)
        XCTAssertEqual(checkpoints.counts.armed, checkpoints.counts.cancellations)
    }

    private func joinMonitorGovernorClose(_ governor: BackgroundProcessingGovernor) async {
        let completion = MonitorDelayCompletion()
        let close = Task { await completion.run { await governor.close() } }
        await fulfillment(of: [completion.finished], timeout: 3)
        if completion.outcome != .pending { await close.value }
        else { close.cancel() }
        XCTAssertEqual(completion.outcome, .succeeded)
    }

    func testNativeObserverSustainedWakeAndJoinedRestart() async throws {
        guard ProcessInfo.processInfo.environment["RETRACE_TEST_NATIVE_GOVERNOR_SOAK"] == "1" else {
            throw XCTSkip("Explicit native governor soak is not enabled")
        }

        // The real governor, resource probe/series and scheduling bridges contain no Log calls.
        // No metric callback, service container, store, preference, capture or inference is used;
        // release builds therefore do not rely on the debug-only file-logging switch for isolation.
        let sampler = ResourceUsageMonitor()
        let governor = BackgroundProcessingGovernor(resourceUsage: sampler)
        let pacingQueue = DispatchQueue(label: "com.retrace.tests.native-governor-soak", qos: .utility)
        do {
            await sampler.start(recordMinute: nil)
            if let permit = try await governor.tryAcquire(.indexing) {
                await governor.release(permit) // Probe admission only; never execute indexed work.
            }

            let started = NativeResourceUsageProbe.uptime
            var samples = Set<Double>()
            var lastSample: Double?
            while NativeResourceUsageProbe.uptime - started < 90 {
                try Task.checkCancellation()
                let snapshot = await governor.snapshot()
                let observed = NativeResourceUsageProbe.uptime
                try requireNativeSoak(!snapshot.isClosed && !snapshot.isRunning &&
                    snapshot.activeKind == nil && snapshot.waitingCount == 0,
                    "Native observation unexpectedly closed, acquired work or retained waiters")
                if let sample = snapshot.resourceUsage.sampleUptime {
                    try requireNativeSoak(sample.isFinite && sample > 0 &&
                        sample <= observed && sample >= (lastSample ?? sample),
                        "Cached native resource sample has invalid or regressing uptime")
                    samples.insert(sample)
                    lastSample = sample
                }
                if observed - started >= 3 {
                    let age = snapshot.resourceUsage.sampleUptime.map { observed - $0 } ?? .infinity
                    try requireNativeSoak(age >= 0 && age <= 3,
                                          "Native observer exceeded the three-second sample freshness bound")
                }
                await nativeSoakPace(on: pacingQueue)
            }
            try requireNativeSoak(samples.count >= 60,
                                  "Native observation did not deliver 60 distinct cached resource samples")
            let finalObservation = await governor.snapshot()
            let finished = NativeResourceUsageProbe.uptime
            let finalAge = finalObservation.resourceUsage.sampleUptime.map { finished - $0 } ?? .infinity
            try requireNativeSoak(finalAge >= 0 && finalAge <= 3,
                                  "Native observer stopped refreshing before the 90-second observation ended")

            await governor.close()
            let closed = await governor.snapshot()
            try requireNativeSoak(closed.isClosed && !closed.isRunning &&
                closed.activeKind == nil && closed.waitingCount == 0,
                "Joined governor close retained active work or waiters")
            var terminalAdmissionDenied = false
            do {
                if let permit = try await governor.tryAcquire(.indexing) {
                    await governor.release(permit)
                }
            } catch is CancellationError {
                terminalAdmissionDenied = true
            }
            try requireNativeSoak(terminalAdmissionDenied, "Joined close did not deny further admission")

            try await governor.reopenAfterJoinedClose()
            let reopened = await governor.snapshot()
            try requireNativeSoak(!reopened.isClosed && !reopened.isRunning &&
                reopened.waitingCount == 0 && reopened.resourceUsage.sampleUptime == nil,
                "Reopened governor retained observations or started work before admission")
            let restarted = NativeResourceUsageProbe.uptime
            if let permit = try await governor.tryAcquire(.indexing) {
                await governor.release(permit)
            }
            var restartedSamples = Set<Double>()
            while NativeResourceUsageProbe.uptime - restarted < 6 && restartedSamples.count < 3 {
                try Task.checkCancellation()
                let snapshot = await governor.snapshot()
                let observed = NativeResourceUsageProbe.uptime
                try requireNativeSoak(!snapshot.isClosed && !snapshot.isRunning &&
                    snapshot.activeKind == nil && snapshot.waitingCount == 0,
                    "Restarted native observation unexpectedly closed or started work")
                if observed - restarted < 6, let sample = snapshot.resourceUsage.sampleUptime,
                   sample.isFinite && sample > restarted && sample <= observed {
                    restartedSamples.insert(sample)
                }
                if restartedSamples.count < 3 { await nativeSoakPace(on: pacingQueue) }
            }
            try requireNativeSoak(restartedSamples.count >= 3,
                                  "Restarted observer did not deliver three fresh samples within six seconds")
            await governor.close()
            await sampler.close()
            let stoppedSampler = await sampler.snapshot()
            try requireNativeSoak(!stoppedSampler.isCurrent, "Joined sampler close left current measurements")
            try Task.checkCancellation()
            print("RETRACE_NATIVE_GOVERNOR_SOAK_COMPLETE")
        } catch {
            // Join in ownership order even when an assertion, admission or cancellation fails.
            await governor.close()
            await sampler.close()
            throw error
        }
    }

    private func requireNativeSoak(_ condition: Bool, _ message: String,
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        guard condition else {
            XCTFail(message, file: file, line: line)
            throw NativeGovernorSoakFailure.failedAssertion
        }
    }

    private func nativeSoakPace(on queue: DispatchQueue) async {
        // Sequential dispatch pacing avoids adding another Task.sleep loop to this diagnostic.
        await withCheckedContinuation { continuation in
            queue.asyncAfter(deadline: .now() + .milliseconds(500)) { continuation.resume() }
        }
    }

    func testOptionalWorkNeverWaitsOrJumpsQueuedWork() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let unavailable = try await governor.tryAcquire(.localSummary)
        XCTAssertNil(unavailable)
        await governor.updateEnvironment(.init(idleSeconds: 600))
        let available = try await governor.tryAcquire(.localSummary)
        let permit = try XCTUnwrap(available)
        let busy = try await governor.tryAcquire(.localSummary)
        XCTAssertNil(busy)
        await governor.release(permit)
        await governor.close()
        do { _ = try await governor.tryAcquire(.localSummary); XCTFail("Closed optional admission") } catch is CancellationError {}
    }
}

private enum NativeGovernorSoakFailure: Error { case failedAssertion }

/// Only the cached resource-read boundary is held. The governor's scheduler,
/// memory-pressure source, monitor queue and one-shot timers remain native.
private final class HeldMonitorGovernorResources: ResourceUsageProviding, @unchecked Sendable {
    struct Counts {
        var calls = 0
        var active = 0
        var maximumActive = 0
    }
    final class HeldRead: @unchecked Sendable {
        let entered = XCTestExpectation(description: "Actual governor monitor requested its resource snapshot")
        private let gate = MonitorDelayAsyncGate()
        private let lock = NSLock()
        private var observed = false
        var wasEntered: Bool { lock.withLock { observed } }
        func markEntered() {
            lock.withLock { observed = true }
            entered.fulfill()
        }
        func wait() async { await gate.wait() }
        func release() { gate.open() }
    }
    private let lock = NSLock()
    private var value = Counts()
    private var nextHold: HeldRead?
    var counts: Counts { lock.withLock { value } }
    func resetMaximumConcurrentReads() {
        lock.withLock { value.maximumActive = value.active }
    }
    func holdNextRead() -> HeldRead {
        lock.withLock {
            precondition(nextHold == nil, "A pending hold must first be consumed by a native read")
            let hold = HeldRead()
            nextHold = hold
            return hold
        }
    }
    func snapshot() async -> ResourceUsageSnapshot {
        let (hold, readNumber) = lock.withLock {
            value.calls += 1
            value.active += 1
            value.maximumActive = max(value.maximumActive, value.active)
            let hold = nextHold
            nextHold = nil
            return (hold, value.calls)
        }
        if let hold {
            hold.markEntered()
            await hold.wait() // Cancellation cannot stand in for the owner's joined reader return.
        }
        lock.withLock { value.active -= 1 }
        return .init(sampleUptime: Double(readNumber))
    }
}

final class ConsumableBackgroundGrant: BackgroundActivityScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var available = true
    var allowsProcessing: Bool { lock.withLock { available } }
    func grant() { lock.withLock { available = true } }
    func start() { }
    func finish(deferred: Bool) { lock.withLock { available = false } }
    func invalidate() { finish(deferred: true) }
}

final class QuietGrantClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private final class AutomaticReviewEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [BackgroundProcessingGovernor.AutomaticReviewEvent] = []
    var values: [BackgroundProcessingGovernor.AutomaticReviewEvent] { lock.withLock { events } }

    func append(_ event: BackgroundProcessingGovernor.AutomaticReviewEvent) {
        lock.withLock { events.append(event) }
    }
}
