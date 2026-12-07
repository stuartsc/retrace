import AppKit
import Foundation
import Shared

public struct LiveSpellingSettings: Sendable, Equatable {
    public let enabled: Bool
    public let endpoint: String

    static func current(in defaults: UserDefaults = .standard) -> Self {
        let endpoint = defaults.string(forKey: LiveSpellingHints.endpointKey) ?? LiveSpellingHints.loopback
        return Self(enabled: defaults.bool(forKey: LiveSpellingHints.enabledKey)
            && FuseIntelSpellingClient.endpoint(endpoint) != nil, endpoint: endpoint)
    }

    static func save(enabled: Bool, endpoint: String, in defaults: UserDefaults = .standard) throws -> Self {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if enabled {
            guard FuseIntelSpellingClient.endpoint(endpoint) != nil else { throw FuseIntelSpellingClient.Failure.invalidEndpoint }
            defaults.set(endpoint, forKey: LiveSpellingHints.endpointKey)
        }
        defaults.set(enabled, forKey: LiveSpellingHints.enabledKey)
        return current(in: defaults)
    }
}

/// Holds lexical hints only in memory. The audio thread never waits on an MCP request.
public final class LiveSpellingHints: @unchecked Sendable {
    static let enabledKey = "fuseIntelSpellingEnabled"
    static let endpointKey = "fuseIntelSpellingEndpoint"
    static let loopback = "http://127.0.0.1:9011/mcp"
    typealias Fetch = @Sendable (URL, Date) async throws -> [String]

    struct Lease: Sendable {
        let terms: [String]
        let generation: UUID
        let expiry: ContinuousClock.Instant

        // A bounded decoder prompt also leaves room for the actual speech.
        var whisperPrompt: String? {
            var value = ""
            for term in terms {
                let next = value.isEmpty ? term : ", " + term
                guard value.utf8.count + next.utf8.count <= 192 else { break }
                value += next
            }
            return value.isEmpty ? nil : value
        }
    }

    private let lock = NSLock()
    private let now: @Sendable () -> ContinuousClock.Instant
    private let wall: @Sendable () -> Date
    private let observeWorkspace: Bool
    private let fetch: Fetch
    private var address: URL?
    private var active = false
    private var identity: Int?
    private var contextAfter = Date.distantPast
    private var generation = UUID()
    private var cache: Lease?
    private var nextRequest: ContinuousClock.Instant?
    private var pending: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         wall: @escaping @Sendable () -> Date = { Date() },
         observeWorkspace: Bool = true,
         fetch: @escaping Fetch = { try await FuseIntelSpellingClient.terms(at: $0, now: $1) }) {
        self.now = now
        self.wall = wall
        self.observeWorkspace = observeWorkspace
        self.fetch = fetch
    }

    func configure(_ endpoint: URL?) {
        lock.withLock {
            guard address != endpoint else { return }
            address = endpoint
            resetLocked()
            contextAfter = wall()
            if endpoint != nil, observeWorkspace, observers.isEmpty {
                let centre = NSWorkspace.shared.notificationCenter
                for event in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                              NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                              NSWorkspace.sessionDidResignActiveNotification] {
                    observers.append(centre.addObserver(forName: event, object: nil, queue: nil) { [weak self] _ in
                        self?.invalidateContext()
                    })
                }
            }
            // Observers hold only a weak reference. Disabled notifications return immediately.
        }
    }

    func setActive(_ value: Bool) {
        lock.withLock {
            guard active != value else { return }
            active = value
            resetLocked()
            contextAfter = wall()
        }
    }

    func invalidateContext() {
        lock.withLock {
            guard address != nil else { return }
            resetLocked()
            contextAfter = wall()
        }
    }

    /// Only a freshly admitted, identifiable screen can establish a local context.
    /// Its app, window and URL never leave the machine in an MCP request.
    func observed(_ metadata: FrameMetadata, at capturedAt: Date) {
        lock.withLock {
            guard active, address != nil, capturedAt >= contextAfter else { return }
            contextAfter = capturedAt
            guard let app = metadata.appBundleID, !app.isEmpty, app != "com.apple.loginwindow",
                  metadata.redactionReason == nil else { resetLocked(); return }
            var hash = Hasher()
            hash.combine(app); hash.combine(metadata.windowName); hash.combine(metadata.browserURL)
            let next = hash.finalize()
            if identity != next { resetLocked(); identity = next }

        }
    }

    func snapshot() -> Lease? {
        lock.withLock {
            guard active, identity != nil, let address else { return nil }
            let stamp = now()
            if let cache, stamp < cache.expiry { return cache }
            cache = nil
            if pending == nil && (nextRequest.map { stamp >= $0 } ?? true) {
                let token = generation, end = wall()
                nextRequest = stamp.advanced(by: .seconds(60))
                pending = Task.detached(priority: .background) { [weak self, fetch] in
                    guard !Task.isCancelled else { return }
                    let words = try? await fetch(address, end)
                    guard !Task.isCancelled else { return }
                    self?.finish(words, generation: token, started: stamp)
                }
            }
            return nil
        }
    }

    func admits(_ lease: Lease) -> Bool {
        lock.withLock { generation == lease.generation && active && identity != nil && now() < lease.expiry }
    }

    private func finish(_ words: [String]?, generation token: UUID, started: ContinuousClock.Instant) {
        lock.withLock {
            guard generation == token else { return }
            pending = nil
            let expiry = started.advanced(by: .seconds(900))
            guard active, identity != nil, let words, now() < expiry else { return }
            cache = Lease(terms: FuseIntelSpellingClient.normalized(words), generation: token, expiry: expiry)
            expiryTask?.cancel()
            expiryTask = Task.detached(priority: .background) { [weak self] in
                do { try await ContinuousClock().sleep(until: expiry) } catch { return }
                self?.expire(token)
            }
        }
    }

    private func expire(_ token: UUID) {
        lock.withLock {
            guard generation == token, let cache, now() >= cache.expiry else { return }
            self.cache = nil
        }
    }

    private func resetLocked() {
        expiryTask?.cancel()
        expiryTask = nil
        pending?.cancel()
        pending = nil; cache = nil; identity = nil; generation = UUID()
    }

    deinit {
        pending?.cancel()
        expiryTask?.cancel()
        if !observers.isEmpty { observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver) }
    }
}
