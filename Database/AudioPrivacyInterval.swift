import Foundation
import Shared
import SQLCipher

/// Recording-store state only. A tombstone fences writes; physical and companion erasure remain pending.
public struct AudioPrivacyInterval: Equatable, Sendable {
    public enum State: String, Sendable { case held, cancelled, deletedInterval = "deleted_interval" }
    public let id: UUID
    public let clickedAt: Date
    public var start: Date { clickedAt.addingTimeInterval(-300) }
    public let state: State
    public let mediaCoverageReady: Bool
}

public enum AudioPrivacyIntervalError: Error { case invalidTime, conflict, unavailable }

extension DatabaseManager {
    /// Commit the click-time read/write fence before the asynchronous media inventory.
    /// Ordinary startup never provisions the schema.
    public func holdFiveMinutesOfAudio(id: UUID, clickedAt: Date, clock: AudioPrivacyInstant? = nil) throws -> AudioPrivacyInterval {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        let seconds = clickedAt.timeIntervalSince1970
        guard seconds.isFinite, (300...253_402_300_799).contains(seconds) else { throw AudioPrivacyIntervalError.invalidTime }
        return try AudioPrivacySQL.transaction(db) {
            try AudioPrivacySQL.install(db)
            if let prior = try AudioPrivacySQL.get(db, id: id) {
                guard prior.clickedAt == clickedAt else { throw AudioPrivacyIntervalError.conflict }
                return prior
            }
            // Native rows use integer milliseconds. Keep the unrounded click for receipts and
            // expand the comparison outwards by less than a millisecond on each boundary.
            let startMS = Int64(((seconds - 300) * 1_000).rounded(.down))
            let endMS = Int64((seconds * 1_000).rounded(.up))
            let key = PipelineSQL.Value.text(id.uuidString)
            try PipelineSQL.execute(db, """
                INSERT INTO retrace_audio_privacy_interval(id,click,start_ms,end_ms,state) VALUES(?,?,?,?,'held')
                """, [key, .real(clickedAt.timeIntervalSinceReferenceDate), .integer(startMS), .integer(endMS)])
            if let clock, clock.date == clickedAt, clock.nanos >= 300_000_000_000, clock.nanos <= UInt64(Int64.max) {
                try PipelineSQL.execute(db, "CREATE TABLE IF NOT EXISTS retrace_audio_privacy_clock(id TEXT PRIMARY KEY,boot TEXT NOT NULL,nanos INTEGER NOT NULL) WITHOUT ROWID")
                try PipelineSQL.execute(db, "INSERT INTO retrace_audio_privacy_clock VALUES(?,?,?)", [key,.text(clock.boot.uuidString),.integer(Int64(clock.nanos))])
            }
            // Commit before any media inventory. Until it completes, all native audio reads and
            // writes fail closed, including non-intersecting rows with unknown shared media.
            return .init(id: id, clickedAt: clickedAt, state: .held, mediaCoverageReady: false)
        }
    }

    public func pendingAudioPrivacyMedia() throws -> AudioPrivacyInterval? {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try AudioPrivacySQL.installed(db) else { return nil }
        return try AudioPrivacySQL.get(db, pendingMedia: true)
    }

    /// Idempotent after a failed scan or process exit. The caller may schedule this after
    /// disclosing that the pause/hold is durable and wait for a quiet moment to scan legacy paths.
    public func prepareAudioPrivacyMedia(id: UUID) throws -> AudioPrivacyInterval {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        return try AudioPrivacySQL.transaction(db) {
            guard try AudioPrivacySQL.installed(db), let prior = try AudioPrivacySQL.get(db, id: id) else {
                throw AudioPrivacyIntervalError.conflict
            }
            guard prior.state != .cancelled, !prior.mediaCoverageReady else { return prior }
            // A sentence wholly before the cutoff may still play a shared straddling batch.
            // Traverse both media names too (older rows have distinct sentence and batch files).
            let overlap = AudioPrivacySQL.overlap(row: "a", start: "i.start_ms", end: "i.end_ms")
            let key = PipelineSQL.Value.text(id.uuidString)
            try PipelineSQL.execute(db, """
                WITH RECURSIVE window AS (SELECT start_ms,end_ms FROM retrace_audio_privacy_interval WHERE id=?),
                seed(path) AS (
                    SELECT audio_path FROM audio_captures a,window i WHERE \(overlap)
                    UNION SELECT batch_audio_path FROM audio_captures a,window i WHERE \(overlap)
                ), linked(path) AS (
                    SELECT path FROM seed WHERE length(path)>0
                    UNION SELECT a.audio_path FROM audio_captures a JOIN linked p ON a.batch_audio_path=p.path WHERE length(a.audio_path)>0
                    UNION SELECT a.batch_audio_path FROM audio_captures a JOIN linked p ON a.audio_path=p.path WHERE length(a.batch_audio_path)>0
                )
                INSERT INTO retrace_audio_privacy_media(interval_id,path) SELECT ?,path FROM linked
                """, [key, key])
            if try PipelineSQL.integers(db,"SELECT count(*) FROM sqlite_schema WHERE name IN ('retrace_audio_privacy_clock','retrace_registered_audio_clock')")==[2] {
                try PipelineSQL.execute(db,"""
                    INSERT OR IGNORE INTO retrace_audio_privacy_media(interval_id,path)
                    SELECT c.id,m.path FROM retrace_audio_privacy_clock c JOIN retrace_registered_audio_clock m ON m.boot=c.boot
                      AND m.lo<c.nanos AND m.hi>c.nanos-300000000000 WHERE c.id=?
                    """,[key])
                // A pre-provisioned clock table may still be empty. The initial
                // recursive lookup already covered all the wall-clock paths.
                if sqlite3_changes(db) > 0 {
                    // A linked sentence file can carry a duplicate of a newly discovered monotonic-clock window.
                    try PipelineSQL.execute(db,"""
                        WITH RECURSIVE linked(path) AS (
                          SELECT path FROM retrace_audio_privacy_media WHERE interval_id=?
                          UNION SELECT a.audio_path FROM audio_captures a JOIN linked p ON a.batch_audio_path=p.path WHERE length(a.audio_path)>0
                          UNION SELECT a.batch_audio_path FROM audio_captures a JOIN linked p ON a.audio_path=p.path WHERE length(a.batch_audio_path)>0)
                        INSERT OR IGNORE INTO retrace_audio_privacy_media(interval_id,path) SELECT ?,path FROM linked
                        """,[key,key])
                }
            }
            try PipelineSQL.execute(db, "UPDATE retrace_audio_privacy_interval SET media_ready=1 WHERE id=?", [key])
            return .init(id: id, clickedAt: prior.clickedAt, state: prior.state, mediaCoverageReady: true)
        }
    }

    public func heldAudioPrivacyInterval() throws -> AudioPrivacyInterval? {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try AudioPrivacySQL.installed(db) else { return nil }
        return try AudioPrivacySQL.get(db)
    }

    public func cancelAudioPrivacyHold(id: UUID) throws -> AudioPrivacyInterval {
        try changeAudioPrivacyHold(id: id, to: .cancelled)
    }

    public func confirmAudioPrivacyHold(id: UUID) throws -> AudioPrivacyInterval {
        try changeAudioPrivacyHold(id: id, to: .deletedInterval)
    }

    private func changeAudioPrivacyHold(id: UUID, to state: AudioPrivacyInterval.State) throws -> AudioPrivacyInterval {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        return try AudioPrivacySQL.transaction(db) {
            guard try AudioPrivacySQL.installed(db), let prior = try AudioPrivacySQL.get(db, id: id) else {
                throw AudioPrivacyIntervalError.conflict
            }
            if prior.state == state { return prior }
            guard prior.state == .held else { throw AudioPrivacyIntervalError.conflict }
            try PipelineSQL.execute(db, "UPDATE retrace_audio_privacy_interval SET state=? WHERE id=? AND state='held'",
                                    [.text(state.rawValue), .text(id.uuidString)])
            if state == .cancelled {
                try PipelineSQL.execute(db, "DELETE FROM retrace_audio_privacy_media WHERE interval_id=?", [.text(id.uuidString)])
            }
            return .init(id: id, clickedAt: prior.clickedAt, state: state, mediaCoverageReady: prior.mediaCoverageReady)
        }
    }
}

enum AudioPrivacySQL {
    static func transaction<T>(_ db: OpaquePointer, body: () throws -> T) throws -> T {
        guard let mutex = sqlite3_db_mutex(db) else { throw AudioPrivacyIntervalError.unavailable }
        sqlite3_mutex_enter(mutex)
        defer { sqlite3_mutex_leave(mutex) }
        return try PipelineSQL.transaction(db, body)
    }

    static func installed(_ db: OpaquePointer) throws -> Bool {
        let code = sqlite3_table_column_metadata(db, "main", "retrace_audio_privacy_interval", nil, nil, nil, nil, nil, nil)
        if code == SQLITE_OK { return true }
        guard code == SQLITE_ERROR else { throw AudioPrivacyIntervalError.unavailable }
        // An independently opened reader can have the pre-provisioning schema cached.
        // Preparing a statement referring to the missing name asks SQLite to refresh
        // that cache under its normal schema-cookie rules. It need not execute a scan.
        var probe: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT 1 FROM main.retrace_audio_privacy_interval LIMIT 0", -1, &probe, nil)
        defer { sqlite3_finalize(probe) }
        if prepared == SQLITE_OK { return true }
        guard prepared == SQLITE_ERROR, String(cString: sqlite3_errmsg(db)) == "no such table: main.retrace_audio_privacy_interval" else {
            throw AudioPrivacyIntervalError.unavailable
        }
        return false
    }

    static func get(_ db: OpaquePointer, id: UUID? = nil, pendingMedia: Bool = false) throws -> AudioPrivacyInterval? {
        let predicate = pendingMedia ? "media_ready=0 AND state IN ('held','deleted_interval') ORDER BY click,id LIMIT 1" : (id == nil ? "state='held'" : "id=?")
        let sql = "SELECT id,click,state,media_ready FROM retrace_audio_privacy_interval WHERE " + predicate
        return try PipelineSQL.query(db, sql, id.map { [.text($0.uuidString)] } ?? []) { row in
            guard let key = sqlite3_column_text(row, 0), let uuid = UUID(uuidString: String(cString: key)),
                  let text = sqlite3_column_text(row, 2), let state = AudioPrivacyInterval.State(rawValue: String(cString: text)) else {
                throw AudioPrivacyIntervalError.unavailable
            }
            return AudioPrivacyInterval(id: uuid, clickedAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 1)), state: state, mediaCoverageReady: sqlite3_column_int(row, 3) == 1)
        }.first
    }

    /// Half-open native row ranges, with point observations retained at their one millisecond of precision.
    static func overlap(row: String, start: String, end: String) -> String {
        "(typeof(\(row).start_time)!='integer' OR typeof(\(row).end_time)!='integer' OR \(row).end_time < \(row).start_time OR (\(row).start_time < \(end) AND max(\(row).end_time,\(row).start_time+1) > \(start)))"
    }

    static func blocked(_ row: String) -> String {
        """
        (EXISTS (SELECT 1 FROM main.retrace_audio_privacy_interval i
                 WHERE i.state IN ('held','deleted_interval') AND (i.media_ready=0 OR \(overlap(row: row, start: "i.start_ms", end: "i.end_ms"))))
        OR EXISTS (SELECT 1 FROM main.retrace_audio_privacy_media p JOIN main.retrace_audio_privacy_interval i ON i.id=p.interval_id
                    WHERE p.path IN (\(row).audio_path,\(row).batch_audio_path) AND i.state IN ('held','deleted_interval')))
        """
    }

    static func install(_ db: OpaquePointer) throws {
        if try installed(db) { return }
        try PipelineSQL.execute(db, """
            CREATE TABLE retrace_audio_privacy_interval(
                id TEXT PRIMARY KEY NOT NULL, click REAL NOT NULL, start_ms INTEGER NOT NULL,
                end_ms INTEGER NOT NULL CHECK(end_ms>start_ms), state TEXT NOT NULL CHECK(state IN ('held','cancelled','deleted_interval')),
                media_ready INTEGER NOT NULL DEFAULT 0 CHECK(media_ready IN (0,1)))
            """)
        try PipelineSQL.execute(db, "CREATE UNIQUE INDEX retrace_audio_privacy_one_hold ON retrace_audio_privacy_interval(state) WHERE state='held'")
        try PipelineSQL.execute(db, """
            CREATE TABLE retrace_audio_privacy_media(path TEXT NOT NULL,interval_id TEXT NOT NULL REFERENCES retrace_audio_privacy_interval(id),
                PRIMARY KEY(path,interval_id)) WITHOUT ROWID
            """)
        try PipelineSQL.execute(db, "CREATE INDEX retrace_audio_privacy_media_interval ON retrace_audio_privacy_media(interval_id)")
        let denied = "BEGIN SELECT RAISE(ABORT,'Audio privacy interval'); END"
        // INSERT OR REPLACE may remove the old row without invoking its delete trigger.
        let replacesBlocked = "EXISTS (SELECT 1 FROM audio_captures prior WHERE prior.id=NEW.id AND \(blocked("prior")))"
        try PipelineSQL.execute(db, "CREATE TRIGGER retrace_audio_privacy_insert BEFORE INSERT ON audio_captures WHEN \(blocked("NEW")) OR \(replacesBlocked) \(denied)")
        try PipelineSQL.execute(db, "CREATE TRIGGER retrace_audio_privacy_update BEFORE UPDATE ON audio_captures WHEN \(blocked("OLD")) OR \(blocked("NEW")) \(denied)")
        // A pending confirmation can be cancelled. Avoid deleting its recoverable history even via an old connection.
        try PipelineSQL.execute(db, "CREATE TRIGGER retrace_audio_privacy_delete BEFORE DELETE ON audio_captures WHEN \(blocked("OLD")) \(denied)")
    }
}

/// Restricts all native audio SELECTs, including nested latest-pass, FTS joins and worker neighbours.
/// Legacy statements deliberately use sqlite3_prepare (v1): SQLite cannot auto-recompile unfiltered
/// SQL if the privacy schema is provisioned between preparation and first step.
public enum NativeAudioPrivacyRead {
    public static func prepare(_ db: OpaquePointer, sql: String, statusIndex: Bool = false) throws -> OpaquePointer {
        try prepare(db, sql: sql, statusIndex: statusIndex, continuing: nil)
    }

    static func prepare(_ db: OpaquePointer, sql: String, statusIndex: Bool = false,
                        continuing parent: OpaquePointer?) throws -> OpaquePointer {
        // A read transaction (even an implicit, stepped SELECT) can predate the fence.
        // Only continue an active statement belonging to this same query/connection.
        let transaction = sqlite3_txn_state(db, "main")
        let continuingRead = parent.map { sqlite3_db_handle($0) == db && sqlite3_stmt_busy($0) != 0 && sqlite3_stmt_readonly($0) != 0 } == true
        guard transaction == SQLITE_TXN_WRITE || (sqlite3_get_autocommit(db) != 0 && (transaction == SQLITE_TXN_NONE || continuingRead)) else {
            throw AudioPrivacyIntervalError.unavailable
        }
        let hint = " INDEXED BY idx_audio_captures_transcript_status"
        let source = statusIndex ? sql.replacingOccurrences(of: "FROM audio_captures", with: "FROM audio_captures" + hint) : sql
        var stmt: OpaquePointer?
        guard sqlite3_prepare(db, source, -1, &stmt, nil) == SQLITE_OK, let legacy = stmt else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        let installed: Bool
        do { installed = try AudioPrivacySQL.installed(db) }
        catch { sqlite3_finalize(legacy); throw error }
        guard installed else { return legacy }
        sqlite3_finalize(legacy)
        let fenced = """
            WITH audio_captures AS NOT MATERIALIZED (
                SELECT a.rowid AS rowid,a.* FROM main.audio_captures a\(statusIndex ? hint : "") WHERE NOT \(AudioPrivacySQL.blocked("a"))
            )
            """ + sql
        guard sqlite3_prepare_v2(db, fenced, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }
}
