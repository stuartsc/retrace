import AppKit
import Database
import Shared
import SwiftUI
import XCTest
@testable import Retrace

@MainActor
final class LiveDraftPresentationLatencyTests: XCTestCase {
    func testBothDraftTracksReachNativeConversationWithFiveHundredSavedRows() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RETRACE_TEST_NATIVE_LIVE_DRAFT_PRESENTATION"] == "1",
                          "Opt in with RETRACE_TEST_NATIVE_LIVE_DRAFT_PRESENTATION=1")

        let origin = Date().addingTimeInterval(-12)
        let history = DraftPresentationHistory(before: origin)
        let (updates, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let live = LiveConversationModel(subscribe: { updates }, didPaint: { _, _ in
            XCTFail("A hidden fixture must never acknowledge an on-screen draw")
        })
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in await history.page() },
            loadScreens: { _ in .init(rows: [], hasMore: false) }, conversation: live)
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false }, openEvidence: { _ in XCTFail() })

        _ = NSApplication.shared
        let controller = NSHostingController(rootView: view.padding(16).environment(\.colorScheme, .dark))
        let size = NSSize(width: 980, height: 610)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            model.setActive(false)
            live.setActive(false)
            writer.finish()
            history.releaseRefresh()
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil
            window.close()
        }

        let surface = ReadingSurface(host: controller.view)
        model.setIncludesScreens(false)
        model.setActive(true)
        live.setActive(true)
        let initialRefresh = Task { await model.refresh() }
        defer { initialRefresh.cancel() }
        try await waitForNativePresentation(on: surface, "500 saved passages at the newest end") {
            guard let scroll = surface.transcriptScroll else { return false }
            return model.presentationReady && !model.isLoading && model.followingLive &&
                model.conversationReading.savedCount == 500 && NativeLiveTranscriptGeometry.isAtNewestEnd(scroll, tolerance: 1) &&
                surface.conversationRows.contains { $0.id == "recording:microphone:1" && $0.frame.intersects(scroll.documentVisibleRect) }
        }

        history.holdNextRefresh = true
        model.audioTextCommitted()
        try await waitForNativePresentation(on: surface, "the saved refresh to enter its hold") { history.waiting }
        let tracks = [AudioSource.microphone, .system]
        let trackIdentities = tracks.map { _ in
            LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: 96_000, sampleRate: 16_000, approximateOrigin: origin)
        }
        let traceIDs = tracks.map { _ in UUID() }
        let storeID = UUID()
        let timing = LivePreviewRecognitionTiming(tapContinuousNanos: nil, callbackContinuousNanos: nil,
            appendContinuousNanos: nil, partialContinuousNanos: AudioCaptureClock.nowNanos(), uncertaintyNanos: nil)

        func snapshot(microphone: String, mac: String) -> LiveTranscriptionSnapshot {
            var value = LiveTranscriptionSnapshot()
            value.nativeStoreID = storeID
            value.enabled = true
            for (index, source) in tracks.enumerated() {
                let draft = VoiceRecognitionUpdate(source: trackIdentities[index], startSample: 0, endSample: 64_000,
                    text: source == .microphone ? microphone : mac, tokens: [], isFinal: false,
                    timing: timing, previewTraceID: traceIDs[index])
                value.sources[source] = .init(source: source, state: .listening, spans: [draft])
            }
            return value
        }

        try await publish(snapshot(microphone: "Bring the research notes.", mac: "The harbour office is open."),
            phase: "first", writer: writer, on: surface)
        XCTAssertTrue(history.waiting && model.isLoading)

        // Change the native layout in the same main-actor turn as the first revision.
        try await publish(snapshot(microphone: "Bring the survey notes from the cabinet.", mac: "The harbour office opens soon."),
            phase: "revision", writer: writer, on: surface) {
                window.setContentSize(.init(width: 820, height: 550))
            }
        XCTAssertTrue(history.waiting && model.isLoading)
        XCTAssertEqual(model.conversationReading.savedCount, 500)

        let latest = snapshot(microphone: "Bring the survey notes from the second cabinet.",
                              mac: "The harbour office opens at eight tomorrow.")
        try await publish(latest, phase: "latest", writer: writer, on: surface) { history.releaseRefresh() }
        try await waitForNativePresentation(on: surface, "the saved arrival alongside both latest drafts") {
            let fields = self.visibleDraftFields(on: surface)
            guard let scroll = surface.transcriptScroll else { return false }
            return !model.isLoading && model.conversationReading.savedCount == 500 && fields.count == 2 &&
                surface.conversationRows.contains { $0.id == "recording:system:501" && $0.frame.intersects(scroll.documentVisibleRect) } &&
                self.matches(latest, in: fields, source: .microphone) && self.matches(latest, in: fields, source: .system)
        }
    }

    private func publish(_ snapshot: LiveTranscriptionSnapshot, phase: String,
                         writer: AsyncStream<LiveTranscriptionSnapshot>.Continuation, on surface: ReadingSurface,
                         afterPublication: () -> Void = {}) async throws {
        let sources: [AudioSource] = [.microphone, .system]
        // Revised recognizer spans retain their original first-partial timing.
        // Timestamp each incoming snapshot separately to measure its own presentation.
        let publishedAt = AudioCaptureClock.nowNanos()
        guard case .enqueued = writer.yield(snapshot) else {
            XCTFail("The fixture must enqueue the \(phase) snapshot without losing a revision")
            throw DraftPresentationError.observationFailed
        }
        afterPublication()
        var observedAt: [AudioSource: UInt64] = [:]
        try await waitForNativePresentation(on: surface,
            "both \(phase) drafts to share the viewport. Missing: \(sources.filter { observedAt[$0] == nil }.map(\.rawValue))") {
            let fields = self.visibleDraftFields(on: surface)
            for source in sources where observedAt[source] == nil && self.matches(snapshot, in: fields, source: source) {
                observedAt[source] = AudioCaptureClock.nowNanos()
            }
            return fields.count == sources.count && sources.allSatisfy { self.matches(snapshot, in: fields, source: $0) }
        }
        for source in sources {
            let elapsed = Double(try XCTUnwrap(observedAt[source]) - publishedAt) / 1_000_000
            print("[LiveDraftNativePresentation] phase=\(phase) source=\(source.rawValue) fixture_rows=500 " +
                  "publication_to_visible_native_text_ms=\(String(format: "%.3f", elapsed))")
        }
    }

    private func visibleDraftFields(on surface: ReadingSurface) -> [LiveDraftTextField] {
        guard let scroll = surface.transcriptScroll, let document = scroll.documentView else { return [] }
        return LiveContextNativeViewTests.nativeDescendants(document).compactMap { $0 as? LiveDraftTextField }.filter { field in
            field.enclosingScrollView === scroll && !field.isHiddenOrHasHiddenAncestor && !field.visibleRect.isEmpty &&
                document.convert(field.bounds, from: field).intersects(scroll.documentVisibleRect)
        }
    }

    private func matches(_ snapshot: LiveTranscriptionSnapshot, in fields: [LiveDraftTextField], source: AudioSource) -> Bool {
        guard let text = snapshot.sources[source]?.spans.first?.text else { return false }
        let label = source == .microphone ? "Microphone" : "Mac audio"
        return fields.contains { $0.accessibilityLabel() == label && $0.stringValue == text }
    }

    // Poll the mounted native text and viewport geometry. No pixel capture or screen draw is measured.
    private func waitForNativePresentation(on surface: ReadingSurface, _ description: @autoclosure () -> String,
                                           until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        repeat {
            surface.host.layoutSubtreeIfNeeded()
            if condition(), ContinuousClock.now < deadline { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        XCTFail("Timed out after five seconds waiting for \(description())")
        throw DraftPresentationError.observationFailed
    }
}

private enum DraftPresentationError: Error { case observationFailed }

@MainActor
private final class DraftPresentationHistory {
    private let release = AsyncStream<Void>.makeStream()
    private var rows: [AudioTranscription]
    private let arrival: AudioTranscription
    var holdNextRefresh = false
    private(set) var waiting = false

    init(before origin: Date) {
        func recording(id: Int64, start: Date, source: AudioSource, text: String) -> AudioTranscription {
            let path = "audio/draft-presentation-\(id).m4a"
            let end = start.addingTimeInterval(10)
            return .init(id: id, sessionID: nil, text: text, startTime: start, endTime: end, source: source,
                confidence: nil, createdAt: end, audioPath: path, batchAudioPath: path, transcriptionPass: 2)
        }
        rows = (1...500).map { index in
            let line = "Every crate contains a numbered survey sample. "
            let words = "Survey archive \(index). " + String(repeating: line, count: 1 + index % 4)
            return recording(id: Int64(index), start: origin.addingTimeInterval(-90 * Double(index)),
                             source: .microphone, text: words)
        }
        arrival = recording(id: 501, start: origin.addingTimeInterval(-45), source: .system,
                            text: "The saved reading has a new survey entry.")
    }

    func page() async -> AudioContextPage {
        if holdNextRefresh {
            holdNextRefresh = false
            waiting = true
            for await _ in release.stream {}
            waiting = false
            rows.removeLast()
            rows.insert(arrival, at: 0)
        }
        return .init(entries: rows, nextCursor: nil)
    }

    func releaseRefresh() { release.continuation.finish() }
}
