import Database
import Foundation
import Shared

extension ServiceContainer {
    /// Reconcile one bounded page after the native database and context store are available.
    /// The caller owns cursor progression and may retry the same page after a transient failure.
    func reconcileRecoveryReviewPage(afterRawID: Int64 = 0) async throws -> Int64? {
        let page = try await database.recoveryReviewReconciliationPage(after: afterRawID)
        guard !page.candidates.isEmpty else { return page.nextRawID }
        let markers = try timelineMarkers()
        for candidate in page.candidates {
            try Task.checkCancellation()
            let fence = try audioPrivacyOutput.permit()
            do {
                guard let manifest = try await markers.audioManifest(relativePath: candidate.path, recordMetrics: false),
                      manifest.hasRecoveryPCMOrigin else { continue }
                let original = candidate.hasSuccessorPredecessor
                    ? try await markers.audioManifest(relativePath: candidate.originalPath, recordMetrics: false) : nil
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
