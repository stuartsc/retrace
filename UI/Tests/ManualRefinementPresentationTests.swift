import App
import XCTest
@testable import Retrace

@MainActor
final class ManualRefinementPresentationTests: XCTestCase {
    func testRecentSpeechCheckOffersStopUntilCancellationIsRequested() {
        let ready = AppCoordinatorWrapper.RefinementState.ready(nil)
        XCTAssertTrue(ready.canActivate)
        XCTAssertEqual(ready.controlLabel, "Check recent speech")

        let running = AppCoordinatorWrapper.RefinementState.running
        XCTAssertTrue(running.canActivate)
        XCTAssertEqual(running.buttonText, "Stop")
        XCTAssertEqual(running.controlLabel, "Stop checking recent speech")

        let stopping = AppCoordinatorWrapper.RefinementState.stopping
        XCTAssertFalse(stopping.canActivate)
        XCTAssertEqual(stopping.buttonText, "Stopping…")
        XCTAssertEqual(stopping.controlLabel, "Stopping transcript check")
    }

    func testZeroSummaryDoesNotClaimTheQueueIsClear() {
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status()), "No transcript changes")
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(reviewAttempted: 1)), "No transcript changes")
    }

    func testRetainedOriginalAndUnfinishedWorkHaveDistinctMessages() {
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(retained: 1)), "Original wording kept")
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(failed: 1)), "1 failed")
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(deferred: 1)), "1 deferred")
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(skipped: 1)), "1 skipped")
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(interrupted: true)), "Refresh interrupted")
    }

    func testNewTranscriptsAndSavedRevisionsAreReportedSeparately() {
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(backfillProcessed: 2)), "2 transcribed")
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(pass2Refined: 1)), "1 update")
        XCTAssertEqual(AppCoordinatorWrapper.refinementMessage(for: status(pass3Refined: 1)), "1 update")
        XCTAssertEqual(
            AppCoordinatorWrapper.refinementMessage(for: status(
                backfillProcessed: 2, pass2Refined: 1, pass3Refined: 2,
                retained: 1, failed: 1, deferred: 2, skipped: 1, interrupted: true
            )),
            "Refresh interrupted, 1 failed, 2 transcribed, 3 updates, Original wording kept, 2 deferred, 1 skipped"
        )
    }

    private func status(
        backfillProcessed: Int = 0, pass2Refined: Int = 0, pass3Refined: Int = 0,
        reviewAttempted: Int = 0, retained: Int = 0, failed: Int = 0,
        deferred: Int = 0, skipped: Int = 0, interrupted: Bool = false
    ) -> AppCoordinator.RefinementRunStatus {
        .init(
            backfillProcessed: backfillProcessed, pass2Refined: pass2Refined,
            pass3Refined: pass3Refined, totalSentencesAffected: 0, reviewAttempted: reviewAttempted,
            retained: retained, failed: failed, deferred: deferred, skipped: skipped, interrupted: interrupted
        )
    }
}
