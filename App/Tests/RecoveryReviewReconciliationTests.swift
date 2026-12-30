import Foundation
import XCTest
@testable import App

final class RecoveryReviewReconciliationTests: XCTestCase {
    func testExhaustedSweepRefreshesAndExplicitRepairCanCheckImmediately() async throws {
        let reconciliation = RecoveryReviewReconciliation()
        let clock = ReconciliationTestClock()
        let ledger = ReconciliationTestLedger(returning: [12, nil, nil, nil])
        let page: RecoveryReviewReconciliation.PageReader = { cursor, limit, checkpoint in
            try await checkpoint()
            return await ledger.page(after: cursor, limit: limit)
        }

        try await reconciliation.advance(.automatic, clock: clock.now, read: page)
        try await reconciliation.advance(.automatic, clock: clock.now, read: page)
        clock.advance(by: .seconds(299))
        try await reconciliation.advance(.automatic, clock: clock.now, read: page)
        let firstSweep = await ledger.entries
        XCTAssertEqual(firstSweep, [.init(cursor: 0, limit: 4), .init(cursor: 12, limit: 4)])

        clock.advance(by: .seconds(1))
        try await reconciliation.advance(.automatic, clock: clock.now, read: page)
        try await reconciliation.advance(.explicit, clock: clock.now, mayRunAutomatically: { false }, read: page)
        let refreshed = await ledger.entries
        XCTAssertEqual(refreshed, firstSweep + [.init(cursor: 0, limit: 4), .init(cursor: 0, limit: 8)])
    }

    func testExplicitRepairSupersedesAnAutomaticPageWithoutWaitingForIt() async throws {
        let reconciliation = RecoveryReviewReconciliation()
        let clock = ReconciliationTestClock()
        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer {
            entered.continuation.finish()
            resume.continuation.finish()
        }

        let automatic = Task {
            try await reconciliation.advance(.automatic, clock: clock.now) { _, _, checkpoint in
                entered.continuation.yield(())
                for await _ in resume.stream { break }
                try await checkpoint()
                return 99
            }
        }
        var started = entered.stream.makeAsyncIterator()
        _ = await started.next()
        let ledger = ReconciliationTestLedger(returning: [9, nil])
        let page: RecoveryReviewReconciliation.PageReader = { cursor, limit, checkpoint in
            try await checkpoint()
            return await ledger.page(after: cursor, limit: limit)
        }
        try await reconciliation.advance(.explicit, clock: clock.now, read: page)
        resume.continuation.yield(())
        do {
            try await automatic.value
            XCTFail("An automatic page from before an explicit repair must yield")
        } catch RecoveryReviewReconciliation.Deferral.yield {}

        try await reconciliation.advance(.explicit, clock: clock.now, read: page)
        let calls = await ledger.entries
        XCTAssertEqual(calls, [.init(cursor: 0, limit: 8), .init(cursor: 9, limit: 8)])
    }
}

private final class ReconciliationTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ContinuousClock.now

    func now() -> ContinuousClock.Instant { lock.withLock { value } }

    func advance(by duration: Duration) {
        lock.withLock { value = value.advanced(by: duration) }
    }
}

private actor ReconciliationTestLedger {
    struct Entry: Equatable, Sendable {
        let cursor: Int64
        let limit: Int
    }

    private(set) var entries: [Entry] = []
    private var results: [Int64?]

    init(returning results: [Int64?]) { self.results = results }

    func page(after cursor: Int64, limit: Int) -> Int64? {
        entries.append(.init(cursor: cursor, limit: limit))
        return results.removeFirst()
    }
}
