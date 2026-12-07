import Foundation
import Shared

/// The context database is separate from the recording database. Discover the exact ranges
/// inside its transaction, release SQLite while reading the recording privacy ledger, then
/// rerun against the actual rows. A first-click revocation fences both COMMIT and publication.
public enum MarkerPrivacyAdmission {
    public typealias Windows = @Sendable (Date, Date) async throws -> [DateInterval]

    private struct Scope: Sendable {
        let fence: NativeMutationFence
        let covered: DateInterval?
        let hidden: [DateInterval]
    }
    private struct MissingCoverage: Error { let bounds: DateInterval }
    @TaskLocal private static var scope: Scope?

    static var active: Bool { scope != nil }

    static func commit<T>(_ operation: () throws -> T) throws -> T {
        if let scope { return try scope.fence.withAdmission(operation) }
        return try operation()
    }

    public static func checked<T: Sendable>(fence: NativeMutationFence, windows: Windows,
            operation: () async throws -> T) async throws -> T {
        var covered: DateInterval?
        var hidden: [DateInterval] = []
        // Under repeated concurrent edits the caller can retry with fresh revisions.
        for _ in 0..<5 {
            try fence.withAdmission {}
            do {
                let result = try await $scope.withValue(Scope(fence: fence, covered: covered, hidden: hidden)) {
                    try await operation()
                }
                return try fence.withAdmission { result }
            } catch let missing as MissingCoverage {
                let lower = min(covered?.start ?? missing.bounds.start, missing.bounds.start)
                let upper = max(covered?.end ?? missing.bounds.end, missing.bounds.end)
                hidden = try await windows(lower, upper)
                covered = DateInterval(start: lower, end: upper)
            }
        }
        throw ContextStoreError.revisionConflict
    }

    /// Zero-length markers are points. A marker exactly at the upper edge is outside the hold.
    public static func hides(_ span: DateInterval, within hidden: [DateInterval]) -> Bool {
        hidden.contains { window in
            span.start < window.end && (span.duration == 0 ? span.start >= window.start : span.end > window.start)
        }
    }

    static func require(_ spans: [DateInterval]) throws {
        guard let scope, let lower = spans.map(\.start).min(), let upper = spans.map(\.end).max() else { return }
        guard let covered = scope.covered, covered.start <= lower, upper <= covered.end else {
            throw MissingCoverage(bounds: DateInterval(start: lower, end: upper))
        }
        guard !spans.contains(where: { hides($0, within: scope.hidden) }) else { throw ContextStoreError.markerNotFound }
    }

    public static func interval(_ marker: TimelineMarker) -> DateInterval {
        if let anchor = marker.spokenObservation?.anchor { return interval(anchor) }
        return DateInterval(start: marker.anchoredAt, duration: 0)
    }

    public static func interval(_ anchor: SpokenMarkerAnchor) -> DateInterval {
        // Called after the store validates the positive sample rate, finite date and ordered samples.
        let duration = (Double(anchor.endSample) - Double(anchor.startSample)) / Double(anchor.sampleRate)
        return DateInterval(start: anchor.approximateStart, duration: duration)
    }
}
