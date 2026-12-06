import CoreGraphics
import Shared
import XCTest
@testable import Capture

final class CaptionWindowCaptureTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 1600, height: 800)

    private func entry(_ id: UInt32, pid: Int32, title: String, layer: Int = 0) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
         kCGWindowOwnerName as String: "Fixture", kCGWindowName as String: title,
         kCGWindowLayer as String: layer, kCGWindowIsOnscreen as String: true,
         kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: display.dictionaryRepresentation]
    }

    func testMissingAndOversizedPolicyInventoriesCannotAuthoriseAnyImage() async {
        let source = CGWindowListCapture()
        let rules = CaptureConfig(excludePrivateWindows: false, redactWindowTitlePatterns: ["Secret"])
        let missing = await source.computeWindowPolicy(config: rules, displayBounds: display, windowList: nil)
        XCTAssertNil(missing)
        let excessive = Array(repeating: entry(1, pid: 10, title: "Fixture"), count: 4097)
        let oversized = await source.computeWindowPolicy(config: rules, displayBounds: display, windowList: excessive)
        XCTAssertNil(oversized)
    }

    func testOnlyOriginallyClearedWindowAndProcessPairsReachTheCompositor() async throws {
        let rules = CaptureConfig(excludePrivateWindows: false, redactWindowTitlePatterns: ["Secret"])
        let initial = [entry(20, pid: 1001, title: "Editor"), entry(42, pid: 1002, title: "Secret", layer: 3)]
        let source = CGWindowListCapture()
        let result = await source.computeWindowPolicy(config: rules, displayBounds: display, windowList: initial)
        let policy = try XCTUnwrap(result)
        XCTAssertEqual(policy.permitted, [20: 1001])
        let panel = CaptionWindowCapture()
        let registration = try XCTUnwrap(panel.register(windowID: 17, onFailure: {}))
        // Arrives after admission. 42 has a cleared title now, 30 is new and
        // 20 first appears under a different owner. Only the attested pair passes.
        let later = [(UInt32(30), Int32(1003)), (42, 1002), (17, 1001), (20, 999), (20, 1001)]
        XCTAssertEqual(later.filter { registration.permits($0.0, owner: $0.1, in: policy.permitted) }.map { $0.0 }, [20])
        XCTAssertFalse(panel.snapshot().permits(17, owner: 1001, in: [17: 1001]))
    }

    func testOpeningAndClosingFenceEvenAFullCaptureAlreadyInProgress() throws {
        let guardOwner = CaptionWindowCapture()
        let original = guardOwner.snapshot()
        XCTAssertFalse(original.isProtecting)
        let first = try XCTUnwrap(guardOwner.register(windowID: 17, onFailure: {}))
        let open = guardOwner.snapshot()
        XCTAssertFalse(guardOwner.isCurrent(original))
        XCTAssertTrue(open.isProtecting)
        XCTAssertNil(guardOwner.register(windowID: 18, onFailure: {}))
        guardOwner.unregister(first)
        XCTAssertFalse(guardOwner.isCurrent(open))
        XCTAssertFalse(guardOwner.isCurrent(original))

        let second = try XCTUnwrap(guardOwner.register(windowID: 17, onFailure: {}))
        guardOwner.unregister(first)
        XCTAssertTrue(guardOwner.isCurrent(second))
        guardOwner.unregister(second)
        XCTAssertFalse(guardOwner.snapshot().isProtecting)
        XCTAssertNil(guardOwner.register(windowID: kCGNullWindowID, onFailure: {}))
    }

    func testAllowedWindowsPreserveOrderAcrossMovesAndOmitPanelEvenWhenInventoryMissesIt() throws {
        let guardOwner = CaptionWindowCapture()
        let opened = try XCTUnwrap(guardOwner.register(windowID: 17, onFailure: {}))
        let allowed: [CGWindowID: pid_t] = [20: 9, 30: 9, 17: 9]
        func ids(_ inventory: [CGWindowID]) -> [CGWindowID] {
            inventory.filter { opened.permits($0, owner: 9, in: allowed) }
        }
        XCTAssertEqual(ids([20, 17, 30, 42]), [20, 30])
        XCTAssertEqual(ids([30, 20, 17]), [30, 20])
        XCTAssertEqual(ids([20, 30]), [20, 30])
        XCTAssertEqual(ids([17]), [])
    }

    func testInvalidatedFailureCannotCloseRecreatedPanelAndFailureIsReportedOnlyOnce() throws {
        let guardOwner = CaptionWindowCapture()
        let called = expectation(description: "current capture failure")
        called.assertForOverFulfill = true
        let stale = try XCTUnwrap(guardOwner.register(windowID: 2, onFailure: { XCTFail("stale panel") }))
        guardOwner.unregister(stale)
        let current = try XCTUnwrap(guardOwner.register(windowID: 3, onFailure: { called.fulfill() }))
        guardOwner.captureFailed(stale)
        guardOwner.captureFailed(current)
        guardOwner.captureFailed(current)
        wait(for: [called], timeout: 0.1)
    }
}
