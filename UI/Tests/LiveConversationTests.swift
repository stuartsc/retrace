import AppKit
import Combine
import Database
import Shared
import XCTest
@testable import Retrace

@MainActor
final class LiveConversationTests: XCTestCase {
    func testCaptionsKeepOneDraftStreamWhenDashboardClosesAndClearOnLastClose() async {
        let (words, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream()
        let subscribed = expectation(description: "one shared stream")
        subscribed.assertForOverFulfill = true
        let read = expectation(description: "caption update with Dashboard closed")
        let live = LiveConversationModel(subscribe: { subscribed.fulfill(); return words })
        var value = LiveTranscriptionSnapshot()
        value.enabled = true
        let observation = live.$snapshot.sink { if $0 == value { read.fulfill() } }
        live.setActive(true)
        live.setCaptionsActive(true)
        live.setActive(false)
        await fulfillment(of: [subscribed], timeout: 2)
        writer.yield(value)
        await fulfillment(of: [read], timeout: 2)
        XCTAssertEqual(live.snapshot, value)
        live.setCaptionsActive(false)
        XCTAssertNil(live.snapshot)
        writer.finish()
        observation.cancel()
    }

    func testCaptionsReserveSpaceForSpokenWordsAndKeepMixedCuesAndRepetitions() {
        let mic = identity(at: Date()), mac = identity(at: Date())
        let mixed = update("[music] go go", start: 0, tap: 10, identity: mic, id: UUID())
        let playback = update("Playback words", start: 0, tap: 15, identity: mac, id: UUID())
        var snapshot = LiveTranscriptionSnapshot()
        snapshot.enabled = true
        snapshot.sources[.microphone] = .init(source: .microphone, state: .listening, spans: [mixed,
            update("…", start: 80, tap: 20, identity: mic, id: UUID()),
            update("[decode_error]", start: 160, tap: 30, identity: mic, id: UUID()),
            update(" (music) ", start: 240, tap: 40, identity: mic, id: UUID())])
        snapshot.sources[.system] = .init(source: .system, state: .listening, spans: [playback])
        XCTAssertEqual(LiveConversationLine.recent(in: snapshot).map(\.update), [playback, mixed])
    }

    func testFloatingWordsHaveNoAccessibilityOrTooltipCopy() {
        let identity = identity(at: Date())
        let canvas = LiveCaptionWordsView(frame: .init(x: 0, y: 0, width: 480, height: 115))
        canvas.display([LiveConversationLine(source: .microphone,
            update: update("Private caption fixture", start: 0, tap: 1, identity: identity, id: UUID()))])
        XCTAssertFalse(canvas.isAccessibilityElement())
        XCTAssertTrue(canvas.subviews.isEmpty)
        XCTAssertNil(canvas.toolTip)
        XCTAssertNil(canvas.accessibilityValue())
        XCTAssertNil(canvas.accessibilityLabel())
        XCTAssertTrue(canvas.accessibilityChildren()?.isEmpty ?? true)
    }

    private func update(_ text: String, start: Int64, tap: UInt64?, identity: LiveAudioSampleIdentity,
                        id: UUID) -> VoiceRecognitionUpdate {
        let timing = LivePreviewRecognitionTiming(tapContinuousNanos: tap, callbackContinuousNanos: nil,
            appendContinuousNanos: nil, partialContinuousNanos: 1_000, uncertaintyNanos: nil)
        return VoiceRecognitionUpdate(source: identity, startSample: start, endSample: start + 80,
            text: text, tokens: [], isFinal: false, timing: timing, previewTraceID: id)
    }

    private func identity(at date: Date) -> LiveAudioSampleIdentity {
        .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
              sampleCount: 1_000, sampleRate: 16_000, approximateOrigin: date)
    }

    func testConversationOrdersBothSourcesBySampleClockAndKeepsIdentityOnRevision() throws {
        let now = Date()
        let mic = identity(at: now.addingTimeInterval(30))
        let mac = identity(at: now)
        let micTrace = UUID(), macTrace = UUID()
        var snapshot = LiveTranscriptionSnapshot()
        snapshot.enabled = true
        snapshot.sources[.microphone] = .init(source: .microphone, state: .listening,
            spans: [update("I approve", start: 100, tap: 10, identity: mic, id: micTrace)])
        snapshot.sources[.system] = .init(source: .system, state: .listening,
            spans: [update("Thank you", start: 120, tap: 20, identity: mac, id: macTrace)])
        let lines = LiveConversationLine.recent(in: snapshot)
        XCTAssertEqual(lines.map(\.source), [.system, .microphone])
        snapshot.sources[.microphone]?.spans = [update("I approve the payment", start: 98, tap: 10, identity: mic, id: micTrace)]
        let revised = LiveConversationLine.recent(in: snapshot)
        XCTAssertEqual(revised.map(\.id), lines.map(\.id))
        XCTAssertEqual(revised.last?.update.text, "I approve the payment")
        snapshot.enabled = false
        XCTAssertTrue(LiveConversationLine.recent(in: snapshot).isEmpty)
    }

    func testDraftsArriveWhileHistoryAndSourceHealthAreBlockedAndVanishOnHide() async {
        let (words, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream()
        let (healthGate, releaseHealth) = AsyncStream<LiveAudioHealthSnapshot>.makeStream()
        let (historyGate, releaseHistory) = AsyncStream<Bool>.makeStream()
        let (screenGate, releaseScreens) = AsyncStream<Bool>.makeStream()
        let historyStarted = expectation(description: "history read started")
        let screensStarted = expectation(description: "screen read started")
        let healthStarted = expectation(description: "health read started")
        let subscribed = expectation(description: "preview subscription started")
        let received = expectation(description: "live words delivered independently")
        let live = LiveConversationModel(subscribe: { subscribed.fulfill(); return words },
            readHealth: {
                healthStarted.fulfill()
                for await value in healthGate { return value }
                return .init()
            })
        let history = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            historyStarted.fulfill()
            for await _ in historyGate { break }
            return .init(entries: [], nextCursor: nil)
        }, loadScreens: { _ in
            screensStarted.fulfill()
            for await _ in screenGate { break }
            return .init(rows: [], hasMore: false)
        }, conversation: live)
        let observation = live.$snapshot.sink { snapshot in
            if snapshot?.sources[.system]?.spans.first?.text == "Call audio" { received.fulfill() }
        }
        history.setActive(true)
        live.setActive(true)
        let reading = Task { await history.refresh() }
        await fulfillment(of: [historyStarted, screensStarted, healthStarted, subscribed], timeout: 3)
        var value = LiveTranscriptionSnapshot()
        value.enabled = true
        value.sources[.system] = .init(source: .system, state: .listening,
            spans: [update("Call audio", start: 0, tap: 20, identity: identity(at: Date()), id: UUID())])
        writer.yield(value)
        await fulfillment(of: [received], timeout: 2)
        XCTAssertFalse(history.presentationReady)
        XCTAssertNil(live.health)
        history.setActive(false)
        XCTAssertNil(live.snapshot)
        writer.yield(value)
        writer.finish()
        releaseHealth.finish()
        releaseHistory.finish()
        releaseScreens.finish()
        await reading.value
        XCTAssertNil(live.snapshot)
        observation.cancel()
    }

    func testCaptureHealthDistinguishesSamplesPermissionAndFailedPersistence() {
        let now = Date()
        XCTAssertEqual(LiveSourcePresentation.capture(nil, now: now), "Awaiting status")
        XCTAssertEqual(LiveSourcePresentation.capture(.init(.running), now: now), "Waiting for samples")
        XCTAssertEqual(LiveSourcePresentation.capture(.init(.running, lastSampleAt: now), now: now), "Receiving audio")
        XCTAssertEqual(LiveSourcePresentation.capture(.init(.running, lastSampleAt: now.addingTimeInterval(-8)), now: now), "No recent samples")
        XCTAssertEqual(LiveSourcePresentation.capture(.init(.blockedByPolicy), now: now), "Withheld by privacy settings")
        let health = LiveAudioHealthSnapshot(microphoneLastSavedAt: now.addingTimeInterval(-2),
                                           recordingSaveFailures: [.system])
        XCTAssertEqual(LiveSourcePresentation.saved(.system, health: health, now: now), "Save failed")
        XCTAssertFalse(LiveSourcePresentation.saved(.microphone, health: health, now: now).contains("failed"))
        XCTAssertEqual(LiveSourcePresentation.queue(.system, health: health), "Saved queue unchecked")
    }

    func testUncompressedCaptureIsVisiblePerTrackAndDoesNotMaskAFailedSave() {
        let now = Date()
        let health = LiveAudioHealthSnapshot(microphoneLastSavedAt: now, systemLastSavedAt: now,
                                            uncompressedSources: [.microphone])
        XCTAssertTrue(LiveSourcePresentation.saved(.microphone, health: health, now: now).contains("more space"))
        XCTAssertFalse(LiveSourcePresentation.saved(.system, health: health, now: now).contains("more space"))
        let failed = LiveAudioHealthSnapshot(microphoneLastSavedAt: now, recordingSaveFailures: [.microphone],
                                            uncompressedSources: [.microphone])
        XCTAssertTrue(LiveSourcePresentation.saved(.microphone, health: failed, now: now).contains("Save failed"))
    }

    func testSourceQueueUsesOnlyItsOwnConfirmedCount() {
        let partial = LiveAudioHealthSnapshot(pendingBySource: [.microphone: 7, .system: 0],
            pendingCountsAreLowerBounds: true)
        XCTAssertEqual(LiveSourcePresentation.queue(.microphone, health: partial), "7+ saved recordings waiting")
        XCTAssertEqual(LiveSourcePresentation.queue(.system, health: partial), "Earlier queue unchecked")
        let complete = LiveAudioHealthSnapshot(pendingBySource: [.system: 0])
        XCTAssertEqual(LiveSourcePresentation.queue(.system, health: complete), "No saved recordings waiting")
        XCTAssertEqual(LiveSourcePresentation.queue(.microphone, health: complete), "Saved queue unchecked")
    }

    func testRenderingToBitmapDoesNotAcknowledgeVisibleWords() throws {
        let field = LiveDraftTextField(labelWithString: "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        field.configure(text: "Do not approve the payment", sourceName: "Microphone", traceID: UUID()) { _, _ in
            XCTFail("An offscreen text field cannot acknowledge visible words")
        }
        let image = try XCTUnwrap(field.bitmapImageRepForCachingDisplay(in: field.bounds))
        field.cacheDisplay(in: field.bounds, to: image)
        XCTAssertNil(field.window)
    }
}
