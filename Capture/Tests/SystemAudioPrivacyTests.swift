import Shared
import XCTest
@testable import Capture

final class SystemAudioPrivacyTests: XCTestCase {
    func testApplicationAllowListExcludesProtectedFamiliesEvenWhenHelperHasUnrelatedBundleID() {
        let gate = SystemAudioPrivacyGate()
        XCTAssertNil(gate.snapshot())
        gate.activate(CaptureConfig(excludedAppBundleIDs: ["test.private"], excludePrivateWindows: false))
        guard let policy = gate.snapshot()?.policy else { return XCTFail("Missing active policy") }
        let safe = SystemAudioProcessIdentity(pid: 1, bundle: "test.safe", owner: "test.safe")
        let excluded = SystemAudioProcessIdentity(pid: 2, bundle: "test.private", owner: "test.private")
        let helper = SystemAudioProcessIdentity(pid: 3, bundle: "test.renderer", owner: "test.private")
        let apps = [safe, excluded, helper]
        XCTAssertEqual(policy.allowedPIDs(apps: apps, output: [helper]), [safe.pid])
        XCTAssertNil(policy.allowedPIDs(apps: [safe, excluded], output: [helper]),
            "An excluded audio helper without a distinct native filter identity must suspend Mac audio")
        XCTAssertNil(policy.allowedPIDs(apps: apps, output: [.init(pid: 4, bundle: nil, owner: nil)]))
    }

    func testUnresolvedOrNestedUserExclusionsAndMeetingConsent() throws {
        let root = SystemAudioProcessIdentity(pid: 1, bundle: "test.music", owner: "test.music")
        let safe = SystemAudioProcessIdentity(pid: 2, bundle: "test.player", owner: "test.player")
        let meet = SystemAudioProcessIdentity(pid: 3, bundle: "com.microsoft.teams2", owner: "com.microsoft.teams2")
        let browser = SystemAudioProcessIdentity(pid: 4, bundle: "com.google.Chrome", owner: "com.google.Chrome")
        let policy = SystemAudioFilterPolicy(CaptureConfig(excludedAppBundleIDs: ["unrelated.plugin"], excludePrivateWindows: false))
        XCTAssertNil(policy.resolved(for: .default, ownerOf: { _ in nil }))
        let blocked = try XCTUnwrap(policy.resolved(for: .default, ownerOf: { _ in "test.music" }))
        XCTAssertEqual(blocked.allowedPIDs(apps: [root, safe, meet, browser], output: [safe]), [2])
        let consent = AudioCaptureConfig(hasConsentedToMeetingRecording: true)
        let permitted = try XCTUnwrap(policy.resolved(for: consent, ownerOf: { _ in "test.music" }))
        XCTAssertEqual(permitted.allowedPIDs(apps: [root, safe, meet, browser], output: [meet]), [2, 3, 4])
    }

    func testMeetingConsentRevokesOldPublicationBeforeNextPacket() async throws {
        let gate = SystemAudioPrivacyGate()
        gate.activate(CaptureConfig(excludePrivateWindows: false))
        let manager = AudioCaptureManager(systemAudioPrivacy: gate)
        let before = try XCTUnwrap(gate.snapshot())
        try await manager.setMeetingAudioConsent(true)
        XCTAssertThrowsError(try before.fence.withAdmission {})
        let granted = try XCTUnwrap(gate.snapshot())
        XCTAssertEqual(granted.meetingAudioConsent, true)
        try await manager.setMeetingAudioConsent(false)
        XCTAssertThrowsError(try granted.fence.withAdmission {})
        XCTAssertEqual(gate.snapshot()?.meetingAudioConsent, false)
        let config = await manager.getConfig()
        XCTAssertFalse(config.hasConsentedToMeetingRecording)
        let capture = await manager.runtimeSnapshot()
        XCTAssertEqual(capture.microphone.state, .paused)
    }

    func testWindowPoliciesAndRevisionFenceCloseAdmissionSynchronously() {
        let gate = SystemAudioPrivacyGate()
        gate.activate(CaptureConfig(excludePrivateWindows: true))
        guard let original = gate.snapshot() else { return XCTFail("Missing active policy") }
        let native = SystemAudioProcessIdentity(pid: 1, bundle: "test.player", owner: "test.player")
        let chrome = SystemAudioProcessIdentity(pid: 2, bundle: "com.google.Chrome", owner: "com.google.Chrome")
        XCTAssertEqual(original.policy.allowedPIDs(apps: [native, chrome], output: [native]), [1])
        gate.invalidate()
        XCTAssertThrowsError(try original.fence.withAdmission {})
        XCTAssertNil(gate.snapshot())
        gate.activate(CaptureConfig(excludePrivateWindows: false, redactWindowTitlePatterns: ["confidential"]))
        XCTAssertNil(gate.snapshot()?.policy.allowedPIDs(apps: [native], output: [native]))
        XCTAssertThrowsError(try original.fence.withAdmission {})
    }
}
