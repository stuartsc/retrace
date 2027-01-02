import Foundation
import Shared
import SQLCipher

/// A narrow index of recordings admitted by the recovery and privacy writers.
/// Its sample clock is separate from transcript sentence times.
enum RecoveryReviewSources {
    // The existing on-disk discriminator already distinguishes an original
    // WAVE (0) from its ALAC successor (1). AAC-origin ALAC has its own value.
    enum SuccessorOrigin: Int64 {
        case recoveryWave = 1
        case aac = 2
    }

    static func installed(_ db: OpaquePointer) throws -> Bool {
        try installed(db, table: "retrace_recovery_review_sources")
    }

    private static func installed(_ db: OpaquePointer, table: String) throws -> Bool {
        let status = sqlite3_table_column_metadata(db, "main", table, nil, nil, nil, nil, nil, nil)
        if status == SQLITE_OK { return true }
        guard status == SQLITE_ERROR else { throw AudioPrivacyIntervalError.unavailable }
        // Refresh an old connection's schema cookie without scanning sqlite_schema
        // or stepping a statement in the hot first-pass selector.
        var probe: OpaquePointer?
        let result = sqlite3_prepare_v2(db, "SELECT 1 FROM main.\(table) LIMIT 0", -1, &probe, nil)
        defer { sqlite3_finalize(probe) }
        if result == SQLITE_OK { return true }
        guard result == SQLITE_ERROR,
              String(cString: sqlite3_errmsg(db)) == "no such table: main.\(table)"
        else { throw AudioPrivacyIntervalError.unavailable }
        return false
    }

    static func install(_ db: OpaquePointer) throws {
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS main.retrace_recovery_review_sources(
                path TEXT PRIMARY KEY, raw_id INTEGER NOT NULL UNIQUE, start_time INTEGER NOT NULL,
                source TEXT NOT NULL, digest TEXT NOT NULL, is_successor INTEGER NOT NULL, original_frames INTEGER NOT NULL
            ) WITHOUT ROWID
            """)
        try PipelineSQL.execute(db, """
            CREATE INDEX IF NOT EXISTS main.retrace_recovery_review_sources_time
            ON retrace_recovery_review_sources(start_time, path)
            """)
        try PipelineSQL.execute(db, """
            CREATE TRIGGER IF NOT EXISTS main.retrace_recovery_review_after_delete
            AFTER DELETE ON audio_captures
            WHEN COALESCE(OLD.batch_audio_path, OLD.audio_path) GLOB '*_recovery.wav'
              OR length(COALESCE(OLD.batch_audio_path, OLD.audio_path)) = 57
            BEGIN
                DELETE FROM retrace_recovery_review_sources
                WHERE path=COALESCE(OLD.batch_audio_path, OLD.audio_path)
                  AND NOT EXISTS(SELECT 1 FROM audio_captures a WHERE a.id=retrace_recovery_review_sources.raw_id
                    AND a.audio_path=retrace_recovery_review_sources.path)
                  AND NOT EXISTS(SELECT 1 FROM audio_captures a WHERE a.batch_audio_path=retrace_recovery_review_sources.path);
            END
            """)
    }

    static func record(_ db: OpaquePointer, path: String, rawID: Int64, start: Int64,
                       source: AudioSource, digest: String, isSuccessor: Bool,
                       originalFrames: Int64? = nil) throws {
        try record(db, path: path, rawID: rawID, start: start, source: source, digest: digest,
            origin: isSuccessor ? .recoveryWave : nil, originalFrames: originalFrames)
    }

    static func record(_ db: OpaquePointer, path: String, rawID: Int64, start: Int64,
                       source: AudioSource, digest: String, origin: SuccessorOrigin?,
                       originalFrames: Int64? = nil) throws {
        if try !installed(db) { try install(db) }
        // A retired receipt alone is never authority to reconstruct the index.
        // A retried publication may see a first-pass row, one or more derived
        // sentences or no remaining evidence after an intentional deletion.
        guard try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.audio_captures WHERE id=? AND audio_path=?
                           AND start_time=? AND source=?)
                OR EXISTS(SELECT 1 FROM main.audio_captures WHERE batch_audio_path=? AND audio_path=? AND source=?)
            """, [.integer(rawID), .text(path), .integer(start), .text(source.rawValue),
                  .text(path), .text(path), .text(source.rawValue)]) == [1] else { return }
        let binding: [PipelineSQL.Value] = [.text(path), .integer(rawID), .integer(start),
            .text(source.rawValue), .text(digest), .integer(origin?.rawValue ?? 0),
            .integer(originalFrames ?? 0)]
        try PipelineSQL.execute(db, "INSERT OR IGNORE INTO main.retrace_recovery_review_sources VALUES(?,?,?,?,?,?,?)", binding)
        guard try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources
                WHERE path=? AND raw_id=? AND start_time=? AND source=? AND digest=? AND is_successor=?
                AND original_frames=?)
            """, binding) == [1] else {
            throw DatabaseError.queryExecutionFailed("Conflicting recovery review recording identity")
        }
    }

    static func needsOriginalProof(_ db: OpaquePointer, id: Int64, path: String) throws -> Bool {
        guard AudioRecoveryPath.isRecording(path) else { return false }
        if try installed(db), try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources
                WHERE (raw_id=? OR path=?) AND (is_successor!=0 OR original_frames>0))
            """, [.integer(id), .text(path)]) == [1] { return true }
        // Recording-clock registration predates the recovery review catalogue.
        // Even a malformed clock requires proof so that it cannot downgrade a read.
        guard try installed(db, table: "retrace_registered_audio_clock") else { return false }
        return try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.retrace_registered_audio_clock WHERE path=?)
            """, [.text(path)]) == [1]
    }

    static func originalManifestMatches(_ db: OpaquePointer, manifest: AudioMediaManifest,
                                        pending: (id: Int64, start: Int64, bytes: Int64)? = nil) throws -> Bool {
        let path = manifest.relativePath
        guard path.hasPrefix("audio/"), AudioRecoveryPath.isRecording(path),
              (1...960_000).contains(manifest.frameCount), (try? CompanionBounds.digest(manifest.sha256)) != nil else { return false }
        let filename = (path as NSString).lastPathComponent.split(separator: "_")
        guard filename[2] == manifest.source.rawValue else { return false }
        if let pending {
            guard Int64(filename[1]) == pending.start, pending.bytes == manifest.frameCount * 2 + 52 else { return false }
        }
        if try installed(db) {
            let byRaw = pending == nil ? "path=?" : "(path=? OR raw_id=?)"
            let exactRaw = pending == nil ? "" : "OR raw_id!=? OR start_time!=?"
            var values: [PipelineSQL.Value] = [.text(path)]
            if let pending { values.append(.integer(pending.id)) }
            values += [.text(path), .text(manifest.source.rawValue), .text(manifest.sha256), .integer(manifest.frameCount)]
            if let pending { values += [.integer(pending.id), .integer(pending.start)] }
            guard try PipelineSQL.integers(db, """
                SELECT NOT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources
                    WHERE \(byRaw) AND (path!=? OR source!=? OR digest!=? OR is_successor!=0
                                      OR original_frames NOT IN (0,?) \(exactRaw)))
                """, values) == [1] else { return false }
        }
        // Older native registry entries can carry a clock without a catalogue
        // row, or omit the clock when the registration retained partial mapping.
        guard let clock = try originalClock(db, path: path) else { return true }
        guard clock.digest == manifest.sha256, clock.start >= 0, clock.end > clock.start else { return false }
        guard let map = manifest.privacySampleMap else { return true }
        guard UUID(uuidString: clock.boot) == map.boot,
              map.frames(in: 0..<UInt64.max, boot: map.boot, frameCount: manifest.frameCount) == 0..<manifest.frameCount,
              let first = map.packets.first, let last = map.packets.last,
              first.nanos >= first.uncertainty else { return false }
        let (end, overflow) = last.nanos.addingReportingOverflow(last.uncertainty + UInt64(last.count) * 62_500)
        return !overflow && Int64(exactly: first.nanos - first.uncertainty) == clock.start && Int64(exactly: end) == clock.end
    }

    private static func originalClock(_ db: OpaquePointer, path: String) throws
        -> (digest: String, boot: String, start: Int64, end: Int64)? {
        guard try installed(db, table: "retrace_registered_audio_clock") else { return nil }
        return try PipelineSQL.query(db, """
            SELECT sha,boot,lo,hi FROM main.retrace_registered_audio_clock WHERE path=?
            """, [.text(path)]) { row in
                guard let sha = sqlite3_column_text(row, 0), let boot = sqlite3_column_text(row, 1),
                      sqlite3_column_bytes(row, 0) == 64, sqlite3_column_bytes(row, 1) == 36,
                      sqlite3_column_type(row, 2) == SQLITE_INTEGER, sqlite3_column_type(row, 3) == SQLITE_INTEGER else {
                    throw AudioPrivacyIntervalError.conflict
                }
                return (String(cString: sha), String(cString: boot), sqlite3_column_int64(row, 2), sqlite3_column_int64(row, 3))
            }.first
    }

    static func retire(_ db: OpaquePointer, path: String) throws {
        guard try installed(db) else { return }
        try PipelineSQL.execute(db, "DELETE FROM main.retrace_recovery_review_sources WHERE path=?", [.text(path)])
    }

    static let isPendingSuccessorSQL = """
        EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources m
            WHERE m.raw_id=audio_captures.id AND m.path=audio_captures.audio_path
              AND m.source=audio_captures.source AND m.start_time=audio_captures.start_time AND m.is_successor IN (1,2))
        """

    static func successorStartSQL(path: String, source: String) -> String {
        """
        (SELECT m.start_time FROM main.retrace_recovery_review_sources m
         WHERE m.path=\(path) AND m.source=\(source) AND m.is_successor IN (1,2))
        """
    }

    static func isSuccessorPath(_ path: String) -> Bool {
        AudioPrivacySuccessorPath.generation(path) != nil
    }

    /// Requires the authenticated privacy ledger, a retired predecessor, and
    /// the exact replacement clock and pending envelope. No pathname grants access.
    static func aacSuccessorIsCurrent(_ db: OpaquePointer, id: Int64, path: String,
                                      source: AudioSource, start: Int64, end: Int64,
                                      manifest: AudioMediaManifest? = nil) throws -> Bool {
        guard let generation = AudioPrivacySuccessorPath.generation(path), try installed(db),
              try installed(db, table: "retrace_audio_erasure_playback"),
              try installed(db, table: "retrace_audio_erasure_files"),
              try installed(db, table: "retrace_registered_audio_clock"),
              try installed(db, table: "retrace_audio_privacy_clock") else { return false }
        var binding: [PipelineSQL.Value] = [.integer(id), .text(path), .text(source.rawValue),
            .integer(start), .text(generation.uuidString)]
        let clock: String
        let verifyTimestamps: ((AudioPrivacyInstant) throws -> Bool)?
        if let manifest {
            guard !manifest.hasRecoveryPCMOrigin, manifest.id == generation,
                  (1...1_920_000).contains(manifest.frameCount),
                  (try? CompanionBounds.digest(manifest.sha256)) != nil,
                  let map = manifest.privacySampleMap, let first = map.packets.first, let last = map.packets.last,
                  map.frames(in: 0..<UInt64.max, boot: map.boot, frameCount: manifest.frameCount) == 0..<manifest.frameCount,
                  first.nanos >= first.uncertainty,
                  let lo = Int64(exactly: first.nanos - first.uncertainty) else { return false }
            let (latest, overflow) = last.nanos.addingReportingOverflow(last.uncertainty + UInt64(last.count) * 62_500)
            guard !overflow, let hi = Int64(exactly: latest) else { return false }
            clock = "AND m.digest=? AND p.frames=? AND c.boot=? AND c.lo=? AND c.hi=?"
            binding += [.text(manifest.sha256), .integer(manifest.frameCount), .text(map.boot.uuidString),
                .integer(lo), .integer(hi)]
            verifyTimestamps = { click in
                let bounds = try AudioPrivacySQL.successorTimestamps(first: first, last: last,
                    frames: manifest.frameCount, clock: click)
                return bounds == (start, end)
            }
        } else {
            clock = ""
            verifyTimestamps = nil
        }
        return try PipelineSQL.query(db, """
            SELECT i.click,q.nanos,q.boot FROM main.retrace_recovery_review_sources m
                JOIN main.retrace_audio_erasure_playback p ON p.row_id=m.raw_id AND p.new_path=m.path AND p.sha=m.digest
                JOIN main.retrace_audio_erasure_files f ON f.interval_id=p.interval_id AND f.path=p.old_path
                JOIN main.retrace_audio_privacy_interval i ON i.id=p.interval_id
                JOIN main.retrace_registered_audio_clock c ON c.path=m.path AND c.sha=m.digest
                JOIN main.retrace_audio_privacy_clock q ON q.id=i.id AND q.boot=c.boot
                WHERE m.raw_id=? AND m.path=? AND m.source=? AND m.start_time=? AND m.is_successor=2
                  AND i.state='deleted_interval' AND i.media_ready=1 AND f.stage='retired'
                  AND f.replacement_id=? AND f.new_id=f.replacement_id AND f.replacement_path=m.path
                  \(clock)
            """, binding) { row in
                guard let verifyTimestamps else { return true }
                guard let nanos = UInt64(exactly: sqlite3_column_int64(row, 1)),
                      let boot = sqlite3_column_text(row, 2),
                      let bootID = UUID(uuidString: String(cString: boot)) else { return false }
                let date = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 0))
                do { return try verifyTimestamps(.init(boot: bootID, nanos: nanos, date: date)) }
                catch AudioPrivacyIntervalError.conflict { return false }
            } == [true]
    }

    static func isAACSuccessor(_ db: OpaquePointer, path: String, source: AudioSource, digest: String) throws -> Bool {
        guard isSuccessorPath(path), try installed(db) else { return false }
        return try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources
                WHERE path=? AND source=? AND digest=? AND is_successor=2)
            """, [.text(path), .text(source.rawValue), .text(digest)]) == [1]
    }
}
