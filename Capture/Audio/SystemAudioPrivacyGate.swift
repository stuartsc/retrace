import AppKit
import CoreAudio
import Darwin
import Foundation
import Shared

/// Shared by the configuration owner and Mac-audio capture in one app container.
public final class SystemAudioPrivacyGate: @unchecked Sendable {
    struct Snapshot {
        let policy: SystemAudioFilterPolicy
        let fence: NativeMutationFence
        let meetingAudioConsent: Bool?
        let boundary: AudioCaptureBoundary
    }
    private let lock = NSLock()
    private var active: Snapshot?
    private var meetingAudioConsent: Bool?
    private var listener: (UUID, AsyncStream<Void>.Continuation)?

    public init() {}

    func snapshot() -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func invalidate() { update { _ in nil } }
    func activate(_ config: CaptureConfig) { update { _ in SystemAudioFilterPolicy(config) } }
    func inventoryChanged(_ boundary: AudioCaptureBoundary = .policyChanged) { update(boundary: boundary) { $0 } }
    func setMeetingAudioConsent(_ granted: Bool) { update(meetingConsent: granted) { $0 } }

    private func update(boundary: AudioCaptureBoundary = .policyChanged, meetingConsent: Bool? = nil,
                        _ policy: (SystemAudioFilterPolicy?) -> SystemAudioFilterPolicy?) {
        lock.lock()
        if let meetingConsent { self.meetingAudioConsent = meetingConsent }
        let next = policy(active?.policy)
        active?.fence.invalidate()
        active = next.map { Snapshot(policy: $0, fence: NativeMutationFence(),
                                     meetingAudioConsent: meetingAudioConsent, boundary: boundary) }
        let continuation = listener?.1
        lock.unlock()
        continuation?.yield()
    }

    func observe() -> (UUID, AsyncStream<Void>) {
        let id = UUID()
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.lock()
        let old = listener
        listener = (id, events.continuation)
        lock.unlock()
        old?.1.finish()
        return (id, events.stream)
    }

    func requestRefresh(for id: UUID) {
        let signal = lock.withLock { listener?.0 == id ? listener?.1 : nil }
        signal?.yield()
    }

    func stopObserving(_ id: UUID) {
        lock.lock()
        let old = listener?.0 == id ? listener?.1 : nil
        if old != nil { listener = nil }
        lock.unlock()
        old?.finish()
    }
}

struct SystemAudioProcessIdentity: Hashable {
    let pid: pid_t
    let bundle: String?
    let owner: String?
    var isMainExecutable = true
    var browserOwner = false

    /// The executable path catches helpers that register an unrelated bundle ID.
    /// Only the enclosing outermost application can authorise an audio producer.
    static func resolve(pid: pid_t, advertised: String?) -> Self {
        let unknown = Self(pid: pid, bundle: advertised, owner: nil)
        guard pid > 0, let advertised, !advertised.isEmpty else { return unknown }
        var bytes = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &bytes, UInt32(bytes.count)) > 0 else { return unknown }
        let executable = URL(fileURLWithPath: String(cString: bytes)).resolvingSymlinksInPath()
        var parent = executable.deletingLastPathComponent()
        var innerBundle: String?
        var outer: Bundle?
        while parent.path != "/" && !parent.path.isEmpty {
            if parent.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                guard let identifier = Bundle(url: parent)?.bundleIdentifier else { return unknown }
                if innerBundle == nil { innerBundle = identifier }
                outer = Bundle(url: parent)
            }
            parent.deleteLastPathComponent()
        }
        guard let outer, let owner = outer.bundleIdentifier, innerBundle == advertised || owner == advertised
        else { return unknown }
        let name = outer.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ??
            outer.object(forInfoDictionaryKey: "CFBundleName") as? String ?? outer.bundleURL.deletingPathExtension().lastPathComponent
        return Self(pid: pid, bundle: advertised, owner: owner,
            isMainExecutable: outer.executableURL?.resolvingSymlinksInPath() == executable,
            browserOwner: PrivateWindowDetector.protectsBrowserOwner(name))

    }
}

struct SystemAudioFilterPolicy {
    private var excluded: Set<String>
    private var protectBrowserWindows: Bool
    private let arbitraryTitleRule: Bool

    init(_ config: CaptureConfig) {
        excluded = config.excludedAppBundleIDs.union(["com.apple.loginwindow"])
        protectBrowserWindows = config.excludePrivateWindows || config.redactBrowserURLPatterns.contains { !$0.isEmpty }
        arbitraryTitleRule = config.redactWindowTitlePatterns.contains { !$0.isEmpty }
    }

    /// Resolve every user-named bundle before admitting a native filter. A
    /// separately named nested helper can belong to an otherwise permitted app.
    /// If its enclosing app cannot be identified, suspending this track is the
    /// only honest claim about the user's exclusion.
    func resolved(for audio: AudioCaptureConfig,
                  ownerOf: (String) -> String? = Self.installedOwner) -> Self? {
        var next = self
        for identifier in excluded where identifier != "com.apple.loginwindow" {
            guard let owner = ownerOf(identifier) else { return nil }
            next.excluded.insert(owner)
        }
        if !audio.hasConsentedToMeetingRecording {
            next.excluded.formUnion(audio.meetingAppBundleIDs)
            next.protectBrowserWindows = true
        }
        return next
    }

    static func installedOwner(_ identifier: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              let bundle = Bundle(url: url), bundle.bundleIdentifier == identifier else { return nil }
        var current = url.resolvingSymlinksInPath().deletingLastPathComponent()
        var root = identifier
        while current.path != "/" && !current.path.isEmpty {
            if current.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                guard let id = Bundle(url: current)?.bundleIdentifier else { return nil }
                root = id
            }
            current.deleteLastPathComponent()
        }
        return root
    }

    private func protected(_ bundle: String) -> Bool {
        if excluded.contains(where: { bundle == $0 || bundle.hasPrefix($0 + ".") || $0.hasPrefix(bundle + ".") }) { return true }
        return protectBrowserWindows && (BrowserURLExtractor.isBrowser(bundle) || bundle.hasPrefix("com.apple.Safari."))
    }

    struct Selection {
        let allowedPIDs: Set<pid_t>
        let allowedOwners: Set<String>
        let isolated: Set<SystemAudioProcessIdentity>

        func covers(_ process: SystemAudioProcessIdentity) -> Bool {
            guard let owner = process.owner, process.bundle != nil else { return false }
            // An unlisted helper of a protected application cannot demonstrate
            // a distinct filter identity. A permitted app must be representable.
            return allowedOwners.contains(owner) || isolated.contains(process)
        }
    }

    func selection(apps: [SystemAudioProcessIdentity]) -> Selection? {
        guard !arbitraryTitleRule else { return nil }
        var pids = Set<pid_t>()
        var owners = Set<String>()
        var isolated = Set<SystemAudioProcessIdentity>()
        for app in apps {
            guard let bundle = app.bundle, let owner = app.owner else { continue }
            let isProtected = protected(owner) || protected(bundle) || (protectBrowserWindows && app.browserOwner)
            if isProtected {
                isolated.insert(app)
            } else if app.isMainExecutable && bundle == owner {
                pids.insert(app.pid)
                owners.insert(owner)
            }
        }
        return pids.isEmpty ? nil : Selection(allowedPIDs: pids, allowedOwners: owners, isolated: isolated)
    }

    func allowedPIDs(apps: [SystemAudioProcessIdentity], output: [SystemAudioProcessIdentity]) -> Set<pid_t>? {
        guard let selection = selection(apps: apps), output.allSatisfy(selection.covers) else { return nil }
        return selection.allowedPIDs
    }
}

/// Inventory is read only when configuration or native ownership changes and
/// never from an audio callback. An unreadable inventory closes Mac audio.
enum SystemAudioClients {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func processes() throws -> [AudioObjectID] {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &bytes) == noErr,
              bytes <= 1024 * MemoryLayout<AudioObjectID>.size,
              Int(bytes).isMultiple(of: MemoryLayout<AudioObjectID>.size) else { throw AudioCaptureError.systemAudioNotAvailable }
        guard bytes > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioObjectID>.size)
        let status = ids.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(system, &address, 0, nil, &bytes, buffer.baseAddress!)
        }
        guard status == noErr else { throw AudioCaptureError.systemAudioNotAvailable }
        return Array(ids.prefix(Int(bytes) / MemoryLayout<AudioObjectID>.size))
    }

    struct Client {
        let object: AudioObjectID
        let identity: SystemAudioProcessIdentity
        let isPlaying: Bool
    }

    static func clients(_ ids: [AudioObjectID]) throws -> [Client] {
        try ids.compactMap { id in
            func integer(_ selector: AudioObjectPropertySelector) throws -> UInt32 {
                var key = address(selector)
                var value: UInt32 = 0
                var bytes = UInt32(MemoryLayout<UInt32>.size)
                guard AudioObjectGetPropertyData(id, &key, 0, nil, &bytes, &value) == noErr else {
                    throw AudioCaptureError.systemAudioNotAvailable
                }
                return value
            }
            let playing = try integer(kAudioProcessPropertyIsRunningOutput) != 0
            let pid = pid_t(bitPattern: try integer(kAudioProcessPropertyPID))
            if pid == getpid() { return nil }
            var bundle: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var key = address(kAudioProcessPropertyBundleID)
            let status = withUnsafeMutablePointer(to: &bundle) {
                AudioObjectGetPropertyData(id, &key, 0, nil, &size, UnsafeMutableRawPointer($0))
            }
            guard status == noErr else { throw AudioCaptureError.systemAudioNotAvailable }
            let identity = SystemAudioProcessIdentity.resolve(pid: pid, advertised: bundle?.takeRetainedValue() as String?)
            return Client(object: id, identity: identity, isPlaying: playing)
        }
    }
}

/// The native allow-list already excludes new applications. Close its publication
/// fence immediately when output ownership, the route or a workspace app changes,
/// then refresh asynchronously. Listener changes are serialised by SystemAudioCapture.
final class SystemAudioInventoryObservation: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.retrace.system-audio-privacy", qos: .userInitiated)
    private let lifetime = NativeMutationFence()
    private let listener: AudioObjectPropertyListenerBlock
    private var inputs = Set<AudioObjectID>()
    private var globals: [AudioObjectPropertySelector] = []
    private var notifications: [NSObjectProtocol] = []

    init(gate: SystemAudioPrivacyGate) throws {
        let lifetime = self.lifetime
        let changed: @Sendable (AudioCaptureBoundary) -> Void = { boundary in
            try? lifetime.withAdmission { gate.inventoryChanged(boundary) }
        }
        self.listener = { count, addresses in
            let route = UnsafeBufferPointer(start: addresses, count: Int(count)).contains {
                $0.mSelector == kAudioHardwarePropertyDefaultOutputDevice
            }
            changed(route ? .routeChanged : .policyChanged)
        }
        do {
            for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyProcessObjectList] {
                try add(SystemAudioClients.system, selector)
                globals.append(selector)
            }
            let center = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                         NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
                let sleep = name == NSWorkspace.willSleepNotification || name == NSWorkspace.didWakeNotification
                notifications.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    changed(sleep ? .sleepWake : .policyChanged)
                })
            }
        } catch {
            stop()
            throw error
        }
    }

    func watchProcesses(_ ids: [AudioObjectID]) throws {
        let next = Set(ids)
        for id in inputs.subtracting(next) {
            remove(id, kAudioProcessPropertyIsRunningOutput)
            inputs.remove(id)
        }
        for id in next.subtracting(inputs) {
            try add(id, kAudioProcessPropertyIsRunningOutput)
            inputs.insert(id)
        }
    }

    private func add(_ id: AudioObjectID, _ key: AudioObjectPropertySelector) throws {
        var address = SystemAudioClients.address(key)
        guard AudioObjectAddPropertyListenerBlock(id, &address, queue, listener) == noErr else {
            throw AudioCaptureError.systemAudioNotAvailable
        }
    }

    private func remove(_ id: AudioObjectID, _ key: AudioObjectPropertySelector) {
        var address = SystemAudioClients.address(key)
        _ = AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener)
    }

    func stop() {
        lifetime.invalidate()
        globals.forEach { remove(SystemAudioClients.system, $0) }
        globals.removeAll()
        for id in inputs { remove(id, kAudioProcessPropertyIsRunningOutput) }
        inputs.removeAll()
        notifications.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        notifications.removeAll()
    }
}
