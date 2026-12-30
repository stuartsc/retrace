import Foundation
import Shared
import SQLCipher

extension AudioPrivacyPlaybackSpan {
    /// Saved times have millisecond resolution. A whole-recording result owns
    /// the last fractional millisecond as well. Reject invalid positions.
    static func interval(origin: Int64, start: Int64, end: Int64, frames: Int64) -> Range<Int64>? {
        let lower = start.subtractingReportingOverflow(origin)
        let upper = end.subtractingReportingOverflow(origin)
        guard (1...1_920_000).contains(frames), !lower.overflow, !upper.overflow,
              lower.partialValue >= 0, upper.partialValue > lower.partialValue,
              upper.partialValue <= (frames + 15) / 16, lower.partialValue * 16 < frames else { return nil }
        if lower.partialValue == 0, upper.partialValue >= frames / 16 { return 0..<frames }
        return lower.partialValue * 16..<min(frames, upper.partialValue * 16)
    }
}

extension DatabaseManager {
    /// Resolve original WAVEs by the current saved row, never by a filename
    /// alone. A pre-index recording needs its independent manifest. An
    /// unmapped writer receipt can establish bytes without inventing a clock.
    package func originalWavePlaybackSpan(rowID: Int64, path: String, source: AudioSource,
                                          manifest: AudioMediaManifest?, frames: Int64) throws -> AudioPrivacyPlaybackSpan? {
        guard let db = getConnection(), let mutex = sqlite3_db_mutex(db) else {
            throw AudioPrivacyIntervalError.unavailable
        }
        guard AudioRecoveryPath.isRecording(path), path.hasPrefix("audio/"), (1...960_000).contains(frames),
              source.isNativeCaptureTrack else { return nil }
        let fields = (path as NSString).lastPathComponent.split(separator: "_")
        guard fields.count == 5, let origin = Int64(fields[1]), fields[2] == source.rawValue else { return nil }
        guard sqlite3_mutex_try(mutex) == SQLITE_OK else { throw AudioContextReadError.connectionBusy }
        defer { sqlite3_mutex_leave(mutex) }
        guard sqlite3_get_autocommit(db) != 0 else { throw AudioContextReadError.connectionBusy }
        let digest: String
        if let manifest {
            guard manifest.nativeStoreID == (try RecallSQL.nativeStore(db)), manifest.source == source,
                  manifest.relativePath == path, manifest.frameCount == frames, manifest.sampleRate == 16_000,
                  try RecoveryReviewSources.originalManifestMatches(db, manifest: manifest) else { return nil }
            try requireAudioPrivacyAccess(to: manifest)
            digest = manifest.sha256
        } else {
            guard try RecoveryReviewSources.installed(db) else { return nil }
            let saved = try PipelineSQL.query(db, """
                SELECT digest FROM main.retrace_recovery_review_sources
                WHERE path=? AND source=? AND start_time=? AND original_frames=0 AND is_successor=0
                """, [.text(path), .text(source.rawValue), .integer(origin)]) { stmt -> String in
                    guard sqlite3_column_bytes(stmt, 0) == 64, let text = sqlite3_column_text(stmt, 0)
                    else { throw AudioPrivacyIntervalError.conflict }
                    return String(cString: text)
                }
            guard let proof = saved.first else { return nil }
            digest = proof
        }
        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: """
            SELECT start_time,end_time,batch_audio_path IS NULL FROM audio_captures
            WHERE id=?1 AND audio_path=?2 AND source=?3 AND (batch_audio_path IS NULL OR batch_audio_path=?2)
            """)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_int64(stmt, 1, rowID) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, path, -1, transient) == SQLITE_OK,
              sqlite3_bind_text(stmt, 3, source.rawValue, -1, transient) == SQLITE_OK
        else { throw AudioPrivacyIntervalError.unavailable }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            let start = sqlite3_column_int64(stmt, 0)
            let end = sqlite3_column_int64(stmt, 1)
            let range: Range<Int64>
            if sqlite3_column_int(stmt, 2) != 0 {
                // A raw row measures elapsed packet time, including any gap.
                // The verified file owns exactly the samples that arrived.
                guard start == origin, end > start else { return nil }
                range = 0..<frames
            } else {
                guard let interval = AudioPrivacyPlaybackSpan.interval(origin: origin, start: start,
                    end: end, frames: frames) else { return nil }
                range = interval
            }
            return .init(rowID: rowID, path: path, digest: digest, frames: frames, playbackFrames: range)
        default: throw AudioPrivacyIntervalError.unavailable
        }
    }
}
