import XCTest
import Shared
@testable import Capture

final class ActivityContextPrivacyTests: XCTestCase {
    func testURLSecretsAreRemovedBeforeAnyMetadataSink() {
        let inputs = [
            "https://alice:password@example.org/report?Token=secret#access_token=secret",
            "https://alice%3Apassword@example.org/report?%74%6Fken=secret&safe=opaque",
            "https://example.org/report?X-Amz-Signature=secret&X-Amz-Credential=secret",
            "https://example.org/report#eyJhbGciOiJIUzI1NiJ9.signature"
        ]
        for input in inputs {
            XCTAssertEqual(CapturedURLPolicy.sanitize(input), "https://example.org/report")
        }
        XCTAssertEqual(CapturedURLPolicy.sanitize("https://example.org/reset-password/opaque-secret-value"), "https://example.org/")
        XCTAssertEqual(CapturedURLPolicy.sanitize("https://example.org/%2574oken/secret"), "https://example.org/")
        XCTAssertNil(CapturedURLPolicy.sanitize("javascript:alert('secret')"))
        XCTAssertNil(CapturedURLPolicy.sanitize("data:text/plain,secret"))
    }

    func testOpaqueNavigationIdentityDoesNotCollapseAfterScrubbing() {
        let first = "https://example.org/report?document=first"
        let second = "https://example.org/report?document=second"
        XCTAssertEqual(CapturedURLPolicy.sanitize(first), CapturedURLPolicy.sanitize(second))
        XCTAssertNotEqual(CapturedURLPolicy.navigationIdentity(first), CapturedURLPolicy.navigationIdentity(second))
        XCTAssertFalse(CapturedURLPolicy.navigationIdentity(first).contains("document"))
    }

    func testOpaqueConversationURLUsesHostWhileOrdinaryDocumentPathsRemainUseful() {
        XCTAssertEqual(CapturedURLPolicy.sanitize("https://chat.example.com/c/12345678-abcd-4567-abcd-123456789012?token=secret"),
                       "https://chat.example.com/")
        XCTAssertEqual(CapturedURLPolicy.sanitize("file:///Users/example/Report.docx?token=secret"),
                       "file:///Users/example/Report.docx")
    }

    // Stuart's decision, 12 Dec 2026: the ai_chat import needs these conversation IDs; nothing else changes.
    func testAIChatConversationAddressesKeepTheirIDButNothingElse() {
        let id = "12345678-abcd-4567-abcd-123456789012"
        let project = "g-p-0123456789abcdef0123456789abcdef-session-auth-notes"
        let kept = [
            "https://claude.ai/chat/\(id)": "https://claude.ai/chat/\(id)",
            "https://claude.ai/chat/\(id)?token=secret#frag": "https://claude.ai/chat/\(id)",
            "https://chatgpt.com/c/\(id)?model=x#y": "https://chatgpt.com/c/\(id)",
            "https://chat.openai.com/c/\(id)": "https://chat.openai.com/c/\(id)",
            "https://chatgpt.com/g/\(project)/c/\(id)?token=secret": "https://chatgpt.com/g/\(project)/c/\(id)"
        ]
        for (input, expected) in kept {
            XCTAssertEqual(CapturedURLPolicy.sanitize(input), expected, input)
        }
        let scrubbed = [
            "https://claude.ai.evil.com/chat/\(id)": "https://claude.ai.evil.com/",
            "https://notclaude.ai/chat/\(id)": "https://notclaude.ai/",
            "https://evil.chatgpt.com/c/\(id)": "https://evil.chatgpt.com/",
            "https://claude.ai@evil.com/chat/\(id)": "https://evil.com/",
            "https://example.org/chat/\(id)": "https://example.org/",
            "http://claude.ai/chat/\(id)": "http://claude.ai/",
            "https://claude.ai:8443/chat/\(id)": "https://claude.ai:8443/",
            "https://claude.ai/chat/%31\(id.dropFirst())": "https://claude.ai/",
            "https://claude.ai/chat/\(id)/extra": "https://claude.ai/",
            "https://claude.ai/chat//\(id)": "https://claude.ai/",
            "https://chatgpt.com/C/\(id)": "https://chatgpt.com/",
            "https://chatgpt.com//c/\(id)": "https://chatgpt.com/",
            "https://claude.ai/project/\(id)": "https://claude.ai/",
            "https://claude.ai/design/p/\(id)": "https://claude.ai/",
            "https://chatgpt.com/share/\(id)": "https://chatgpt.com/",
            "https://chatgpt.com/c/WEB:70bd51d1-0000-4000-8000-000000000000": "https://chatgpt.com/",
            "https://chatgpt.com/g/g-p_bad!/c/\(id)": "https://chatgpt.com/",
            "https://chatgpt.com/x/y/c/\(id)": "https://chatgpt.com/"
        ]
        for (input, expected) in scrubbed {
            XCTAssertEqual(CapturedURLPolicy.sanitize(input), expected, input)
        }
        XCTAssertEqual(CapturedURLPolicy.sanitize("https://claude.ai/oauth/authorize?code=secret"), "https://claude.ai/")
        XCTAssertEqual(CapturedURLPolicy.sanitize("https://claude.ai/new?q=secret"), "https://claude.ai/new")
    }

    func testUnvalidatedOpaquePathsAreRemovedFromURLsAndLabelsWithoutMergingIdentity() {
        let paths = [
            "https://example.test/8a78e29d-7349-43d3-a7d8-064f0c97d94e",
            "https://example.test/s/a1b2c3d4e5f60718293a4b5c6d7e8f901",
            "https://example.test/%38a78e29d-7349-43d3-a7d8-064f0c97d94e",
            "https://example.test/s/%25611b2c3d4e5f60718293a4b5c6d7e8f901"
        ]
        for path in paths {
            XCTAssertEqual(CapturedURLPolicy.sanitize(path), "https://example.test/")
            let label = CapturedURLPolicy.sanitizeLabel("Captured tab: \(path)")
            XCTAssertEqual(label, "Captured tab: https://example.test/")
        }
        XCTAssertNotEqual(CapturedURLPolicy.navigationIdentity(paths[0]), CapturedURLPolicy.navigationIdentity(paths[1]),
                          "Scrubbing a URL cannot merge separately observed documents")
        XCTAssertFalse(CapturedURLPolicy.navigationIdentity(paths[0]).contains("8a78e29d"))
    }

    func testBrowserAccessibilityTitleMayCarryOnlyTheAppNameSuffix() {
        let chrome = ActivityContext(appBundleID: "com.google.Chrome", appName: "Google Chrome", processID: 11,
                                     processGeneration: "chrome", windowID: 3, windowGeneration: "w", windowTitle: "Claude")
        XCTAssertTrue(AppInfoProvider.accessibilityTitle("Claude", matches: chrome))
        XCTAssertTrue(AppInfoProvider.accessibilityTitle("Claude - Google Chrome", matches: chrome))
        XCTAssertTrue(AppInfoProvider.accessibilityTitle("Claude - Google Chrome \u{2013} Work (Profile)", matches: chrome))
        XCTAssertFalse(AppInfoProvider.accessibilityTitle("Claude - Google Chromeish", matches: chrome))
        XCTAssertFalse(AppInfoProvider.accessibilityTitle("Other - Google Chrome", matches: chrome))
        XCTAssertFalse(AppInfoProvider.accessibilityTitle("Claude - Brave", matches: chrome))
        XCTAssertFalse(AppInfoProvider.accessibilityTitle(nil, matches: chrome))
        let editor = ActivityContext(appBundleID: "com.test.editor", appName: "Editor", processID: 12,
                                     processGeneration: "editor", windowID: 4, windowGeneration: "w", windowTitle: "Notes")
        XCTAssertFalse(AppInfoProvider.accessibilityTitle("Notes - Editor", matches: editor),
                       "Only browsers may differ from the WindowServer title")
    }
}
