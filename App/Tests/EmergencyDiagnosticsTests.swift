import Foundation
import XCTest
@testable import Shared

/// Run with `--sanitize=address`: the fault these guard against is a write to freed memory,
/// which an ordinary run usually survives. Neither test writes a report to disk.
final class EmergencyDiagnosticsTests: XCTestCase {
    func testAProbeAnsweredAfterItsReportTouchesNoFreedMemory() {
        let report = probe { finished in finished.wait() }
        XCTAssertTrue(report.contains("NO RESPONSE after 50ms"))
        // The main thread recovers and the late answer arrives.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    func testAResponsiveMainThreadIsReportedAsResponding() {
        let report = probe { finished in
            while finished.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        XCTAssertTrue(report.contains("RESPONDED within 50ms"))
    }

    /// Takes the backtrace on another thread while the main thread does `meanwhile`.
    private func probe(meanwhile: (DispatchSemaphore) -> Void) -> String {
        let finished = DispatchSemaphore(value: 0)
        let report = ReportBox()
        Thread.detachNewThread {
            report.text = EmergencyDiagnostics.captureMainThreadBacktrace()
            finished.signal()
        }
        meanwhile(finished)
        return report.text
    }
}

private final class ReportBox: @unchecked Sendable { var text = "" }
