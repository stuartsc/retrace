import Foundation

/// Cheap Live read, independent of history paging, queue scans and recogniser updates.
public struct LiveAudioHealthSnapshot: Sendable, Equatable {
    public let runtime: AudioCaptureRuntime?
    public let microphoneLastSavedAt: Date?
    public let systemLastSavedAt: Date?
    public let recordingSaveFailures: Set<AudioSource>
    public let uncompressedSources: Set<AudioSource>
    public let workerNotice: String?
    public let qualityWorkerNeedsAttention: Bool
    public let pendingBySource: [AudioSource: Int]
    public let pendingCountsAreLowerBounds: Bool
    public var previewQueueDrops: [AudioSource: Int] = [:]
    /// Sustained zero-valued PCM reaching speech recognition, independent of disk and queue health.
    public var microphoneInputIsDigitallySilent: Bool = false

    public init(runtime: AudioCaptureRuntime? = nil, microphoneLastSavedAt: Date? = nil,
                systemLastSavedAt: Date? = nil, recordingSaveFailures: Set<AudioSource> = [],
                workerNotice: String? = nil, qualityWorkerNeedsAttention: Bool = false, pendingBySource: [AudioSource: Int] = [:],
                pendingCountsAreLowerBounds: Bool = false, uncompressedSources: Set<AudioSource> = []) {
        self.runtime = runtime
        self.microphoneLastSavedAt = microphoneLastSavedAt
        self.systemLastSavedAt = systemLastSavedAt
        self.recordingSaveFailures = recordingSaveFailures
        self.uncompressedSources = uncompressedSources
        self.workerNotice = workerNotice
        self.qualityWorkerNeedsAttention = qualityWorkerNeedsAttention
        self.pendingBySource = pendingBySource
        self.pendingCountsAreLowerBounds = pendingCountsAreLowerBounds
    }
}

/// Bounded status-row inventory. Counts are lower bounds when truncated; they
/// are not speech counts or a promise that retained media is decodable.
/// A missing snapshot means unavailable, never an empty queue.
public struct AudioPreparationStatus: Codable, Sendable, Equatable {
    /// Nil for snapshots from builds that only recorded the aggregate.
    public let pendingBySource: [AudioSource: Int]?
    public let observedAt: Date
    public let pendingCountLowerBound: Int
    public let hasMorePending: Bool
    public let oldestPendingAt: Date?
    public let repairCountLowerBound: Int
    public let hasMoreRepair: Bool
    public let oldestRepairAt: Date?

    public init(observedAt: Date, pendingCountLowerBound: Int, hasMorePending: Bool,
                oldestPendingAt: Date?, repairCountLowerBound: Int, hasMoreRepair: Bool,
                oldestRepairAt: Date?, pendingBySource: [AudioSource: Int]? = nil) {
        self.pendingBySource = pendingBySource
        self.observedAt = observedAt
        self.pendingCountLowerBound = pendingCountLowerBound
        self.hasMorePending = hasMorePending
        self.oldestPendingAt = oldestPendingAt
        self.repairCountLowerBound = repairCountLowerBound
        self.hasMoreRepair = hasMoreRepair
        self.oldestRepairAt = oldestRepairAt
    }
}
