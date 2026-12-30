import Foundation
import Shared
import SQLCipher

/// Staged AAC and recovery PCM each keep one lossless successor for the union of confirmed sample cuts.
/// Each interval receives its own erased-sample receipt.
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

    /// Only the staging journal owner can retire a staged file that an ordinary scan also discovered.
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
            for (member, owned) in zip(cuts.members, works) {
                guard owned.original == original.relativePath,
                      try PipelineSQL.integers(db, """
                        SELECT count(*) FROM retrace_audio_erasure_files f JOIN retrace_erasure_staged_blank s
                          ON s.interval_id=f.interval_id AND s.path=f.path
                        WHERE f.interval_id=? AND f.path=? AND f.new_id=? AND s.sha=? AND f.stage='reserved'
                        """, [.text(member.id.uuidString), .text(owned.original), .text(owned.newID.uuidString), .text(original.sha256)]) == [1] else {
                    throw AudioPrivacyIntervalError.conflict
                }
            }
            if works.count == 1 {
                try writePrivacyMapping(first.id, work: work, original: original, replacement: replacement, db: db)
                return
            }
            try PipelineSQL.execute(db, """
                CREATE TABLE IF NOT EXISTS retrace_shared_staged_cuts(interval_id TEXT NOT NULL,path TEXT NOT NULL,
                    lead_id TEXT NOT NULL, generation TEXT NOT NULL,lo INTEGER NOT NULL,hi INTEGER NOT NULL,PRIMARY KEY(interval_id,path)) WITHOUT ROWID
                """)
            for (member, owned) in zip(cuts.members, works) {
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

    /// When preparing a WAV claim, run the same retirement checks without dropping rows or unlinking.
    /// The caller holds the verified original's exclusive descriptor across both transactions.
    public func retireStagedPrivacyCuts(_ cuts: StagedBlankPrivacyCuts, works: [AudioPrivacyMediaWork], original: AudioMediaManifest,
                                      prepareRecovery: RecoveryRecording? = nil,
                                      remove: @Sendable () throws -> Void) throws {
        guard let db = getConnection(), let first = cuts.members.first, let leader = works.first,
              cuts.members.count == works.count else { throw AudioPrivacyIntervalError.conflict }
        try AudioPrivacySQL.transaction(db) {
            guard cuts == (try stagedBlankPrivacyCuts(for: first.id, original: original)) else { throw AudioPrivacyIntervalError.conflict }
            if works.count > 1 {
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
            }
            try retireMappedRecording(first.id, work: leader, original: original, unionCoversAll: cuts.removedFrames == original.frameCount,
                                      verifyOnly: prepareRecovery != nil, db: db, remove: remove)
            if let prepareRecovery {
                try recordRecoveryRetirementClaim(prepareRecovery, original: original, cuts: cuts, works: works, db: db)
                return
            }
            for member in cuts.members.dropFirst() {
                try PipelineSQL.execute(db, "UPDATE retrace_audio_erasure_files SET stage='retired' WHERE interval_id=? AND path=?",
                                        [.text(member.id.uuidString), .text(original.relativePath)])
            }
        }
    }
}

/// Durable proof of the generation created by a single media cut. A nil successor means the cut removed every frame.
public struct PublishedPrivacySuccessor: Equatable, Sendable {
    public let path: String
    public let generation: UUID
    public let sha: String
    public let frames: Int64
}

extension DatabaseManager {
    /// A cut published before the second request owns its original generation. Apply the later request
    /// to that exact generation through the ordinary reader-aware, journalled media cutter.
    public func hasEarlierPublishedStagedCut(_ cuts: StagedBlankPrivacyCuts, works: [AudioPrivacyMediaWork]) throws -> Bool {
        guard cuts.members.count == 2, works.count == 2, ["published","retired"].contains(works[0].stage),
              ["reserved","retired"].contains(works[1].stage) else { return false }
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        if try PipelineSQL.integers(db, "SELECT count(*) FROM sqlite_schema WHERE name='retrace_shared_staged_cuts'") == [0] { return true }
        return try PipelineSQL.integers(db, "SELECT count(*) FROM retrace_shared_staged_cuts WHERE interval_id=? AND path=?",
            [.text(cuts.members[0].id.uuidString), .text(works[0].original)]) == [0]
    }

    public func publishedPrivacySuccessor(_ interval: UUID, work: AudioPrivacyMediaWork, originalSHA: String,
                                          requireRetired: Bool = false) throws -> PublishedPrivacySuccessor? {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        let records = try PipelineSQL.query(db, """
            SELECT f.replacement_path,f.replacement_id,v.sha,v.frames FROM retrace_audio_erasure_files f
            LEFT JOIN retrace_audio_erasure_playback v ON v.interval_id=f.interval_id AND v.old_path=f.path AND v.new_path=f.replacement_path
            WHERE f.interval_id=? AND f.path=? AND f.new_id=? AND f.original_sha=? AND f.stage IN ('published','retired')
              AND (?=0 OR f.stage='retired')
            """, [.text(interval.uuidString), .text(work.original), .text(work.newID.uuidString), .text(originalSHA), .integer(requireRetired ? 1 : 0)]) {
                row -> PublishedPrivacySuccessor? in
                guard let pathBytes = sqlite3_column_text(row,0), let id = sqlite3_column_text(row,1) else { throw AudioPrivacyIntervalError.conflict }
                let path = String(cString: pathBytes), generation = String(cString: id)
                if path.isEmpty && generation.isEmpty && sqlite3_column_type(row,2) == SQLITE_NULL { return nil }
                let expected = (work.original as NSString).deletingLastPathComponent + "/" + work.newID.uuidString.lowercased() + ".m4a"
                guard path == expected, UUID(uuidString: generation) == work.newID, let digest = sqlite3_column_text(row,2),
                      sqlite3_column_type(row,3) == SQLITE_INTEGER else { throw AudioPrivacyIntervalError.conflict }
                let sha = String(cString: digest), frames = sqlite3_column_int64(row,3)
                try CompanionBounds.digest(sha)
                guard (1...1_920_000).contains(frames) else { throw AudioPrivacyIntervalError.conflict }
                return .init(path: path, generation: work.newID, sha: sha, frames: frames)
            }
        guard records.count == 1 else { throw AudioPrivacyIntervalError.conflict }
        return records[0]
    }

    public func reservePublishedPrivacySuccessor(_ path: String, interval: UUID) throws -> AudioPrivacyMediaWork {
        guard let db = getConnection() else { throw AudioPrivacyIntervalError.unavailable }
        return try AudioPrivacySQL.transaction(db) {
            guard try PipelineSQL.integers(db, """
                SELECT count(*) FROM retrace_audio_privacy_media p JOIN retrace_audio_privacy_interval i ON i.id=p.interval_id
                WHERE p.interval_id=? AND p.path=? AND i.state='deleted_interval' AND i.media_ready=1
                """, [.text(interval.uuidString),.text(path)]) == [1] else { throw AudioPrivacyIntervalError.conflict }
            return try Self.mediaWork(db,id: interval,path: path)
        }
    }

    public func finishLaterStagedCut(_ cuts: StagedBlankPrivacyCuts, works: [AudioPrivacyMediaWork], original: AudioMediaManifest,
                                     earlier: PublishedPrivacySuccessor?, followup: AudioPrivacyMediaWork?, survivor: PublishedPrivacySuccessor?,
                                     prepareRecovery: RecoveryRecording? = nil,
                                     remove: @Sendable () throws -> Void) throws {
        guard let db = getConnection(), cuts.members.count == 2, works.count == 2 else { throw AudioPrivacyIntervalError.conflict }
        let first = cuts.members[0], later = cuts.members[1], source = works[0], duplicate = works[1]
        try AudioPrivacySQL.transaction(db) {
            guard cuts == (try stagedBlankPrivacyCuts(for: first.id, original: original)),
                  try publishedPrivacySuccessor(first.id, work: source, originalSHA: original.sha256) == earlier,
                  (survivor?.frames ?? 0) == original.frameCount - cuts.removedFrames,
                  (earlier?.frames ?? 0) == original.frameCount - Int64(first.frames.count) else { throw AudioPrivacyIntervalError.conflict }
            if let followup {
                guard let earlier, followup.original == earlier.path,
                      try publishedPrivacySuccessor(later.id, work: followup, originalSHA: earlier.sha, requireRetired: true) == survivor else {
                    throw AudioPrivacyIntervalError.conflict
                }
            } else {
                guard survivor == earlier, cuts.removedFrames == Int64(first.frames.count) else { throw AudioPrivacyIntervalError.conflict }
            }
            if let prepareRecovery {
                try retireMappedRecording(first.id, work: source, original: original, unionCoversAll: cuts.removedFrames == original.frameCount,
                                          verifyOnly: true, db: db, remove: remove)
                try recordRecoveryRetirementClaim(prepareRecovery, original: original, cuts: cuts, works: works, db: db)
                return
            }
            try recordErasedSamples(id: later.id, original: original, click: later.click, cut: later.frames, db: db)
            try retireMappedRecording(first.id, work: source, original: original, unionCoversAll: cuts.removedFrames == original.frameCount, db: db, remove: remove)
            let result: [PipelineSQL.Value] = [.text(original.sha256), .text(survivor?.path ?? ""), .text(survivor?.generation.uuidString ?? "")]
            try PipelineSQL.execute(db, """
                UPDATE retrace_audio_erasure_files SET stage='retired',original_sha=?,replacement_path=?,replacement_id=?
                WHERE interval_id=? AND path=? AND new_id=? AND (stage='reserved' OR
                    (stage='retired' AND original_sha=? AND replacement_path=? AND replacement_id=?))
                """, result + [.text(later.id.uuidString), .text(original.relativePath), .text(duplicate.newID.uuidString)] + result)
            guard sqlite3_changes(db) == 1 else { throw AudioPrivacyIntervalError.conflict }
        }
    }
}

extension DatabaseManager {
    private func recordRecoveryRetirementClaim(_ recording: RecoveryRecording, original: AudioMediaManifest,
                                               cuts: StagedBlankPrivacyCuts, works: [AudioPrivacyMediaWork], db: OpaquePointer) throws {
        guard recording.isValid, !recording.sourceMappingIncomplete, original.hasRecoveryPCMOrigin,
              recording.relativePath == original.relativePath, recording.sha256 == original.sha256 else {
            throw AudioPrivacyIntervalError.conflict
        }
        let commitment = recording.commitment
        try CompanionBounds.digest(commitment)
        let identity = recording.id.uuidString + ":" + commitment
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS retrace_staged_recovery_retirement(
                interval_id TEXT NOT NULL,path TEXT NOT NULL,new_id TEXT NOT NULL,capture_id TEXT NOT NULL,sha TEXT NOT NULL,
                PRIMARY KEY(interval_id,path)) WITHOUT ROWID
            """)
        for (member, work) in zip(cuts.members, works) {
            guard work.original == original.relativePath else { throw AudioPrivacyIntervalError.conflict }
            let values: [PipelineSQL.Value] = [.text(member.id.uuidString), .text(work.original), .text(work.newID.uuidString),
                                               .text(identity), .text(original.sha256)]
            try PipelineSQL.execute(db, """
                INSERT OR IGNORE INTO retrace_staged_recovery_retirement
                SELECT f.interval_id,f.path,f.new_id,s.capture_id,s.sha
                FROM retrace_audio_erasure_files f JOIN retrace_erasure_staged_blank s
                  ON s.interval_id=f.interval_id AND s.path=f.path
                WHERE f.interval_id=? AND f.path=? AND f.new_id=? AND s.capture_id=? AND s.sha=?
                  AND (f.stage='reserved' OR (f.stage IN ('published','retired') AND f.original_sha=s.sha))
                """, values)
            guard try PipelineSQL.integers(db, """
                SELECT count(*) FROM retrace_staged_recovery_retirement
                WHERE interval_id=? AND path=? AND new_id=? AND capture_id=? AND sha=?
                """, values) == [1] else { throw AudioPrivacyIntervalError.conflict }
        }
    }
}
