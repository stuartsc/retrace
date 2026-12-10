import CoreGraphics
import Shared
import XCTest
@testable import Capture

/// 8 Dec 2026: with any excluded app configured (login window is always excluded),
/// WindowServer's bundle-less menu-bar and cursor windows were withheld as privacy
/// redactions on every frame, so every segment lost its app and window context.
final class SystemWindowPolicyTests: XCTestCase {
    private let display = CGRect(x: 0, y: 0, width: 1600, height: 900)
    private let windowServerPID: Int32 = 900_001
    private let impostorPID: Int32 = 900_002
    private let windowServer = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"
    private let rules = CaptureConfig(excludedAppBundleIDs: ["com.apple.loginwindow", "com.brave.Browser"],
                                      excludePrivateWindows: false)

    private func entry(_ id: UInt32, pid: Int32, owner: String, layer: Int) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
         kCGWindowOwnerName as String: owner, kCGWindowLayer as String: layer,
         kCGWindowIsOnscreen as String: true, kCGWindowAlpha as String: 1.0,
         kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 1600, height: 24).dictionaryRepresentation]
    }

    private func source() -> CGWindowListCapture {
        let path = windowServer, server = windowServerPID
        return CGWindowListCapture(processPath: { $0 == server ? path : "/tmp/impostor" })
    }

    func testWindowServerChromeIsNotAPrivacyRedaction() async throws {
        let windows = [entry(5, pid: windowServerPID, owner: "Window Server", layer: 25),
                       entry(6, pid: windowServerPID, owner: "Window Server", layer: Int(Int32.max) - 17)]
        let policy = try XCTUnwrap(await source().computeWindowPolicy(config: rules, displayBounds: display,
                                                                      windowList: windows))
        XCTAssertTrue(policy.redactedWindowIDs.isEmpty, "system chrome must not mark the frame redacted")
        XCTAssertTrue(policy.redactionWindowOrder.isEmpty)
        // Still never composited into retained pixels.
        XCTAssertTrue(policy.permitted.isEmpty)
    }

    func testOnlyNonAppLayersOfTheRealWindowServerAreCarvedOut() async throws {
        let windows = [entry(7, pid: windowServerPID, owner: "Window Server", layer: 0),
                       entry(8, pid: impostorPID, owner: "Window Server", layer: 25),
                       entry(9, pid: impostorPID, owner: "Mystery", layer: 0)]
        let policy = try XCTUnwrap(await source().computeWindowPolicy(config: rules, displayBounds: display,
                                                                      windowList: windows))
        XCTAssertEqual(policy.redactedWindowIDs, [7, 8, 9], "unknown owners stay fail-closed")
        XCTAssertTrue(policy.permitted.isEmpty)
    }
}
