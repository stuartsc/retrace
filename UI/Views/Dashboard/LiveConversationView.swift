import AppKit
import Shared
import SwiftUI

/// These controls live with the recording details. Opening the reader observes
/// the existing recogniser; enabling it is always an explicit action.
struct LiveConversationSettings: View {
    @ObservedObject var model: LiveConversationModel
    @ObservedObject private var captions = LiveCaptionsPanel.shared
    let recording: Bool

    var body: some View {
        HStack(spacing: 14) {
            Button {
                if captions.isVisible { captions.close() } else { captions.open(model) }
            } label: {
                Label(captions.isVisible ? "Hide captions" : "Show captions", systemImage: "captions.bubble")
            }
            .disabled(!captions.isVisible && (model.snapshot?.enabled != true || !recording))
            Toggle("Live preview", isOn: Binding(get: { model.snapshot?.enabled == true }, set: { enabled in
                Task { await model.setDraftsEnabled(enabled) }
            }))
            .toggleStyle(.switch).disabled(model.changingEnabled || model.snapshot == nil)
        }.controlSize(.small)
    }
}

struct LiveConversationHealth: View {
    @ObservedObject var model: LiveConversationModel
    @ObservedObject private var captions = LiveCaptionsPanel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            sourceStatus
            if model.health?.runtime?.systemAudio.state == .blockedByPolicy {
                Text("Mac audio is withheld by your recording exclusions. An open microphone can still hear room speakers.")
                    .foregroundStyle(Color.retraceWarning)
            }
            if let notice = model.health?.workerNotice { Text(notice) }
            if let notice = captions.notice { Text(notice) }
            if model.snapshot?.sources.values.contains(where: { $0.speechAssetsNeedPreparation }) == true {
                Button(model.preparingDraftAssets ? "Preparing speech recognition…" : "Prepare speech recognition") {
                    Task { await model.prepareDraftSpeech() }
                }
                .disabled(model.preparingDraftAssets)
                .help("Prepare Apple’s on-device speech files for Retrace. macOS may download them.")
            }
            if let message = model.draftAssetMessage { Text(message) }
        }.font(.caption)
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

/// A real multiline field records the first on-screen draw. Partial words
/// wrap to exactly the same reading measure as the saved paragraph.
struct LiveDraftWords: NSViewRepresentable {
    let text: String
    let sourceName: String
    let traceID: UUID?
    let onPaint: @MainActor (UUID, UInt64) -> Void

    func makeNSView(context: Context) -> LiveDraftTextField {
        let field = LiveDraftTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 16)
        field.textColor = .labelColor
        field.maximumNumberOfLines = 0
        field.lineBreakMode = .byWordWrapping
        field.isSelectable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: LiveDraftTextField, context: Context) {
        field.configure(text: text, sourceName: sourceName, traceID: traceID, onPaint: onPaint)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiveDraftTextField, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let cell = nsView.cell else { return nil }
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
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
            invalidateIntrinsicContentSize()
            setAccessibilityValue(text)
        }
        setAccessibilityLabel(sourceName)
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
