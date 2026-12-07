import CryptoKit
import Foundation
import Shared
import SQLCipher

public struct AudioPrivacyProgress: Equatable, Sendable {
    public let interval: AudioPrivacyInterval
    public let transcriptPagesClean: Bool
    public let remoteReceived: Bool
    public let remotePeer: String?
    public let remainingMediaPaths: Int
    public let verifiedLocalParts: Set<AudioErasureLocalPart>

    /// Local recordings, clips, and downstream archives each need their own physical receipt.
    /// Completing the recording database alone cannot acknowledge every local store.
    public let localCleanupComplete: Bool
}

public enum AudioErasureLocalPart: String, CaseIterable, Sendable {
    case stagedAudio, context, speakerCatalogue, companionFiles, recordingFiles
}

extension DatabaseManager {
    public func audioPrivacyProgress() throws -> AudioPrivacyProgress? {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try AudioPrivacySQL.installed(db) else { return nil }
        let ids = try PipelineSQL.query(db, """
            SELECT id FROM retrace_audio_privacy_interval WHERE state IN ('held','deleted_interval')
            ORDER BY (state='held') DESC,click DESC,id LIMIT 1
            """, []) { String(cString: sqlite3_column_text($0, 0)) }
        guard let raw = ids.first, let id = UUID(uuidString: raw) else { return nil }
        return try audioPrivacyProgress(id: id)
    }

    /// A newer confirmation must not strand work for an older offline companion or blocked file.
    public func nextAudioPrivacyWork(after cursor: UUID?) throws -> AudioPrivacyProgress? {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try AudioPrivacySQL.installed(db) else { return nil }
        let hasReceipts = try PipelineSQL.integers(db,"SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_erasure_receipts'") == [1]
        let needsWork = hasReceipts ? """
            AND (NOT EXISTS(SELECT 1 FROM retrace_audio_erasure_receipts r WHERE r.interval_id=i.id AND r.part='native')
              OR EXISTS(SELECT 1 FROM retrace_audio_erasure_delivery d WHERE d.id=i.id AND d.peer IS NOT NULL AND d.remote_received=0))
            """ : ""
        let ids = try PipelineSQL.query(db, """
            SELECT id FROM retrace_audio_privacy_interval i WHERE (state='held' AND media_ready=0) OR (state='deleted_interval' \(needsWork))
            ORDER BY (id>?) DESC,id LIMIT 1
            """, [.text(cursor?.uuidString ?? "")]) { String(cString: sqlite3_column_text($0,0)) }
        guard let text = ids.first, let id = UUID(uuidString: text) else { return nil }
        return try audioPrivacyProgress(id:id)
    }

    public func audioPrivacyProgress(id: UUID) throws -> AudioPrivacyProgress {
        guard let db = getConnection(), let interval = try AudioPrivacySQL.get(db, id: id) else {
            throw AudioPrivacyIntervalError.unavailable
        }
        let value = PipelineSQL.Value.text(id.uuidString)
        let filesInstalled = try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_erasure_files'") == [1]
        let unresolved = filesInstalled ? " AND NOT EXISTS(SELECT 1 FROM retrace_audio_erasure_files f WHERE f.path=p.path AND f.interval_id=p.interval_id AND f.stage='retired')" : ""
        let paths = try PipelineSQL.integers(db, "SELECT count(*) FROM retrace_audio_privacy_media p WHERE p.interval_id=?" + unresolved, [value])
        let installed = try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE type='table' AND name='retrace_audio_erasure_delivery'") == [1]
        let row: (Bool, Bool, String?)? = installed ? try PipelineSQL.query(db, """
            SELECT transcript_pages_clean,remote_received,peer FROM retrace_audio_erasure_delivery WHERE id=?
            """, [value]) { row in
                (sqlite3_column_int(row, 0) == 1, sqlite3_column_int(row, 1) == 1,
                 sqlite3_column_text(row, 2).map { String(cString: $0) })
            }.first : nil
        let hasReceipts = try PipelineSQL.integers(db,"SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_erasure_receipts'") == [1]
        let parts = hasReceipts ? try PipelineSQL.query(db,"SELECT part FROM retrace_audio_erasure_receipts WHERE interval_id=?", [value]) {
            String(cString: sqlite3_column_text($0,0))
        } : []
        return AudioPrivacyProgress(interval: interval, transcriptPagesClean: row?.0 ?? false,
            remoteReceived: row?.1 == true && parts.contains("remote"), remotePeer: row?.2, remainingMediaPaths: Int(paths.first ?? 0),
            verifiedLocalParts: Set(parts.compactMap(AudioErasureLocalPart.init(rawValue:))), localCleanupComplete: parts.contains("native"))
    }

    /// An endpoint identity is recorded only on this explicit confirmation. A replacement Mac cannot acknowledge it.
    public func confirmAudioErasure(id: UUID, peer: String?) throws -> AudioPrivacyProgress {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        try AudioPrivacySQL.transaction(db) {
            guard let interval = try AudioPrivacySQL.get(db, id: id), interval.state != .cancelled else {
                throw AudioPrivacyIntervalError.conflict
            }
            try PipelineSQL.execute(db, """
                CREATE TABLE IF NOT EXISTS retrace_audio_erasure_delivery(
                  id TEXT PRIMARY KEY REFERENCES retrace_audio_privacy_interval(id), peer TEXT,
                  transcript_pages_clean INTEGER NOT NULL DEFAULT 0, compacted INTEGER NOT NULL DEFAULT 0, remote_received INTEGER NOT NULL DEFAULT 0
                ) WITHOUT ROWID
                """)
            try AudioPrivacySQL.installErasureProofs(db)
            let key = PipelineSQL.Value.text(id.uuidString)
            if let peer {
                try PipelineSQL.execute(db, "INSERT OR IGNORE INTO retrace_audio_erasure_delivery(id,peer) VALUES(?,?)", [key, .text(peer)])
            } else {
                try PipelineSQL.execute(db, "INSERT OR IGNORE INTO retrace_audio_erasure_delivery(id) VALUES(?)", [key])
            }
            try PipelineSQL.execute(db, "UPDATE retrace_audio_privacy_interval SET state='deleted_interval' WHERE id=? AND state='held'", [key])
        }
        return try audioPrivacyProgress(id: id)
    }

    public func noteRemoteErasure(id: UUID, peer: String, receipt: AudioErasureRemoteReceipt) throws {
        guard let db = getConnection(), receipt.verified else { throw AudioPrivacyIntervalError.unavailable }
        try AudioPrivacySQL.transaction(db) {
            let key = PipelineSQL.Value.text(id.uuidString)
            try PipelineSQL.execute(db, """
                UPDATE retrace_audio_erasure_delivery SET remote_received=1 WHERE id=? AND peer=?
                    AND EXISTS(SELECT 1 FROM retrace_audio_privacy_interval i WHERE i.id=? AND i.state='deleted_interval')
                """, [key, .text(peer), key])
            guard sqlite3_changes(db) == 1 else { throw AudioPrivacyIntervalError.conflict }
            try PipelineSQL.execute(db,"INSERT OR REPLACE INTO retrace_audio_erasure_receipts VALUES(?,'remote',?,?,?,?,?,?)",
                [key,.text(receipt.commandSHA256),.text(receipt.replySHA256),.integer(Int64(receipt.busy)),.integer(Int64(receipt.log)),
                 .integer(Int64(receipt.checkpointed)),.integer(receipt.walBytes)])
        }
    }

    public func noteLocalErasurePart(_ part: AudioErasureLocalPart, id: UUID, check: String) throws {
        guard let db = getConnection(), let interval = try AudioPrivacySQL.get(db,id: id), interval.state == .deletedInterval,
              !check.isEmpty, check.utf8.count <= 4_096 else { throw AudioPrivacyIntervalError.conflict }
        let digest = Self.erasureDigest(id.uuidString + "|" + part.rawValue + "|" + check)
        try PipelineSQL.execute(db,"INSERT OR REPLACE INTO retrace_audio_erasure_receipts(interval_id,part,sha) VALUES(?,?,?)",
                                [.text(id.uuidString),.text(part.rawValue),.text(digest)])
    }

    /// Commit only after every independently owned store has supplied its receipt, then verify that
    /// the final transaction itself checkpointed. A restart rechecks truncation before exposure.
    public func finishLocalAudioErasure(id: UUID) throws -> AudioPrivacyProgress {
        let progress = try audioPrivacyProgress(id: id)
        guard let db = getConnection(), progress.interval.state == .deletedInterval, progress.interval.mediaCoverageReady,
              progress.transcriptPagesClean, progress.remainingMediaPaths == 0,
              progress.verifiedLocalParts.count == AudioErasureLocalPart.allCases.count else { throw AudioPrivacyIntervalError.conflict }
        let parts = try PipelineSQL.query(db,"SELECT part||'='||sha FROM retrace_audio_erasure_receipts WHERE interval_id=? AND part NOT IN ('native','remote') ORDER BY part",
            [.text(id.uuidString)]) { String(cString: sqlite3_column_text($0,0)) }
        let digest = Self.erasureDigest(parts.joined(separator:"|"))
        let check = try Self.verifyMainWALTruncation(db)
        try PipelineSQL.execute(db,"INSERT OR REPLACE INTO retrace_audio_erasure_receipts VALUES(?,'native',?,NULL,?,?,?,0)",
            [.text(id.uuidString),.text(digest),.integer(check.busy),.integer(check.log),.integer(check.checkpointed)])
        do { try Self.verifyMainWALTruncation(db) } catch {
            try PipelineSQL.execute(db,"DELETE FROM retrace_audio_erasure_receipts WHERE interval_id=? AND part='native'",[.text(id.uuidString)])
            throw error
        }
        return try audioPrivacyProgress(id:id)
    }

    private static func erasureDigest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format:"%02x",$0) }.joined()
    }

    /// Independently retire only rows whose complete native time interval is contained. A straddling
    /// row has no safe word boundary in the legacy schema; it stays fenced for media reconciliation.
    public func retireConfirmedAudioText(id: UUID) throws -> AudioPrivacyProgress {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        let progress = try audioPrivacyProgress(id: id)
        guard progress.interval.state == .deletedInterval, progress.interval.mediaCoverageReady else { throw AudioPrivacyIntervalError.conflict }
        guard !progress.transcriptPagesClean else { return progress }
        guard try PipelineSQL.integers(db, "PRAGMA main.secure_delete=ON") == [1] else { throw AudioPrivacyIntervalError.unavailable }
        let key = PipelineSQL.Value.text(id.uuidString)
        let removed = try AudioPrivacySQL.transaction(db) {
            guard try PipelineSQL.integers(db, "SELECT count(*) FROM retrace_audio_erasure_delivery WHERE id=?", [key]) == [1] else {
                throw AudioPrivacyIntervalError.conflict
            }
            try PipelineSQL.execute(db, "INSERT INTO audio_captures_fts(audio_captures_fts,rank) VALUES('secure-delete',1)")
            guard try PipelineSQL.integers(db, "SELECT v FROM audio_captures_fts_config WHERE k='secure-delete'") == [1] else {
                throw AudioPrivacyIntervalError.unavailable
            }
            let ids = try PipelineSQL.integers(db, """
                SELECT a.id FROM retrace_audio_privacy_interval i JOIN audio_captures a ON a.start_time>=i.start_ms AND a.start_time<i.end_ms
                WHERE i.id=? AND i.state='deleted_interval' AND \(AudioPrivacySQL.provenRow("a", interval:"i.id"))
                  AND NOT EXISTS(SELECT 1 FROM retrace_audio_privacy_interval h WHERE h.state='held' AND
                      (h.media_ready=0 OR \(AudioPrivacySQL.overlap(row:"a",start:"h.start_ms",end:"h.end_ms")) OR
                       EXISTS(SELECT 1 FROM retrace_audio_privacy_media m WHERE m.interval_id=h.id AND m.path IN (a.audio_path,a.batch_audio_path))))
                ORDER BY a.start_time,a.id LIMIT 64
                """, [key])
            guard !ids.isEmpty else { return 0 }
            // The normal trigger protects even legacy DELETE statements throughout reversible holds.
            // BEGIN IMMEDIATE owns the writer while this exact, confirmed subset is removed. Failure
            // rolls back the rows, FTS postings and trigger definition in the same transaction.
            try PipelineSQL.execute(db, "DROP TRIGGER retrace_audio_privacy_delete")
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            try PipelineSQL.execute(db, "DELETE FROM audio_captures WHERE id IN (\(placeholders))", ids.map(PipelineSQL.Value.integer))
            guard sqlite3_changes(db) == ids.count else { throw AudioPrivacyIntervalError.conflict }
            try PipelineSQL.execute(db, """
                CREATE TRIGGER retrace_audio_privacy_delete BEFORE DELETE ON audio_captures WHEN \(AudioPrivacySQL.blocked("OLD"))
                BEGIN SELECT RAISE(ABORT,'Audio privacy interval'); END
                """)
            return ids.count
        }
        if removed == 64 { return try audioPrivacyProgress(id: id) }
        let compacted = try PipelineSQL.integers(db,"SELECT compacted FROM retrace_audio_erasure_delivery WHERE id=?",[key]) == [1]
        if removed > 0 || !compacted {
            try PipelineSQL.execute(db, "INSERT INTO audio_captures_fts(audio_captures_fts) VALUES('optimize')")
            try PipelineSQL.execute(db, "INSERT INTO audio_captures_fts(audio_captures_fts,rank) VALUES('integrity-check',1)")
            try PipelineSQL.execute(db, "UPDATE retrace_audio_erasure_delivery SET compacted=1 WHERE id=?", [key])
        }
        try Self.verifyMainWALTruncation(db)
        // Never mark the FTS store clean while a straddling/unknown text row remains.
        let unsettled = try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM audio_captures a, retrace_audio_privacy_interval i
                WHERE i.id=? AND \(AudioPrivacySQL.overlap(row: "a", start: "i.start_ms", end: "i.end_ms")))
            """, [key])
        if unsettled == [0] {
            try PipelineSQL.execute(db, "UPDATE retrace_audio_erasure_delivery SET transcript_pages_clean=1 WHERE id=?", [key])
            do { try Self.verifyMainWALTruncation(db) }
            catch {
                try PipelineSQL.execute(db,"UPDATE retrace_audio_erasure_delivery SET transcript_pages_clean=0 WHERE id=?", [key])
                throw error
            }
        }
        return try audioPrivacyProgress(id: id)
    }
}

extension DatabaseManager {
    public func requireAudioPrivacyAccess(to manifest: AudioMediaManifest) throws {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try AudioPrivacySQL.installed(db) else { return }
        if let timing=manifest.privacySampleMap,
           try PipelineSQL.integers(db,"SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_privacy_clock'")==[1] {
            let cuts=try PipelineSQL.integers(db,"""
                SELECT c.nanos FROM retrace_audio_privacy_clock c JOIN retrace_audio_privacy_interval i ON i.id=c.id
                  WHERE c.boot=? AND i.state IN ('held','deleted_interval')
                """,[.text(timing.boot.uuidString)])
            for end in cuts {
                guard end>=300_000_000_000,
                      let selected=timing.frames(in:UInt64(end-300_000_000_000)..<UInt64(end),boot:timing.boot,frameCount:manifest.frameCount),
                      selected.isEmpty else { throw AudioPrivacyIntervalError.conflict }
            }
        }
        let active = try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM retrace_audio_privacy_interval i
            WHERE i.state IN ('held','deleted_interval') AND (i.media_ready=0 OR EXISTS(
              SELECT 1 FROM retrace_audio_privacy_media p WHERE p.interval_id=i.id AND p.path=?)))
            """, [.text(manifest.relativePath)])
        guard active == [0] else { throw AudioPrivacyIntervalError.conflict }
        let filesInstalled = try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_erasure_files'") == [1]
        let exempt = filesInstalled ? """
            AND NOT EXISTS(SELECT 1 FROM retrace_audio_erasure_files f WHERE f.interval_id=i.id AND f.replacement_path=?
                AND f.replacement_id=? AND f.stage IN ('published','retired'))
            """ : ""
        for mapping in manifest.sourceRanges {
            let clock = mapping.source
            guard clock.isValid else { throw AudioPrivacyIntervalError.unavailable }
            let lower = clock.approximateOrigin.timeIntervalSince1970 + Double(clock.startSample) / Double(clock.sampleRate)
            let upper = clock.approximateOrigin.timeIntervalSince1970 + Double(clock.startSample + clock.sampleCount) / Double(clock.sampleRate)
            var parameters: [PipelineSQL.Value] = [.real((upper * 1_000).rounded(.up)), .real((lower * 1_000).rounded(.down))]
            if filesInstalled { parameters += [.text(manifest.relativePath), .text(manifest.id.uuidString)] }
            let hits = try PipelineSQL.integers(db, "SELECT EXISTS(SELECT 1 FROM retrace_audio_privacy_interval i WHERE i.state IN ('held','deleted_interval') AND i.start_ms<? AND i.end_ms>? " + exempt + ")", parameters)
            guard hits == [0] else { throw AudioPrivacyIntervalError.conflict }
        }
    }

    public func requireAudioPrivacyAccess(from start: TimeInterval, to end: TimeInterval) throws {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try AudioPrivacySQL.installed(db) else { return }
        guard start.isFinite, end.isFinite, end >= start else { throw AudioPrivacyIntervalError.unavailable }
        let hits = try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM retrace_audio_privacy_interval
              WHERE state IN ('held','deleted_interval') AND start_ms<? AND end_ms>?)
            """, [.real(max((end * 1_000).rounded(.up),(start * 1_000).rounded(.down) + 1)), .real((start * 1_000).rounded(.down))])
        guard hits == [0] else { throw AudioPrivacyIntervalError.conflict }
    }
}

extension DatabaseManager {
    /// One indexed read for a whole marker page. Empty on recording stores which have never received a hold.
    public func audioPrivacyIntervals(from lower: Date, to upper: Date) throws -> [DateInterval] {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try AudioPrivacySQL.installed(db) else { return [] }
        let windows = try PipelineSQL.query(db, """
            SELECT start_ms,end_ms FROM retrace_audio_privacy_interval WHERE state IN ('held','deleted_interval')
                AND start_ms<=? AND end_ms>? ORDER BY start_ms LIMIT 513
            """, [.real((upper.timeIntervalSince1970 * 1_000).rounded(.up)),
                  .real((lower.timeIntervalSince1970 * 1_000).rounded(.down))]) { row in
            DateInterval(start: Date(timeIntervalSince1970: Double(sqlite3_column_int64(row, 0)) / 1_000),
                         end: Date(timeIntervalSince1970: Double(sqlite3_column_int64(row, 1)) / 1_000))
        }
        guard windows.count <= 512 else { throw AudioPrivacyIntervalError.unavailable }
        return windows
    }
}
