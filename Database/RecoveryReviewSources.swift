import Foundation
import Shared
import SQLCipher

/// A narrow index of recordings admitted by the recovery and privacy writers.
/// Its sample clock is separate from transcript sentence times.
enum RecoveryReviewSources {
    static func installed(_ db: OpaquePointer) throws -> Bool {
        let status = sqlite3_table_column_metadata(db, "main", "retrace_recovery_review_sources", nil,
                                                    nil, nil, nil, nil, nil)
        if status == SQLITE_OK { return true }
        guard status == SQLITE_ERROR else { throw AudioPrivacyIntervalError.unavailable }
        // Refresh an old connection's schema cookie without scanning sqlite_schema
        // or stepping a statement in the hot first-pass selector.
        var probe: OpaquePointer?
        let result = sqlite3_prepare_v2(db, "SELECT 1 FROM main.retrace_recovery_review_sources LIMIT 0", -1, &probe, nil)
        defer { sqlite3_finalize(probe) }
        if result == SQLITE_OK { return true }
        guard result == SQLITE_ERROR,
              String(cString: sqlite3_errmsg(db)) == "no such table: main.retrace_recovery_review_sources"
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
            .text(source.rawValue), .text(digest), .integer(isSuccessor ? 1 : 0),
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
        guard AudioRecoveryPath.isRecording(path), try installed(db) else { return false }
        return try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources
                WHERE raw_id=? AND path=? AND is_successor=0 AND original_frames > 0)
            """, [.integer(id), .text(path)]) == [1]
    }

    static func retire(_ db: OpaquePointer, path: String) throws {
        guard try installed(db) else { return }
        try PipelineSQL.execute(db, "DELETE FROM main.retrace_recovery_review_sources WHERE path=?", [.text(path)])
    }

    static let isPendingSuccessorSQL = """
        EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources m
            WHERE m.raw_id=audio_captures.id AND m.path=audio_captures.audio_path
              AND m.source=audio_captures.source AND m.start_time=audio_captures.start_time AND m.is_successor=1)
        """

    static func successorStartSQL(path: String, source: String) -> String {
        """
        (SELECT m.start_time FROM main.retrace_recovery_review_sources m
         WHERE m.path=\(path) AND m.source=\(source) AND m.is_successor=1)
        """
    }

    static func isSuccessorPath(_ path: String) -> Bool {
        // Privacy successors take a canonical UUID name in the native date folder.
        guard path.utf8.count == 57, path.hasSuffix(".m4a") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "audio",
              parts[1].utf8.count == 4, parts[2].utf8.count == 2, parts[3].utf8.count == 2,
              parts[1...3].allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return false }
        let name = parts[4].dropLast(4)
        guard let id = UUID(uuidString: String(name)) else { return false }
        return id.uuidString.lowercased() == name
    }
}
