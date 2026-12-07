import Foundation
import Shared
import SQLCipher

/// Each receipt covers only its own sample cut. The original recording has one lossless successor for their union.
public struct StagedBlankPrivacyCuts: Equatable, Sendable {
    public struct Member: Equatable, Sendable {
        public let id: UUID
        public let click: AudioPrivacyInstant
        public let frames: Range<Int64>
    }
    public let members: [Member]
    public let removed: [Range<Int64>]
    public var removedFrames: Int64 { removed.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
}

extension DatabaseManager {
    public func stagedBlankPrivacyCuts(for id: UUID, original: AudioMediaManifest) throws -> StagedBlankPrivacyCuts {
        guard let db = getConnection(), let timing = original.privacySampleMap, let first = timing.packets.first, let last = timing.packets.last,
              timing.frames(in: 0..<UInt64.max, boot: timing.boot, frameCount: original.frameCount) == 0..<original.frameCount,
              last.nanos <= UInt64(Int64.max) - UInt64(last.count)*62_500 - last.uncertainty - 300_000_000_000,
              first.nanos >= first.uncertainty else { throw AudioPrivacyIntervalError.conflict }
        let lo = Int64(first.nanos - first.uncertainty)
        let latestClick = Int64(last.nanos + UInt64(last.count)*62_500 + last.uncertainty + 300_000_000_000)
        let ids = try PipelineSQL.query(db, """
            SELECT i.id FROM retrace_audio_privacy_interval i LEFT JOIN retrace_audio_privacy_clock c ON c.id=i.id
            WHERE i.state IN ('held','deleted_interval') AND ((c.boot=? AND c.nanos>? AND c.nanos<?)
                OR (coalesce(c.boot,'')!=? AND (i.media_ready=0 OR EXISTS(
                SELECT 1 FROM retrace_audio_privacy_media m WHERE m.interval_id=i.id AND m.path=?))))
            ORDER BY c.nanos,i.id LIMIT 65
            """, [.text(timing.boot.uuidString), .integer(lo), .integer(latestClick), .text(timing.boot.uuidString), .text(original.relativePath)]) {
                UUID(uuidString: String(cString: sqlite3_column_text($0, 0)))
            }
        guard ids.count <= 64 else { throw AudioPrivacyIntervalError.conflict }
        var members: [StagedBlankPrivacyCuts.Member] = []
        for rawID in ids {
            guard let other = rawID, let interval = try AudioPrivacySQL.get(db,id: other),
                  interval.mediaCoverageReady, interval.state == .deletedInterval, let clock = try privacyMediaClock(other),
                  let frames = timing.frames(in: (clock.nanos-300_000_000_000)..<clock.nanos, boot: clock.boot,
                                             frameCount: original.frameCount) else { throw AudioPrivacyIntervalError.conflict }
            if !frames.isEmpty { members.append(.init(id: other, click: clock, frames: frames)) }
        }
        guard members.contains(where: { $0.id == id }) else { throw AudioPrivacyIntervalError.conflict }
        var removed: [Range<Int64>] = []
        for cut in members.map(\.frames).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let prior = removed.last, prior.upperBound >= cut.lowerBound {
                removed[removed.count-1] = prior.lowerBound..<max(prior.upperBound, cut.upperBound)
            } else { removed.append(cut) }
        }
        return .init(members: members, removed: removed)
    }

    /// Only the private journal owner can retire a staged file. Another ordinary scan might also have discovered its public link.
    public func isPrivateStagedErasure(_ path: String) throws -> Bool {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        guard try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE name='retrace_erasure_staged_blank'") == [1] else { return false }
        return try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM retrace_erasure_staged_blank s JOIN retrace_audio_erasure_files f
              ON f.interval_id=s.interval_id AND f.path=s.path WHERE s.path=? AND f.stage!='retired')
            """, [.text(path)]) == [1]
    }

    /// Positive receipts and the only playable replacement share one transaction. No intermediate
    /// ALAC containing another confirmed interval is published. A new reversible hold aborts this transaction.
    public func publishStagedPrivacyCuts(_ cuts: StagedBlankPrivacyCuts, works: [AudioPrivacyMediaWork], original: AudioMediaManifest,
                                       replacement: AudioMediaManifest?) throws {
        guard let db = getConnection(), let first = cuts.members.first, let work = works.first,
              cuts.members.count == works.count else { throw AudioPrivacyIntervalError.conflict }
        try AudioPrivacySQL.transaction(db) {
            guard cuts == (try stagedBlankPrivacyCuts(for: first.id, original: original)),
                  (replacement?.frameCount ?? 0) == original.frameCount - cuts.removedFrames else { throw AudioPrivacyIntervalError.conflict }
            if works.count == 1 {
                try writePrivacyMapping(first.id, work: work, original: original, replacement: replacement, db: db)
                return
            }
            try PipelineSQL.execute(db, """
                CREATE TABLE IF NOT EXISTS retrace_shared_staged_cuts(interval_id TEXT NOT NULL,path TEXT NOT NULL,
                    lead_id TEXT NOT NULL, generation TEXT NOT NULL,lo INTEGER NOT NULL,hi INTEGER NOT NULL,PRIMARY KEY(interval_id,path)) WITHOUT ROWID
                """)
            for (member, owned) in zip(cuts.members, works) {
                guard owned.original == original.relativePath,
                      try PipelineSQL.integers(db, """
                        SELECT count(*) FROM retrace_audio_erasure_files f JOIN retrace_erasure_staged_blank b
                          ON b.interval_id=f.interval_id AND b.path=f.path
                        WHERE f.interval_id=? AND f.path=? AND f.new_id=? AND b.sha=? AND f.stage='reserved'
                        """, [.text(member.id.uuidString), .text(owned.original), .text(owned.newID.uuidString), .text(original.sha256)]) == [1] else {
                    throw AudioPrivacyIntervalError.conflict
                }
                try PipelineSQL.execute(db, "INSERT INTO retrace_shared_staged_cuts VALUES(?,?,?,?,?,?)",
                    [.text(member.id.uuidString), .text(owned.original), .text(first.id.uuidString), .text(work.newID.uuidString),
                     .integer(member.frames.lowerBound), .integer(member.frames.upperBound)])
            }
            try writePrivacyMapping(first.id, work: work, original: original, replacement: replacement, db: db)
            for (member, owned) in zip(cuts.members.dropFirst(), works.dropFirst()) {
                try recordErasedSamples(id: member.id, original: original, click: member.click, cut: member.frames, db: db)
                try PipelineSQL.execute(db, """
                    UPDATE retrace_audio_erasure_files SET stage='published',original_sha=?,replacement_path=?,replacement_id=?
                    WHERE interval_id=? AND path=? AND new_id=? AND stage='reserved'
                    """, [.text(original.sha256), .text(replacement?.relativePath ?? ""), .text(replacement?.id.uuidString ?? ""),
                         .text(member.id.uuidString), .text(owned.original), .text(owned.newID.uuidString)])
                guard sqlite3_changes(db) == 1 else { throw AudioPrivacyIntervalError.conflict }
            }
        }
    }

    public func retireStagedPrivacyCuts(_ cuts: StagedBlankPrivacyCuts, works: [AudioPrivacyMediaWork], original: AudioMediaManifest,
                                      remove: @Sendable () throws -> Void) throws {
        guard let db = getConnection(), let first = cuts.members.first, let leader = works.first,
              cuts.members.count == works.count else { throw AudioPrivacyIntervalError.conflict }
        try AudioPrivacySQL.transaction(db) {
            guard cuts == (try stagedBlankPrivacyCuts(for: first.id, original: original)) else { throw AudioPrivacyIntervalError.conflict }
            if works.count == 1 {
                try retireMappedRecording(first.id, work: leader, original: original, db: db, remove: remove)
                return
            }
            guard try PipelineSQL.integers(db, "SELECT count(*) FROM retrace_shared_staged_cuts WHERE path=? AND lead_id=? AND generation=?",
                       [.text(original.relativePath), .text(first.id.uuidString), .text(leader.newID.uuidString)]) == [Int64(cuts.members.count)] else {
                throw AudioPrivacyIntervalError.conflict
            }
            for (member, work) in zip(cuts.members, works) {
                guard try PipelineSQL.integers(db, """
                    SELECT count(*) FROM retrace_shared_staged_cuts c JOIN retrace_audio_erasure_files f ON c.interval_id=f.interval_id AND c.path=f.path
                    WHERE c.interval_id=? AND c.path=? AND c.lead_id=? AND c.generation=? AND c.lo=? AND c.hi=?
                      AND f.new_id=? AND f.original_sha=? AND f.stage IN ('published','retired')
                    """, [.text(member.id.uuidString), .text(original.relativePath), .text(first.id.uuidString), .text(leader.newID.uuidString),
                          .integer(member.frames.lowerBound), .integer(member.frames.upperBound), .text(work.newID.uuidString), .text(original.sha256)]) == [1] else {
                    throw AudioPrivacyIntervalError.conflict
                }
            }
            try retireMappedRecording(first.id, work: leader, original: original, unionCoversAll: cuts.removedFrames == original.frameCount, db: db, remove: remove)
            for member in cuts.members.dropFirst() {
                try PipelineSQL.execute(db, "UPDATE retrace_audio_erasure_files SET stage='retired' WHERE interval_id=? AND path=?",
                                        [.text(member.id.uuidString), .text(original.relativePath)])
            }
        }
    }
}
