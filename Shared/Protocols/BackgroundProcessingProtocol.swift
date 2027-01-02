import Foundation

/// Automatic work only. Recording, playback, explicit searches and dictation do not acquire a permit.
public enum BackgroundProcessingKind: String, Sendable {
    case livePreview, conversationOverlap, freshTranscription, overdueTranscription, recentTranscription
    case ambientSpeech, ambientSilence, freshOCR, historicalOCR, refinement, indexing, localSummary
    /// One verified local recording, never a bulk refinement pass.
    case localAudioRefinement
    /// One explicit check of recent speech. Live recognition can reclaim the slot.
    case dashboardRefresh

    /// Fresh capture preparation has a latency budget, not an inactivity requirement.
    public var isFreshAudio: Bool { self == .livePreview || self == .freshTranscription }
    public var isFresh: Bool { self == .freshOCR || isFreshAudio }
    /// Saved audio outside the fresh lane shares an ordinary rest.
    public var isPacedTranscription: Bool { self == .overdueTranscription || self == .recentTranscription }
    /// Preparing first-pass text from a saved audio row, including repairing a draft.
    public var isFirstPass: Bool { self == .freshTranscription || isPacedTranscription }
}

/// Synchronous, lock-protected cancellation for native inference callbacks.
public final class BackgroundProcessingCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var deadline: (at: TimeInterval, now: @Sendable () -> TimeInterval)?
    private var expired = false
    public init() {}

    /// Arm once before admission. The synchronous native abort callback and
    /// final database check can run before the first resource sample after wake.
    package func expire(at instant: TimeInterval, now: @escaping @Sendable () -> TimeInterval) {
        lock.withLock {
            guard !cancelled, !expired, deadline == nil else { return }
            deadline = (instant, now)
        }
    }

    public var isCancelled: Bool {
        lock.withLock {
            if !cancelled, !expired, let deadline {
                let time = deadline.now()
                expired = !time.isFinite || !(time < deadline.at)
            }
            return cancelled || expired
        }
    }

    package var didExpire: Bool { lock.withLock { expired } }
    public func cancel() { lock.withLock { cancelled = true } }
}

public struct BackgroundProcessingPermit: Sendable {
    public let id: UUID
    public let threadCount: Int
    public let cancellation: BackgroundProcessingCancellation
    public init(id: UUID = UUID(), threadCount: Int, cancellation: BackgroundProcessingCancellation = .init()) {
        self.id = id
        self.threadCount = threadCount
        self.cancellation = cancellation
    }
}

public protocol BackgroundProcessingProtocol: Sendable {
    /// The caller must release the permit after native work has actually returned, even on cancellation.
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit
    /// Optional work may skip model enrichment without delaying an explicit UI request.
    func tryAcquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit?
    /// True only during the extra rest imposed on a paced recording.
    /// A selection hint, never a substitute for acquiring a permit.
    func isRestingPacedTranscription(_ kind: BackgroundProcessingKind) async -> Bool
    func release(_ permit: BackgroundProcessingPermit) async
    /// Whether finished work may start another small piece on the same permit instead of releasing it.
    func mayContinue(_ permit: BackgroundProcessingPermit) async -> Bool
}

public extension BackgroundProcessingProtocol {
    func isRestingPacedTranscription(_ kind: BackgroundProcessingKind) async -> Bool { false }
    func tryAcquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit? { nil }
    func mayContinue(_ permit: BackgroundProcessingPermit) async -> Bool { false }
}

/// Real speech arriving from an authorised capture stream may defer a saved audio pass.
public protocol LivePreviewSpeechScheduling: BackgroundProcessingProtocol {
    func livePreviewSpeechWindowArrived() async
    /// Recheck an authorised native stream when its notification reaches the scheduler.
    func livePreviewSpeechWindowArrived(requiring admission: NativeMutationFence) async
    /// A soft, speech-like pattern may also be a chime. Never let this
    /// probe interrupt confirmed work or extend the hold on saved audio.
    func tryAcquireQuietPreview() async throws -> BackgroundProcessingPermit?
}

/// A successful write on the fresh lane is distinct from releasing a permit
/// after a stale selection, failed decode or rollback. No audio or text leaves
/// the processing worker.
public protocol FreshTranscriptionProgressReporting: BackgroundProcessingProtocol {
    func noteFreshTranscriptionCommitted(_ permit: BackgroundProcessingPermit) async
}
