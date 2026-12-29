import XCTest
import Database
import Shared
@testable import Processing

final class AudioRefinementSchedulingPolicyTests: XCTestCase {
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
        XCTAssertEqual(historicalTurns, [.recentQuality, .recentContext, .historicalQuality, .historicalContext])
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
