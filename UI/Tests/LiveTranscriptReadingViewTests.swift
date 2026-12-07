import App
import AppKit
import Database
import Shared
import SwiftUI
import XCTest
@testable import Retrace

/// The actual dashboard, with fictional recordings and no devices, live store or foreground window.
@MainActor
final class LiveTranscriptReadingViewTests: XCTestCase {
    func testReadingProgressAndDisclosureInNeverShownWindow() async throws {
        let size = NSSize(width: 800, height: 840)
        let now = Date()
        // Keep the authored minute on one calendar day, including when the suite runs at midnight.
        let dayStart = Calendar.current.startOfDay(for: now)
        let referenceTime = now.timeIntervalSince(dayStart) >= 120 ? now : dayStart.addingTimeInterval(-120)
        let fixture = ReadingFixture(now: referenceTime)
        let health = LiveAudioHealthSnapshot(
            runtime: .init(microphone: .init(.running, lastSampleAt: now), systemAudio: .init(.running, lastSampleAt: now)),
            microphoneLastSavedAt: now.addingTimeInterval(-4), systemLastSavedAt: now.addingTimeInterval(-7),
            pendingBySource: [.microphone: 3, .system: 1])
        var preview = LiveTranscriptionSnapshot()
        preview.enabled = true
        let sampleRange = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: now)
        let partial = VoiceRecognitionUpdate(source: sampleRange, startSample: 0, endSample: 16_000,
            text: "Let’s open the next page.", tokens: [], isFinal: false, previewTraceID: UUID())
        preview.sources = [.microphone: .init(source: .microphone, state: .listening, spans: [partial]),
                           .system: .init(source: .system, state: .listening)]
        let (updates, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        writer.yield(preview)
        defer { writer.finish() }
        let conversation = LiveConversationModel(subscribe: { updates }, readHealth: { health },
            didPaint: { _, _ in XCTFail("An offscreen rendering cannot count towards visible speech latency") })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-reading-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let storeID = UUID()
        let changes = ContextRangePresentationService(markers: TimelineMarkerService(storageRoot: scratch, nativeStoreID: { storeID }),
            validateEvidence: { _ in }, currentEpoch: { "authored" })
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in await fixture.page() },
            loadScreens: { _ in await fixture.screenPage() },
            readEntry: { id in await fixture.row(id) }, sourceChanges: { changes }, conversation: conversation)
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in
            XCTFail("Reading must not prepare audio playback")
            throw EvidenceUnavailableReason.unsupported
        }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false },
            openEvidence: { _ in XCTFail("Reading must not open the timeline") },
            openVoiceMarkerSettings: { XCTFail("Reading must not open Settings") })
        model.setActive(true)
        conversation.setActive(true)
        await model.refresh()

        _ = NSApplication.shared
        let controller = NSHostingController(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(12).background(Color.retraceBackground).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(.init(width: size.width + 24, height: size.height + 24))
        let host = controller.view
        defer {
            XCTAssertFalse(window.isVisible)
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertFalse(window.isMainWindow)
            model.setActive(false)
            conversation.setActive(false)
            evidence.closeEvidence()
            playback.stop(reason: .closed)
            window.contentViewController = nil
            window.close()
        }

        typealias AX = LiveContextNativeViewTests
        func elements(_ id: String) -> [NSObject] {
            AX.accessibleElements(in: host).filter {
                (AX.modernAttribute("accessibilityIdentifier", of: $0) as? String) == id
            }
        }
        func group() -> NSObject? {
            elements("live-waiting-recordings").first { AX.accessibleText($0).contains("3 saved recordings") }
        }
        func read(_ object: NSObject?) -> String { object.map(AX.accessibleText) ?? "" }
        func press(_ object: NSObject?, called label: String) throws {
            let object = try XCTUnwrap(object, label)
            XCTAssertTrue(try AX.accessiblePressAction(object, label: label)(), label)
        }
        func settle(_ description: String, until predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            repeat {
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(30))
            } while ContinuousClock.now < deadline
            let labels = AX.accessibleElements(in: host).map(AX.accessibleText).filter { !$0.isEmpty }
            XCTFail("\(description). Actual dashboard labels: \(labels.prefix(70))")
            throw ReadingFixtureError.presentation
        }

        try await settle("Collapsed waiting run and latest saved words must be present") {
            model.presentationReady && read(group()).contains("Collapsed") &&
                !elements("live-latest-saved-words").isEmpty && !elements("live-latest-saved-words-row").isEmpty
        }
        XCTAssertTrue(model.followingLive)
        XCTAssertTrue(read(group()).contains("2 waiting for words"))
        XCTAssertTrue(read(group()).contains("1 for review"))
        XCTAssertEqual(elements("live-waiting-recordings").count, 2, "Words separate the newer and older waiting runs")
        XCTAssertEqual(model.transcriptFeed.latestSavedWords?.id, "recording:microphone:3")
        let labels = AX.accessibleElements(in: host).map(AX.accessibleText).joined(separator: "\n")
        for phrase in ["Let’s open the next page.", "The green notebook is ready.", "I’ll check the figures this afternoon.", "Microphone", "Mac audio"] {
            XCTAssertTrue(labels.contains(phrase), "Missing from the actual dashboard: \(phrase)")
        }
        XCTAssertTrue(labels.localizedCaseInsensitiveContains("refined"), "The latest saved words must show their stage")

        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, Int(size.width))
        XCTAssertGreaterThan(png.count, 16_000, "The rendered dashboard must contain readable content")
        try exportIfRequested(png)

        try press(group(), called: "Show the saved recordings")
        try await settle("Disclosure exposes separate actions for both sources") {
            read(group()).contains("Expanded") && AX.accessibleElements(in: host).filter {
                AX.accessibleText($0).contains("Play recording from")
            }.count >= 5
        }
        let frame = FrameReference(id: .init(value: 42), timestamp: referenceTime,
            segmentID: .init(value: 100), frameIndexInSegment: 0,
            metadata: .init(appBundleID: "test.reading", appName: "Authored", windowName: "Fictional notebook"))
        await fixture.setScreen(.init(value: .init(frame: frame, videoInfo: nil), sourceGeneration: "authored"))
        await model.refresh(forceAfterJoin: true)
        XCTAssertEqual(model.screens.first?.frame.id, frame.id)
        let oldRevision = model.sourceInvalidationRevision
        await fixture.setScreen(nil)
        changes.invalidate(.init(.init(targets: [.frame(frame.id.value)])))
        try await settle("An unrelated screen change retires its evidence while preserving the open recordings") {
            model.sourceInvalidationRevision != oldRevision && model.screens.isEmpty && read(group()).contains("Expanded")
        }
        window.setContentSize(.init(width: size.width + 24, height: 560))
        host.layoutSubtreeIfNeeded()
        let observer = try XCTUnwrap(AX.nativeDescendants(host).compactMap { $0 as? LiveContextScrollInteractionObserver.ObserverView }.first)
        let scroll = try XCTUnwrap(NativeLiveTranscriptGeometry.scroll(in: host, observer: observer,
            expectedIDs: NativeLiveTranscriptGeometry.identities(in: model)))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height, "Exercise an overflowing native document")
        try press(elements("live-latest-saved-words").first, called: "Jump to latest saved words")
        try await settle("Jump reaches the saved recording and offers Return to live") {
            let words = NativeLiveTranscriptGeometry.renderedRows(in: scroll)?.first { $0.id == "recording:microphone:3" }
            return !model.followingLive && !elements("live-return-to-live").isEmpty &&
                words.map { $0.frame.intersects(scroll.documentVisibleRect) } == true
        }
        let pinned = model.transcripts.map(\.id)
        let pinnedAnchor = try XCTUnwrap(NativeLiveTranscriptGeometry.anchor(in: scroll,
            expectedIDs: NativeLiveTranscriptGeometry.identities(in: model)))
        await fixture.addArrival()
        await model.refresh(forceAfterJoin: true)
        XCTAssertEqual(model.transcripts.map(\.id), pinned)
        try await settle("New content leaves the existing recordings in place") {
            read(elements("live-return-to-live").first).contains("New content")
        }
        let retained = try XCTUnwrap(NativeLiveTranscriptGeometry.anchor(in: scroll,
            expectedIDs: NativeLiveTranscriptGeometry.identities(in: model)))
        XCTAssertEqual(retained.itemID, pinnedAnchor.itemID)
        XCTAssertEqual(retained.offsetY, pinnedAnchor.offsetY, accuracy: 1, "An arrival must leave the words in place")
        try press(elements("live-return-to-live").first, called: "Return to live")
        try await settle("Return to live shows the arrival and collapses waiting recordings") {
            model.followingLive && model.transcripts.first?.id == 7 && read(group()).contains("Collapsed") &&
                NativeLiveTranscriptGeometry.isAtNewestEnd(scroll, tolerance: 1)
        }
        XCTAssertEqual(playback.state.phase, .idle)
    }

    private func exportIfRequested(_ png: Data) throws {
        guard let path = ProcessInfo.processInfo.environment["RETRACE_LIVE_TRANSCRIPT_RENDER_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let temporaryRoots = [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/private/tmp")]
        let isTemporaryChild = temporaryRoots.contains {
            directory.path.hasPrefix($0.standardizedFileURL.resolvingSymlinksInPath().path + "/")
        }
        guard isTemporaryChild, try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw ReadingFixtureError.exportDirectory
        }
        try png.write(to: directory.appendingPathComponent("live-transcript-reading.png"), options: .atomic)
    }
}

private enum ReadingFixtureError: Error { case presentation, exportDirectory }

private actor ReadingFixture {
    let now: Date
    var entries: [AudioTranscription]
    private var screen: DashboardScreenshotRow?

    init(now: Date) {
        self.now = now
        entries = [Self.recording(6, .microphone, now, status: "needs_review"),
                   Self.recording(5, .system, now), Self.recording(4, .microphone, now),
                   Self.recording(3, .microphone, now, status: "transcribed", words: "The green notebook is ready.", pass: 2),
                   Self.recording(2, .system, now, status: "transcribed", words: "I’ll check the figures this afternoon."),
                   Self.recording(1, .microphone, now)]
    }

    func addArrival() {
        entries.insert(Self.recording(7, .microphone, now, status: "transcribed", words: "The new recording is ready."), at: 0)
    }
    func page() -> AudioContextPage { .init(entries: entries, nextCursor: nil) }
    func row(_ id: Int64) -> AudioTranscription? { entries.first { $0.id == id } }
    func setScreen(_ value: DashboardScreenshotRow?) { screen = value }
    func screenPage() -> LiveContextScreenPage { .init(rows: screen.map { [$0] } ?? [], hasMore: false) }

    private static func recording(_ id: Int64, _ source: AudioSource, _ now: Date,
                                  status: String = "pending", words: String = "", pass: Int = 1) -> AudioTranscription {
        let start = now.addingTimeInterval(Double(id - 9) * 10)
        return .init(id: id, sessionID: nil, text: words, startTime: start, endTime: start.addingTimeInterval(15),
                     source: source, confidence: nil, createdAt: now, audioPath: "audio/authored-batch-\(id).m4a",
                     transcriptStatus: status, transcriptionPass: pass)
    }
}
