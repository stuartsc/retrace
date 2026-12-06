import AppKit
import Shared
import SwiftUI

struct LiveConversationView: View {
    @ObservedObject var model: LiveConversationModel
    @ObservedObject var captions = LiveCaptionsPanel.shared
    let following: Bool
    let recording: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Live conversation", systemImage: "waveform").font(.headline)
                Spacer()
                Button {
                    if captions.isVisible { captions.close() } else { captions.open(model) }
                } label: {
                    Label(captions.isVisible ? "Hide captions" : "Show captions", systemImage: "captions.bubble")
                }
                .controlSize(.small)
                .disabled(!captions.isVisible && (model.snapshot?.enabled != true || !recording))
                Toggle("Live preview", isOn: Binding(get: { model.snapshot?.enabled == true }, set: { enabled in
                    Task { await model.setDraftsEnabled(enabled) }
                }))
                .toggleStyle(.switch).controlSize(.small)
                .disabled(model.changingEnabled || model.snapshot == nil)
            }
            if model.snapshot?.enabled == true {
                liveWords
            }
            sourceStatus
            if model.health?.runtime?.systemAudio.state == .blockedByPolicy {
                Text("Mac audio is withheld by your recording exclusions. An open microphone can still hear room speakers.")
                    .font(.caption).foregroundStyle(Color.retraceWarning)
            }
            if let notice = model.health?.workerNotice {
                Label(notice, systemImage: "waveform.badge.magnifyingglass")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let notice = captions.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if model.snapshot?.sources.values.contains(where: { $0.speechAssetsNeedPreparation }) == true {
                Button(model.preparingDraftAssets ? "Preparing speech recognition…" : "Prepare speech recognition") {
                    Task { await model.prepareDraftSpeech() }
                }
                .controlSize(.small).disabled(model.preparingDraftAssets)
                .help("Prepare Apple's on-device speech files for Retrace. macOS may download them.")
            }
            if let message = model.draftAssetMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
        .onAppear { model.setActive(true) }
        .onDisappear { model.setActive(false) }
    }

    private var liveWords: some View {
        let lines = recording && following ? LiveConversationLine.recent(in: model.snapshot) : []
        return VStack(alignment: .leading, spacing: 2) {
            if recording && following && !lines.isEmpty {
                ForEach(lines) { line in
                    HStack(spacing: 8) {
                        Text(LiveSourcePresentation.name(line.source))
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 76, alignment: .leading)
                        LiveDraftWords(line: line, onPaint: model.painted)
                            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 17)
                    }
                }
            } else {
                Text(!recording ? "Recording paused" : following ? "Waiting for live words" : "Reading saved history")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        // Live revisions cannot move the saved transcript while someone reads.
        .frame(maxWidth: .infinity, minHeight: 55, maxHeight: 55, alignment: .topLeading)
    }

    private var sourceStatus: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 3) {
            GridRow {
                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                Text("Capture")
                Text("Last saved")
                Text("Text preparation")
            }
            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            ForEach([AudioSource.microphone, .system], id: \.self) { source in
                let health = model.health
                let capture = source == .system ? health?.runtime?.systemAudio : health?.runtime?.microphone
                let now = Date()
                let captureText = LiveSourcePresentation.capture(capture, now: now)
                let saved = LiveSourcePresentation.saved(source, health: health, now: now)
                let preparation = model.snapshot?.sources[source]?.notice ??
                    (model.snapshot?.enabled == false ? "Live preview off" : "Awaiting status")
                let queue = LiveSourcePresentation.queue(source, health: health)
                let missed = health?.previewQueueDrops[source] ?? 0
                let queueDetail = missed > 0 ? "\(queue) · Missed \(missed) preview buffers" : queue
                let name = LiveSourcePresentation.name(source)
                GridRow {
                    Text(name).fontWeight(.medium)
                    Text(captureText)
                    Text(saved)
                        .foregroundStyle(health?.recordingSaveFailures.contains(source) == true ? Color.retraceWarning : Color.primary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(preparation)
                        Text(queueDetail).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name). Capture, \(captureText). Last saved, \(saved). Text preparation, \(preparation). \(queueDetail).")
            }
        }
    }
}

/// Own the word renderer so t_ui_paint is taken in its actual draw call. A
/// snapshot, field update, SwiftUI appearance or offscreen image is not a paint.
private struct LiveDraftWords: NSViewRepresentable {
    let line: LiveConversationLine
    let onPaint: @MainActor (UUID, UInt64) -> Void

    func makeNSView(context: Context) -> LiveDraftTextField {
        let field = LiveDraftTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingHead
        field.maximumNumberOfLines = 1
        field.font = .preferredFont(forTextStyle: .body)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: LiveDraftTextField, context: Context) {
        field.configure(text: line.update.text, sourceName: LiveSourcePresentation.name(line.source),
                        traceID: line.update.previewTraceID, onPaint: onPaint)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiveDraftTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: 17)
    }
}

@MainActor
final class LiveDraftTextField: NSTextField {
    private var traceID: UUID?
    private var reportedID: UUID?
    private var onPaint: (@MainActor (UUID, UInt64) -> Void)?

    func configure(text: String, sourceName: String, traceID: UUID?,
                   onPaint: @escaping @MainActor (UUID, UInt64) -> Void) {
        self.onPaint = onPaint
        if self.traceID != traceID {
            self.traceID = traceID
            reportedID = nil
            needsDisplay = true
        }
        if text != stringValue {
            stringValue = text
            toolTip = text
            setAccessibilityLabel("\(sourceName) preview")
            setAccessibilityValue(text)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        windowVisibilityChanged()
    }

    @objc private func windowVisibilityChanged() {
        if traceID != reportedID { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let traceID, traceID != reportedID, !stringValue.isEmpty, let window, window.isVisible,
              !window.isMiniaturized, window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor,
              !visibleRect.intersection(dirtyRect).isEmpty, NSGraphicsContext.current?.isDrawingToScreen == true else { return }
        let drawnAt = AudioCaptureClock.nowNanos()
        reportedID = traceID
        onPaint?(traceID, drawnAt)
    }
}
