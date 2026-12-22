import AppKit
import SwiftUI

/// Headless tests may exercise the very same mounted control action, including its real scroll proxy.
/// A release uses the ordinary SwiftUI button. Nothing registers while reading a normal debug dashboard.
struct LiveTranscriptButton<Label: View>: View {
    let id: String
    let action: () -> Void
    let label: Label
    #if DEBUG
    @Environment(\.observesTranscriptControlActions) private var observesActions
    #endif

    init(_ id: String, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.id = id
        self.action = action
        self.label = label()
    }

    var body: some View {
        let button = Button(action: action) { label }
        #if DEBUG
        if observesActions {
            button.background(TranscriptControlActionWitness(id: id, action: action))
        } else {
            button
        }
        #else
        button
        #endif
    }
}

#if DEBUG
private struct ObserveTranscriptControlActions: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var observesTranscriptControlActions: Bool {
        get { self[ObserveTranscriptControlActions.self] }
        set { self[ObserveTranscriptControlActions.self] = newValue }
    }
}

struct TranscriptControlActionWitness: NSViewRepresentable {
    let id: String
    let action: () -> Void

    final class WitnessView: NSView {
        var controlID = ""
        var controlAction: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> WitnessView {
        let view = WitnessView()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: WitnessView, context: Context) {
        view.controlID = id
        view.controlAction = action
    }

    static func dismantleNSView(_ view: WitnessView, coordinator: ()) {
        view.controlAction = nil
        view.controlID = ""
    }
}
#endif

/// Native layout establishes initial following on macOS 13/14 too. The local
/// input observer never consumes events or treats programmatic scrolls as reading.
struct LiveContextScrollInteractionObserver: NSViewRepresentable {
    /// When a long jump realises mixed-height paragraphs the estimated footer
    /// can move several screens beyond the position AppKit just selected.
    /// Give only those jumps a bounded lead. Ordinary wheel motion still needs
    /// to reach the final viewport, and layout alone cannot request a page.
    static func approachesOlderEnd(distance: CGFloat, prior: CGFloat, end: CGFloat,
                                   viewport: CGFloat, finalRowVisible: Bool) -> Bool {
        guard distance.isFinite, prior.isFinite, end.isFinite, viewport.isFinite,
              viewport > 0, end > 0, distance > 2, distance > prior + 0.01 else { return false }
        let jumpAllowance = distance - prior > viewport * 2 ? min(end * 0.10, viewport * 8) : 0
        return finalRowVisible || end - distance <= max(min(800, viewport), jumpAllowance)
    }

    var isActive: @MainActor () -> Bool = { true }
    var shouldInitiallyFollow: (@MainActor () -> Bool)? = nil
    var onReturnToNewest: (@MainActor () -> Void)? = nil
    var onReadingPosition: (@MainActor (String) -> Void)? = nil
    var olderPageRevision: UInt64 = 0
    var lastPassageID: String? = nil
    var onApproachOlderEnd: (@MainActor () -> Bool)? = nil
    let onScroll: @MainActor () -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isActive = isActive
        view.onScroll = onScroll
        view.onReturnToNewest = onReturnToNewest
        view.onReadingPosition = onReadingPosition
        view.olderPageRevision = olderPageRevision
        view.lastPassageID = lastPassageID
        view.onApproachOlderEnd = onApproachOlderEnd
        view.shouldInitiallyFollow = shouldInitiallyFollow
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.isActive = isActive
        view.onScroll = onScroll
        view.onReturnToNewest = onReturnToNewest
        view.onReadingPosition = onReadingPosition
        view.olderPageRevision = olderPageRevision
        view.lastPassageID = lastPassageID
        view.onApproachOlderEnd = onApproachOlderEnd
        view.shouldInitiallyFollow = shouldInitiallyFollow
        view.scheduleInitialFollow()
    }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) { view.stop() }

    final class ObserverView: NSView {
        var isActive: @MainActor () -> Bool = { true }
        var onScroll: (@MainActor () -> Void)?
        var onReturnToNewest: (@MainActor () -> Void)?
        var onReadingPosition: (@MainActor (String) -> Void)?
        var olderPageRevision: UInt64 = 0
        var lastPassageID: String?
        var onApproachOlderEnd: (@MainActor () -> Bool)?
        private var inspectedDistance: CGFloat = 0
        private var lastRequestedPage: UInt64?
        private var lastVisibleID: String?
        var shouldInitiallyFollow: (@MainActor () -> Bool)?
        private var monitor: Any?
        private weak var attachedWindow: NSWindow?
        private weak var cachedScroll: NSScrollView?
        private var readingWork: DispatchWorkItem?
        private var initialFollowWork: DispatchWorkItem?
        private var initialFollowGeneration = UUID()
        private var initialFollowAttempts = 0
        private var initialFollowFinished = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // SwiftUI can move the same representable within its existing
            // window during header/layout updates. That is not owner teardown.
            if let window, attachedWindow === window {
                scheduleInitialFollow()
                return
            }
            stop()
            attachedWindow = window
            guard window != nil else { return }
            initialFollowFinished = false
            initialFollowAttempts = 0
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown, .leftMouseDragged]) { [weak self] event in
                // A retained hidden transcript can overlap the active Settings pane.
                // Ignore its input before touching the pending initial follow.
                guard let self, self.isActive() else { return event }
                if self.isReadingInteraction(event) {
                    if self.onReturnToNewest != nil {
                        let endRequested = event.type == .keyDown && (event.keyCode == 119 ||
                            (event.keyCode == 125 && event.modifierFlags.contains(.command)))
                        self.observeReadingMovement(endRequested: endRequested)
                    } else {
                        self.cancelInitialFollow()
                        self.onScroll?()
                    }
                }
                return event
            }
            scheduleInitialFollow()
        }

        override func layout() {
            super.layout()
            scheduleInitialFollow()
        }

        func scheduleInitialFollow() {
            guard window != nil, !initialFollowFinished,
                  shouldInitiallyFollow != nil else { return }
            guard isActive(), shouldInitiallyFollow?() == true else { invalidateInitialFollowWork(); return }
            guard initialFollowWork == nil else { return }
            let generation = initialFollowGeneration
            let work = DispatchWorkItem { [weak self] in self?.initiallyFollow(generation: generation) }
            initialFollowWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16), execute: work)
        }

        private func initiallyFollow(generation: UUID) {
            guard generation == initialFollowGeneration, window != nil,
                  !initialFollowFinished else { return }
            guard isActive(), shouldInitiallyFollow?() == true else { invalidateInitialFollowWork(); return }
            initialFollowAttempts += 1
            // The newest end is the top. Older lazy rows can retain estimated
            // heights without moving initial following to an estimated bottom.
            if let scroll = transcriptScrollView(), let document = scroll.documentView,
               scroll.contentView.bounds.height > 0 {
                scroll.layoutSubtreeIfNeeded()
                document.layoutSubtreeIfNeeded()
                let top = document.isFlipped ? document.bounds.minY
                    : max(document.bounds.minY, document.bounds.maxY - scroll.contentView.bounds.height)
                if document.bounds.height > 0, top.isFinite {
                    scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: top))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    if abs(scroll.contentView.bounds.minY - top) <= 1 {
                        cancelInitialFollow()
                        return
                    }
                }
            }
            initialFollowWork = nil
            // Attachment can need another layout pass. Never leave an unbounded
            // retry or a delayed move after reading starts.
            if initialFollowAttempts < 6 { scheduleInitialFollow() }
            else { cancelInitialFollow() }
        }

        private func transcriptScrollView() -> NSScrollView? {
            if let cachedScroll, cachedScroll.window === window, contains(cachedScroll) { return cachedScroll }
            guard let content = window?.contentView else { return nil }
            // Breadth first avoids walking the entire eager document before
            // reaching its enclosing scroll view. Geometry and row ownership
            // together exclude adjacent, parent and nested scroll views.
            var pending = [content], visited = 0
            while visited < pending.count, visited < 5_000 {
                let view = pending[visited]
                visited += 1
                if let scroll = view as? NSScrollView, contains(scroll), hasTranscriptRow(in: scroll) {
                    cachedScroll = scroll
                    return scroll
                }
                pending.append(contentsOf: view.subviews)
            }
            return nil
        }

        // A local monitor sees input *before* AppKit scrolls. Pressing Home,
        // brushing the trackpad at the top, or scrolling the outer dashboard
        // must not pin this reader and suppress the next live utterance.
        private func observeReadingMovement(endRequested: Bool) {
            guard readingWork == nil, let owner = window,
                  let scroll = transcriptScrollView(), let document = scroll.documentView else { return }
            func distanceFromNewest() -> CGFloat {
                let visible = scroll.documentVisibleRect
                return max(0, document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY)
            }
            let before = distanceFromNewest()
            invalidateInitialFollowWork()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.readingWork = nil
                guard self.window === owner, scroll.documentView === document, self.isActive() else { return }
                let after = distanceFromNewest()
                // Ignore elastic overscroll and fractional-pixel layout rounding at the head.
                if abs(after - before) > 0.01 {
                    if after > 2 {
                        self.cancelInitialFollow()
                        self.onScroll?()
                        self.inspectReadingPosition(before: before, endRequested: endRequested)
                    } else if before > 2 {
                        self.resetReadingPosition()
                        self.onReturnToNewest?()
                        self.inspectReadingPosition(before: before)
                    }
                }
                self.scheduleInitialFollow()
            }
            readingWork = work
            DispatchQueue.main.async(execute: work)
        }

        // Inspect the native clip after an actual input movement, never from
        // layout, lazy-row appearance or an ongoing SwiftUI position binding.
        // Reading metadata does not publish a new dashboard body per line.
        func inspectReadingPosition(before: CGFloat? = nil, endRequested: Bool = false) {
            guard isActive(), onReadingPosition != nil || onApproachOlderEnd != nil,
                  let scroll = transcriptScrollView(), let document = scroll.documentView else { return }
            // AppKit used the pre-layout height for End. Finish the same jump
            // against the realised height before requesting another page. No
            // delayed callbacks that could move the reader after new input.
            if endRequested {
                for _ in 0..<2 {
                    let clip = scroll.documentVisibleRect
                    let bottom = document.isFlipped ? document.bounds.maxY - clip.height : document.bounds.minY
                    guard clip.height > 0, bottom.isFinite, abs(bottom - clip.minY) > 1 else { break }
                    document.scroll(NSPoint(x: clip.minX, y: bottom))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    scroll.layoutSubtreeIfNeeded()
                }
            }
            let visible = scroll.documentVisibleRect
            let distance = document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
            let end = document.bounds.height - visible.height
            guard distance.isFinite, end.isFinite, visible.height > 0 else { return }
            let prior = before ?? inspectedDistance
            inspectedDistance = distance
            let rows = visiblePassages(in: scroll, document: document, clip: visible)
            if let id = rows.first, lastVisibleID != id {
                lastVisibleID = id
                onReadingPosition?(id)
            }
            guard LiveContextScrollInteractionObserver.approachesOlderEnd(distance: distance, prior: prior,
                end: end, viewport: visible.height, finalRowVisible: rows.includesLast) else { return }
            // Several wheel events, including momentum, can fall within the
            // same footer. A new page may add just one short line.
            if lastRequestedPage != olderPageRevision, onApproachOlderEnd?() == true {
                lastRequestedPage = olderPageRevision
            }
        }

        private func visiblePassages(in scroll: NSScrollView, document: NSView, clip: NSRect) -> (first: String?, includesLast: Bool) {
            var pending = [document], visited = 0
            var first: (id: String, offset: CGFloat)?
            var includesLast = false
            while let view = pending.popLast(), visited < 1_024 {
                visited += 1
                if let marker = view as? LiveContextTranscriptRowIdentity.MarkerView,
                   marker.enclosingScrollView === scroll, !marker.isHiddenOrHasHiddenAncestor {
                    let rect = document.convert(marker.bounds, from: marker)
                    guard !rect.isEmpty, rect.intersects(clip) else { continue }
                    if marker.rowID == lastPassageID { includesLast = true }
                    let offset = document.isFlipped ? rect.minY - clip.minY : clip.maxY - rect.maxY
                    if offset < (first?.offset ?? .infinity) { first = (marker.rowID, offset) }
                } else if !(view is NSScrollView) {
                    pending.append(contentsOf: view.subviews.prefix(1_024 - visited - pending.count))
                }
            }
            return (first?.id, includesLast)
        }

        private func resetReadingPosition() {
            inspectedDistance = 0
            lastRequestedPage = nil
            lastVisibleID = nil
        }

        private func hasTranscriptRow(in scroll: NSScrollView) -> Bool {
            guard let document = scroll.documentView else { return false }
            var pending = [document], visited = 0
            while visited < pending.count, visited < 5_000 {
                let view = pending[visited]
                visited += 1
                if let marker = view as? LiveContextTranscriptRowIdentity.MarkerView,
                   marker.enclosingScrollView === scroll { return true }
                pending.append(contentsOf: view.subviews)
            }
            return false
        }

        private func cancelInitialFollow() {
            initialFollowFinished = true
            invalidateInitialFollowWork()
        }

        private func invalidateInitialFollowWork() {
            // Inactivity is temporary: keep the remaining initial-follow budget
            // so the same populated attachment can become active later. Reading,
            // completion, exhaustion and detachment call cancelInitialFollow.
            initialFollowGeneration = UUID()
            initialFollowWork?.cancel()
            initialFollowWork = nil
        }

        private func isReadingInteraction(_ event: NSEvent) -> Bool {
            guard let window, event.windowNumber == window.windowNumber else { return false }
            switch event.type {
            case .scrollWheel:
                return bounds.contains(convert(event.locationInWindow, from: nil)) && event.scrollingDeltaY != 0
            case .keyDown:
                // Page/Home/End and vertical arrows can move the native scroll view
                // without generating any wheel event. Scope them to its actual
                // first responder, never an unrelated search/name editor.
                guard [UInt16(115), 116, 119, 121, 125, 126, 49].contains(event.keyCode),
                      !event.modifierFlags.contains(.control),
                      let responder = window.firstResponder as? NSView,
                      !(responder is NSControl),
                      !((responder as? NSTextView)?.isEditable ?? false),
                      let scroll = (responder as? NSScrollView) ?? responder.enclosingScrollView else { return false }
                if event.keyCode == 49 && !event.modifierFlags.intersection([.command, .option]).isEmpty { return false }
                return contains(scroll)
            case .leftMouseDown, .leftMouseDragged:
                guard let content = window.contentView else { return false }
                var hit = content.hitTest(content.convert(event.locationInWindow, from: nil))
                while let view = hit {
                    if let scroller = view as? NSScroller,
                       let scroll = ancestorScrollView(of: scroller) { return contains(scroll) }
                    hit = view.superview
                }
                return false
            default:
                return false
            }
        }

        private func ancestorScrollView(of view: NSView) -> NSScrollView? {
            // A native scroller is a sibling of the clip view. AppKit's
            // enclosingScrollView is intended for document descendants and
            // need not identify the owner of the scroller itself.
            var ancestor = view.superview
            while let candidate = ancestor {
                if let scroll = candidate as? NSScrollView { return scroll }
                ancestor = candidate.superview
            }
            return nil
        }

        private func contains(_ scroll: NSScrollView) -> Bool {
            let rect = convert(scroll.bounds, from: scroll)
            // The representable is the ScrollView background, rather than a child
            // of its clip view. Compare native geometry to scope sibling views.
            return !rect.isEmpty && bounds.insetBy(dx: -1, dy: -1).contains(rect)
        }

        func stop() {
            resetReadingPosition()
            attachedWindow = nil
            cachedScroll = nil
            readingWork?.cancel()
            readingWork = nil
            cancelInitialFollow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            readingWork?.cancel()
            initialFollowWork?.cancel()
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

/// Opaque identity attached to the real row content. It supplies no accessibility
/// label or evidence text and never infers identity from a table index.
struct LiveContextTranscriptRowIdentity: NSViewRepresentable {
    let rowID: String
    func makeNSView(context: Context) -> MarkerView { MarkerView(rowID: rowID) }
    func updateNSView(_ view: MarkerView, context: Context) { view.rowID = rowID }

    final class MarkerView: NSView {
        var rowID: String
        init(rowID: String) { self.rowID = rowID; super.init(frame: .zero) }
        required init?(coder: NSCoder) { return nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Native scroll identity preserves a visible row when lazy heights settle or
/// older speaker turns join the page. macOS 13 retains the same ordered lazy
/// stack and explicit ScrollViewReader following without calling newer APIs.
struct LiveTranscriptScrollTargets: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 14.0, *) { content.scrollTargetLayout() }
        else { content }
    }
}

struct LiveTranscriptScrollPosition: ViewModifier {
    @Binding var position: String?
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 14.0, *) { content.scrollPosition(id: $position) }
        else { content }
    }
}
