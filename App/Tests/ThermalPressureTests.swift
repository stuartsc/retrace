import Foundation
import notify
import XCTest
@testable import App

/// Uses the real notification service under a private name, so no heat is needed.
final class ThermalPressureTests: XCTestCase {
    func testLevelTwoCountsAsHoldingBack() throws {
        let name = "io.retrace.tests.thermal.\(UUID().uuidString)"
        var token: Int32 = 0
        XCTAssertEqual(notify_register_check(name, &token), UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(token) }
        let reader = ThermalPressure(notification: name)
        for (level, holding) in [(0, false), (1, false), (2, true), (3, true), (4, true)] as [(UInt64, Bool)] {
            XCTAssertEqual(notify_set_state(token, level), UInt32(NOTIFY_STATUS_OK))
            XCTAssertEqual(reader.level, level)
            XCTAssertEqual(reader.isHoldingBack, holding, "level \(level)")
        }
    }

    func testTheSystemLevelIsReadableWithoutPrivileges() throws {
        XCTAssertLessThanOrEqual(try XCTUnwrap(ThermalPressure.shared.level), 4)
    }
}
