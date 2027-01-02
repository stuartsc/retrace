import Foundation
import Shared
import SQLCipher

extension RecoveryRecording {
    func matchesStagedOriginal(_ original: AudioMediaManifest) -> Bool {
        guard isValid, !sourceMappingIncomplete, original.relativePath == relativePath,
              original.sha256 == sha256, original.source == source, original.frameCount == frameCount,
              original.sampleRate == 16_000, original.sourceRanges == sourceRanges,
              original.privacySampleMap == privacySampleMap, original.originalZeroCoverage == originalZeroCoverage
        else { return false }
        return isRegisteredAAC ? !original.hasRecoveryPCMOrigin : original.hasRecoveryPCMOrigin
    }
}

public struct AudioPrivacyPlaybackSpan: Sendable, Equatable {
    public let rowID: Int64
    public let path: String
    public let digest: String
    public let frames: Int64
    /// 16 kHz offsets within the verified replacement. A raw row covers
    /// the full file, while each later sentence owns only its saved span.
    public let playbackFrames: Range<Int64>
}

public struct AudioPrivacyMediaWork: Sendable {
    public let original: String
    public let newID: UUID
    public let stage: String
}

extension DatabaseManager {
    public func privacyMediaClock(_ id: UUID) throws -> AudioPrivacyInstant? {
        guard let db = getConnection(),
              try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_privacy_clock'") == [1],
              let interval = try AudioPrivacySQL.get(db,id: id), interval.state == .deletedInterval else { return nil }
        return try PipelineSQL.query(db, "SELECT boot,nanos FROM retrace_audio_privacy_clock WHERE id=?", [.text(id.uuidString)]) { stmt in
            guard let boot = UUID(uuidString: String(cString: sqlite3_column_text(stmt,0))),
                  let nanos = UInt64(exactly: sqlite3_column_int64(stmt,1)), nanos >= 300_000_000_000 else { throw AudioPrivacyIntervalError.conflict }
            return AudioPrivacyInstant(boot: boot, nanos: nanos, date: interval.clickedAt)
        }.first
    }

    public func pendingPrivacyMedia(_ id: UUID, after: String?, limit: Int = 16) throws -> [AudioPrivacyMediaWork] {
        guard let db = getConnection(), let interval = try AudioPrivacySQL.get(db,id: id),
              interval.state == .deletedInterval, interval.mediaCoverageReady, (1...64).contains(limit) else { throw AudioPrivacyIntervalError.conflict }
        return try AudioPrivacySQL.transaction(db) {
            try Self.ensureMediaWorkTable(db)
            let keys = try PipelineSQL.query(db, """
                SELECT p.path FROM retrace_audio_privacy_media p LEFT JOIN retrace_audio_erasure_files f
                ON f.interval_id=p.interval_id AND f.path=p.path
                WHERE p.interval_id=? AND p.path>? AND coalesce(f.stage,'reserved')!='retired' ORDER BY p.path LIMIT ?
                """, [.text(id.uuidString),.text(after ?? ""),.integer(Int64(limit))]) { String(cString: sqlite3_column_text($0,0)) }
            return try keys.map { try Self.mediaWork(db, id: id, path: $0) }
        }
    }

    private static func ensureMediaWorkTable(_ db: OpaquePointer) throws {
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS retrace_audio_erasure_files(interval_id TEXT NOT NULL,path TEXT NOT NULL,new_id TEXT NOT NULL,
            stage TEXT NOT NULL DEFAULT 'reserved',original_sha TEXT,replacement_path TEXT,replacement_id TEXT,
            PRIMARY KEY(interval_id,path)) WITHOUT ROWID
            """)
    }

    static func mediaWork(_ db: OpaquePointer, id: UUID, path: String) throws -> AudioPrivacyMediaWork {
        let keys: [PipelineSQL.Value] = [.text(id.uuidString),.text(path)]
        try PipelineSQL.execute(db, "INSERT OR IGNORE INTO retrace_audio_erasure_files(interval_id,path,new_id) VALUES(?,?,?)",
                                keys + [.text(UUID().uuidString)])
        guard let work = try PipelineSQL.query(db, "SELECT new_id,stage FROM retrace_audio_erasure_files WHERE interval_id=? AND path=?", keys, map: { row in
            guard let uuid = UUID(uuidString: String(cString: sqlite3_column_text(row,0))) else { throw AudioPrivacyIntervalError.conflict }
            return AudioPrivacyMediaWork(original: path,newID: uuid,stage: String(cString: sqlite3_column_text(row,1)))
        }).first else { throw AudioPrivacyIntervalError.conflict }
        return work
    }

    /// An interrupted new capture can precede its native raw row. Enrol its private, content-verified
    /// source in the confirmed interval before publishing any surviving bytes to the archive.
    public func reserveStagedBlankErasure(_ id: UUID, captureID: UUID, original: AudioMediaManifest) async throws -> AudioPrivacyMediaWork {
        guard let proof = original.originalZeroCoverage,
              proof.covers(track: original.source, frames: original.frameCount, ranges: original.sourceRanges) else {
            throw AudioPrivacyIntervalError.conflict
        }
        return try await reserveStagedErasure(id, identity: captureID.uuidString, original: original, originalMissing: false)
    }

    /// Bind the verified AAC or recovery WAV and its clocks to this exact cut.
    /// A missing original needs a retirement claim or completed retirement.
    public func reserveStagedRecoveryErasure(_ id: UUID, recording: RecoveryRecording, original: AudioMediaManifest,
                                             originalMissing: Bool) async throws -> AudioPrivacyMediaWork {
        guard recording.matchesStagedOriginal(original) else { throw AudioPrivacyIntervalError.conflict }
        let commitment = recording.commitment
        try CompanionBounds.digest(commitment)
        return try await reserveStagedErasure(id, identity: recording.id.uuidString + ":" + commitment,
                                               original: original, originalMissing: originalMissing)
    }

    private func reserveStagedErasure(_ id: UUID, identity: String, original: AudioMediaManifest,
                                      originalMissing: Bool) async throws -> AudioPrivacyMediaWork {
        let store = try await activityStoreID()
        guard let db = getConnection(), original.nativeStoreID == store,
              let timing = original.privacySampleMap, let click = try privacyMediaClock(id),
              let cut = timing.frames(in: (click.nanos - 300_000_000_000)..<click.nanos, boot: click.boot, frameCount: original.frameCount), !cut.isEmpty,
              try AudioPrivacySQL.get(db,id: id)?.mediaCoverageReady == true else { throw AudioPrivacyIntervalError.conflict }
        try CompanionBounds.digest(original.sha256)
        return try AudioPrivacySQL.transaction(db) {
            let keys: [PipelineSQL.Value] = [.text(id.uuidString),.text(original.relativePath)]
            let binding = keys + [.text(identity), .text(original.sha256)]
            if originalMissing {
                let hasClaims = try PipelineSQL.integers(db, """
                    SELECT count(*) FROM sqlite_schema WHERE name='retrace_staged_recovery_retirement'
                    """) == [1]
                let claim = hasClaims ? """
                    OR (f.stage IN ('reserved','published') AND (f.stage='reserved' OR f.original_sha=s.sha)
                        AND EXISTS(SELECT 1 FROM retrace_staged_recovery_retirement r
                            WHERE r.interval_id=s.interval_id AND r.path=s.path AND r.capture_id=s.capture_id
                              AND r.sha=s.sha AND r.new_id=f.new_id))
                    """ : ""
                guard try PipelineSQL.integers(db, """
                    SELECT count(*) FROM sqlite_schema WHERE name IN ('retrace_erasure_staged_blank','retrace_audio_erasure_files')
                    """) == [2], let work = try PipelineSQL.query(db, """
                    SELECT f.new_id,f.stage FROM retrace_erasure_staged_blank s JOIN retrace_audio_erasure_files f
                      ON s.interval_id=f.interval_id AND s.path=f.path
                    WHERE s.interval_id=? AND s.path=? AND s.capture_id=? AND s.sha=?
                      AND ((f.original_sha=s.sha AND f.stage='retired') \(claim))
                    """, binding, map: { row in
                        guard let value = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) else {
                            throw AudioPrivacyIntervalError.conflict
                        }
                        return AudioPrivacyMediaWork(original: original.relativePath, newID: value,
                                                     stage: String(cString: sqlite3_column_text(row, 1)))
                    }).first else { throw AudioPrivacyIntervalError.conflict }
                return work
            }
            try Self.ensureMediaWorkTable(db)
            // Keep the historical table name so existing staged AAC work remains resumable.
            try PipelineSQL.execute(db, """
                CREATE TABLE IF NOT EXISTS retrace_erasure_staged_blank(interval_id TEXT NOT NULL,path TEXT NOT NULL,capture_id TEXT NOT NULL,
                  sha TEXT NOT NULL,PRIMARY KEY(interval_id,path),UNIQUE(interval_id,capture_id)) WITHOUT ROWID
                """)
            try PipelineSQL.execute(db,"INSERT OR IGNORE INTO retrace_erasure_staged_blank VALUES(?,?,?,?)",binding)
            guard try PipelineSQL.integers(db,"SELECT count(*) FROM retrace_erasure_staged_blank WHERE interval_id=? AND path=? AND capture_id=? AND sha=?",binding)==[1] else {
                throw AudioPrivacyIntervalError.conflict
            }
            try PipelineSQL.execute(db,"INSERT OR IGNORE INTO retrace_audio_privacy_media(interval_id,path) VALUES(?,?)",keys)
            if sqlite3_changes(db) == 1 {
                // Discovery after an older attempt invalidates receipts that depended on the smaller inventory.
                try PipelineSQL.execute(db,"DELETE FROM retrace_audio_erasure_receipts WHERE interval_id=?",[keys[0]])
                try PipelineSQL.execute(db,"UPDATE retrace_audio_erasure_delivery SET transcript_pages_clean=0,compacted=0,remote_received=0 WHERE id=?",[keys[0]])
            }
            let work = try Self.mediaWork(db,id:id,path:original.relativePath)
            if work.stage != "reserved" {
                guard try PipelineSQL.integers(db,"SELECT count(*) FROM retrace_audio_erasure_files WHERE interval_id=? AND path=? AND original_sha=?",
                                               keys + [.text(original.sha256)]) == [1] else { throw AudioPrivacyIntervalError.conflict }
            }
            return work
        }
    }

    public func publishPrivacyMapping(_ id: UUID, work: AudioPrivacyMediaWork, original: AudioMediaManifest,
                                      replacement: AudioMediaManifest?) throws {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        try AudioPrivacySQL.transaction(db) { try writePrivacyMapping(id, work: work, original: original, replacement: replacement, db: db) }
    }

    func writePrivacyMapping(_ id: UUID, work: AudioPrivacyMediaWork, original: AudioMediaManifest, replacement: AudioMediaManifest?, db: OpaquePointer) throws {
        guard let interval = try AudioPrivacySQL.get(db,id: id), interval.state == .deletedInterval,
              original.relativePath == work.original, replacement.map({ $0.id == work.newID && $0.nativeStoreID == original.nativeStoreID && $0.source == original.source }) ?? true
        else { throw AudioPrivacyIntervalError.conflict }
        let result = replacement.map { [$0.relativePath, $0.id.uuidString] } ?? ["",""]
        guard let click = try privacyMediaClock(id), let timing = original.privacySampleMap,
              let cut = timing.frames(in: (click.nanos - 300_000_000_000)..<click.nanos, boot: click.boot,
                                     frameCount: original.frameCount), !cut.isEmpty else { throw AudioPrivacyIntervalError.conflict }
        try recordErasedSamples(id: id, original: original, click: click, cut: cut, db: db)
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS retrace_audio_erasure_playback(row_id INTEGER PRIMARY KEY,interval_id TEXT NOT NULL,
            old_path TEXT NOT NULL,new_path TEXT NOT NULL,sha TEXT NOT NULL,frames INTEGER NOT NULL,
            UNIQUE(interval_id,old_path))
            """)
        let aacOrigin = try !original.hasRecoveryPCMOrigin &&
            (RegisteredAACPath.journalID(original.relativePath) != nil ||
                RecoveryReviewSources.isAACSuccessor(db, path: original.relativePath, source: original.source, digest: original.sha256))
        if let replacement, let clock = try privacyMediaClock(id), let packetMap = replacement.privacySampleMap,
           let first = packetMap.packets.first, let last = packetMap.packets.last {
            let (lowerMS, upperMS) = try AudioPrivacySQL.successorTimestamps(
                first: first, last: last, frames: replacement.frameCount, clock: clock)
            let prior = try PipelineSQL.integers(db, "SELECT row_id FROM retrace_audio_erasure_playback WHERE interval_id=? AND old_path=?",
                                                 [.text(id.uuidString),.text(original.relativePath)])
            let blank = replacement.originalZeroCoverage?.covers(track: replacement.source, frames: replacement.frameCount,
                ranges: replacement.sourceRanges) == true
            let rawID: Int64
            if let existing = prior.first {
                rawID = existing
            } else {
                try PipelineSQL.execute(db, """
                    INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcription_pass,pipeline_version,transcript_status,audio_variant,quality_flags)
                    VALUES('',?,?,?,?,1,?,?,'raw',nullif(?,''))
                    """,[.integer(lowerMS),.integer(upperMS),.text(original.source.rawValue),.text(replacement.relativePath),.integer(Int64(CURRENT_PIPELINE_VERSION)),
                         .text(blank ? "transcribed" : "pending"),.text(blank ? AudioPreparationMetadata.verifiedBlank : "")])
                rawID = sqlite3_last_insert_rowid(db)
                try PipelineSQL.execute(db,"INSERT INTO retrace_audio_erasure_playback VALUES(?,?,?,?,?,?)",
                                        [.integer(rawID),.text(id.uuidString),.text(original.relativePath),.text(replacement.relativePath),
                                         .text(replacement.sha256),.integer(replacement.frameCount)])
            }
            guard replacement.hasRecoveryPCMOrigin == original.hasRecoveryPCMOrigin else {
                throw AudioPrivacyIntervalError.conflict
            }
            if replacement.hasRecoveryPCMOrigin || (aacOrigin && !blank) {
                let folder = (original.relativePath as NSString).deletingLastPathComponent
                let expected = folder + "/" + replacement.id.uuidString.lowercased() + ".m4a"
                guard replacement.relativePath == expected, RecoveryReviewSources.isSuccessorPath(expected),
                      replacement.sampleRate == 16_000, (1...1_920_000).contains(replacement.frameCount),
                      (try? CompanionBounds.digest(replacement.sha256)) != nil,
                      try PipelineSQL.integers(db, """
                        SELECT EXISTS(SELECT 1 FROM main.retrace_audio_erasure_playback
                            WHERE row_id=? AND interval_id=? AND old_path=? AND new_path=? AND sha=? AND frames=?)
                        """, [.integer(rawID), .text(id.uuidString), .text(original.relativePath),
                              .text(expected), .text(replacement.sha256), .integer(replacement.frameCount)]) == [1] else {
                    throw AudioPrivacyIntervalError.conflict
                }
                guard try RecallSQL.nativeStore(db) == original.nativeStoreID else {
                    throw AudioPrivacyIntervalError.conflict
                }
                try RecoveryReviewSources.record(db, path: expected, rawID: rawID, start: lowerMS,
                    source: replacement.source, digest: replacement.sha256,
                    origin: replacement.hasRecoveryPCMOrigin ? .recoveryWave : .aac)
            }
        }
        try PipelineSQL.execute(db, """
        UPDATE retrace_audio_erasure_files SET stage='published',original_sha=?,replacement_path=?,replacement_id=?
        WHERE interval_id=? AND path=? AND new_id=? AND stage IN ('reserved','published')
        AND (original_sha IS NULL OR (original_sha=? AND replacement_path=? AND replacement_id=?))
        """, [.text(original.sha256),.text(result[0]),.text(result[1]),.text(id.uuidString),.text(work.original),
              .text(work.newID.uuidString),.text(original.sha256),.text(result[0]),.text(result[1])])
        guard sqlite3_changes(db)==1 else { throw AudioPrivacyIntervalError.conflict }
        if original.hasRecoveryPCMOrigin { try RecoveryReviewSources.retire(db, path: original.relativePath) }
    }

    /// File removal holds BEGIN IMMEDIATE. The unlink callback verifies the old inode and bytes. Retrying
    /// an interrupted unlink is safe only after a verified mapping was durably published.
    public func retirePrivacyMedia(_ id: UUID, work: AudioPrivacyMediaWork, original: AudioMediaManifest,
                                  remove: @Sendable () throws -> Void) throws {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        try AudioPrivacySQL.transaction(db) { try retireMappedRecording(id, work: work, original: original, db: db, remove: remove) }
    }

    func retireMappedRecording(_ id: UUID, work: AudioPrivacyMediaWork, original: AudioMediaManifest, unionCoversAll: Bool = false,
                               verifyOnly: Bool = false, db: OpaquePointer, remove: @Sendable () throws -> Void) throws {
        let key = PipelineSQL.Value.text(id.uuidString), path = PipelineSQL.Value.text(work.original)
        let owned = try PipelineSQL.integers(db, """
            SELECT count(*) FROM retrace_audio_erasure_files f JOIN retrace_audio_privacy_interval i ON i.id=f.interval_id
            WHERE f.interval_id=? AND f.path=? AND f.new_id=? AND f.original_sha=? AND f.stage IN ('published','retired') AND i.state='deleted_interval'
            """, [key,path,.text(work.newID.uuidString),.text(original.sha256)])
        guard owned == [1] else { throw AudioPrivacyIntervalError.conflict }
        // A legacy sentence outside the purge can contain an independent user annotation or
        // an unmapped pre-cutoff seek. Retain the old inode until that reference is translated.
        let rowProved = AudioPrivacySQL.provenRow("a", interval: "i.id")
        let sharedHold = try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM retrace_audio_privacy_interval i WHERE i.id!=? AND i.state='held'
              AND (i.media_ready=0 OR EXISTS(SELECT 1 FROM retrace_audio_privacy_media m WHERE m.interval_id=i.id AND m.path=?)))
            """, [key, path])
        guard sharedHold == [0] else { throw AudioPrivacyIntervalError.conflict }
        var permittedStatus = """
            a.transcript_status='pending' OR (a.transcript_status='transcribed' AND a.quality_flags='verified_original_blank_v1' AND EXISTS(
                SELECT 1 FROM retrace_audio_erasure_playback v JOIN retrace_audio_erasure_files f ON f.interval_id=i.id
                AND f.path=v.new_path AND f.original_sha=v.sha WHERE v.row_id=a.id AND v.new_path=a.audio_path))
            """
        if try PipelineSQL.integers(db,"SELECT count(*) FROM sqlite_schema WHERE name='retrace_verified_blank'") == [1] {
            permittedStatus += """
             OR (a.transcript_status='transcribed' AND a.quality_flags='verified_original_blank_v1' AND EXISTS(
                SELECT 1 FROM retrace_verified_blank v JOIN retrace_audio_erasure_files f ON f.interval_id=i.id
                AND f.path=v.path AND f.original_sha=v.digest WHERE v.row_id=a.id AND v.path=a.audio_path))
            """
        }
        if AudioRecoveryPath.isRecording(original.relativePath) || RegisteredAACPath.journalID(original.relativePath) != nil,
           try PipelineSQL.integers(db, """
            SELECT count(*) FROM sqlite_schema WHERE name IN ('retrace_recovery_recording','retrace_erasure_staged_blank')
            """) == [2] {
            permittedStatus += """
             OR (a.transcript_status='awaiting_media' AND EXISTS(
                SELECT 1 FROM retrace_recovery_recording r JOIN retrace_erasure_staged_blank s
                  ON s.capture_id=(r.id || ':' || r.commitment)
                JOIN retrace_audio_erasure_files f ON f.interval_id=s.interval_id AND f.path=s.path AND f.original_sha=s.sha
                WHERE r.raw_id=a.id AND s.interval_id=i.id AND s.path=a.audio_path))
            """
        }
        let rawEnvelope = """
            (a.batch_audio_path IS NULL AND a.text='' AND a.session_id IS NULL AND a.confidence IS NULL
             AND a.audio_variant='raw' AND a.transcription_pass=1 AND a.source=? AND (\(permittedStatus))
             AND EXISTS(SELECT 1 FROM retrace_audio_erasure_buckets b WHERE b.interval_id=i.id AND b.path=a.audio_path
                    AND (b.entire=1 OR \(unionCoversAll ? "1" : "0") OR EXISTS(SELECT 1 FROM retrace_audio_erasure_playback v WHERE v.interval_id=i.id AND v.old_path=b.path))))
            """
        let unknownOutside = try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM audio_captures a,retrace_audio_privacy_interval i WHERE i.id=?
                AND (a.audio_path=? OR a.batch_audio_path=?) AND NOT coalesce((\(rowProved) OR \(rawEnvelope)),0))
            """,[key,path,path,.text(original.source.rawValue)])
        guard unknownOutside == [0] else { throw AudioPrivacyIntervalError.conflict }
        // A raw capture envelope with no words, user changes or independent reference now has
        // a verified successor row. Retire the obsolete envelope in the same transaction.
        let envelopes = try PipelineSQL.integers(db, """
            SELECT a.id FROM audio_captures a,retrace_audio_privacy_interval i WHERE i.id=? AND a.audio_path=? AND \(rawEnvelope) LIMIT 65
            """,[key,path,.text(original.source.rawValue)])
        guard envelopes.count <= 64 else { throw AudioPrivacyIntervalError.conflict }
        if verifyOnly { return }
        if !envelopes.isEmpty {
            try PipelineSQL.execute(db,"DROP TRIGGER retrace_audio_privacy_delete")
            let marks = envelopes.map { _ in "?" }.joined(separator: ",")
            try PipelineSQL.execute(db,"DELETE FROM audio_captures WHERE id IN (\(marks))",envelopes.map(PipelineSQL.Value.integer))
            try PipelineSQL.execute(db, """
                CREATE TRIGGER retrace_audio_privacy_delete BEFORE DELETE ON audio_captures WHEN \(AudioPrivacySQL.blocked("OLD"))
                BEGIN SELECT RAISE(ABORT,'Audio privacy interval'); END
                """)
        }
        try remove()
        try PipelineSQL.execute(db,"UPDATE retrace_audio_erasure_files SET stage='retired' WHERE interval_id=? AND path=?", [key,path])
    }
}


extension DatabaseManager {
    public func privacyPlaybackSpan(rowID: Int64, path: String) throws -> AudioPrivacyPlaybackSpan? {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_erasure_playback'") == [1] else { return nil }
        let sentences = try RecoveryReviewSources.installed(db) ? """
            UNION ALL
            SELECT r.sha, r.frames, m.start_time, a.start_time, a.end_time
            FROM audio_captures a
            JOIN retrace_recovery_review_sources m ON m.path=a.batch_audio_path AND m.source=a.source
            JOIN retrace_audio_erasure_playback r ON r.row_id=m.raw_id AND r.new_path=m.path AND r.sha=m.digest
            WHERE a.id=?1 AND a.audio_path=?2 AND a.batch_audio_path=?2 AND m.is_successor IN (1,2)
              AND a.id != r.row_id AND a.transcription_pass >= 1
            """ : ""
        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: """
            SELECT r.sha, r.frames, NULL, NULL, NULL
            FROM audio_captures a JOIN retrace_audio_erasure_playback r ON a.id=r.row_id AND a.audio_path=r.new_path
            WHERE a.id=?1 AND r.new_path=?2
            \(sentences)
            """)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_int64(stmt, 1, rowID) == SQLITE_OK,
              sqlite3_bind_text(stmt, 2, path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
        else { throw AudioPrivacyIntervalError.unavailable }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            let frames = sqlite3_column_int64(stmt, 1)
            guard frames > 0, let sha = sqlite3_column_text(stmt, 0) else { return nil }
            var range: Range<Int64> = 0..<frames
            if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
                let origin = sqlite3_column_int64(stmt, 2)
                guard let interval = AudioPrivacyPlaybackSpan.interval(origin: origin, start: sqlite3_column_int64(stmt, 3),
                    end: sqlite3_column_int64(stmt, 4), frames: frames) else { return nil }
                range = interval
            }
            return .init(rowID: rowID, path: path, digest: String(cString: sha), frames: frames, playbackFrames: range)
        default: throw AudioPrivacyIntervalError.unavailable
        }
    }
}

extension AudioPrivacySQL {
    /// Convert the verified sample edge to the raw row's saved civil bounds.
    /// The same calculation fences recognition after the database reopens.
    static func successorTimestamps(first: AudioPrivacySampleMap.Packet, last: AudioPrivacySampleMap.Packet,
                                    frames: Int64, clock: AudioPrivacyInstant) throws -> (Int64, Int64) {
        guard (1...1_920_000).contains(frames), first.frame == 0,
              (1...frames).contains(last.count), last.frame == frames - last.count,
              first.nanos <= UInt64(Int64.max), last.nanos <= UInt64(Int64.max) - UInt64(last.count) * 62_500,
              (300_000_000_000...UInt64(Int64.max)).contains(clock.nanos) else { throw AudioPrivacyIntervalError.conflict }
        let lower = first.nanos, upper = last.nanos + UInt64(last.count) * 62_500
        let cutoff = clock.nanos - 300_000_000_000
        guard upper <= cutoff || lower >= clock.nanos else { throw AudioPrivacyIntervalError.conflict }
        let time: (UInt64) -> Double = {
            clock.date.timeIntervalSince1970 + Double(Int64($0) - Int64(clock.nanos)) / 1_000_000_000
        }
        guard var lowerMS = Int64(exactly: (time(lower) * 1_000).rounded(.down)),
              var upperMS = Int64(exactly: (time(upper) * 1_000).rounded(.down)),
              let cutoffMS = Int64(exactly: ((clock.date.timeIntervalSince1970 - 300) * 1_000).rounded(.down)),
              let clickMS = Int64(exactly: (clock.date.timeIntervalSince1970 * 1_000).rounded(.up)) else {
            throw AudioPrivacyIntervalError.conflict
        }
        if upper <= cutoff { upperMS = min(upperMS, cutoffMS) }
        else { lowerMS = max(lowerMS, clickMS) }
        guard lowerMS < upperMS else { throw AudioPrivacyIntervalError.conflict }
        return (lowerMS, upperMS)
    }

    static func installErasureProofs(_ db: OpaquePointer) throws {
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS retrace_audio_erasure_buckets(interval_id TEXT NOT NULL,path TEXT NOT NULL,track TEXT NOT NULL,
                entire INTEGER NOT NULL,lower_ms INTEGER NOT NULL,upper_ms INTEGER NOT NULL,PRIMARY KEY(interval_id,path)) WITHOUT ROWID
            """)
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS retrace_audio_erasure_samples(interval_id TEXT NOT NULL,path TEXT NOT NULL,ordinal INTEGER NOT NULL,
                store TEXT NOT NULL,track TEXT NOT NULL,generation TEXT NOT NULL,continuity TEXT NOT NULL,origin REAL NOT NULL,
                rate INTEGER NOT NULL,lo INTEGER NOT NULL,hi INTEGER NOT NULL,PRIMARY KEY(interval_id,path,ordinal)) WITHOUT ROWID
            """)
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS retrace_audio_erasure_receipts(interval_id TEXT NOT NULL,part TEXT NOT NULL,sha TEXT NOT NULL,
                reply_sha TEXT,busy INTEGER,log INTEGER,checkpointed INTEGER,wal_bytes INTEGER,PRIMARY KEY(interval_id,part)) WITHOUT ROWID
            """)
    }

    /// A civil millisecond is only a lookup hint. Every media name must be bound to a checked H/W clock;
    /// both uncertain one-millisecond bins must fit strictly within its proven, clock-consistent cut.
    static func provenRow(_ a: String, interval: String) -> String {
        func covered(_ field: String) -> String {
            """
            (\(field) IS NULL OR EXISTS(SELECT 1 FROM retrace_audio_erasure_buckets p WHERE p.interval_id=\(interval)
              AND p.path=\(field) AND p.track=\(a).source AND \(a).start_time>=p.lower_ms AND \(a).end_time<p.upper_ms))
            """
        }
        return """
            (typeof(\(a).start_time)='integer' AND typeof(\(a).end_time)='integer' AND \(a).end_time>=\(a).start_time
             AND (\(a).audio_path IS NOT NULL OR \(a).batch_audio_path IS NOT NULL)
             AND \(covered(a+".audio_path")) AND \(covered(a+".batch_audio_path")))
            """
    }
}

extension DatabaseManager {
    func recordErasedSamples(id: UUID, original: AudioMediaManifest, click: AudioPrivacyInstant,
                                     cut: Range<Int64>, db: OpaquePointer) throws {
        guard let timing = original.privacySampleMap, let mapped = timing.retaining([cut]), let first = mapped.packets.first,
              let last = mapped.packets.last, let whole = timing.packets.first,
              click.nanos <= UInt64(Int64.max), last.nanos <= UInt64(Int64.max) - UInt64(last.count)*62_500 else {
            throw AudioPrivacyIntervalError.conflict
        }
        let toUTC: (UInt64) -> Double = { click.date.timeIntervalSince1970 + Double(Int64($0)-Int64(click.nanos))/1_000_000_000 }
        let sourceKey: [PipelineSQL.Value] = [.text(id.uuidString),.text(original.relativePath)]
        var consistent = true
        var next: Int64 = 0
        for (ordinal, mapping) in original.sourceRanges.enumerated() {
            let identity = mapping.source
            guard identity.isValid, identity.sampleRate == 16_000, mapping.batchStartSample == next,
                  identity.sampleCount <= original.frameCount-next else { throw AudioPrivacyIntervalError.conflict }
            next += identity.sampleCount
            let approximate = identity.approximateOrigin.timeIntervalSince1970 + Double(identity.startSample)/16_000
            let expected = toUTC(whole.nanos) + Double(mapping.batchStartSample)/16_000
            consistent = consistent && abs(approximate-expected) <= 0.001
            let lo = max(cut.lowerBound,mapping.batchStartSample), hi = min(cut.upperBound,next)
            if lo < hi {
                let firstSample = identity.startSample + (lo-mapping.batchStartSample)
                try PipelineSQL.execute(db,"INSERT OR IGNORE INTO retrace_audio_erasure_samples VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    sourceKey + [.integer(Int64(ordinal)),.text(original.nativeStoreID.uuidString),.text(original.source.rawValue),
                     .text(identity.recordingGeneration.uuidString),.text(identity.continuityID.uuidString),
                     .real(identity.approximateOrigin.timeIntervalSince1970),.integer(16_000),.integer(firstSample),.integer(firstSample+(hi-lo))])
            }
        }
        guard next == original.frameCount else { throw AudioPrivacyIntervalError.conflict }
        // A discontinuity, or a civil-clock step inconsistent with continuous capture, can never authorise
        // deleting timestamp-only sentences. Exact sample-linked media and edits can still be reconciled.
        for p in timing.packets {
            guard whole.nanos<=UInt64(Int64.max)-UInt64(p.frame)*62_500 else { throw AudioPrivacyIntervalError.conflict }
            let expected = whole.nanos + UInt64(p.frame)*62_500
            let drift = p.nanos >= expected ? p.nanos-expected : expected-p.nanos
            consistent = consistent && drift <= 1_000_000 && p.uncertainty <= 1_000_000
        }
        let lower = max(click.date.addingTimeInterval(-300).timeIntervalSince1970, toUTC(first.nanos))
        let upper = min(click.date.timeIntervalSince1970, toUTC(last.nanos + UInt64(last.count)*62_500))
        let lowerMS = consistent ? Int64((lower*1_000).rounded(.up))+2 : 1
        let upperMS = consistent ? Int64((upper*1_000).rounded(.down))-2 : 0
        try PipelineSQL.execute(db,"INSERT OR IGNORE INTO retrace_audio_erasure_buckets VALUES(?,?,?,?,?,?)",
            sourceKey + [.text(original.source.rawValue),.integer(cut.count == original.frameCount ? 1 : 0),.integer(lowerMS),.integer(upperMS)])
    }

    public func erasedSourceSamples(_ id: UUID, after: Int64 = 0, limit: Int = 128) throws -> [(Int64, NativeAudioSampleRange)] {
        guard let db = getConnection(), (1...256).contains(limit),
              let interval = try AudioPrivacySQL.get(db,id: id), interval.state == .deletedInterval else { throw AudioPrivacyIntervalError.conflict }
        return try PipelineSQL.query(db, """
            SELECT store,track,generation,continuity,origin,rate,lo,hi FROM retrace_audio_erasure_samples
            WHERE interval_id=? ORDER BY path,ordinal LIMIT ? OFFSET ?
            """,[.text(id.uuidString),.integer(Int64(limit)),.integer(after)]) { s in
            func uuid(_ n: Int32) throws -> UUID {
                guard let raw = sqlite3_column_text(s,n), let result = UUID(uuidString: String(cString: raw)) else { throw AudioPrivacyIntervalError.conflict }
                return result
            }
            guard let source = AudioSource(rawValue: String(cString: sqlite3_column_text(s,1))) else { throw AudioPrivacyIntervalError.conflict }
            let lo = sqlite3_column_int64(s,6), hi = sqlite3_column_int64(s,7)
            let range = LiveAudioSampleIdentity(recordingGeneration: try uuid(2),continuityID: try uuid(3),startSample: lo,sampleCount: hi-lo,
                sampleRate: Int(sqlite3_column_int64(s,5)),approximateOrigin: Date(timeIntervalSince1970: sqlite3_column_double(s,4)))
            guard range.isValid else { throw AudioPrivacyIntervalError.conflict }
            return NativeAudioSampleRange(nativeStoreID: try uuid(0),source: source,identity: range)
        }.enumerated().map { (after+Int64($0.offset)+1,$0.element) }
    }
}

extension DatabaseManager {
    public func compactErasedSourceSamples(_ id: UUID) throws -> [NativeAudioSampleRange] {
        var cursor: Int64=0, byClock: [String: [NativeAudioSampleRange]]=[:]
        while cursor<8192 {
            let page=try erasedSourceSamples(id,after:cursor,limit:256)
            for (_,range) in page {
                let s=range.identity
                let key=[range.nativeStoreID.uuidString,range.source.rawValue,s.recordingGeneration.uuidString,s.continuityID.uuidString].joined(separator:"|")
                byClock[key,default:[]].append(range)
            }
            if page.count<256 { break }
            cursor+=256
        }
        guard cursor<8192 else { throw AudioPrivacyIntervalError.unavailable }
        var result:[NativeAudioSampleRange]=[]
        for key in byClock.keys.sorted() {
            let ordered=(byClock[key] ?? []).sorted { $0.identity.startSample<$1.identity.startSample }
            for range in ordered {
                if let previous=result.last, previous.nativeStoreID==range.nativeStoreID,previous.source==range.source {
                    let a=previous.identity,b=range.identity, last=max(a.startSample+a.sampleCount,b.startSample+b.sampleCount)
                    if a.recordingGeneration==b.recordingGeneration,a.continuityID==b.continuityID,
                       b.startSample<=a.startSample+a.sampleCount,last-a.startSample<=960_000 {
                        result[result.count-1] = .init(nativeStoreID:range.nativeStoreID,source:range.source,
                            identity:.init(recordingGeneration:a.recordingGeneration,continuityID:a.continuityID,startSample:a.startSample,
                                           sampleCount:last-a.startSample,sampleRate:a.sampleRate,approximateOrigin:a.approximateOrigin))
                        continue
                    }
                }
                result.append(range)
            }
        }
        guard result.count<=512 else { throw AudioPrivacyIntervalError.unavailable }
        return result
    }
}

extension DatabaseManager {
    /// Keep a cheap boot-scoped envelope in the recording store. This lets the first-click inventory
    /// find samples even if a wall-clock correction put their legacy rows outside the displayed interval.
    public func registerAudioPrivacyClock(_ manifest: AudioMediaManifest) throws {
        guard let map=manifest.privacySampleMap else { return }
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        try AudioPrivacySQL.transaction(db) {
            try requireAudioPrivacyAccess(to: manifest)
            try AudioPrivacySQL.registerClock(db, map: map, frames: manifest.frameCount, path: manifest.relativePath, digest: manifest.sha256)
        }
    }
}

extension AudioPrivacySQL {
    static func requireAccessibleSamples(_ db: OpaquePointer, map: AudioPrivacySampleMap, frames: Int64) throws {
        guard try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_privacy_clock'") == [1] else { return }
        let cuts = try PipelineSQL.integers(db, """
            SELECT c.nanos FROM retrace_audio_privacy_clock c JOIN retrace_audio_privacy_interval i ON i.id=c.id
            WHERE c.boot=? AND i.state IN ('held','deleted_interval')
            """, [.text(map.boot.uuidString)])
        for end in cuts {
            guard end >= 300_000_000_000,
                  let samples = map.frames(in: UInt64(end-300_000_000_000)..<UInt64(end), boot: map.boot, frameCount: frames),
                  samples.isEmpty else { throw AudioPrivacyIntervalError.conflict }
        }
    }

    static func installRegisteredClockStorage(_ db: OpaquePointer) throws {
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS retrace_registered_audio_clock(path TEXT PRIMARY KEY,boot TEXT NOT NULL,
                lo INTEGER NOT NULL,hi INTEGER NOT NULL,sha TEXT NOT NULL) WITHOUT ROWID
            """)
        try PipelineSQL.execute(db, "CREATE INDEX IF NOT EXISTS retrace_audio_clock_lookup ON retrace_registered_audio_clock(boot,lo,hi)")
    }

    /// Called inside the native writer transaction that owns the recording or its verified media registration.
    static func registerClock(_ db: OpaquePointer, map: AudioPrivacySampleMap, frames: Int64, path: String, digest: String) throws {
        guard let first = map.packets.first, let last = map.packets.last,
              map.frames(in: 0..<UInt64.max, boot: map.boot, frameCount: frames) == 0..<frames,
              first.nanos >= first.uncertainty, last.nanos <= UInt64(Int64.max)-last.uncertainty-UInt64(last.count)*62_500 else {
            throw AudioPrivacyIntervalError.conflict
        }
        try installRegisteredClockStorage(db)
        let values: [PipelineSQL.Value] = [.text(path), .text(map.boot.uuidString), .integer(Int64(first.nanos-first.uncertainty)),
            .integer(Int64(last.nanos+last.uncertainty+UInt64(last.count)*62_500)), .text(digest)]
        try PipelineSQL.execute(db,"INSERT OR IGNORE INTO retrace_registered_audio_clock VALUES(?,?,?,?,?)", values)
        guard try PipelineSQL.integers(db, "SELECT count(*) FROM retrace_registered_audio_clock WHERE path=? AND boot=? AND lo=? AND hi=? AND sha=?", values) == [1] else {
            throw AudioPrivacyIntervalError.conflict
        }
    }
}

extension DatabaseManager {
    public func erasedWholeAudioObjects(_ id: UUID) throws -> [String] {
        guard let db=getConnection(),let interval=try AudioPrivacySQL.get(db,id:id),interval.state == .deletedInterval else { throw AudioPrivacyIntervalError.conflict }
        guard try PipelineSQL.integers(db,"SELECT count(*) FROM sqlite_schema WHERE name='retrace_audio_erasure_files'")==[1] else { return [] }
        let result=try PipelineSQL.query(db,"""
            SELECT DISTINCT f.original_sha FROM retrace_audio_erasure_files f JOIN retrace_audio_erasure_buckets b
              ON b.interval_id=f.interval_id AND b.path=f.path WHERE f.interval_id=? AND f.stage='retired' AND b.entire=1
              ORDER BY f.original_sha LIMIT 513
            """,[.text(id.uuidString)]) { String(cString:sqlite3_column_text($0,0)) }
        guard result.count<=512 else { throw AudioPrivacyIntervalError.conflict }
        return result
    }
}
