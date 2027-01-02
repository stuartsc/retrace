import XCTest
import Database
import Shared
@testable import Processing

final class AudioRefinementSchedulingPolicyTests: XCTestCase {
    func testUnavailableModelEndsSinglePermitWithoutAdvancingAQueue() async {
        var priority = AudioReviewPriority()
        for _ in 0..<3 { await priority.runTurn { _ in true } }
        let failed = ReviewTurnProbe()
        await priority.runAutomaticTurn { lane in
            _ = await failed.attempt(lane)
            return .unavailable
        }
        let probes = await failed.turns
        XCTAssertEqual(probes, [.historicalQuality])
        XCTAssertTrue(priority.owesHistoricalTurn)

        let retry = ReviewTurnProbe()
        await priority.runAutomaticTurn { lane in
            _ = await retry.attempt(lane)
            return .submitted
        }
        let attempts = await retry.turns
        XCTAssertEqual(attempts, probes)
        XCTAssertFalse(priority.owesHistoricalTurn)
    }

    func testExtraMediaAndOverlapChecksShareThreeSelectionsAndOneDeadline() {
        let start = ContinuousClock.now
        var screening = RefinementScreening(now: start)
        let end = start.advanced(by: .milliseconds(250))
        XCTAssertEqual(screening.selectionDeadline, end)
        XCTAssertNil(screening.lookupDeadline)
        for _ in 0..<2 {
            XCTAssertTrue(screening.canSelect(at: start))
            screening.select()
            screening.skipBeforeInference()
            XCTAssertEqual(screening.lookupDeadline, end)
            XCTAssertEqual(screening.attempts, 0)
        }
        XCTAssertTrue(screening.canSelect(at: start.advanced(by: .milliseconds(249))))
        XCTAssertFalse(screening.canSelect(at: end))
        screening.select()
        XCTAssertEqual(screening.attempts, 1)
        screening.skipBeforeInference()
        XCTAssertFalse(screening.canSelect(at: start))

        let shorter = start.advanced(by: .milliseconds(50))
        AudioTranscriptionQueries.$reviewSelectionDeadline.withValue(shorter) {
            var bounded = RefinementScreening(now: start)
            bounded.select()
            bounded.skipBeforeInference()
            XCTAssertEqual(bounded.selectionDeadline, shorter)
            XCTAssertEqual(bounded.lookupDeadline, shorter)
            XCTAssertFalse(bounded.canSelect(at: shorter))
        }
    }

    func testMissingManifestCannotContinueAfterRevocationOrDuringAnExplicitRead() {
        let fence = NativeMutationFence()
        let failure = AudioRefinementMediaError.missingManifest(fence)
        func verdict(privacy: NativeMutationFence?) -> AudioRefinementBatchResult {
            .mediaFailure(failure, automatic: true, requiresManifest: true, privacy: privacy)
        }
        guard case .absentInput(.manifest) = verdict(privacy: nil) else {
            return XCTFail("A registered automatic search can check the next recording")
        }
        BackgroundProcessingContext.$explicitRequest.withValue(true) {
            guard case .failed(.media, _) = verdict(privacy: nil) else {
                return XCTFail("Keep explicit review failure semantics")
            }
        }
        let closed = NativeMutationFence()
        closed.invalidate()
        guard case .deferred(.media, _) = verdict(privacy: closed) else {
            return XCTFail("The outer authorisation was withdrawn")
        }
        fence.invalidate()
        guard case .deferred(.media, _) = verdict(privacy: nil) else {
            return XCTFail("The manifest authorisation was withdrawn")
        }
    }

    func testMissedWorkGetsBothChecksAndStillReservesOldestWork() async {
        var policy = AudioReviewPriority()
        let expected: [AudioReviewPriority.Lane] = [
            .missedQuality, .missedQuality, .missedContext, .historicalQuality,
            .missedQuality, .missedQuality, .missedContext, .historicalContext
        ]
        for lane in expected {
            let probe = ReviewTurnProbe(eligible: [.missedQuality, .missedContext, .historicalQuality, .historicalContext])
            await policy.runTurn { await probe.attempt($0) }
            let turns = await probe.turns
            XCTAssertEqual(turns.last, lane)
            if lane == .missedQuality || lane == .missedContext {
                XCTAssertEqual(Set(turns.prefix(2)), [.recentQuality, .recentContext])
            } else {
                XCTAssertEqual(turns, [lane])
            }
        }
    }

    func testFreshSpeechPreemptsMissedChecksAndRevocationStopsFallback() async {
        var policy = AudioReviewPriority()
        let empty = ReviewTurnProbe(eligible: [.missedContext])
        await policy.runTurn { await empty.attempt($0) }
        let first = await empty.turns
        XCTAssertEqual(first, [.recentQuality, .recentContext, .missedQuality, .missedContext])
        let fresh = ReviewTurnProbe()
        await policy.runTurn { await fresh.attempt($0) }
        let second = await fresh.turns
        XCTAssertEqual(second, [.recentQuality])

        let permit = BackgroundProcessingPermit(threadCount: 1)
        let cancel = ReviewTurnProbe(eligible: [.historicalQuality])
        await BackgroundProcessingContext.$permit.withValue(permit) {
            await policy.runTurn { lane in
                if lane == .missedQuality { permit.cancellation.cancel() }
                return await cancel.attempt(lane)
            }
        }
        let attempts = await cancel.turns
        XCTAssertEqual(attempts.last, .missedQuality)
    }

    func testMissedBoundsFollowTheTimeOfAdmission() {
        let firstAdmission = Date(timeIntervalSince1970: 1_800_000_000)
        for now in [firstAdmission, firstAdmission.addingTimeInterval(1)] {
            let freshCutoff = now.addingTimeInterval(-15 * 60)
            let missedCutoff = now.addingTimeInterval(-7 * 86_400)
            for lane in [AudioReviewPriority.Lane.missedQuality, .missedContext] {
                let span = lane.bounds(recentSince: freshCutoff)
                XCTAssertEqual(span.since, missedCutoff)
                XCTAssertEqual(span.before, freshCutoff)
            }
            for lane in [AudioReviewPriority.Lane.recentQuality, .recentContext] {
                let span = lane.bounds(recentSince: freshCutoff)
                XCTAssertEqual(span.since, freshCutoff)
                XCTAssertNil(span.before)
            }
            for lane in [AudioReviewPriority.Lane.historicalQuality, .historicalContext] {
                let span = lane.bounds(recentSince: freshCutoff)
                XCTAssertNil(span.since)
                XCTAssertEqual(span.before, freshCutoff)
            }
        }
    }

    func testRecentOnlyTurnCanServeMissedWorkAndSkipsHistoricalFallback() async {
        var policy = AudioReviewPriority()
        let missed = ReviewTurnProbe(eligible: [.missedContext, .historicalQuality])
        await policy.runTurn(recentOnly: true) { await missed.attempt($0) }
        let missedTurns = await missed.turns
        XCTAssertEqual(missedTurns, [.recentQuality, .recentContext, .missedQuality, .missedContext])

        let history = ReviewTurnProbe(eligible: [.historicalQuality])
        await policy.runTurn(recentOnly: true) { await history.attempt($0) }
        let historicalTurns = await history.turns
        XCTAssertEqual(historicalTurns, [.recentQuality, .recentContext, .missedQuality, .missedContext])
    }

    func testRecentOnlyTurnsLeaveDueHistoryForNormalAdmission() async {
        var policy = AudioReviewPriority()
        let early = ReviewTurnProbe()
        for _ in 0..<4 {
            await policy.runTurn(recentOnly: true) { await early.attempt($0) }
        }
        let earlyTurns = await early.turns
        XCTAssertEqual(earlyTurns, [.recentQuality, .recentQuality, .recentContext])
        XCTAssertTrue(policy.owesHistoricalTurn)

        let empty = ReviewTurnProbe(eligible: [.historicalQuality])
        await policy.runTurn(recentOnly: true) { await empty.attempt($0) }
        let emptyTurns = await empty.turns
        XCTAssertTrue(emptyTurns.isEmpty)

        let normal = ReviewTurnProbe()
        await policy.runTurn { await normal.attempt($0) }
        let normalTurns = await normal.turns
        XCTAssertEqual(normalTurns, [.historicalQuality])
        XCTAssertFalse(policy.owesHistoricalTurn)
    }

    func testRecentContextGetsThirdTurnAndHistoryRotatesEveryFourthTurnDuringBurst() async {
        var policy = AudioReviewPriority()
        let expected: [AudioReviewPriority.Lane] = [
            .recentQuality, .recentQuality, .recentContext, .historicalQuality,
            .recentQuality, .recentQuality, .recentContext, .historicalContext
        ]
        for lane in expected {
            let probe = ReviewTurnProbe()
            await policy.runTurn { await probe.attempt($0) }
            let turns = await probe.turns
            XCTAssertEqual(turns, [lane], "An attempted recording consumes its permit")
        }
    }

    func testSustainedFreshSpeechStillLetsBothMissedChecksAdvance() async {
        var policy = AudioReviewPriority()
        var served: [AudioReviewPriority.Lane] = []
        for _ in 0..<36 {
            let probe = ReviewTurnProbe()
            await policy.runTurn { await probe.attempt($0) }
            let turns = await probe.turns
            XCTAssertEqual(turns.count, 1)
            served.append(contentsOf: turns)
        }
        let recovered = served.filter { $0 == .missedQuality || $0 == .missedContext }
        XCTAssertEqual(recovered, [.missedQuality, .missedQuality, .missedContext])
        for (index, lane) in served.enumerated() {
            switch index % 4 {
            case 0: XCTAssertEqual(lane, .recentQuality)
            case 1 where index % 12 == 9: XCTAssertTrue(lane == .missedQuality || lane == .missedContext)
            case 1: XCTAssertEqual(lane, .recentQuality)
            case 2: XCTAssertEqual(lane, .recentContext)
            default: XCTAssertEqual(lane, index % 8 == 3 ? .historicalQuality : .historicalContext)
            }
        }
    }

    func testMissedSpeechCanUseExistingLongTurnsWithoutMovingRecentOrHistoricalReservations() async {
        typealias Lane = AudioReviewPriority.Lane
        var policy = AudioReviewPriority()
        var retry: Lane?
        var paid: [Lane] = []
        var completed: [Lane] = []
        for slot in 1...54 {
            let long = slot.isMultiple(of: 3)
            let probe = ReviewTurnProbe()
            await policy.runAutomaticTurn(recoveringMissed: long ? retry : nil) { lane in
                await probe.attempt(lane) ? .submitted : .noRequest
            }
            let attempts = await probe.turns
            XCTAssertEqual(attempts.count, 1)
            guard let lane = attempts.first else { return XCTFail("No work at slot \(slot)") }
            switch slot % 4 {
            case 1: XCTAssertEqual(lane, .recentQuality)
            case 3: XCTAssertEqual(lane, .recentContext)
            case 0: XCTAssertEqual(lane, slot % 8 == 4 ? .historicalQuality : .historicalContext)
            default: break
            }
            if lane == .missedQuality || lane == .missedContext {
                paid.append(lane)
                retry = long ? nil : lane
                if long { completed.append(lane) }
            }
        }
        XCTAssertEqual(paid.prefix(2), [.missedQuality, .missedQuality])
        XCTAssertEqual(completed.prefix(3), [.missedQuality, .missedQuality, .missedContext])
    }

    func testRecoveryIsOneEligibilityCheckAndCannotDuplicateOrBypassARevokedSelection() async {
        for blocked in [false, true] {
            var policy = AudioReviewPriority()
            for _ in 0..<17 { await policy.runTurn { _ in true } }
            let permit = BackgroundProcessingPermit(threadCount: 1)
            let empty = ReviewTurnProbe(eligible: [.historicalQuality])
            await BackgroundProcessingContext.$permit.withValue(permit) {
                await policy.runAutomaticTurn(recoveringMissed: .missedQuality) { lane in
                    if blocked { permit.cancellation.cancel() }
                    return await empty.attempt(lane) ? .submitted : .noRequest
                }
            }
            let attempted = await empty.turns
            XCTAssertEqual(attempted, blocked ? [.missedQuality] :
                [.missedQuality, .recentQuality, .recentContext, .missedContext, .historicalQuality])
            XCTAssertEqual(attempted.filter { $0 == .missedQuality }.count, 1)
        }
    }

    func testRecoveryOfInterruptedQualityCannotDisplaceAnAlreadyDueMissedContext() async {
        var policy = AudioReviewPriority()
        for _ in 0..<33 { await policy.runTurn { _ in true } }
        let probe = ReviewTurnProbe()
        await policy.runAutomaticTurn(recoveringMissed: .missedQuality) { lane in
            await probe.attempt(lane) ? .submitted : .noRequest
        }
        let attempts = await probe.turns
        XCTAssertEqual(attempts, [.missedContext])
    }

    func testEmptyReservedRecoveryOffersFreshSpeechOnceAndHonoursRevocation() async {
        var policy = AudioReviewPriority()
        for _ in 0..<9 { await policy.runTurn { _ in true } }
        var cancelled = policy
        let fallback = ReviewTurnProbe(eligible: [.recentQuality])
        await policy.runTurn { await fallback.attempt($0) }
        let turns = await fallback.turns
        XCTAssertEqual(turns, [.missedQuality, .missedContext, .recentQuality])

        let permit = BackgroundProcessingPermit(threadCount: 1)
        let probe = ReviewTurnProbe(eligible: [.recentQuality])
        await BackgroundProcessingContext.$permit.withValue(permit) {
            await cancelled.runTurn { lane in
                if lane == .missedQuality { permit.cancellation.cancel() }
                return await probe.attempt(lane)
            }
        }
        let cancelledTurns = await probe.turns
        XCTAssertEqual(cancelledTurns, [.missedQuality])
    }

    func testEmptyForcedContextAndHistoryFallThroughWithinTheSamePermit() async {
        var policy = AudioReviewPriority()
        let qualityOnly = ReviewTurnProbe(eligible: [.recentQuality])
        for _ in 0..<4 { await policy.runTurn { await qualityOnly.attempt($0) } }
        let turns = await qualityOnly.turns
        XCTAssertEqual(turns, [
            .recentQuality, .recentQuality, .recentContext, .recentQuality,
            .historicalQuality, .historicalContext, .recentQuality
        ])
    }

    func testEmptyQualityGivesRecentContextTheNextOpportunityBeforeHistory() async {
        var policy = AudioReviewPriority()
        let context = ReviewTurnProbe(eligible: [.recentContext])
        await policy.runTurn { await context.attempt($0) }
        let contextualTurns = await context.turns
        XCTAssertEqual(contextualTurns, [.recentQuality, .recentContext])

        let history = ReviewTurnProbe(eligible: [.historicalContext])
        await policy.runTurn { await history.attempt($0) }
        let historicalTurns = await history.turns
        XCTAssertEqual(historicalTurns, [.recentQuality, .recentContext, .missedQuality, .missedContext,
                                          .historicalQuality, .historicalContext])
    }

    func testRevokedPermitCannotFallThroughToAnotherLane() async {
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let probe = ReviewTurnProbe(eligible: [.historicalQuality])
        var policy = AudioReviewPriority()
        await BackgroundProcessingContext.$permit.withValue(permit) {
            await policy.runTurn { lane in
                permit.cancellation.cancel()
                return await probe.attempt(lane)
            }
        }
        let turns = await probe.turns
        XCTAssertEqual(turns, [.recentQuality])
    }

    func testRevocationBeforeStartingWorkPreservesEachOwedLane() async {
        let owedTurns: [(chargedAttempts: Int, lane: AudioReviewPriority.Lane)] = [
            (2, .recentContext),
            (3, .historicalQuality),
            (9, .missedQuality),
            (33, .missedContext)
        ]
        for (chargedAttempts, lane) in owedTurns {
            var policy = AudioReviewPriority()
            for _ in 0..<chargedAttempts { await policy.runTurn { _ in true } }

            let revokedPermit = BackgroundProcessingPermit(threadCount: 1)
            let revoked = ReviewTurnProbe(eligible: [])
            await BackgroundProcessingContext.$permit.withValue(revokedPermit) {
                await policy.runTurn { offeredLane in
                    revokedPermit.cancellation.cancel()
                    return await revoked.attempt(offeredLane)
                }
            }
            let revokedTurns = await revoked.turns
            XCTAssertEqual(revokedTurns, [lane], "Expected the owed lane after \(chargedAttempts) attempts")

            let retryPermit = BackgroundProcessingPermit(threadCount: 1)
            let retry = ReviewTurnProbe()
            await BackgroundProcessingContext.$permit.withValue(retryPermit) {
                await policy.runTurn { await retry.attempt($0) }
            }
            let retryTurns = await retry.turns
            XCTAssertEqual(retryTurns, [lane], "Revocation forfeited the lane after \(chargedAttempts) attempts")
        }
    }

    func testAlreadyRevokedPermitPreservesReservedMissedReview() async {
        var policy = AudioReviewPriority()
        for _ in 0..<9 { await policy.runTurn { _ in true } }

        let revokedPermit = BackgroundProcessingPermit(threadCount: 1)
        revokedPermit.cancellation.cancel()
        let revoked = ReviewTurnProbe()
        await BackgroundProcessingContext.$permit.withValue(revokedPermit) {
            await policy.runTurn { await revoked.attempt($0) }
        }
        let revokedTurns = await revoked.turns
        XCTAssertTrue(revokedTurns.isEmpty)

        let retryPermit = BackgroundProcessingPermit(threadCount: 1)
        let retry = ReviewTurnProbe()
        await BackgroundProcessingContext.$permit.withValue(retryPermit) {
            await policy.runTurn { await retry.attempt($0) }
        }
        let retryTurns = await retry.turns
        XCTAssertEqual(retryTurns, [.missedQuality])
    }

    func testRevocationDuringHistoricalFallbackPreservesOwedHistory() async {
        var policy = AudioReviewPriority()
        for _ in 0..<3 { await policy.runTurn { _ in true } }

        let revokedPermit = BackgroundProcessingPermit(threadCount: 1)
        let revoked = ReviewTurnProbe(eligible: [])
        await BackgroundProcessingContext.$permit.withValue(revokedPermit) {
            await policy.runTurn { lane in
                if lane == .historicalContext { revokedPermit.cancellation.cancel() }
                return await revoked.attempt(lane)
            }
        }
        let revokedTurns = await revoked.turns
        XCTAssertEqual(revokedTurns, [.historicalQuality, .historicalContext])
        XCTAssertTrue(policy.owesHistoricalTurn)

        let retryPermit = BackgroundProcessingPermit(threadCount: 1)
        let retry = ReviewTurnProbe()
        await BackgroundProcessingContext.$permit.withValue(retryPermit) {
            await policy.runTurn { await retry.attempt($0) }
        }
        let retryTurns = await retry.turns
        XCTAssertEqual(retryTurns, [.historicalQuality])
        XCTAssertFalse(policy.owesHistoricalTurn)
    }

    func testStartedAttemptCountsOnceWhenItsPermitIsRevoked() async {
        var policy = AudioReviewPriority()
        for _ in 0..<2 { await policy.runTurn { _ in true } }

        let revokedPermit = BackgroundProcessingPermit(threadCount: 1)
        let started = ReviewTurnProbe()
        await BackgroundProcessingContext.$permit.withValue(revokedPermit) {
            await policy.runTurn { lane in
                let attempted = await started.attempt(lane)
                revokedPermit.cancellation.cancel()
                return attempted
            }
        }
        let startedTurns = await started.turns
        XCTAssertEqual(startedTurns, [.recentContext])
        XCTAssertTrue(policy.owesHistoricalTurn)

        let nextTurns = ReviewTurnProbe()
        for _ in 0..<2 {
            let permit = BackgroundProcessingPermit(threadCount: 1)
            await BackgroundProcessingContext.$permit.withValue(permit) {
                await policy.runTurn { await nextTurns.attempt($0) }
            }
        }
        let turns = await nextTurns.turns
        XCTAssertEqual(turns, [.historicalQuality, .recentQuality])
    }

    func testPass2RefinementYieldsWhenPass1IsActive() {
        let decision = AudioRefinementSchedulingPolicy.decision(
            isPass1Active: true,
            busyWaitDuration: 30
        )

        XCTAssertTrue(decision.shouldYield)
        XCTAssertEqual(decision.delaySeconds, 30)
    }

    func testPass2RefinementProcessesWhenPass1IsIdle() {
        let decision = AudioRefinementSchedulingPolicy.decision(
            isPass1Active: false,
            busyWaitDuration: 30,
            isCancelled: false
        )

        XCTAssertFalse(decision.shouldYield)
        XCTAssertFalse(decision.shouldExit)
        XCTAssertEqual(decision.delaySeconds, 0)
    }

    func testPass2RefinementExitsPromptlyWhenCancelled() {
        let decision = AudioRefinementSchedulingPolicy.decision(
            isPass1Active: true,
            busyWaitDuration: 30,
            isCancelled: true
        )

        XCTAssertFalse(decision.shouldYield)
        XCTAssertTrue(decision.shouldExit)
        XCTAssertEqual(decision.delaySeconds, 0)
    }

    func testAutomaticReadRetriesOnlyOnceWhenConnectionIsBusy() async throws {
        let recovered = RefinementReadAttempts(errors: [.connectionBusy])
        let value = try await AutomaticRefinementProgression.retryBusyRead { try await recovered.read() }
        XCTAssertEqual(value, 2)

        let stillBusy = RefinementReadAttempts(errors: [.connectionBusy, .connectionBusy])
        do {
            _ = try await AutomaticRefinementProgression.retryBusyRead { try await stillBusy.read() }
            XCTFail("A second busy read must defer")
        } catch AudioContextReadError.connectionBusy {}
        let attempts = await stillBusy.count
        XCTAssertEqual(attempts, 2)
    }

    func testAutomaticReadDoesNotRetryBudgetOrCancelledPermit() async throws {
        let budget = RefinementReadAttempts(errors: [.budgetExceeded])
        do {
            _ = try await AutomaticRefinementProgression.retryBusyRead { try await budget.read() }
            XCTFail("An exhausted budget must defer")
        } catch AudioContextReadError.budgetExceeded {}
        let budgetAttempts = await budget.count
        XCTAssertEqual(budgetAttempts, 1)

        let revoked = RefinementReadAttempts(errors: [.connectionBusy])
        let permit = BackgroundProcessingPermit(threadCount: 1)
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await AutomaticRefinementProgression.retryBusyRead {
                    permit.cancellation.cancel()
                    return try await revoked.read()
                }
            }
            XCTFail("Permit cancellation must stop a busy read from retrying")
        } catch is CancellationError {}
        let cancelledAttempts = await revoked.count
        XCTAssertEqual(cancelledAttempts, 1)
    }
}

private actor ReviewTurnProbe {
    private let eligible: [AudioReviewPriority.Lane]?
    private(set) var turns: [AudioReviewPriority.Lane] = []

    init(eligible: [AudioReviewPriority.Lane]? = nil) { self.eligible = eligible }

    func attempt(_ lane: AudioReviewPriority.Lane) -> Bool {
        turns.append(lane)
        return eligible?.contains(lane) ?? true
    }
}

private actor RefinementReadAttempts {
    private let errors: [AudioContextReadError]
    private(set) var count = 0

    init(errors: [AudioContextReadError]) { self.errors = errors }

    func read() throws -> Int {
        defer { count += 1 }
        if count < errors.count { throw errors[count] }
        return count + 1
    }
}
