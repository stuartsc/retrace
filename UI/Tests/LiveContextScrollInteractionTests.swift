import AppKit
import XCTest
@testable import Retrace

@MainActor
final class LiveContextScrollInteractionTests: XCTestCase {
    func testConversationFollowsTheActualLiveEdgeAndPreservesDeliberateReading() async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 240)
        let window = HiddenTranscriptWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: bounds)
        let document = NativeLiveScrollFixture.ReadingDocument(frame: NSRect(x: 0, y: 0, width: 340, height: 2_000))
        scroll.hasVerticalScroller = true
        scroll.documentView = document
        let observer = LiveContextScrollInteractionObserver.ObserverView(frame: bounds)
        var following = true
        var requestedPages: [UInt64] = []
        var anchor: String?
        observer.onScroll = { following = false }
        observer.onReturnToNewest = { following = true }
        observer.onReadingPosition = { anchor = $0 }
        observer.onApproachOlderEnd = { [weak observer] in
            guard let observer else { return false }
            requestedPages.append(observer.olderPageRevision)
            return true
        }
        window.contentView?.addSubview(scroll)
        window.contentView?.addSubview(observer)
        XCTAssertTrue(window.makeFirstResponder(document))
        window.contentView?.layoutSubtreeIfNeeded()
        defer {
            observer.stop()
            XCTAssertFalse(window.isVisible)
            XCTAssertFalse(window.isKeyWindow)
            window.close()
        }
        func position(_ y: CGFloat) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        let finalRow = try XCTUnwrap(document.subviews.last)
        let finalMarker = try XCTUnwrap(finalRow.subviews.last as? LiveContextTranscriptRowIdentity.MarkerView)
        XCTAssertEqual(finalMarker.rowID, "authored-row-99")
        func finalPassageIsVisible() -> Bool {
            document.convert(finalMarker.bounds, from: finalMarker).intersects(scroll.documentVisibleRect)
        }
        func reflow(to height: CGFloat) {
            let retainedOrigin = scroll.documentVisibleRect.minY
            document.setFrameSize(.init(width: document.frame.width, height: height))
            finalRow.setFrameOrigin(.init(x: finalRow.frame.minX, y: height - finalRow.frame.height))
            // Model a lazy height revision that retains the old clip position.
            position(retainedOrigin)
        }
        func read(_ keyCode: UInt16) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode))
            let deliveries = document.receivedReadingKeys
            NSApp.sendEvent(event)
            // An unordered window receives local event monitoring but may not get key delivery.
            // Route that same key to its authored responder without activating a window.
            if document.receivedReadingKeys == deliveries { document.keyDown(with: event) }
            await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        }
        position(0)
        try await read(115) // Home at the newest paragraph.
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        XCTAssertTrue(following, "A reading key that moved nothing must leave new speech visible")
        try await read(121) // Page Down into older conversation.
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 2)
        XCTAssertFalse(following)
        XCTAssertNotNil(anchor)
        XCTAssertTrue(requestedPages.isEmpty, "Reading the middle of a page cannot request another page")
        try await read(119)
        XCTAssertEqual(requestedPages, [0])
        try await read(126)
        try await read(125)
        XCTAssertEqual(requestedPages, [0], "Momentum within the same page must not issue duplicate requests")
        document.setFrameSize(.init(width: document.frame.width, height: document.frame.height + 20))
        observer.olderPageRevision = 1
        try await read(119)
        XCTAssertEqual(requestedPages, [0, 1], "A single extra line must rearm pagination on the next movement")
        observer.lastPassageID = "authored-row-99"
        // End again while this revision still has an outstanding page.
        try await read(119)
        reflow(to: 2_180)
        await settleNativeLayout()
        XCTAssertTrue(finalPassageIsVisible())
        XCTAssertEqual(requestedPages, [0, 1])
        observer.olderPageRevision = 2
        var terminalChecks = 0
        observer.onApproachOlderEnd = { terminalChecks += 1; return false }
        // End first reaches the old layout. Let all four original 16 ms
        // callbacks run before realising a taller last page.
        try await read(119)
        XCTAssertTrue(finalPassageIsVisible())
        for _ in 0..<5 {
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(24)) { next.resume() }
            }
        }
        reflow(to: 2_480)
        XCTAssertFalse(finalPassageIsVisible(), "Reflow must put the last words outside the old clip")
        await settleNativeLayout()
        XCTAssertTrue(finalPassageIsVisible(), "End must reveal the final words even after late reflow")
        XCTAssertEqual(terminalChecks, 1, "Finishing an End jump must not request another page")
        try await read(119)
        try await read(116) // Page Up must win over deferred End correction.
        let selectedY = scroll.documentVisibleRect.minY
        XCTAssertLessThan(scroll.documentVisibleRect.maxY, document.bounds.maxY - 100)
        reflow(to: 2_780)
        await settleNativeLayout()
        XCTAssertEqual(scroll.documentVisibleRect.minY, selectedY, accuracy: 1)
        XCTAssertFalse(finalPassageIsVisible())
        XCTAssertEqual(terminalChecks, 2)
        position(0)
        reflow(to: 220)
        try await read(119)
        reflow(to: 2_000)
        await settleNativeLayout()
        XCTAssertTrue(finalPassageIsVisible(),
            "An End requested while the estimate fits should still reach the realised last row")
        XCTAssertEqual(terminalChecks, 3)
        position(0)
        await Task.yield()
        XCTAssertFalse(following, "A layout or programmatic scroll must not pull a pinned reader back to Live")
        position(420)
        try await read(115)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        XCTAssertTrue(following, "Scrolling back to the newest paragraph should follow new words again")
        XCTAssertEqual(anchor, "authored-row-0", "A custom interval needs the correct anchor after Home")
        try await read(119)
        let originBeforeDetach = scroll.documentVisibleRect.minY
        observer.removeFromSuperview()
        reflow(to: 2_500)
        await settleNativeLayout()
        XCTAssertEqual(scroll.documentVisibleRect.minY, originBeforeDetach, accuracy: 1)
        XCTAssertFalse(finalPassageIsVisible(), "A detached reader must leave the clip at its current position")
        XCTAssertEqual(terminalChecks, 4)
    }

    func testEndDoesNotFollowTheOldDocumentAfterSameWindowReaderReplacement() async throws {
        try await assertEndStopsAfterReplacingReader(movePreviousAside: true)
        try await assertEndStopsAfterReplacingReader(movePreviousAside: false)
    }

    private func assertEndStopsAfterReplacingReader(movePreviousAside: Bool) async throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 360, height: 240)
        let window = HiddenTranscriptWindow(contentRect: .init(x: 0, y: 0, width: 720, height: 240),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        let documentFrame = NSRect(x: 0, y: 0, width: 340, height: 2_000)
        let previousScroll = NSScrollView(frame: frame)
        let previousDocument = NativeLiveScrollFixture.ReadingDocument(frame: documentFrame)
        previousScroll.documentView = previousDocument
        let replacementScroll = NSScrollView(frame: frame)
        let replacementDocument = NativeLiveScrollFixture.ReadingDocument(frame: documentFrame)
        replacementScroll.documentView = replacementDocument
        let observer = LiveContextScrollInteractionObserver.ObserverView(frame: frame)
        observer.lastPassageID = "authored-row-99"
        observer.onReadingPosition = { _ in }
        content.addSubview(previousScroll)
        content.addSubview(observer)
        defer {
            observer.stop()
            XCTAssertFalse(window.isVisible)
            window.close()
        }

        observer.inspectReadingPosition(endRequested: true)
        let previousOrigin = previousScroll.documentVisibleRect.minY
        let finalRow = try XCTUnwrap(previousDocument.subviews.last)
        XCTAssertTrue(finalRow.frame.intersects(previousScroll.documentVisibleRect))

        // Both documents stay attached to the original window. In the
        // overlapping case, only native hit testing distinguishes the readers.
        if movePreviousAside { previousScroll.setFrameOrigin(.init(x: frame.maxX, y: frame.minY)) }
        content.addSubview(replacementScroll, positioned: .above, relativeTo: previousScroll)
        XCTAssertTrue(observer.window === window && previousScroll.window === window && replacementScroll.window === window)
        let hit = content.hitTest(.init(x: frame.midX, y: frame.midY))
        XCTAssertTrue(hit === replacementScroll || hit?.isDescendant(of: replacementScroll) == true)
        let replacementOrigin = replacementScroll.documentVisibleRect.minY
        var replacementReveals: [String] = []
        observer.revealLastPassage = { replacementReveals.append($0) }

        let newHeight: CGFloat = 2_500
        previousDocument.setFrameSize(.init(width: documentFrame.width, height: newHeight))
        finalRow.setFrameOrigin(.init(x: 0, y: newHeight - finalRow.frame.height))
        previousScroll.contentView.scroll(to: .init(x: 0, y: previousOrigin))
        previousScroll.reflectScrolledClipView(previousScroll.contentView)
        XCTAssertFalse(finalRow.frame.intersects(previousScroll.documentVisibleRect))

        await settleNativeLayout()
        XCTAssertTrue(replacementReveals.isEmpty, "Old geometry must not move the replacement reader by passage ID")
        XCTAssertEqual(replacementScroll.documentVisibleRect.minY, replacementOrigin, accuracy: 1)
        XCTAssertEqual(previousScroll.documentVisibleRect.minY, previousOrigin, accuracy: 1,
            "Old geometry must not move the previous reader either")
    }

    func testEndRetriesTheLastPassageWhenTheNativeBottomIsBlank() async throws {
        try await assertEndRecoversFromBlankTail(revealSucceeds: true)
        try await assertEndRecoversFromBlankTail(revealSucceeds: false)
    }

    func testEndFindsTheLastMountedPassageAboveABlankFooterBeforeReturningToAnOldPage() async throws {
        try await assertEndRecoversFromBlankTail(revealSucceeds: false, nearby: true)
    }

    func testEndChecksNearbyWordsEvenIfAProxyJumpLandsInAnotherBlankViewport() async throws {
        try await assertEndRecoversFromBlankTail(revealSucceeds: false, nearby: true, proxyMoves: true)
    }

    func testEndRecoversWhenTheLastPassageReflowsAfterBothProxyRevealsFail() async throws {
        try await assertEndRecoversFromBlankTail(revealSucceeds: false, reflowsAfterFailedReveal: true)
    }

    private func assertEndRecoversFromBlankTail(revealSucceeds: Bool, nearby: Bool = false,
                                               proxyMoves: Bool = false, reflowsAfterFailedReveal: Bool = false) async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 240)
        let window = HiddenTranscriptWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        let scroll = NSScrollView(frame: bounds)
        let document = NativeLiveScrollFixture.ReadingDocument(frame: .init(x: 0, y: 0, width: 340, height: nearby ? 2_300 : 3_480))
        let observer = LiveContextScrollInteractionObserver.ObserverView(frame: bounds)
        let finalRow = try XCTUnwrap(document.subviews.last)
        let finalMarker = try XCTUnwrap(finalRow.subviews.last as? LiveContextTranscriptRowIdentity.MarkerView)
        scroll.documentView = document
        observer.lastPassageID = finalMarker.rowID
        observer.onReadingPosition = { _ in }
        var olderPageChecks = 0
        observer.onApproachOlderEnd = { olderPageChecks += 1; return false }
        content.addSubview(scroll)
        content.addSubview(observer)
        defer {
            observer.stop()
            XCTAssertFalse(window.isVisible)
            window.close()
        }

        let readingOrigin: CGFloat = 1_200
        scroll.contentView.scroll(to: .init(x: 0, y: readingOrigin))
        scroll.reflectScrolledClipView(scroll.contentView)
        observer.inspectReadingPosition()

        let estimatedOrigin = document.bounds.maxY - scroll.documentVisibleRect.height
        var revealTargets: [String] = []
        var revealOrigins: [CGFloat] = []
        observer.revealLastPassage = { id in
            revealTargets.append(id)
            revealOrigins.append(scroll.documentVisibleRect.minY)
            if proxyMoves {
                // A lazy ID estimate can move the clip while still showing no actual passage.
                scroll.contentView.scroll(to: .init(x: 0, y: estimatedOrigin - 30))
                scroll.reflectScrolledClipView(scroll.contentView)
                return
            }
            // The first reveal cannot realise a row in the multi-screen
            // gap. Only the viewport that actually showed words can retry.
            guard abs(scroll.documentVisibleRect.minY - readingOrigin) <= 1 else { return }
            let row = document.convert(finalMarker.bounds, from: finalMarker)
            let destination = revealSucceeds ? row.maxY - scroll.documentVisibleRect.height : estimatedOrigin
            scroll.contentView.scroll(to: .init(x: 0, y: destination))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        observer.inspectReadingPosition(endRequested: true)
        XCTAssertEqual(scroll.documentVisibleRect.minY, estimatedOrigin, accuracy: 1)
        XCTAssertFalse(finalRow.frame.intersects(scroll.documentVisibleRect))
        await settleNativeLayout()
        if nearby {
            XCTAssertTrue(document.convert(finalMarker.bounds, from: finalMarker).intersects(scroll.documentVisibleRect))
            XCTAssertFalse(revealOrigins.contains(readingOrigin))
            XCTAssertEqual(revealTargets, [finalMarker.rowID])
            return
        }
        XCTAssertEqual(revealTargets, [finalMarker.rowID, finalMarker.rowID])
        XCTAssertEqual(revealOrigins, [estimatedOrigin, readingOrigin])
        if revealSucceeds {
            XCTAssertTrue(document.convert(finalMarker.bounds, from: finalMarker).intersects(scroll.documentVisibleRect))
        } else {
            XCTAssertEqual(scroll.documentVisibleRect.minY, readingOrigin, accuracy: 1)
            XCTAssertTrue(document.subviews.contains { $0.frame.intersects(scroll.documentVisibleRect) })
        }
        guard reflowsAfterFailedReveal else { return }

        // The lazy estimates finally settle after both reveals came back
        // blank. AppKit retains the fallback clip while the document grows.
        let realisedHeight = document.frame.height + 300
        document.setFrameSize(.init(width: document.frame.width, height: realisedHeight))
        finalRow.setFrameOrigin(.init(x: finalRow.frame.minX, y: realisedHeight - finalRow.frame.height))
        scroll.contentView.scroll(to: .init(x: 0, y: readingOrigin))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertFalse(document.convert(finalMarker.bounds, from: finalMarker).intersects(scroll.documentVisibleRect))
        await settleNativeLayout()

        XCTAssertTrue(document.convert(finalMarker.bounds, from: finalMarker).intersects(scroll.documentVisibleRect),
            "A new native layout must complete the remaining End intent")
        XCTAssertEqual(revealTargets, [finalMarker.rowID, finalMarker.rowID],
            "A reachable native bottom needs no further proxy reveals")
        XCTAssertEqual(olderPageChecks, 1, "Layout recovery must not request older pages")
    }

    func testGenericReadingOwnerSurvivesSameWindowReparentAndStopsOnDetach() async throws {
        let fixture = NativeLiveScrollFixture(enablesInitialFollow: true)
        defer { fixture.close() }
        await settleNativeLayout()
        try fixture.sendReadingKey(121)
        XCTAssertFalse(fixture.following)
        let origin = fixture.scroll.contentView.bounds.origin
        let originalWindow = try XCTUnwrap(fixture.observer.window)
        let content = try XCTUnwrap(fixture.panel.contentView)
        let parent = NSView(frame: content.bounds)
        content.addSubview(parent)
        parent.addSubview(fixture.observer)
        XCTAssertTrue(fixture.observer.window === originalWindow)
        await settleNativeLayout()
        XCTAssertEqual(fixture.scroll.contentView.bounds.origin.y, origin.y, accuracy: 0.5,
            "A same-window native reparent must preserve the pinned document")
        let notifications = fixture.readingNotifications
        fixture.following = true
        try fixture.sendReadingKey(121)
        XCTAssertFalse(fixture.following)
        XCTAssertEqual(fixture.readingNotifications, notifications + 1,
            "Reparenting must retain exactly one native input observer")

        fixture.observer.removeFromSuperview()
        XCTAssertNil(fixture.observer.window)
        fixture.following = true
        try fixture.sendReadingKey(121)
        XCTAssertTrue(fixture.following, "A detached owner must no longer process native reading input")
        XCTAssertEqual(fixture.readingNotifications, notifications + 1)
    }

    func testKeyboardLiveScrollStartWithoutEndCannotResumeFollowingOrBlockLaterReading() async throws {
        let fixture = NativeLiveScrollFixture(enablesInitialFollow: true)
        defer { fixture.close() }
        await settleNativeLayout()
        try fixture.sendReadingKey(121)
        let pinned = fixture.scroll.contentView.bounds.origin
        // AppKit can emit start after Page Up without an end. Native input
        // remains authoritative; this notification must not own reading state.
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: fixture.scroll)
        fixture.observer.scheduleInitialFollow()
        await settleNativeLayout()
        XCTAssertFalse(fixture.following)
        XCTAssertEqual(fixture.scroll.contentView.bounds.origin.y, pinned.y, accuracy: 0.5)
        let notifications = fixture.readingNotifications
        try fixture.sendReadingKey(121)
        XCTAssertFalse(fixture.following)
        XCTAssertEqual(fixture.readingNotifications, notifications + 1)
    }

    private func settleNativeLayout() async {
        // Assert the resulting scroll position after AppKit has run its delayed
        // callbacks, including when a busy host services the main queue late.
        await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { settled.resume() }
        }
    }

    func testInactiveMountedObserverIgnoresReadingKeysUntilLiveResumes() throws {
        let fixture = NativeLiveScrollFixture()
        defer { fixture.close() }
        XCTAssertTrue(fixture.panel.makeFirstResponder(fixture.document))
        // NSEvent.keyEvent has an explicit native window contract. Converting a
        // fabricated CGEvent wheel produced windowNumber == 0 on this Mac, so
        // wheel delivery remains the real-input native fixture's responsibility.
        for code: UInt16 in [116, 115, 121, 119, 126, 125] {
            fixture.active = false
            fixture.following = true
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: fixture.panel.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            XCTAssertEqual(key.windowNumber, fixture.panel.windowNumber)
            XCTAssertTrue(fixture.panel.firstResponder === fixture.document,
                "The event must exercise the retained native transcript responder")
            NSApp.sendEvent(key)
            XCTAssertTrue(fixture.following, "Inactive Live must ignore native reading key \(code)")
            fixture.active = true
            NSApp.sendEvent(key)
            XCTAssertFalse(fixture.following,
                "The same window-associated reading key \(code) must pause following after Live resumes")
        }
    }

    func testNativeInitialFollowingResumesAfterInactivityWithoutReattaching() async {
        for initiallyActive in [false, true] {
            let fixture = NativeLiveScrollFixture(initiallyActive: initiallyActive, enablesInitialFollow: true)
            defer { fixture.close() }
            let originalWindow = fixture.observer.window
            XCTAssertNotNil(originalWindow)
            XCTAssertEqual(fixture.document.authoredRowCount, 100)
            XCTAssertGreaterThan(fixture.document.bounds.height, fixture.scroll.contentView.bounds.height)
            fixture.scroll.contentView.scroll(to: NSPoint(x: 0, y: 600))
            fixture.scroll.reflectScrolledClipView(fixture.scroll.contentView)
            let originalOrigin = fixture.scroll.contentView.bounds.origin
            // Cover both inactive attachment and becoming inactive after the
            // first deferred attempt was queued. No native view is recreated.
            fixture.active = false
            let stayedInactive = expectation(description: "Inactive native attachment settles: \(initiallyActive)")
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { stayedInactive.fulfill() }
            await fulfillment(of: [stayedInactive], timeout: 1)
            XCTAssertEqual(fixture.scroll.contentView.bounds.origin, originalOrigin,
                "An inactive populated document must not consume its pending initial follow")

            fixture.active = true
            fixture.observer.scheduleInitialFollow() // The production representable's update hook.
            let resumed = expectation(description: "Native initial follow resumes: \(initiallyActive)")
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { resumed.fulfill() }
            await fulfillment(of: [resumed], timeout: 1)
            XCTAssertTrue(fixture.observer.window === originalWindow, "Activation must use the same attachment")
            XCTAssertTrue(fixture.following, "Programmatic initial following must not become a reading event")
            XCTAssertLessThan(fixture.scroll.contentView.bounds.origin.y, originalOrigin.y)
            XCTAssertEqual(fixture.scroll.documentVisibleRect.minY, fixture.document.bounds.minY, accuracy: 1,
                "The real native document must reveal its newest row at the top after activation")
        }
    }

    func testNativeReadingKeysPauseFollowingButProgrammaticScrollingAndOtherFieldsDoNot() throws {
        let fixture = NativeLiveScrollFixture()
        defer { fixture.close() }
        for code: UInt16 in [116, 115, 121, 119, 126, 125] {
            fixture.following = true
            XCTAssertTrue(fixture.panel.makeFirstResponder(fixture.document))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: fixture.panel.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            NSApp.sendEvent(event)
            XCTAssertFalse(fixture.following, "Native reading key \(code) must pin the visible history")
        }
        fixture.following = true
        fixture.document.scroll(NSPoint(x: 0, y: 600))
        fixture.scroll.reflectScrolledClipView(fixture.scroll.contentView)
        XCTAssertTrue(fixture.following, "Return to live and layout scrolling must not pause themselves")
        XCTAssertTrue(fixture.panel.makeFirstResponder(fixture.field))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: fixture.panel.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 115))
        NSApp.sendEvent(event)
        XCTAssertTrue(fixture.following, "Editing another field must not change transcript following")
    }

    func testNativeScrollbarTrackingPausesBeforeItsPositionChanges() throws {
        let fixture = NativeLiveScrollFixture()
        defer { fixture.close() }
        let scroller = try XCTUnwrap(fixture.scroll.verticalScroller)
        XCTAssertTrue(scroller.isEnabled, "The authored document must have enough rows for native scrolling")
        XCTAssertLessThan(scroller.knobProportion, 1)
        let knob = scroller.rect(for: .knob)
        let rect = try XCTUnwrap(knob.isEmpty ? nil : knob, "A nonoverflowing document has no draggable knob")
        let point = scroller.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let content = try XCTUnwrap(fixture.panel.contentView)
        var hit = content.hitTest(content.convert(point, from: nil))
        while let view = hit, view !== scroller { hit = view.superview }
        XCTAssertTrue(hit === scroller, "The native mouse event must hit the actual scrollbar")
        let originalOrigin = fixture.scroll.contentView.bounds.origin
        let timestamp = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x, y: y), modifierFlags: [],
                timestamp: timestamp, windowNumber: fixture.panel.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        // NSScroller owns a native tracking loop; queue its drag/release first so
        // the test exercises that loop without waiting for physical user input.
        NSApp.postEvent(try event(.leftMouseDragged, y: point.y - 30), atStart: false)
        NSApp.postEvent(try event(.leftMouseUp, y: point.y - 30), atStart: false)
        NSApp.sendEvent(try event(.leftMouseDown, y: point.y))
        XCTAssertNotEqual(fixture.scroll.contentView.bounds.origin, originalOrigin, "The real NSScroller drag must move the document")
        XCTAssertFalse(fixture.following)
    }
}

@MainActor
private final class NativeLiveScrollFixture {
    let panel: NSPanel
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 40, width: 300, height: 200))
    let document = ReadingDocument(frame: NSRect(x: 0, y: 0, width: 280, height: 2_000))
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 25))
    let observer = LiveContextScrollInteractionObserver.ObserverView(frame: NSRect(x: 0, y: 40, width: 300, height: 200))
    var following = true
    var readingNotifications = 0
    var active: Bool
    init(initiallyActive: Bool = true, enablesInitialFollow: Bool = false) {
        active = initiallyActive
        _ = NSApplication.shared
        panel = NSPanel(contentRect: NSRect(x: -20_000, y: -20_000, width: 300, height: 240),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .legacy
        scroll.documentView = document
        panel.contentView?.addSubview(scroll)
        panel.contentView?.addSubview(field)
        observer.onScroll = { [weak self] in self?.following = false; self?.readingNotifications += 1 }
        observer.isActive = { [weak self] in self?.active == true }
        if enablesInitialFollow {
            observer.shouldInitiallyFollow = { [weak self] in
                self?.active == true && self?.following == true
            }
        }
        panel.contentView?.addSubview(observer)
        panel.orderFront(nil)
        panel.makeKey()
        panel.contentView?.layoutSubtreeIfNeeded()
    }
    func close() { observer.stop(); panel.orderOut(nil); panel.close() }
    func sendReadingKey(_ code: UInt16) throws {
        panel.makeKey()
        // A headless run cannot take key focus while another application is in use.
        if !panel.isKeyWindow, ProcessInfo.processInfo.environment["RETRACE_TEST_NONINTERACTIVE"] == "1" {
            throw XCTSkip("Key focus is unavailable in a noninteractive run while another app is frontmost")
        }
        XCTAssertTrue(panel.isKeyWindow)
        XCTAssertTrue(panel.makeFirstResponder(document))
        let deliveries = document.receivedReadingKeys
        let origin = scroll.documentVisibleRect.minY
        let characters = code == 116 ? "\u{F72C}" : "\u{F72D}"
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        NSApp.sendEvent(event)
        XCTAssertEqual(document.receivedReadingKeys, deliveries + 1,
            "The actual generic document must receive the reading key")
        XCTAssertGreaterThan(abs(scroll.documentVisibleRect.minY - origin), 1,
            "Native reading input must move the real document")
    }

    final class ReadingDocument: NSView {
        let authoredRowCount = 100
        private(set) var receivedReadingKeys = 0
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            for index in 0..<authoredRowCount {
                let row = NSView(frame: NSRect(x: 0, y: CGFloat(index) * 20, width: frameRect.width, height: 20))
                let label = NSTextField(labelWithString: "Authored transcript row \(index)")
                label.frame = row.bounds
                row.addSubview(label)
                let marker = LiveContextTranscriptRowIdentity.MarkerView(rowID: "authored-row-\(index)")
                marker.frame = row.bounds
                row.addSubview(marker)
                addSubview(row)
            }
        }
        required init?(coder: NSCoder) { fatalError("Authored fixture is constructed programmatically") }
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            guard let scroll = enclosingScrollView else { return }
            receivedReadingKeys += 1
            let visible = scroll.documentVisibleRect
            let lastOrigin = max(0, bounds.maxY - visible.height)
            let desired: CGFloat
            switch event.keyCode {
            case 115: desired = 0
            case 119: desired = lastOrigin
            case 116: desired = visible.minY - visible.height * 0.75
            case 121: desired = visible.minY + visible.height * 0.75
            case 126: desired = visible.minY - 20
            case 125: desired = visible.minY + 20
            default: super.keyDown(with: event); return
            }
            self.scroll(NSPoint(x: 0, y: max(0, min(lastOrigin, desired))))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
}
