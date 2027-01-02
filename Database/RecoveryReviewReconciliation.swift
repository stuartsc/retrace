import Foundation
import Shared
import SQLCipher

package struct RecoveryReviewReconciliationCandidate: Equatable, Sendable {
    package let path: String
    package let originalPath: String
    fileprivate let rawID: Int64
    fileprivate let generation: UUID
    fileprivate let source: AudioSource
    fileprivate let start: Int64
    fileprivate let end: Int64
    fileprivate let digest: String
    fileprivate let originalDigest: String
    fileprivate let frames: Int64
    fileprivate let boot: UUID
    fileprivate let clockStart: Int64
    fileprivate let clockEnd: Int64
    fileprivate let matchingPredecessorClock: Bool
    fileprivate let retiredEmptyPending: Bool

    package var hasSuccessorPredecessor: Bool { RecoveryReviewSources.isSuccessorPath(originalPath) }
}

package struct RecoveryReviewReconciliationPage: Sendable {
    package let candidates: [RecoveryReviewReconciliationCandidate]
    package let nextRawID: Int64?
}

extension DatabaseManager {
    /// Explicit work can take up to half a page from the recent probe.
    /// The remaining slots advance the ledger cursor even when rows are ineligible.
    package func recoveryReviewReconciliationPage(after rawID: Int64 = 0, limit: Int = 8,
                                                  prioritizingRecent: Bool = false) throws
        -> RecoveryReviewReconciliationPage {
        try Task.checkCancellation()
        guard let db = getConnection(), rawID >= 0, (1...16).contains(limit) else {
            throw AudioPrivacyIntervalError.unavailable
        }
        guard let mutex = sqlite3_db_mutex(db), sqlite3_mutex_try(mutex) == SQLITE_OK else {
            throw AudioContextReadError.connectionBusy
        }
        defer { sqlite3_mutex_leave(mutex) }
        guard sqlite3_get_autocommit(db) != 0 else { throw AudioContextReadError.connectionBusy }
        guard try RecoveryReviewReconciliationSQL.available(db) else {
            return .init(candidates: [], nextRawID: nil)
        }
        let recent = prioritizingRecent && limit > 1
            ? try RecoveryReviewReconciliationSQL.recentCandidates(db, limit: limit / 2) : []
        try Task.checkCancellation()
        let historyLimit = limit - recent.count
        let ids = try PipelineSQL.integers(db, """
            SELECT row_id FROM main.retrace_audio_erasure_playback WHERE row_id>? ORDER BY row_id LIMIT ?
            """, [.integer(rawID), .integer(Int64(historyLimit))])
        let recentIDs = Set(recent.map(\.rawID))
        let history = try RecoveryReviewReconciliationSQL.candidates(db, ids: ids.filter { !recentIDs.contains($0) })
        try Task.checkCancellation()
        return .init(candidates: recent + history, nextRawID: ids.count == historyLimit ? ids.last : nil)
    }

    /// Revalidate the exact durable receipt after the App's separate context-store read.
    /// Registration is the only write, and its commit joins the Audio Privacy fence.
    package func reconcileRecoveryReviewSource(_ candidate: RecoveryReviewReconciliationCandidate,
        manifest: AudioMediaManifest, originalManifest: AudioMediaManifest?, privacyFence: NativeMutationFence) throws -> Bool {
        try Task.checkCancellation()
        guard let db = getConnection(), let mutex = sqlite3_db_mutex(db) else {
            throw AudioPrivacyIntervalError.unavailable
        }
        guard sqlite3_mutex_try(mutex) == SQLITE_OK else { throw AudioContextReadError.connectionBusy }
        defer { sqlite3_mutex_leave(mutex) }
        guard sqlite3_get_autocommit(db) != 0 else { throw AudioContextReadError.connectionBusy }
        guard try RecoveryReviewReconciliationSQL.available(db),
              let origin = RecoveryReviewReconciliationSQL.origin(candidate, manifest: manifest, original: originalManifest,
                                                                nativeStore: try RecallSQL.nativeStore(db)) else { return false }
        try PipelineSQL.execute(db, "BEGIN IMMEDIATE TRANSACTION")
        var committed = false
        defer { if !committed { try? PipelineSQL.execute(db, "ROLLBACK") } }
        guard try RecoveryReviewReconciliationSQL.candidates(db, ids: [candidate.rawID]) == [candidate] else {
            return false
        }
        try requireAudioPrivacyAccess(to: manifest)
        try RecoveryReviewSources.record(db, path: candidate.path, rawID: candidate.rawID, start: candidate.start,
            source: candidate.source, digest: candidate.digest, origin: origin)
        if origin == .aac {
            guard try RecoveryReviewSources.aacSuccessorIsCurrent(db, id: candidate.rawID, path: candidate.path,
                source: candidate.source, start: candidate.start, end: candidate.end, manifest: manifest) else { return false }
        }
        try privacyFence.withJoinedAdmission {
            try Task.checkCancellation()
            try PipelineSQL.execute(db, "COMMIT")
        }
        committed = true
        return true
    }
}

private enum RecoveryReviewReconciliationSQL {
    static func available(_ db: OpaquePointer) throws -> Bool {
        try PipelineSQL.integers(db, """
            SELECT count(*) FROM main.sqlite_schema WHERE type='table' AND name IN
                ('retrace_audio_erasure_playback', 'retrace_audio_erasure_files',
                 'retrace_audio_privacy_interval', 'retrace_registered_audio_clock')
            """) == [4]
    }

    static func recentCandidates(_ db: OpaquePointer, limit: Int) throws -> [RecoveryReviewReconciliationCandidate] {
        // Limit each index walk before testing eligibility. The ledger tail also catches older
        // recordings whose privacy cut was published recently, even during heavy capture.
        let inserted = try PipelineSQL.integers(db, """
            SELECT row_id FROM main.retrace_audio_erasure_playback ORDER BY row_id DESC LIMIT 64
            """)
        let hasTimeIndex = try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.sqlite_schema
                WHERE type='index' AND name='idx_audio_captures_time' AND tbl_name='audio_captures')
            """) == [1]
        if !hasTimeIndex {
            let byID = try candidates(db, ids: inserted)
            return Array(byID.reversed().prefix(limit))
        }
        let byTime = try PipelineSQL.integers(db, """
            SELECT id FROM main.audio_captures INDEXED BY idx_audio_captures_time
            ORDER BY start_time DESC, end_time DESC, id DESC LIMIT 256
            """)
        let eligible = try candidates(db, ids: Array(Set(inserted).union(byTime)))
        return Array(eligible.sorted { ($0.start, $0.end, $0.rawID) > ($1.start, $1.end, $1.rawID) }.prefix(limit))
    }

    static func candidates(_ db: OpaquePointer, ids: [Int64]) throws
        -> [RecoveryReviewReconciliationCandidate] {
        guard !ids.isEmpty else { return [] }
        let parameters = ids.map { _ in "?" }.joined(separator: ",")
        let missing = try RecoveryReviewSources.installed(db) ? """
            AND NOT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources r WHERE r.path=v.new_path)
            AND NOT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources r WHERE r.raw_id=v.row_id)
            """ : ""
        return try PipelineSQL.query(db, """
            SELECT v.row_id, v.new_path, v.old_path, f.replacement_id, a.source, a.start_time, a.end_time,
                   v.sha, f.original_sha, v.frames, c.boot, c.lo, c.hi, prior.path IS NOT NULL,
                   f.stage='retired' AND a.transcript_status='pending' AND a.text='' AND a.quality_flags IS NULL
            FROM main.retrace_audio_erasure_playback v
            CROSS JOIN main.audio_captures a ON a.id=v.row_id AND a.audio_path=v.new_path
            CROSS JOIN main.retrace_audio_erasure_files f ON f.interval_id=v.interval_id AND f.path=v.old_path
            CROSS JOIN main.retrace_audio_privacy_interval i ON i.id=v.interval_id
            CROSS JOIN main.retrace_registered_audio_clock c ON c.path=v.new_path AND c.sha=v.sha
            LEFT JOIN main.retrace_registered_audio_clock prior ON prior.path=v.old_path
                AND prior.sha=f.original_sha AND prior.boot=c.boot
            WHERE v.row_id IN (\(parameters)) AND a.batch_audio_path IS NULL AND a.audio_size IS NULL
              AND a.transcription_pass=1 AND a.audio_variant='raw' AND a.session_id IS NULL
              AND a.source IN ('microphone','system') AND a.start_time>0 AND a.end_time>a.start_time
              AND a.transcript_status IN ('pending','needs_repair','needs_review','language_uncertain','transcribed')
              AND f.stage IN ('published','retired') AND f.replacement_path=v.new_path AND f.new_id=f.replacement_id
              AND i.state='deleted_interval' AND i.media_ready=1 \(missing)
            ORDER BY v.row_id
            """, ids.map(PipelineSQL.Value.integer), map: candidate).compactMap { $0 }
    }

    private static func candidate(_ row: OpaquePointer) -> RecoveryReviewReconciliationCandidate? {
        func field(_ index: Int32) -> String? {
            guard let bytes = sqlite3_column_text(row, index), (1...160).contains(sqlite3_column_bytes(row, index)) else {
                return nil
            }
            let value = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, index)))
            return value.contains(0) ? nil : String(bytes: value, encoding: .utf8)
        }
        guard let path = field(1), RecoveryReviewSources.isSuccessorPath(path),
              let originalPath = field(2), originalPath != path,
              let generation = field(3).flatMap(UUID.init(uuidString:)),
              let source = field(4).flatMap(AudioSource.init(rawValue:)),
              let digest = field(7), let originalDigest = field(8),
              (try? CompanionBounds.digest(digest)) != nil, (try? CompanionBounds.digest(originalDigest)) != nil,
              let boot = field(10).flatMap(UUID.init(uuidString:)) else { return nil }
        let folder = (path as NSString).deletingLastPathComponent
        guard (originalPath as NSString).deletingLastPathComponent == folder,
              path == folder + "/" + generation.uuidString.lowercased() + ".m4a" else { return nil }
        if !RecoveryReviewSources.isSuccessorPath(originalPath) {
            guard AudioRecoveryPath.isRecording(originalPath) || RegisteredAACPath.journalID(originalPath) != nil,
                  (originalPath as NSString).lastPathComponent.split(separator: "_")[2] == source.rawValue else { return nil }
        }
        let frames = sqlite3_column_int64(row, 9), lo = sqlite3_column_int64(row, 11), hi = sqlite3_column_int64(row, 12)
        guard (1...1_920_000).contains(frames), lo >= 0, hi > lo else { return nil }
        return .init(path: path, originalPath: originalPath, rawID: sqlite3_column_int64(row, 0),
            generation: generation, source: source, start: sqlite3_column_int64(row, 5), end: sqlite3_column_int64(row, 6),
            digest: digest, originalDigest: originalDigest, frames: frames, boot: boot, clockStart: lo, clockEnd: hi,
            matchingPredecessorClock: sqlite3_column_int(row, 13) == 1,
            retiredEmptyPending: sqlite3_column_int(row, 14) == 1)
    }

    static func origin(_ candidate: RecoveryReviewReconciliationCandidate, manifest: AudioMediaManifest,
                        original: AudioMediaManifest?, nativeStore: UUID) -> RecoveryReviewSources.SuccessorOrigin? {
        guard manifest.nativeStoreID == nativeStore, manifest.id == candidate.generation,
              manifest.relativePath.utf8.elementsEqual(candidate.path.utf8), manifest.source == candidate.source,
              manifest.sha256 == candidate.digest, manifest.sampleRate == 16_000, manifest.frameCount == candidate.frames,
              manifest.originalZeroCoverage == nil,
              (1...256).contains(manifest.sourceRanges.count),
              let map = manifest.privacySampleMap, map.boot == candidate.boot,
              map.frames(in: 0..<UInt64.max, boot: map.boot, frameCount: manifest.frameCount) == 0..<manifest.frameCount,
              let first = map.packets.first, let last = map.packets.last else { return nil }
        let (lastSample, intervalOverflow) = last.nanos.addingReportingOverflow(UInt64(last.count) * 62_500)
        let (latest, uncertaintyOverflow) = lastSample.addingReportingOverflow(last.uncertainty)
        guard first.nanos >= first.uncertainty, !intervalOverflow, !uncertaintyOverflow,
              Int64(exactly: first.nanos - first.uncertainty) == candidate.clockStart,
              Int64(exactly: latest) == candidate.clockEnd else { return nil }
        var nextFrame: Int64 = 0
        for range in manifest.sourceRanges {
            guard range.batchStartSample == nextFrame, range.source.isValid, range.source.sampleRate == manifest.sampleRate,
                  range.source.sampleCount <= manifest.frameCount - nextFrame else { return nil }
            nextFrame += range.source.sampleCount
        }
        guard nextFrame == manifest.frameCount else { return nil }
        let origin: RecoveryReviewSources.SuccessorOrigin = manifest.hasRecoveryPCMOrigin ? .recoveryWave : .aac
        if origin == .aac, !candidate.retiredEmptyPending { return nil }
        if candidate.hasSuccessorPredecessor {
            // An earlier WAVE-origin ALAC can already have lost its context manifest.
            // Keep the previous WAVE reconciliation rule. Older AAC needs the
            // current predecessor manifest to establish how it was captured.
            guard let original else {
                return origin == .recoveryWave && candidate.matchingPredecessorClock ? origin : nil
            }
            guard original.nativeStoreID == nativeStore, original.source == candidate.source,
                  original.hasRecoveryPCMOrigin == manifest.hasRecoveryPCMOrigin, original.sha256 == candidate.originalDigest,
                  original.relativePath.utf8.elementsEqual(candidate.originalPath.utf8),
                  original.relativePath.hasSuffix(original.id.uuidString.lowercased() + ".m4a") else { return nil }
        } else {
            let predecessorOrigin: RecoveryReviewSources.SuccessorOrigin =
                AudioRecoveryPath.isRecording(candidate.originalPath) ? .recoveryWave : .aac
            guard predecessorOrigin == origin else { return nil }
        }
        return origin
    }
}
