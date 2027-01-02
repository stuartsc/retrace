import Foundation
import Processing
import Shared

/// Accumulates one explicit run across the same review lanes used by the
/// automatic scheduler. Rejecting a duplicate prompt advances the scan
/// without spending one of the requested readings.
actor ManualTranscriptReviews {
    private struct Pass {
        let limit: Int
        var attempted = 0
        var updated = 0
        var retained = 0
        var skipped = 0
        var deferred = 0
        var failed = 0
        var sentences = 0
        var selectionFailed = false

        var canSelect: Bool { attempted < limit && !selectionFailed }

        mutating func record(attempted: Int, updated: Int, retained: Int, skipped: Int,
                             deferred: Int, failed: Int, sentences: Int) {
            self.attempted += attempted
            self.updated += updated
            self.retained += retained
            self.skipped += skipped
            self.deferred += deferred
            self.failed += failed
            self.sentences += sentences
            selectionFailed = attempted == 0 && failed > 0
        }
    }

    private let quality: AudioRefinementManager?
    private let context: AudioContextualRefinementManager?
    private let recentSince: Date
    private let recentOnly: Bool
    private var qualityPass: Pass
    private var contextPass: Pass
    private var pausedLanes: Set<AudioReviewPriority.Lane> = []
    private var priority = AudioReviewPriority()
    private var yielded = false

    init(quality: AudioRefinementManager?, context: AudioContextualRefinementManager?,
         recentSince: Date, qualityLimit: Int, contextLimit: Int, recentOnly: Bool = false) {
        self.quality = quality
        self.context = context
        self.recentSince = recentSince
        self.recentOnly = recentOnly
        qualityPass = Pass(limit: qualityLimit)
        contextPass = Pass(limit: contextLimit)
    }

    private var interrupted: Bool {
        Task.isCancelled || (recentOnly && BackgroundProcessingContext.permit?.cancellation.isCancelled == true)
    }

    func runTurns(upTo turnLimit: Int) async {
        var nextPriority = priority
        for _ in 0..<turnLimit {
            guard !interrupted, !yielded else { break }
            let attempted = qualityPass.attempted + contextPass.attempted
            let screened = contextPass.skipped
            await nextPriority.runTurn(recentOnly: recentOnly) { lane in await self.attempt(lane) }
            if qualityPass.attempted + contextPass.attempted == attempted,
               contextPass.skipped == screened { break }
        }
        priority = nextPriority
    }

    private func attempt(_ lane: AudioReviewPriority.Lane) async -> Bool {
        let (since, before) = lane.bounds(recentSince: recentSince)
        let recent = before == nil
        guard !interrupted, !pausedLanes.contains(lane), !yielded, !recentOnly || recent else { return false }
        let attempted: Int
        let deferred: Int
        switch lane {
        case .recentQuality, .missedQuality, .historicalQuality:
            guard let quality, qualityPass.canSelect else { return false }
            let result = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since,
                freshOnly: recent, historicalBefore: before)
            qualityPass.record(attempted: result.attemptedCount, updated: result.refinedCount,
                retained: result.keptCount, skipped: result.skippedCount, deferred: result.deferredCount,
                failed: result.failedCount, sentences: result.totalSentences)
            attempted = result.attemptedCount
            deferred = result.deferredCount
        case .recentContext, .missedContext, .historicalContext:
            guard let context, contextPass.canSelect else { return false }
            let result = await context.processAllPendingRefinements(runMode: .manual, maxBatches: 1,
                recentSince: since, freshOnly: recent, historicalBefore: before)
            contextPass.record(attempted: result.attemptedCount, updated: result.refinedCount,
                retained: result.keptCount, skipped: result.skippedCount, deferred: result.deferredCount,
                failed: result.failedCount, sentences: result.totalSentences)
            attempted = result.attemptedCount
            deferred = result.deferredCount
            // Count a group of screened hints against the outer turn cap.
            // Leave the next lane to the scheduler instead of scanning all
            // three age ranges in a single turn.
            if attempted == 0, result.skippedCount > 0, deferred == 0 { return true }
        }
        if recentOnly && deferred > 0 { yielded = true }
        // An unavailable selection can retry on the next explicit request.
        if attempted == 0 && deferred > 0 { pausedLanes.insert(lane) }
        return attempted > 0
    }

    func result(backfill: AudioBackfillManager.BackfillResult?) -> AppCoordinator.RefinementRunStatus {
        .init(
            backfillProcessed: backfill?.processedCount ?? 0,
            pass2Refined: qualityPass.updated,
            pass3Refined: contextPass.updated,
            totalSentencesAffected: qualityPass.sentences + contextPass.sentences + (backfill?.totalSentences ?? 0),
            reviewAttempted: qualityPass.attempted + contextPass.attempted + (backfill?.attemptedCount ?? 0),
            retained: qualityPass.retained + contextPass.retained + (backfill?.keptCount ?? 0),
            failed: qualityPass.failed + contextPass.failed + (backfill?.failedCount ?? 0),
            deferred: qualityPass.deferred + contextPass.deferred + (backfill?.deferredCount ?? 0),
            skipped: qualityPass.skipped + contextPass.skipped + (backfill?.silenceCount ?? 0),
            interrupted: interrupted
        )
    }
}
