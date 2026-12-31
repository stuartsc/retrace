import Database
import Foundation
import Processing
import Shared

/// Native recordings registered before pairing have no companion job. Find one
/// possible recording at a time on the separate automatic reader. The paired
/// authority owns these cursors, so a configuration change drops every hint.
actor EarlierRecordingReview {
    typealias Lane = AudioReviewPriority.Lane
    typealias Candidate = AudioTranscriptionQueries.AutomaticRefinementCandidate
    typealias Target = AudioTranscriptionQueries.EarlierReview

    private let enrollment: CompanionEnrollment
    private let markers: TimelineMarkerService
    private var cursors: [Lane: Candidate] = [:]
    private var ready: [Lane: Target] = [:]
    private var next = 0
    private var recoveryWaiting = false
    private var giveRecoveryFirst = Set<Lane>()
    private static let lanes: [Lane] = [
        .recentQuality, .recentContext, .missedQuality, .historicalQuality, .missedContext, .historicalContext
    ]

    init(enrollment: CompanionEnrollment, markers: TimelineMarkerService) {
        self.enrollment = enrollment
        self.markers = markers
    }

    // A position after a previous hit is useful on the next ordinary turn.
    // Only a page of unfinished checks warrants faster follow-up while idle.
    private var unfinished = Set<Lane>()
    var hasMoreToCheck: Bool { !unfinished.isEmpty && ready.isEmpty }

    /// Share one time and statement budget across lanes. Empty lanes yield
    /// immediately. Restart the next slice in a different lane so one long
    /// stretch of previously assigned jobs cannot starve the other passes.
    func prepare(reader: LiveAudioContextReader, recoveryWaiting: Bool, now: Date = Date(),
                 continuing: Bool = false) async throws -> Bool {
        self.recoveryWaiting = recoveryWaiting
        let recent = now.addingTimeInterval(-AudioReviewPriority.recentWindow)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(continuing ? 100 : 250))
        var remaining = 12
        for _ in Self.lanes {
            guard remaining > 0, ContinuousClock.now < deadline else { break }
            let lane = Self.lanes[next]
            next = (next + 1) % Self.lanes.count
            guard ready[lane] == nil else { continue }
            let bounds = lane.bounds(recentSince: recent)
            let before = min(enrollment.startedAt, bounds.before ?? enrollment.startedAt)
            let scope: AudioTranscriptionQueries.AutomaticRefinementScope
            if let since = bounds.since {
                guard since < before else {
                    unfinished.remove(lane)
                    cursors[lane] = nil
                    continue
                }
                scope = .missed(since: since, before: before)
            } else {
                scope = .oldestBefore(before)
            }
            let pass: Int
            switch lane {
            case .recentQuality, .missedQuality, .historicalQuality: pass = 1
            case .recentContext, .missedContext, .historicalContext: pass = 2
            }
            var skipped: [String] = []
            while remaining > 0 && ContinuousClock.now < deadline {
                remaining -= 1
                let position = cursors[lane]
                let result: AudioTranscriptionQueries.AutomaticRefinementSelection
                do {
                    result = try await AudioTranscriptionQueries.$reviewSelectionDeadline.withValue(deadline) {
                        try await reader.selectAutomaticRefinement(inputPass: pass, scope: scope,
                            cursor: position, excluding: skipped, requireNearbyContext: pass == 2)
                    }
                } catch let error as AudioContextReadError where error == .budgetExceeded || error == .connectionBusy {
                    try Task.checkCancellation()
                    // Preserve a previous hit or useful continuation. A cold
                    // failure with neither still surfaces as a failed check.
                    guard !ready.isEmpty || !unfinished.isEmpty else { throw error }
                    return !ready.isEmpty
                }
                try Task.checkCancellation()
                switch result {
                case .exhausted:
                    cursors[lane] = nil
                    unfinished.remove(lane)
                case .scanIncomplete(let boundary):
                    cursors[lane] = boundary
                    if boundary != position { unfinished.insert(lane) }
                    else { unfinished.remove(lane) }
                case .candidate(let candidate):
                    // Dates only narrow the scan. A recording that started
                    // before pairing might have been registered afterwards.
                    let manifest = try await markers.neverEnrolledRecording(
                        relativePath: candidate.path, enrollmentID: enrollment.id)
                    try Task.checkCancellation()
                    cursors[lane] = candidate
                    if let manifest, let target = Target(candidate: candidate, pass: pass, manifest: manifest) {
                        ready[lane] = target
                        unfinished.remove(lane)
                        return true
                    }
                    unfinished.insert(lane)
                    skipped.append(candidate.path)
                    continue
                }
                break
            }
        }
        return !ready.isEmpty
    }

    struct Offer: Sendable {
        fileprivate let lane: Lane
        fileprivate let candidate: Candidate
        let target: Target?
    }

    /// One governor permit owns the offer. Keep its position through the
    /// recording read. A nil target gives recovery audio the next chance.
    func offer(_ lane: Lane) -> Offer? {
        guard (try? BackgroundProcessingContext.checkCancellation()) != nil,
              let entry = ready[lane] else { return nil }
        let recoveryFirst = recoveryWaiting && giveRecoveryFirst.contains(lane)
        return Offer(lane: lane, candidate: entry.candidate, target: recoveryFirst ? nil : entry)
    }

    /// Consume stale candidates as well as submitted work. A revoked
    /// preflight leaves both the exact candidate and format order alone.
    func finish(_ offer: Offer) {
        guard ready[offer.lane]?.candidate == offer.candidate else { return }
        if offer.target == nil {
            giveRecoveryFirst.remove(offer.lane)
        } else {
            giveRecoveryFirst.insert(offer.lane)
            ready[offer.lane] = nil
        }
    }
}
