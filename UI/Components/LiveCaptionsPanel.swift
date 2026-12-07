import AppKit
import Capture
import Combine
import Shared

@MainActor
final class LiveCaptionsPanel: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = LiveCaptionsPanel()
    @Published private(set) var isVisible = false
    @Published private(set) var notice: String?
    private var panel: NSPanel?
    private var owner: LiveConversationModel?
    private var observation: AnyCancellable?
    private var registration: CaptionWindowCapture.Snapshot?
    private var session: UUID?
    private var closeAction = "closed"

    func open(_ model: LiveConversationModel) {
        guard panel == nil, model.snapshot?.enabled == true,
              ProcessInfo.processInfo.environment["RETRACE_TEST_NONINTERACTIVE"] != "1" else { return }
        notice = nil
        let panel = NonactivatingCaptionsWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 130),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Live captions"
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isExcludedFromWindowsMenu = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.sharingType = .none
        if !panel.setFrameUsingName("RetraceLiveCaptions") { panel.center() }
        panel.setFrameAutosaveName("RetraceLiveCaptions")

        let id = UUID()
        guard let windowID = CGWindowID(exactly: panel.windowNumber),
              let protected = CaptionWindowCapture.shared.register(windowID: windowID, onFailure: { [weak self] in
                  Task { @MainActor in
                      guard let self, self.session == id else { return }
                      self.notice = "Captions closed because screen capture could not exclude the panel."
                      self.closeAction = "protection_unavailable"
                      self.close()
                  }
              }) else {
            notice = "Captions could not open with screen capture protection."
            panel.close()
            Task { await model.recordCaptionAction("protection_unavailable") }
            return
        }
        session = id
        registration = protected
        owner = model
        if model.audioPrivacyCoordinator != nil,
           UserDefaults(suiteName: "io.retrace.app")?.bool(forKey: "audioPrivacyReviewEnabled") == true {
            let stop = NSButton(title: "Pause & review", target: self, action: #selector(pauseForPrivacy))
            stop.bezelStyle = .rounded
            stop.controlSize = .small
            stop.toolTip = "Pause capture and review the last five minutes of audio in Live"
            stop.sizeToFit()
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .right
            accessory.view = stop
            panel.addTitlebarAccessoryViewController(accessory)
        }
        self.panel = panel
        closeAction = "closed"
        let words = LiveCaptionWordsView(frame: panel.contentRect(forFrameRect: panel.frame))
        words.painted = { [weak model] id, nanos in model?.painted(id, at: nanos) }
        panel.contentView = words
        panel.delegate = self
        model.setCaptionsActive(true)
        // Registration precedes even the publisher's synchronous initial value.
        observation = model.$snapshot.sink { [weak words] value in
            words?.display(LiveConversationLine.recent(in: value))
        }
        panel.orderFront(nil)
        isVisible = true
        Task { await model.recordCaptionAction("opened") }
    }

    @objc private func pauseForPrivacy() {
        guard let coordinator = owner?.audioPrivacyCoordinator else { return }
        let mark = AudioPrivacyInstant.now(), click = mark?.date ?? Date()
        close()
        Task {
            do { _ = try await coordinator.pauseForAudioReview(clickedAt: click, clock: mark)
                notice = "Capture paused. Review the audio in Live." }
            catch { notice = "Open Live to check the capture and privacy status." }
        }
    }

    func close() { panel?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSPanel, closing === panel else { return }
        observation?.cancel()
        observation = nil
        (closing.contentView as? LiveCaptionWordsView)?.display([])
        closing.orderOut(nil)
        closing.contentView = nil
        if let registration { CaptionWindowCapture.shared.unregister(registration) }
        self.registration = nil
        owner?.setCaptionsActive(false)
        if let owner {
            let action = closeAction
            Task { await owner.recordCaptionAction(action) }
        }
        owner = nil
        panel = nil
        session = nil
        isVisible = false
    }
}

@MainActor
private final class NonactivatingCaptionsWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Glyphs are drawn directly. The view has no AX text nodes, values, titles,
/// descriptions, tooltips or selectable child fields. Window controls and
/// the main Live view retain their normal accessibility behaviour.
@MainActor
final class LiveCaptionWordsView: NSView {
    private var lines: [LiveConversationLine] = []
    private var paintedIDs = Set<UUID>()
    var painted: ((UUID, UInt64) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    func display(_ value: [LiveConversationLine]) {
        guard lines != value else { return }
        lines = value
        paintedIDs.formIntersection(value.compactMap { $0.update.previewTraceID })
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 24 else { return }
        let canReport = window?.isVisible == true && window?.isMiniaturized == false
            && window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
            && NSGraphicsContext.current?.isDrawingToScreen == true
        if lines.isEmpty {
            ("Waiting for live words" as NSString).draw(at: CGPoint(x: 12, y: 12), withAttributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor
            ])
            return
        }
        for (index, line) in lines.prefix(3).enumerated() {
            let top = CGFloat(6 + index * 41)
            (LiveSourcePresentation.name(line.source) as NSString).draw(at: CGPoint(x: 12, y: top + 2),
                withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                 .foregroundColor: NSColor.secondaryLabelColor])
            let rect = CGRect(x: 94, y: top, width: bounds.width - 106, height: 38)
            guard rect.width > 0, rect.intersects(dirtyRect), rect.intersects(visibleRect) else { continue }
            let words = NSAttributedString(string: line.update.text,
                attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor])
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            words.draw(with: rect, options: options)
            let drawnBounds = words.boundingRect(with: rect.size, options: options).offsetBy(dx: rect.minX, dy: rect.minY)
            if canReport, drawnBounds.intersects(dirtyRect.intersection(visibleRect)),
               let id = line.update.previewTraceID, paintedIDs.insert(id).inserted {
                painted?(id, AudioCaptureClock.nowNanos())
            }
        }
    }
}
