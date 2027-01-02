import AppKit
import Database
import Shared
import Vision
import XCTest
@testable import Retrace

/// Uses the production panel without presenting it or sending desktop input.
@MainActor
final class TranscriptPanelViewportTests: XCTestCase {
    func testInitialTimelineCueIsOnscreenAndPassiveRefreshKeepsNativeReadingOffset() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let selected = base.addingTimeInterval(48 * 12 + 4)
        let rows = recordings(from: base, revised: false)
        let refreshed = TranscriptRecordingPage(transcriptions: recordings(from: base, revised: true), isTruncated: false)
        _ = NSApplication.shared
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let events = TranscriptPublicationEvents()
        let gate = TranscriptPanelRefreshGate()
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in },
            loadRecordings: { _ in
                let publication = events.guardBeforeRead()
                let first = try await gate.startRead()
                var page = first ? TranscriptRecordingPage(transcriptions: rows, isTruncated: false) : refreshed
                page.recordingSummary = "148 with words"
                page.enrichmentNotice = "Some speaker labels are unavailable."
                publication.narrow(recordings: page.transcriptions, speakers: [])
                page.publication = publication
                return page
            })
        controller.currentTimestampProvider = { selected }
        await controller.open(at: selected)
        let panel = try XCTUnwrap(controller.window)
        panel.isReleasedWhenClosed = false
        let hosting = try XCTUnwrap(panel.contentView as? FirstMouseHostingView<TranscriptContentView>)
        defer {
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(panel.isKeyWindow)
            XCTAssertFalse(panel.isMainWindow)
            controller.hide()
            panel.close()
        }

        try await waitForLayout(in: hosting, "the selected time and covering text to render deep in the list") {
            guard let scroll = scrollView(in: hosting), let document = scroll.documentView else { return false }
            let visible = scroll.documentVisibleRect
            let distanceFromNewest = abs(visible.minY - newestOrigin(in: scroll, document: document))
            guard visible.height > 0, distanceFromNewest > visible.height * 2 else { return false }
            let words = try renderedWords(in: scroll, hosting: hosting)
            return words.contains("selected time") && words.contains("cedar lantern")
        }
        try exportSelectionIfRequested(hosting)
        let scroll = try XCTUnwrap(scrollView(in: hosting))
        let document = try XCTUnwrap(scroll.documentView)

        // Browse away using the native scroll document, to an offset that is
        // neither the initial cue nor the newest edge.
        let newest = newestOrigin(in: scroll, document: document)
        let offset = scroll.documentVisibleRect.height * 0.8
        document.scroll(NSPoint(x: scroll.documentVisibleRect.minX, y: newest + (document.isFlipped ? offset : -offset)))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForLayout(in: hosting, "the browsed recordings to replace the selected cue") {
            let words = try renderedWords(in: scroll, hosting: hosting)
            return words.contains("river beacon") && !words.contains("selected time")
        }
        let readingOrigin = scroll.documentVisibleRect.origin
        XCTAssertGreaterThan(abs(readingOrigin.y - newestOrigin(in: scroll, document: document)), offset / 2)

        let update = try XCTUnwrap(controller.refreshIfNeeded(now: Date().addingTimeInterval(20)))
        await update.value
        try await waitForLayout(in: hosting, "updated text to render without moving the browsed viewport") {
            guard let current = scrollView(in: hosting), current === scroll, current.documentView === document else { return false }
            let words = try renderedWords(in: current, hosting: hosting)
            return words.contains("river beacon revised") && !words.contains("selected time") &&
                abs(current.documentVisibleRect.minY - readingOrigin.y) <= 1
        }
        XCTAssertEqual(scroll.documentVisibleRect.minY, readingOrigin.y, accuracy: 1)
        // An actual pending-to-sentence save revokes the read. Hold the new
        // one until a layout without any of the revoked words has occurred.
        await gate.block()
        events.send(.source(.all))
        try await waitForLayout(in: hosting, "revoked words to clear while their replacement loads") {
            guard hosting.rootView.recordingsAreUpdating, hosting.rootView.transcriptions.isEmpty else { return false }
            return try !renderedWords(in: scroll, hosting: hosting).contains("river beacon")
        }
        await gate.release()
        try await waitForLayout(in: hosting, "the same reading position after a source invalidation") {
            guard let current = scrollView(in: hosting), current === scroll,
                  !hosting.rootView.recordingsAreUpdating else { return false }
            let words = try renderedWords(in: current, hosting: hosting)
            return words.contains("river beacon revised") && !words.contains("selected time") &&
                abs(current.documentVisibleRect.minY - readingOrigin.y) <= 1
        }

        // The missing summary and banner must not enlarge the clipping area,
        // which would silently move the reader back from the oldest edge.
        let bottom = document.isFlipped ? document.bounds.maxY - scroll.documentVisibleRect.height : document.bounds.minY
        document.scroll(NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForLayout(in: hosting, "oldest audio with the summary and banner") {
            try renderedWords(in: scroll, hosting: hosting).contains("pine harbour")
        }
        let oldestPosition = scroll.documentVisibleRect
        await gate.block()
        events.send(.source(.all))
        try await waitForLayout(in: hosting, "revoked audio hidden while reading at the oldest edge") {
            hosting.rootView.recordingsAreUpdating && hosting.rootView.transcriptions.isEmpty
        }
        let clearedPosition = scroll.documentVisibleRect
        await gate.release()
        try await waitForLayout(in: hosting, "revised audio at the oldest edge") {
            guard !hosting.rootView.recordingsAreUpdating else { return false }
            return try renderedWords(in: scroll, hosting: hosting).contains("pine harbour")
        }
        XCTAssertEqual(clearedPosition.height, oldestPosition.height, accuracy: 1)
        XCTAssertEqual(clearedPosition.minY, oldestPosition.minY, accuracy: 1)
        XCTAssertEqual(scroll.documentVisibleRect.minY, oldestPosition.minY, accuracy: 1)

        await gate.block()
        events.send(.source(.all))
        try await waitForLayout(in: hosting, "clear rows before privacy changes during a reload") {
            hosting.rootView.recordingsAreUpdating && hosting.rootView.transcriptions.isEmpty
        }
        NotificationCenter.default.post(name: .retraceAudioPrivacyChanged, object: nil)
        await gate.release()
        try await waitForLayout(in: hosting, "the private panel to be discarded") {
            !controller.isVisible && controller.window == nil && panel.contentView == nil
        }
        XCTAssertNil(playback.player)
    }

    private func recordings(from base: Date, revised: Bool) -> [AudioTranscription] {
        (0..<148).map { index in
            let start = base.addingTimeInterval(Double(index * 12))
            let text: String
            switch index {
            case 0...4: text = "Pine harbour."
            case 48: text = "Cedar lantern at the selected recording."
            case 95...: text = revised ? "River beacon revised." : "River beacon."
            default: text = "An ordinary recording."
            }
            return AudioTranscription(id: Int64(index + 1), sessionID: nil, text: text,
                startTime: start, endTime: start.addingTimeInterval(9), source: .microphone,
                confidence: nil, createdAt: start, audioPath: "audio/authored-\(index).m4a", transcriptionPass: 2)
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func newestOrigin(in scroll: NSScrollView, document: NSView) -> CGFloat {
        if document.isFlipped { return document.bounds.minY }
        return document.bounds.maxY - scroll.documentVisibleRect.height
    }

    private func waitForLayout(in hosting: NSView, _ boundary: String, until ready: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        var consecutiveSamples = 0
        repeat {
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
            consecutiveSamples = try ready() ? consecutiveSamples + 1 : 0
            if consecutiveSamples == 3 { return }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        try? exportSelectionIfRequested(hosting)
        let visible = scrollView(in: hosting)?.documentVisibleRect
        XCTFail("Timed out waiting for \(boundary). Visible document rect: \(String(describing: visible))")
        throw NSError(domain: "TranscriptPanelViewportTestTimeout", code: 1)
    }

    private func bitmap(in rect: NSRect, hosting: NSView) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: rect))
        hosting.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    private func renderedWords(in scroll: NSScrollView, hosting: NSView) throws -> String {
        // OCR reads only the clipped viewport, so a laid-out but off-screen cue
        // or the identically worded header button cannot satisfy the check.
        let clip = scroll.contentView
        let rect = hosting.convert(clip.bounds, from: clip).intersection(hosting.bounds).integral
        let image = try XCTUnwrap(bitmap(in: rect, hosting: hosting).cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").lowercased()
    }

    private func exportSelectionIfRequested(_ hosting: NSView) throws {
        guard let path = ProcessInfo.processInfo.environment["RETRACE_TRANSCRIPT_PANEL_RENDER_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let temporary = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath()
        guard path.hasPrefix("/"), directory.path.hasPrefix(temporary.path + "/"),
              try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw NSError(domain: "TranscriptPanelRenderDirectoryMustBeBelowTmp", code: 1)
        }
        let image = try bitmap(in: hosting.bounds, hosting: hosting)
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("transcript-panel-selected-time.png"), options: .withoutOverwriting)
    }
}


private actor TranscriptPanelRefreshGate {
    private var isFirst = true
    private var blocked = false
    func block() { blocked = true }
    func release() { blocked = false }
    func startRead() async throws -> Bool {
        let first = isFirst
        isFirst = false
        while blocked { try await Task.sleep(for: .milliseconds(10)) }
        return first
    }
}
