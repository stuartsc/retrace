import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Registers the one floating captions window before it is given any words.
/// Every pixel reader checks the same generation after its native capture.
public final class CaptionWindowCapture: @unchecked Sendable {
    public static let shared = CaptionWindowCapture()

    public struct Snapshot: Equatable, Sendable {
        fileprivate let generation: UUID
        fileprivate let windowID: CGWindowID?
        public var isProtecting: Bool { windowID != nil }

        func permits(_ id: CGWindowID, owner: pid_t?, in permitted: [CGWindowID: pid_t]) -> Bool {
            guard id != kCGNullWindowID, id != windowID, let owner, owner > 0 else { return false }
            return permitted[id] == owner
        }
    }

    private let lock = NSLock()
    private var current = Snapshot(generation: UUID(), windowID: nil)
    private var onFailure: (@Sendable () -> Void)?

    public func register(windowID: CGWindowID, onFailure: @escaping @Sendable () -> Void) -> Snapshot? {
        lock.withLock {
            guard windowID != kCGNullWindowID, !current.isProtecting else { return nil }
            current = Snapshot(generation: UUID(), windowID: windowID)
            self.onFailure = onFailure
            return current
        }
    }

    /// The owner clears the words and orders the window out before releasing protection.
    public func unregister(_ registration: Snapshot) {
        lock.withLock {
            guard current == registration, current.isProtecting else { return }
            current = Snapshot(generation: UUID(), windowID: nil)
            onFailure = nil
        }
    }

    public func snapshot() -> Snapshot { lock.withLock { current } }
    public func isCurrent(_ snapshot: Snapshot) -> Bool { lock.withLock { current == snapshot } }

    func captureFailed(_ snapshot: Snapshot) {
        let report = lock.withLock { () -> (@Sendable () -> Void)? in
            guard current == snapshot, current.isProtecting else { return nil }
            defer { onFailure = nil }
            return onFailure
        }
        report?()
    }

    /// The Timeline limit is part of this first admission. Later inventories
    /// can remove windows from this set, but must never add newly visible ones.
    public func protectedImage(_ snapshot: Snapshot, displayID: CGDirectDisplayID,
                               below window: CGWindowID? = nil) async -> CGImage? {
        guard snapshot.isProtecting, isCurrent(snapshot), !Task.isCancelled,
              let candidates = Self.windowSources(below: window) else { return nil }
        let permitted = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0.owner) })
        return await imageOfPermittedWindows(snapshot, displayID: displayID, permitted: permitted, below: window)
    }

    /// Both compositors use only (window ID, owner PID) pairs authorised before
    /// reading pixels. This also protects ordinary recording while captions are closed.
    func imageOfPermittedWindows(_ snapshot: Snapshot, displayID: CGDirectDisplayID,
                                 permitted: [CGWindowID: pid_t], below window: CGWindowID? = nil) async -> CGImage? {
        guard !permitted.isEmpty, isCurrent(snapshot), !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              let currentSources = Self.windowSources(below: window) else { return nil }
        let allowed = currentSources.filter { snapshot.permits($0.id, owner: $0.owner, in: permitted) }
        guard !allowed.isEmpty else { return nil }
        // The CG array can include permitted desktop and menu surfaces unavailable
        // to SCK, and composites them at the display's native coordinates.
        if let image = cgImage(snapshot, displayID: displayID, allowed: allowed) { return image }
        guard #available(macOS 14, *), isCurrent(snapshot), !Task.isCancelled else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }),
                  isCurrent(snapshot), !Task.isCancelled else { return nil }
            let allowedByID = Dictionary(uniqueKeysWithValues: allowed.map { ($0.id, $0.owner) })
            let windows = content.windows.filter {
                snapshot.permits($0.windowID, owner: $0.owningApplication?.processID, in: allowedByID)
            }
            guard !windows.isEmpty else { return nil }
            let filter = SCContentFilter(display: display, including: windows)
            let scale = CGFloat(filter.pointPixelScale)
            let bounds = CGDisplayBounds(displayID)
            guard scale.isFinite, scale > 0, !bounds.isEmpty,
                  abs(filter.contentRect.width - bounds.width) < 1,
                  abs(filter.contentRect.height - bounds.height) < 1 else { return nil }
            let config = SCStreamConfiguration()
            config.width = Int((bounds.width * scale).rounded())
            config.height = Int((bounds.height * scale).rounded())
            config.showsCursor = false
            guard config.width > 0, config.height > 0 else { return nil }
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return isCurrent(snapshot) && !Task.isCancelled ? image : nil
        } catch {
            return nil
        }
    }

    /// Explicit feedback attachments use the same positive selection synchronously.
    public func protectedImageSync(_ snapshot: Snapshot, displayID: CGDirectDisplayID) -> CGImage? {
        guard snapshot.isProtecting, isCurrent(snapshot), !Task.isCancelled, CGPreflightScreenCaptureAccess(),
              let candidates = Self.windowSources(below: nil) else { return nil }
        let permitted = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0.owner) })
        let allowed = candidates.filter { snapshot.permits($0.id, owner: $0.owner, in: permitted) }
        return cgImage(snapshot, displayID: displayID, allowed: allowed)
    }

    private typealias WindowSource = (id: CGWindowID, owner: pid_t)

    private func cgImage(_ snapshot: Snapshot, displayID: CGDirectDisplayID, allowed: [WindowSource]) -> CGImage? {
        guard isCurrent(snapshot), !Task.isCancelled, !allowed.isEmpty,
              let array = CFArrayCreateMutable(nil, allowed.count, nil) else { return nil }
        // WindowServer expects raw IDs rather than the NSNumbers in its inventory.
        for candidate in allowed { CFArrayAppendValue(array, UnsafeRawPointer(bitPattern: UInt(candidate.id))) }
        let image = CGImage(windowListFromArrayScreenBounds: CGDisplayBounds(displayID),
                            windowArray: array, imageOption: [.bestResolution])
        return isCurrent(snapshot) && !Task.isCancelled ? image : nil
    }

    private static func windowSources(below window: CGWindowID?) -> [WindowSource]? {
        let options: CGWindowListOption = window == nil ? .optionOnScreenOnly : .optionOnScreenBelowWindow
        guard let entries = CGWindowListCopyWindowInfo(options, window ?? kCGNullWindowID) as? [[String: Any]],
              entries.count <= 4096 else { return nil }
        var seen = Set<CGWindowID>()
        var sources = [WindowSource]()
        for entry in entries {
            guard let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value, id != kCGNullWindowID,
                  let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner > 0 else { continue }
            guard seen.insert(id).inserted else { return nil }
            sources.append((id, owner))
        }
        return sources
    }
}
