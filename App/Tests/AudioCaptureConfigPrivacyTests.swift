import XCTest
import Shared
@testable import App

final class AudioCaptureConfigPrivacyTests: XCTestCase {
    func testEligibleSavedDraftsFollowLiveWithoutRequiringAHiddenSecondOptIn() {
        let suite = "retrace-draft-preference-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        XCTAssertTrue(ServiceContainer.nativeSavedDraftsEnabled(in: preferences))
        preferences.set(false, forKey: "nativeFirstPassReuseTrialEnabled")
        XCTAssertFalse(ServiceContainer.nativeSavedDraftsEnabled(in: preferences))
    }

    func testDefaultAudioCaptureKeepsSystemAndMeetingAudioOptIn() {
        let config = AudioCaptureConfig.default

        XCTAssertFalse(config.systemAudioEnabled)
        XCTAssertFalse(config.hasConsentedToMeetingRecording)
    }
}
