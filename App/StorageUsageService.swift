import Foundation
import Shared
import Storage

/// Owns storage accounting independently of capture writers and UI lifetime.
/// Construction and startup perform no scan. One begins only when a screen needs the total.
public actor StorageUsageService: StorageUsageReportingProtocol {
    private let roots: [StorageUsageRoot]
    private let resources: any ResourceUsageProviding
    private let isHeldBack: @Sendable () -> Bool
    private var monitor: StorageUsageMonitor?
    private var closing: Task<Void, Never>?
    private var previous = StorageUsageSnapshot()
    private var lifecycleGeneration: UInt64 = 0

    public init(roots: [StorageUsageRoot], resources: any ResourceUsageProviding,
                isHeldBack: @escaping @Sendable () -> Bool = { ThermalPressure.shared.isHoldingBack }) {
        self.roots = roots
        self.resources = resources
        self.isHeldBack = isHeldBack
    }

    public static func roots(native: URL, includeRelatedLibraries: Bool) -> [StorageUsageRoot] {
        var roots = [StorageUsageRoot(id: "native", url: native, classifyNativeLibrary: true)]
        guard includeRelatedLibraries else { return roots }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let support = home.appendingPathComponent("Library/Application Support")
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Caches")
        roots += [
            .init(id: "backups", url: support.appendingPathComponent("Retrace Backups"),
                  defaultCategory: .backups, missingBehavior: .knownZero),
            .init(id: "candidates", url: support.appendingPathComponent("Retrace Candidates"),
                  defaultCategory: .candidates, missingBehavior: .knownZero),
            .init(id: "imported", url: URL(fileURLWithPath: AppPaths.expandedRewindStorageRoot),
                  defaultCategory: .imported, missingBehavior: .knownZero),
            .init(id: "nativeLogs", url: home.appendingPathComponent("Library/Logs/Retrace"),
                  defaultCategory: .logs, missingBehavior: .knownZero),
            .init(id: "nativeCaches", url: cache.appendingPathComponent("io.retrace.app"),
                  defaultCategory: .caches, missingBehavior: .knownZero),
            .init(id: "searchThumbnails", url: cache.appendingPathComponent("search_thumbnails_v1"),
                  defaultCategory: .caches, missingBehavior: .knownZero),
            .init(id: "searchResults", url: cache.appendingPathComponent("search_results_cache.json"),
                  defaultCategory: .caches, missingBehavior: .knownZero),
            .init(id: "otherApps", url: cache.appendingPathComponent("other_apps_cache.json"),
                  defaultCategory: .caches, missingBehavior: .knownZero)
        ]
        return roots
    }

    public func start() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        if let closing {
            await closing.value
            guard generation == lifecycleGeneration else { return }
            self.closing = nil
        }
        guard monitor == nil else { return }
        monitor = StorageUsageMonitor(roots: roots, shouldDefer: { [resources, isHeldBack] in
            if isHeldBack() { return true }
            let sample = await resources.snapshot()
            return sample.systemFiveSecondCPUPercent.map { $0 > 80 } ?? false
        })
    }

    public func snapshot() async -> StorageUsageSnapshot {
        if let monitor { return await monitor.snapshot() }
        return previous
    }

    /// Waits for a cooler moment while macOS limits the processor. The Refresh button does not.
    public func refreshIfStale() async {
        guard !isHeldBack() else { return }
        await monitor?.refreshIfStale()
    }

    public func refresh() async -> StorageUsageSnapshot {
        guard let monitor else { return previous }
        return await monitor.refresh()
    }

    public func close() async {
        lifecycleGeneration &+= 1
        if let closing { await closing.value; return }
        let monitor = self.monitor
        self.monitor = nil
        let task = Task<Void, Never> {
            await monitor?.close()
        }
        closing = task
        await task.value
        previous = await monitor?.snapshot() ?? .init(isClosed: true)
    }
}
