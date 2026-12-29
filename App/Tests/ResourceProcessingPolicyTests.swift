import XCTest
import Shared
@testable import App

final class ResourceProcessingPolicyTests: XCTestCase {
    func testCaptureNearBudgetCanRecoverWithoutFallingBelowFifteenPercent() {
        var policy = ResourceProcessingPolicy()
        policy.update(sample(0, cpu: 40), idleSeconds: 0)
        for time in 1...15 {
            policy.update(sample(Double(time), cpu: 19), idleSeconds: 0)
            XCTAssertEqual(policy.reason, .cpuBudget)
        }
        policy.update(sample(16, cpu: 19), idleSeconds: 0)
        XCTAssertNil(policy.reason, "Capture alone can use 15–20%; recovery must not permanently starve fresh text")
        policy.update(sample(17, cpu: 21), idleSeconds: 0)
        XCTAssertEqual(policy.reason, .cpuBudget, "New work still stops above the target")
        for time in 18...33 { policy.update(sample(Double(time), cpu: 20), idleSeconds: 0) }
        XCTAssertEqual(policy.reason, .cpuBudget, "The target itself leaves no measured capacity")
    }

    func testActiveBudgetAndContinuousRecoveryHysteresis() {
        var policy = ResourceProcessingPolicy()
        policy.update(sample(10, cpu: 25), idleSeconds: 0)
        XCTAssertEqual(policy.reason, .cpuBudget)
        for time in 11...25 {
            policy.update(sample(Double(time), cpu: 10), idleSeconds: 0)
            XCTAssertEqual(policy.reason, .cpuBudget)
        }
        policy.update(sample(26, cpu: 10), idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testMissingSampleBreaksRecoveryAndDoesNotMeanIdle() {
        var policy = ResourceProcessingPolicy()
        policy.update(sample(0, cpu: 25), idleSeconds: 0)
        for time in 1...10 { policy.update(sample(Double(time), cpu: 10), idleSeconds: 0) }
        policy.update(.unavailable, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .measurementsUnavailable)
        for time in 11...25 { policy.update(sample(Double(time), cpu: 10), idleSeconds: 0) }
        XCTAssertEqual(policy.reason, .cpuBudget)
        policy.update(sample(26, cpu: 10), idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testQuietCatchUpDoesNotUseActiveBudgetButHonoursSystemOverload() {
        var policy = ResourceProcessingPolicy()
        policy.update(sample(0, cpu: 300), idleSeconds: 600)
        XCTAssertNil(policy.reason)
        policy.update(sample(1, cpu: 300, system: 85), idleSeconds: 600)
        XCTAssertEqual(policy.reason, .systemBusy)
        for time in 2...17 { policy.update(sample(Double(time), cpu: 300, system: 50), idleSeconds: 600) }
        XCTAssertNil(policy.reason)
        policy.update(sample(18, cpu: 300), idleSeconds: 0)
        XCTAssertEqual(policy.reason, .cpuBudget)
    }

    func testProducerRecoveryContinuesBetweenPollsWhileActiveAppBudgetStillApplies() {
        var samples = HostCPUFixture(appPercent: 25)
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time, hostPercent: 90) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)

        for time in 6...22 { samples.append(time) }
        let cachedSample = samples.snapshot
        for _ in 0..<20 { policy.update(cachedSample, idleSeconds: 0) }
        XCTAssertEqual(policy.reason, .systemBusy, "Repeated polls cannot advance the recovery clock")

        samples.append(23)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .cpuBudget, "Only the host hold cleared after 15 measured seconds")
    }

    func testProducerLatchesOverloadThatOccursBetweenConsumerPolls() {
        var samples = HostCPUFixture()
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertNil(policy.reason)

        for time in 6...10 { samples.append(time, hostPercent: 100) }
        for time in 11...15 { samples.append(time) }
        XCTAssertEqual(samples.snapshot.systemFiveSecondCPUPercent, 50)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)

        for time in 16...29 { samples.append(time) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testProducerGapRestartsRecoveryEvenWithCurrentFiveSecondAverage() {
        var samples = HostCPUFixture()
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time, hostPercent: 90) }
        for time in 6...16 { samples.append(time) }
        samples.append(20)
        XCTAssertEqual(samples.snapshot.systemFiveSecondCPUPercent, 50)

        for time in 21...34 { samples.append(time) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)
        samples.append(35)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testProducerMissingHostCountersBreakRecoveryAndRequireCompleteCoverage() {
        var samples = HostCPUFixture()
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time, hostPercent: 90) }
        for time in 6...15 { samples.append(time) }
        samples.append(16, hasHostCounter: false)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .measurementsUnavailable)

        for time in 17...21 { samples.append(time) }
        XCTAssertTrue(samples.snapshot.isCurrent)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .measurementsUnavailable, "The latest interval alone is insufficient")

        for time in 22...36 { samples.append(time) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)
        samples.append(37)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testProducerInvalidAppCounterBreaksHostRecovery() {
        var samples = HostCPUFixture()
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time, hostPercent: 90) }
        for time in 6...15 { samples.append(time) }
        samples.append(16, hasAppCounter: false)
        XCTAssertEqual(samples.snapshot.systemFiveSecondCPUPercent, 50)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .measurementsUnavailable)

        for time in 17...32 { samples.append(time) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)
        samples.append(33)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testProducerRecoveryAtSixtyEightRestartsAfterSeventyOne() {
        var samples = HostCPUFixture()
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time, hostPercent: 90) }
        for time in 6...19 { samples.append(time, hostPercent: 68) }
        for time in 20...24 { samples.append(time, hostPercent: 71) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)

        for time in 25...40 { samples.append(time, hostPercent: 68) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)
        samples.append(41, hostPercent: 68)
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testProducerStateRequiresCurrentMatchingMeasurement() throws {
        var samples = HostCPUFixture()
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time) }
        let current = samples.snapshot
        let observed = try XCTUnwrap(current.hostCPULoad)
        XCTAssertFalse(observed.isOverloaded)

        var stale = current
        stale.isCurrent = false
        XCTAssertEqual(stale.hostCPULoad, observed)
        policy.update(stale, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .measurementsUnavailable)

        var replacedMeasurement = current
        replacedMeasurement.sampleUptime = 6
        policy.update(replacedMeasurement, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .measurementsUnavailable)

        var invalid = current
        invalid.systemFiveSecondCPUPercent = .nan
        policy.update(invalid, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .measurementsUnavailable)

        policy.update(current, idleSeconds: 0)
        XCTAssertNil(policy.reason)
    }

    func testDelayedOlderProducerSnapshotCannotClearObservedOverload() {
        var samples = HostCPUFixture()
        var policy = ResourceProcessingPolicy()
        for time in 0...5 { samples.append(time) }
        let delayed = samples.snapshot
        for time in 6...10 { samples.append(time, hostPercent: 90) }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)

        for _ in 0..<2 {
            policy.update(delayed, idleSeconds: 0)
            XCTAssertEqual(policy.reason, .measurementsUnavailable)
        }
        policy.update(samples.snapshot, idleSeconds: 0)
        XCTAssertEqual(policy.reason, .systemBusy)
    }

    func testFreshOCRCanPassQueuedHistoricalWorkDuringInteraction() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(1, cpu: 10)))
        let historical = Task { try await governor.acquire(.historicalOCR) }
        for _ in 0..<100 {
            if await governor.snapshot().waitingCount == 1 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let optional = try await governor.tryAcquire(.freshOCR)
        let permit = try XCTUnwrap(optional, "A deferred history waiter must not block fresh OCR")
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(2, cpu: 30)))
        XCTAssertFalse(permit.cancellation.isCancelled, "An admitted bounded fresh job can finish its own CPU burst")
        await governor.release(permit)
        // The 2 s pace is asserted deterministically in BackgroundProcessingGovernorTests
        // (injected clock); this real-clock test makes no timing assumption.
        historical.cancel()
        do { _ = try await historical.value; XCTFail("History admitted during input") } catch is CancellationError {}
        await governor.close()
    }

    func testFirstPassProgressesAboveAppSoftBudgetButHonoursHostPressure() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(1, cpu: 40)))
        let optional = try await governor.tryAcquire(.freshTranscription)
        let permit = try XCTUnwrap(optional, "Recording CPU above the soft target cannot suppress all first-pass text")
        clock.advance(1)
        await governor.release(permit)
        let refinement = try await governor.tryAcquire(.refinement)
        XCTAssertNil(refinement)
        let ocr = try await governor.tryAcquire(.freshOCR)
        await governor.release(try XCTUnwrap(ocr, "Fresh OCR shares the protected admission, paced to one per 2 s"))
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(2, cpu: 40, system: 85)))
        let overloaded = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(overloaded, "System overload still prevents admission")
        for time in 3...17 {
            clock.advance(1)
            await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(Double(time), cpu: 46, system: 55)))
        }
        let premature = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(premature)
        clock.advance(1)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(18, cpu: 46, system: 55)))
        let recovered = try await governor.tryAcquire(.freshTranscription)
        await governor.release(try XCTUnwrap(recovered, "Live text must resume when host load has recovered even while recording is above the app-only CPU budget"))
        let history = try await governor.tryAcquire(.refinement)
        XCTAssertNil(history)
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false))
        let pressure = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(pressure)
        await governor.close()
    }

    func testLivePreviewResumesAfterMeasuredHostRecoveryWhileSavedWorkWaits() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(1, cpu: 40, system: 86)))
        let overloaded = try await governor.tryAcquire(.livePreview)
        XCTAssertNil(overloaded)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(2, cpu: 40, system: 72)))
        let stillBusy = try await governor.tryAcquire(.livePreview)
        XCTAssertNil(stillBusy)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(3, cpu: 40, system: 69)))
        let saved = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(saved)
        let recovered = try await governor.tryAcquire(.livePreview)
        let preview = try XCTUnwrap(recovered)
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false,
                                               resourceUsage: sample(4, cpu: 40, system: 69)))
        XCTAssertTrue(preview.cancellation.isCancelled, "Thermal and memory pressure still cancel an admitted preview")
        await governor.release(preview)
        let blocked = try await governor.tryAcquire(.livePreview)
        XCTAssertNil(blocked)
        await governor.close()
    }

    func testConversationOverlapRunsAtHighAppLoadWithPacingAndHardPressureLimits() async throws {
        let clock = ConversationOverlapTestClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.time })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(1, cpu: 42)))
        let first = try await governor.tryAcquire(.conversationOverlap)
        let permit = try XCTUnwrap(first)
        XCTAssertEqual(permit.threadCount, 1)
        let ocr = Task { try await governor.acquire(.freshOCR) }
        for _ in 0..<1_000 {
            if await governor.snapshot().waitingCount == 1 { break }
            await Task.yield()
        }
        let beforeRelease = await governor.snapshot()
        XCTAssertEqual(beforeRelease.waitingCount, 1)
        XCTAssertFalse(permit.cancellation.isCancelled, "Periodic OCR must not restart a visible reader check")
        await governor.release(permit)
        let ocrPermit = try await ocr.value
        await governor.release(ocrPermit)
        let paced = try await governor.tryAcquire(.conversationOverlap)
        XCTAssertNil(paced)
        clock.advance(to: 13)
        let afterPacing = try await governor.tryAcquire(.conversationOverlap)
        let second = try XCTUnwrap(afterPacing)
        await governor.updateEnvironment(.init(idleSeconds: 0, pressureAllowsProcessing: false,
                                               resourceUsage: sample(2, cpu: 42)))
        XCTAssertTrue(second.cancellation.isCancelled)
        await governor.release(second)
        clock.advance(to: 26)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(3, cpu: 42, system: 85)))
        let hostBusy = try await governor.tryAcquire(.conversationOverlap)
        XCTAssertNil(hostBusy)
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: .unavailable))
        let noMeasurement = try await governor.tryAcquire(.conversationOverlap)
        XCTAssertNil(noMeasurement)
        await governor.close()
    }

    func testVisibleOverlapGetsATurnAmidQueuedSavedWork() async throws {
        // All four contenders are eligible. Exercise the priority rule
        // independently of how long the test process took to enqueue them.
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        await governor.updateEnvironment(.init(idleSeconds: 0, resourceUsage: sample(1, cpu: 42)))
        let firstSaved = try await governor.acquire(.freshTranscription)
        let overlap = Task { try await governor.acquire(.conversationOverlap) }
        defer { overlap.cancel() }
        try await waitForOverlapQueue(governor, count: 1)
        var saved: [Task<BackgroundProcessingPermit, Error>] = []
        defer { saved.forEach { $0.cancel() } }
        for count in 2...4 {
            saved.append(Task { try await governor.acquire(.freshTranscription) })
            try await waitForOverlapQueue(governor, count: count)
        }
        await governor.release(firstSaved)
        await governor.release(try await saved[0].value)
        await governor.release(try await saved[1].value)
        let active = await governor.snapshot()
        XCTAssertEqual(active.activeKind, .conversationOverlap)
        XCTAssertEqual(active.waitingCount, 1)
        guard active.activeKind == .conversationOverlap else {
            await governor.release(try await saved[2].value)
            await governor.release(try await overlap.value)
            await governor.close()
            return
        }
        let proof = try await overlap.value
        XCTAssertEqual(proof.threadCount, 1)
        await governor.release(proof)
        await governor.release(try await saved[2].value)
        await governor.close()
    }

    func testVisibleOverlapCanRunDuringSavedAudioRest() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let working = BackgroundProcessingEnvironment(idleSeconds: 1, resourceUsage: sample(1, cpu: 42))
        await governor.updateEnvironment(working)
        let first = try await governor.acquire(.freshTranscription)
        let next = Task { try await governor.acquire(.freshTranscription) }
        let overlap = Task { try await governor.acquire(.conversationOverlap) }
        defer { next.cancel(); overlap.cancel() }
        try await waitForOverlapQueue(governor, count: 2)
        clock.advance(3)
        await governor.release(first)
        let duringRest = await governor.snapshot()
        XCTAssertEqual(duringRest.activeKind, .conversationOverlap)
        guard duringRest.activeKind == .conversationOverlap else { return }
        await governor.release(try await overlap.value)
        let waiting = await governor.snapshot()
        XCTAssertEqual(waiting.waitReason, .audioPacing)
        clock.advance(6)
        await governor.updateEnvironment(working)
        let resumed = await governor.snapshot()
        XCTAssertEqual(resumed.activeKind, .freshTranscription)
        guard resumed.activeKind == .freshTranscription else { return }
        await governor.release(try await next.value)
        await governor.close()
    }

    private func waitForOverlapQueue(_ governor: BackgroundProcessingGovernor, count: Int) async throws {
        for _ in 0..<1_000 {
            if await governor.snapshot().waitingCount == count { return }
            await Task.yield()
        }
        throw CocoaError(.userCancelled)
    }

    private func sample(_ time: Double, cpu: Double, system: Double = 50) -> ResourceUsageSnapshot {
        .init(observedAt: Date(), sampleUptime: time, cpuPercent: cpu,
              systemCPUPercent: system, systemFiveSecondCPUPercent: system,
              logicalCoreCount: 10, oneMinute: .init(cpuPercent: cpu, sampledSeconds: 60, elapsedSeconds: 60),
              isCurrent: true)
    }
}

private struct HostCPUFixture {
    private let appPercent: Double
    private var series = ResourceUsageSeries()
    private var lastSecond = 0
    private var busyTicks: UInt32 = 0
    private var idleTicks: UInt32 = 0

    init(appPercent: Double = 10) { self.appPercent = appPercent }

    var snapshot: ResourceUsageSnapshot { series.snapshot }

    mutating func append(_ second: Int, hostPercent: UInt32 = 50, hasHostCounter: Bool = true,
                         hasAppCounter: Bool = true) {
        let elapsed = UInt32(second - lastSecond)
        lastSecond = second
        busyTicks += hostPercent * elapsed
        idleTicks += (100 - hostPercent) * elapsed
        series.append(.init(uptime: Double(second), date: Date(timeIntervalSince1970: Double(second)),
                            cpuSeconds: hasAppCounter ? Double(second) * appPercent / 100 : nil,
                            systemTicks: hasHostCounter
                                ? .init(user: busyTicks, system: 0, idle: idleTicks, nice: 0) : nil,
                            physicalFootprintBytes: nil, logicalCoreCount: 10))
    }
}

private final class ConversationOverlapTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 0
    var time: TimeInterval { lock.withLock { now } }
    func advance(to time: TimeInterval) { lock.withLock { now = time } }
}
