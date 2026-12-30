import Database
import Foundation
import Shared

/// Shared by explicit repair and opportunistic maintenance. Each call owns
/// one bounded page. Explicit work also checks recent recordings and keeps
/// a separate history cursor. No task or database reader survives the call.
actor RecoveryReviewReconciliation {
    enum Mode: Sendable, Equatable { case explicit, automatic }
    enum Deferral: Error { case yield }

    typealias Checkpoint = @Sendable () async throws -> Void
    typealias PageReader = @Sendable (Int64, Int, Checkpoint) async throws -> Int64?

    private var automaticRawID: Int64 = 0
    private var explicitRawID: Int64 = 0
    private var refreshAfter: ContinuousClock.Instant?
    private var generation: UInt64 = 0
    private var explicitActive = false
    private var automaticActive = false

    func advance(_ mode: Mode, clock: @Sendable @escaping () -> ContinuousClock.Instant = { .now },
                 mayRunAutomatically: @Sendable @escaping () async -> Bool = { true },
                 read: PageReader) async throws {
        try Task.checkCancellation()
        let start = clock()
        switch mode {
        case .explicit:
            guard !explicitActive else { return }
            explicitActive = true
            generation &+= 1
        case .automatic:
            guard !explicitActive, !automaticActive, refreshAfter.map({ start >= $0 }) ?? true else { return }
            automaticActive = true
        }
        defer {
            if mode == .explicit { explicitActive = false } else { automaticActive = false }
        }

        let admitted = generation
        let deadline = start.advanced(by: .milliseconds(250))
        let checkpoint: Checkpoint = { [self] in
            try Task.checkCancellation()
            guard clock() < deadline else { throw Deferral.yield }
            if mode == .automatic {
                guard await mayRunAutomatically(), await mayContinueAutomatic(admitted) else { throw Deferral.yield }
            }
        }
        try await checkpoint()
        let next = try await read(mode == .explicit ? explicitRawID : automaticRawID,
                                  mode == .explicit ? 8 : 4, checkpoint)
        try Task.checkCancellation()
        guard generation == admitted else { return }
        switch mode {
        case .explicit:
            explicitRawID = next ?? 0
        case .automatic:
            automaticRawID = next ?? 0
            refreshAfter = next == nil ? clock().advanced(by: .seconds(300)) : nil
        }
    }

    private func mayContinueAutomatic(_ admitted: UInt64) -> Bool {
        !explicitActive && generation == admitted
    }
}

extension ServiceContainer {
    func advanceRecoveryReviewReconciliation(_ owner: RecoveryReviewReconciliation,
        mode: RecoveryReviewReconciliation.Mode, mayRunAutomatically: @Sendable @escaping () async -> Bool = { true }) async throws {
        try await owner.advance(mode, mayRunAutomatically: mayRunAutomatically) { [self] rawID, limit, checkpoint in
            try await reconcileRecoveryReviewPage(afterRawID: rawID, limit: limit,
                prioritizingRecent: mode == .explicit, checkpoint: checkpoint)
        }
    }

    /// Reconcile one bounded page after the native database and context store are available.
    /// An interrupted page is safe to retry. The writer revalidates each exact receipt.
    private func reconcileRecoveryReviewPage(afterRawID: Int64, limit: Int, prioritizingRecent: Bool,
                                             checkpoint: RecoveryReviewReconciliation.Checkpoint) async throws -> Int64? {
        let page = try await database.recoveryReviewReconciliationPage(after: afterRawID, limit: limit,
            prioritizingRecent: prioritizingRecent)
        guard !page.candidates.isEmpty else { return page.nextRawID }
        try await checkpoint()
        let markers = try timelineMarkers()
        for candidate in page.candidates {
            try await checkpoint()
            let fence = try audioPrivacyOutput.permit()
            do {
                guard let manifest = try await markers.audioManifest(relativePath: candidate.path, recordMetrics: false),
                      manifest.hasRecoveryPCMOrigin else { continue }
                try await checkpoint()
                let original = candidate.hasSuccessorPredecessor
                    ? try await markers.audioManifest(relativePath: candidate.originalPath, recordMetrics: false) : nil
                try await checkpoint()
                _ = try await database.reconcileRecoveryReviewSource(candidate, manifest: manifest,
                    originalManifest: original, privacyFence: fence)
            } catch is DecodingError {
                continue
            } catch ContextStoreError.invalidInput {
                continue
            } catch AudioPrivacyIntervalError.conflict {
                continue
            }
        }
        return page.nextRawID
    }
}
