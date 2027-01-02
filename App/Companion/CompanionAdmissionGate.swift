import Foundation
import Processing
import Shared

/// A route is established by the durable enrolment transition, never inferred
/// from a reachability indicator or an initial, unconfigured UI snapshot.
enum LocalReviewRoute: Sendable {
    case standalone, recoveryOnly

    func allows(_ manifest: AudioMediaManifest) -> Bool {
        self == .standalone || manifest.hasRecoveryPCMOrigin
    }
}

/// The sole review permit can outlive selection, decoding and multiple actor
/// hops. Retire it synchronously and fence the final SQLite commit separately.
final class LocalReviewAuthority: @unchecked Sendable {
    let route: LocalReviewRoute
    let admission = NativeMutationFence()
    private let lock = NSLock()
    private var waiting: Task<BackgroundProcessingPermit, Error>?
    private var active: BackgroundProcessingPermit?
    private var retired = false

    // Two lane names at most. No recording, path, media or stale cursor
    // survives a completed permit or crosses a change in ownership.
    private var missedChecks: [(lane: AudioReviewPriority.Lane, expires: ContinuousClock.Instant)] = []

    func missedRetry(for permit: BackgroundProcessingPermit, now: ContinuousClock.Instant = .now)
        -> AudioReviewPriority.Lane? {
        lock.withLock {
            guard route == .standalone, !retired, active?.id == permit.id,
                  active?.cancellation === permit.cancellation, !permit.cancellation.isCancelled else { return nil }
            missedChecks.removeAll { $0.expires <= now }
            return missedChecks.first?.lane
        }
    }

    func recordMissedCheck(_ lane: AudioReviewPriority.Lane, permit: BackgroundProcessingPermit,
                           committed: Bool, shortDeadline: Bool, retrySubmitted: Bool = false,
                           now: ContinuousClock.Instant = .now) {
        guard lane == .missedQuality || lane == .missedContext else { return }
        lock.withLock {
            guard route == .standalone, !retired, active?.id == permit.id,
                  active?.cancellation === permit.cancellation else { return }
            missedChecks.removeAll { $0.expires <= now }
            let previous = missedChecks.first { $0.lane == lane }
            missedChecks.removeAll { $0.lane == lane }
            // Even an interrupted retry has used the one extra opportunity.
            // Leave actual recording completion to the durable review state.
            guard !committed, !retrySubmitted else { return }
            if shortDeadline {
                missedChecks.append((lane, now.advanced(by: .seconds(1_800))))
            } else if let previous {
                // A cooling file or empty selection must not block the other pass.
                missedChecks.append(previous)
            }
        }
    }

    let earlier: EarlierRecordingReview?

    init(_ route: LocalReviewRoute, earlier: EarlierRecordingReview? = nil) {
        self.route = route
        self.earlier = earlier
    }

    /// A route change must also remove an outstanding request from the
    /// governor's queue. A returned permit is always finished by the caller.
    func acquire(from governor: BackgroundProcessingGovernor) async throws -> BackgroundProcessingPermit {
        try Task.checkCancellation()
        let request = try lock.withLock {
            guard !retired, waiting == nil, active == nil else { throw CancellationError() }
            let standalone = route == .standalone ? admission : nil
            let request = Task { try await governor.acquire(.localAudioRefinement, standalone: standalone) }
            waiting = request
            return request
        }
        defer { lock.withLock { waiting = nil } }
        return try await withTaskCancellationHandler {
            try await request.value
        } onCancel: { request.cancel() }
    }

    func begin(_ permit: BackgroundProcessingPermit) -> Bool {
        lock.withLock {
            guard !retired, active == nil, !permit.cancellation.isCancelled else { return false }
            active = permit
            return true
        }
    }

    func finish(_ permit: BackgroundProcessingPermit) {
        lock.withLock {
            if active?.id == permit.id { active = nil }
        }
    }

    func retire() {
        lock.withLock {
            retired = true
            missedChecks.removeAll()
            admission.closeAdmission()
            waiting?.cancel()
            active?.cancellation.cancel()
            active = nil
        }
        admission.invalidate()
    }
}

/// Synchronous revocation fences actual URLSession task resume, before actor scheduling.
/// It cannot retract bytes already sent by an admitted task; that partial delivery is explicit.
public final class CompanionAdmissionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    private var allowed = false
    private var localReview: LocalReviewAuthority?
    private let replacement = NSLock()

    var reviewAuthority: LocalReviewAuthority? { lock.withLock { localReview } }

    func establishLocalReview(_ route: LocalReviewRoute, reservation: UUID,
                              earlier: EarlierRecordingReview? = nil) throws {
        try lock.withLock {
            guard generation == reservation, localReview == nil else { throw CompanionError.staleEvidence }
            localReview = LocalReviewAuthority(route, earlier: earlier)
        }
    }

    public init() {}
    @discardableResult public func replace(allowed: Bool) -> UUID {
        // No new settings transition may overtake an already admitted commit.
        // Release the transport lock before waiting for that short commit.
        replacement.withLock {
            let (next, previous) = lock.withLock {
                let previous = localReview
                localReview = nil
                generation = UUID()
                self.allowed = allowed
                return (generation, previous)
            }
            previous?.retire()
            return next
        }
    }
    public func check(_ expected: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        guard allowed, generation == expected else { throw CompanionError.staleEvidence }
    }
    /// A settings transition reserves a generation before persistence or actor handoff.
    /// Checking a reservation never enables transport.
    public func checkReservation(_ expected: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        guard generation == expected else { throw CompanionError.staleEvidence }
    }
    public func activate(_ expected: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        guard generation == expected else { throw CompanionError.staleEvidence }
        allowed = true
    }
    public func admit(_ expected: UUID, resume: () -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard allowed, generation == expected else { throw CompanionError.staleEvidence }
        resume()
    }
}
