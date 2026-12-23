import XCTest
import Database
import Shared
@testable import Processing

final class AudioRefinementSchedulingPolicyTests: XCTestCase {
    func testThreeFreshReviewsLeaveOneTurnForBacklogAndEmptyFreshQueueYieldsImmediately() {
        var policy = AudioReviewPriority()
        for _ in 0..<3 {
            XCTAssertTrue(policy.tryFreshFirst)
            policy.recordFreshAttempt()
        }
        XCTAssertFalse(policy.tryFreshFirst)
        policy.beginBacklogTurn()
        XCTAssertTrue(policy.tryFreshFirst)
        policy.recordFreshAttempt()
        policy.beginBacklogTurn()
        XCTAssertTrue(policy.tryFreshFirst)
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
