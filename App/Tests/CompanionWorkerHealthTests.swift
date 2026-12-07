import Foundation
import XCTest
@testable import App

final class CompanionWorkerHealthTests: XCTestCase {
    func testReceiptIsBoundedAndOnlyRecognisesTheVersionedWorkerStates() {
        func read(_ json: String, status: Int = 200) -> CompanionWorkerReadiness {
            .read(status: status, data: Data(json.utf8))
        }
        XCTAssertEqual(read(#"{"version":1,"state":"ready","reason":null}"#), .ready)
        XCTAssertEqual(read(#"{"version":1,"state":"checking","reason":null}"#), .checking)
        XCTAssertEqual(read(#"{"version":1,"state":"unavailable","reason":"worker_offline"}"#), .workerOffline)
        XCTAssertEqual(read(#"{"version":1,"state":"unavailable","reason":"dependency_mismatch"}"#), .unavailable(.dependencyMismatch))
        XCTAssertEqual(read(#"{"version":1,"state":"ready","reason":"model_mismatch"}"#), .invalid)
        XCTAssertEqual(read(#"{"version":2,"state":"ready"}"#), .invalid)
        XCTAssertEqual(read(#"{"version":1,"state":"unavailable","reason":"untrusted content"}"#), .invalid)
        XCTAssertEqual(read(String(repeating: " ", count: 1_025) + #"{"version":1,"state":"ready"}"#), .invalid)
        XCTAssertEqual(read("Private server error", status: 403), .unauthorised)
        XCTAssertEqual(read("Private server error", status: 404), .unsupported)
        XCTAssertEqual(read("Private server error", status: 500), .invalid)
    }

    func testWorkerFaultAndTransportOutageHaveIndependentClocksAndLocalFaultSurvivesRemoteRecovery() {
        var status = CompanionWorkerHealth()
        let start = ContinuousClock.now
        XCTAssertEqual(status.connection(at: start), .connecting)
        XCTAssertFalse(status.needsAttention(at: start))
        status.record(.checking, localFault: nil, at: start)
        XCTAssertFalse(status.needsAttention(at: start))
        status.record(.unavailable(.dependencyMismatch), localFault: nil, at: start)
        XCTAssertEqual(status.connection(at: start), .ready)
        XCTAssertEqual(status.notice(at: start), "Other Mac quality worker · dependency mismatch")
        XCTAssertTrue(status.needsAttention(at: start))

        status.record(nil, localFault: nil, at: start)
        status.record(nil, localFault: .modelMismatch, at: start.advanced(by: .seconds(28)))
        XCTAssertEqual(status.connection(at: start.advanced(by: .seconds(29))), .connecting)
        let offline = start.advanced(by: .seconds(30))
        XCTAssertEqual(status.connection(at: offline), .offline)
        XCTAssertTrue(status.notice(at: offline)?.contains("unreachable") == true)
        XCTAssertTrue(status.notice(at: offline)?.contains("This Mac quality worker · speech model mismatch") == true)
        status.record(.ready, localFault: .modelMismatch, at: offline)
        XCTAssertEqual(status.connection(at: offline), .ready)
        XCTAssertEqual(status.notice(at: offline), "This Mac quality worker · speech model mismatch")
        status.record(.ready, localFault: nil, at: offline)
        XCTAssertNil(status.notice(at: offline))
        XCTAssertFalse(status.needsAttention(at: offline))

        status.record(nil, localFault: nil, at: offline)
        XCTAssertEqual(status.connection(at: offline.advanced(by: .seconds(29))), .connecting)
        XCTAssertFalse(status.needsAttention(at: offline.advanced(by: .seconds(29))))
        XCTAssertTrue(status.needsAttention(at: offline.advanced(by: .seconds(30))))
    }
}
