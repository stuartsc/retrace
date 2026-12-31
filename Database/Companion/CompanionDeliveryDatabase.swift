import CryptoKit
import Darwin
import Dispatch
import Foundation
import SQLCipher
import Shared

/// Independently versioned sender catalog. Immutable wire bytes and receipts stay local;
/// active work is a bounded projection, never the lifetime retained-history count.
public actor CompanionDeliveryDatabase {
    private static let applicationID = 1_381_253_977
    private let path: String
    private let nativeStoreID: UUID
    private let readOnly: Bool
    private var db: OpaquePointer?
    private var catalogID: UUID?
    private var closed = false
    #if DEBUG
    private var readInstructionLimitForTesting: Int?
    func setReadInstructionLimitForTesting(_ limit: Int?) { readInstructionLimitForTesting = limit }
    #endif
    public init(databasePath: String, nativeStoreID: UUID, readOnly: Bool = false) {
        path = databasePath; self.nativeStoreID = nativeStoreID; self.readOnly = readOnly
    }
    public func identity() throws -> UUID {
        guard !closed, db != nil, let catalogID else { throw CompanionError.unavailable }
        return catalogID
    }
    deinit { if let db { sqlite3_close_v2(db) } }
    public func initialize() throws {
        guard !closed else { throw CompanionError.closed }
        if db != nil { return }
        try Task.checkCancellation()
        guard !path.isEmpty, !path.contains("\0") else { throw CompanionError.unsafeStorage }
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var directory = stat(), info = stat()
        guard lstat(parent, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
              directory.st_uid == geteuid(), directory.st_mode & 0o077 == 0 else { throw CompanionError.unsafeStorage }
        if lstat(path, &info) != 0 {
            guard !readOnly, errno == ENOENT else { throw CompanionError.unavailable }
            let fd = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CompanionError.unsafeStorage }; Darwin.close(fd)
            let directoryFD = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard directoryFD >= 0 else { throw CompanionError.unsafeStorage }
            let synced = fsync(directoryFD); Darwin.close(directoryFD)
            guard synced == 0 else { throw CompanionError.unsafeStorage }
            guard lstat(path, &info) == 0 else { throw CompanionError.unsafeStorage }
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw CompanionError.unsafeStorage }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(path, &opened, (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let opened else { if let opened { sqlite3_close_v2(opened) }; throw CompanionError.unavailable }
        db = opened
        do {
            sqlite3_busy_timeout(opened, 1000)
            // First publication can commit between two PRAGMA reads. Bind all
            // identity/schema checks to one read snapshot so a new catalog
            // cannot appear to have a mixed application ID and version.
            if readOnly { try execute("BEGIN") }
            let application = try scalar("PRAGMA application_id"), version = try scalar("PRAGMA user_version")
            if application == 0 && version == 0 && !readOnly {
                guard try scalar("SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") == 0 else { throw CompanionError.unsafeStorage }
                try transaction {
                    try execute(Self.schema)
                    try run("INSERT INTO metadata(singleton,catalog_id,native_id) VALUES(1,?,?)", [.text(UUID().uuidString), .text(nativeStoreID.uuidString)])
                    try execute("PRAGMA application_id=\(Self.applicationID)"); try execute("PRAGMA user_version=1")
                }
            } else { if readOnly && application == 0 && version == 0 {
                guard try scalar("SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'") == 0 else { throw CompanionError.unsafeStorage }
                throw CompanionDeliveryDatabaseError.unpublished
            }; guard application == Self.applicationID, version == 1 else { throw CompanionError.unsafeStorage } }
            do {
                let statement = try prepare("SELECT catalog_id,native_id FROM metadata WHERE singleton=1")
                defer { sqlite3_finalize(statement) }
                guard sqlite3_step(statement) == SQLITE_ROW, let identity = UUID(uuidString: try text(statement, 0)),
                      UUID(uuidString: try text(statement, 1)) == nativeStoreID else { throw CompanionError.nativeStoreMismatch }
                catalogID = identity
            }
            if readOnly { try execute("COMMIT") }
            // A statement paused at SQLITE_ROW owns a read transaction. Finish it
            // before changing journal mode, including the first database creation.
            if !readOnly {
                try execute("PRAGMA journal_mode=WAL"); try execute("PRAGMA synchronous=FULL")
                try execute("PRAGMA secure_delete=ON")
                try execute("CREATE TABLE IF NOT EXISTS speaker_refinements(quality_id TEXT PRIMARY KEY, repair_id TEXT NOT NULL UNIQUE, accepted INTEGER NOT NULL DEFAULT 0)")
                try execute(Self.wordingSchema)
                try execute(Self.voiceLinkSchema)
                try execute("CREATE VIRTUAL TABLE IF NOT EXISTS speaker_search USING fts5(job_id UNINDEXED, text, tokenize='unicode61')")
                try execute("CREATE TABLE IF NOT EXISTS speaker_repair_owners(row_id INTEGER NOT NULL,job_id TEXT NOT NULL,PRIMARY KEY(row_id,job_id))")
                try execute("CREATE TABLE IF NOT EXISTS speaker_search_progress(singleton INTEGER PRIMARY KEY, sequence INTEGER NOT NULL)")
                try run("INSERT OR IGNORE INTO speaker_search_progress VALUES(1,0)", [])
                try prepareSpeakerSearch()
            }
        } catch {
            if readOnly { try? execute("ROLLBACK") }
            sqlite3_close_v2(opened); db = nil; catalogID = nil; throw error
        }
    }
    public func close() throws {
        if let db { guard sqlite3_close(db) == SQLITE_OK else { throw CompanionError.unavailable } }
        db = nil; catalogID = nil; closed = true
    }
    public func activeCount() throws -> Int { try check(); return Int(try scalar("SELECT count(*) FROM jobs WHERE active=1")) }
    public func migrationComplete() throws -> Bool { try check(); return try scalar("SELECT migrated FROM metadata WHERE singleton=1") != 0 }
    public func completeLegacyMigration() throws { try writable(); try run("UPDATE metadata SET migrated=1 WHERE singleton=1") }
    public func recoverPublicationReservations() throws { try writable(); try run("DELETE FROM object_leases") }

    public func group(groupID: String) throws -> CompanionBatchPublicationReceipt? {
        try check(); try CompanionBounds.digest(groupID)
        let s = try prepare("SELECT receipt,semantic_payload FROM publication_groups WHERE id=?", [.text(groupID)]); defer { sqlite3_finalize(s) }
        let status = sqlite3_step(s); if status == SQLITE_DONE { try Task.checkCancellation(); return nil }
        guard status == SQLITE_ROW else { throw CompanionError.unavailable }
        let value = try JSONDecoder().decode(CompanionBatchPublicationReceipt.self, from: blob(s, 0, 65536))
        guard Self.digest(try blob(s, 1, 768 * 1024)) == groupID, value.groupID == groupID,
              value.jobIDs.count <= 32, value.coverageJobIDs.count <= 256,
              Set(value.jobIDs).count == value.jobIDs.count,
              Set(value.coverageJobIDs).count == value.coverageJobIDs.count,
              value.alreadyCovered == value.jobIDs.isEmpty else { throw CompanionError.conflictingPublication }
        for id in value.jobIDs + value.coverageJobIDs { try CompanionBounds.digest(id) }
        try Task.checkCancellation(); return value
    }
    public func latestBatchGroup(batchKey: String) throws -> CompanionBatchPublicationReceipt? {
        try check(); try CompanionBounds.digest(batchKey)
        let s = try prepare("SELECT group_id FROM batch_plans WHERE batch_key=? ORDER BY sequence DESC LIMIT 1", [.text(batchKey)])
        defer { sqlite3_finalize(s) }; let status = sqlite3_step(s)
        if status == SQLITE_DONE { try Task.checkCancellation(); return nil }; guard status == SQLITE_ROW else { throw CompanionError.unavailable }
        return try group(groupID: text(s, 0))
    }
    public func publishGroup(semanticPayload: Data, requests: [Data], reservationID: UUID, batchKey: String? = nil, coverageJobIDs: [String] = []) throws -> CompanionBatchPublicationReceipt {
        try writable()
        guard !semanticPayload.isEmpty, semanticPayload.count <= 768 * 1024, requests.count <= 32 else { throw CompanionError.invalidPayload }
        if let batchKey { try CompanionBounds.digest(batchKey) }
        guard coverageJobIDs.count <= 256, Set(coverageJobIDs).count == coverageJobIDs.count else { throw CompanionError.invalidPayload }
        for id in coverageJobIDs { try CompanionBounds.digest(id) }
        let groupID = Self.digest(semanticPayload)
        let decoded = try requests.map { data -> (String, Data, CompanionJobRequest) in (Self.digest(data), data, try request(data)) }
        guard Set(decoded.map { $0.0 }).count == decoded.count else { throw CompanionError.invalidPayload }
        return try transaction {
            for (id,_,job) in decoded { try checkAudioErasure(job,id:id) }
            if let previous = try group(groupID: groupID) { try releaseReservation(reservationID); return previous }
            for id in coverageJobIDs {
                guard let dependency = try record(jobID: id, includeResult: false), dependency.stage != .invalidated,
                      try request(dependency.requestPayload).speaker != nil else { throw CompanionError.staleEvidence }
            }
            let new = try decoded.filter { try scalar("SELECT count(*) FROM jobs WHERE id=?", [.text($0.0)]) == 0 }
            guard try scalar("SELECT count(*) FROM jobs WHERE active=1") + Int64(new.count) <= 256 else { throw CompanionError.capacityExceeded }
            for (id, data, request) in decoded {
                if let previous = try record(jobID: id, includeResult: false) {
                    guard previous.requestPayload == data else { throw CompanionError.conflictingPublication }
                    guard previous.stage != .invalidated else { throw CompanionError.staleEvidence }; continue
                }
                for object in request.speaker?.media ?? [] {
                    guard try scalar("SELECT count(*) FROM objects WHERE id=? AND bytes=? AND state='ready'", [.text(object.sha256), .integer(Int64(object.byteCount))]) == 1 else { throw CompanionError.unavailable }
                }
                try insertJob(id: id, data: data, request: request)
            }
            let receipt = CompanionBatchPublicationReceipt(groupID: groupID, jobIDs: decoded.map { $0.0 }, alreadyCovered: decoded.isEmpty, coverageJobIDs: coverageJobIDs)
            try run("INSERT INTO publication_groups(id,semantic_payload,receipt) VALUES(?,?,?)", [.text(groupID), .blob(semanticPayload), .blob(try JSONEncoder().encode(receipt))])
            if let batchKey { try run("INSERT INTO batch_plans(batch_key,group_id) VALUES(?,?)", [.text(batchKey), .text(groupID)]) }
            try releaseReservation(reservationID)
            return receipt
        }
    }
    private func insertJob(id: String, data: Data, request: CompanionJobRequest) throws {
        try checkAudioErasure(request,id:id)
        let source = request.speaker?.sourceIdentity
        let start = source.map { $0.approximateOrigin.timeIntervalSince1970 + Double($0.startSample) / 16000 }
        let end = source.map { $0.approximateOrigin.timeIntervalSince1970 + Double($0.startSample + $0.sampleCount) / 16000 }
        try run("""
            INSERT INTO jobs(id,request,kind,observed,stage,active,source_start,source_end,recording_generation,continuity,origin,sample_start,sample_end,marker_id)
            VALUES(?,?,?,?,'queued',1,?,?,?,?,?,?,?,?)
            """, [.text(id), .blob(data), .text(request.kind.rawValue), .real(request.observedAt.timeIntervalSince1970),
                start.map(Binding.real) ?? .null, end.map(Binding.real) ?? .null,
                source.map { .text($0.recordingGeneration.uuidString) } ?? .null, source.map { .text($0.continuityID.uuidString) } ?? .null,
                try source.map { .blob(try Self.origin($0.approximateOrigin)) } ?? .null,
                source.map { .integer($0.startSample) } ?? .null, source.map { .integer($0.startSample + $0.sampleCount) } ?? .null,
                request.context.map { .text($0.markerID.uuidString) } ?? .null])
        try indexRepairOwnership(id, request)
        for hash in Set(request.speaker?.media.map(\.sha256) ?? []) {
            try run("INSERT INTO job_objects(job_id,object_id) VALUES(?,?)", [.text(id), .text(hash)])
        }
    }
    /// One-time bounded legacy import. No current source disclosure or inference is admitted here.
    public func importLegacy(requestPayload: Data, resultPayload: Data?, stage: CompanionDeliveryStage,
                             supersededMarkerID: UUID? = nil, refreshCompleted: Bool = false) throws {
        try writable(); let decoded = try request(requestPayload), id = Self.digest(requestPayload)
        try transaction {
            if let previous = try record(jobID: id, includeResult: false) {
                guard previous.requestPayload == requestPayload else { throw CompanionError.conflictingPublication }
            } else { try insertJob(id: id, data: requestPayload, request: decoded) }
            if let resultPayload { try insertResult(jobID: id, payload: resultPayload) }
            if stage == .acknowledged { try advance(id, .imported) }
            try advance(id, stage)
            if let marker = supersededMarkerID {
                guard stage == .invalidated, decoded.context?.markerID == marker else { throw CompanionError.invalidPayload }
                try run("INSERT OR IGNORE INTO context_refresh(job_id,marker_id,completed) VALUES(?,?,?)",
                        [.text(id), .text(marker.uuidString), .integer(refreshCompleted ? 1 : 0)])
            }
            guard try scalar("SELECT count(*) FROM jobs WHERE active=1") <= 256 else { throw CompanionError.capacityExceeded }
        }
    }
    public func record(jobID: String, includeResult: Bool = true) throws -> CompanionDeliveryRecord? {
        try check(); try CompanionBounds.digest(jobID)
        return try rows("WHERE j.id=?", [.text(jobID)], limit: 1, includeResult: includeResult).first
    }
    public func records(activeOnly: Bool, kind: CompanionJobRequest.Kind? = nil, limit: Int = 256) throws -> [CompanionDeliveryRecord] {
        try check(); guard (1...256).contains(limit) else { throw CompanionError.invalidPayload }
        var conditions = [String](), bindings = [Binding]()
        if activeOnly { conditions.append("j.active=1") }
        if let kind { conditions.append("j.kind=?"); bindings.append(.text(kind.rawValue)) }
        return try rows(conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND "), bindings, limit: limit)
    }
    public func activeRecords(beforeSequence: Int64? = nil, limit: Int = 8) throws -> [CompanionDeliveryRecord] {
        try check(); guard (1...32).contains(limit), beforeSequence == nil || beforeSequence! > 0 else { throw CompanionError.invalidPayload }
        return try rows("WHERE j.active=1 AND j.sequence<?", [.integer(beforeSequence ?? Int64.max)], limit: limit,
                        order: "j.sequence DESC", index: "jobs_active_sequence")
    }
    public func speakerCoverage(intersecting source: LiveAudioSampleIdentity, track: AudioSource = .microphone, limit: Int = 256) throws -> [CompanionDeliveryRecord] {
        try check(); guard source.isValid, track.isNativeCaptureTrack, (1...256).contains(limit) else { throw CompanionError.invalidPayload }
        // Every request is <=60 seconds. Earlier starts cannot intersect this source.
        let lower = max(0, source.startSample - 960_000 + 1)
        let records = try rows("WHERE j.kind='speaker' AND j.stage!='invalidated' AND j.recording_generation=? AND j.continuity=? AND j.origin=? AND j.sample_start>=? AND j.sample_start<? AND j.sample_end>? AND COALESCE(json_extract(CAST(j.request AS TEXT),'$.speaker.source'),'microphone')=?",
            [.text(source.recordingGeneration.uuidString), .text(source.continuityID.uuidString), .blob(try Self.origin(source.approximateOrigin)),
             .integer(lower), .integer(source.startSample + source.sampleCount), .integer(source.startSample), .text(track.rawValue)], limit: limit + 1,
             order: "j.sample_start DESC,j.id DESC", index: "jobs_source_samples")
        guard records.count <= limit else { throw CompanionError.capacityExceeded }; return records
    }
    public func speakerPage(from: Date, to: Date, before: CompanionDeliveryCursor? = nil, limit: Int = 32,
                            forEditing: Bool = false) throws -> CompanionDeliveryPage {
        try check(); try CompanionBounds.date(from); try CompanionBounds.date(to)
        guard from <= to, (1...64).contains(limit), let catalogID else { throw CompanionError.invalidPayload }
        if let before {
            guard before.catalogID == catalogID, before.nativeStoreID == nativeStoreID,
                  try Self.origin(before.from) == Self.origin(from), try Self.origin(before.to) == Self.origin(to),
                  before.maximumSequence >= 0, before.beforeSourceStart.isFinite, before.beforeSourceStart > 0 else { throw CompanionError.staleEvidence }
            try CompanionBounds.digest(before.beforeID)
        }
        let upper: Int64
        if let before { upper = before.maximumSequence } else { upper = try scalar("SELECT COALESCE(MAX(sequence),0) FROM receipts") }
        var predicate = "WHERE j.kind='speaker' AND j.stage IN ('imported','acknowledged') AND j.import_sequence<=? AND j.source_start>=? AND j.source_start<=? AND j.source_end>=?"
        let hasLinks = try scalar("SELECT count(*) FROM sqlite_master WHERE name='speaker_refinements'") != 0
        if hasLinks && forEditing {
            // Page the two original IDs independently for a user-initiated comparison.
            // A worker-declined retry only carries a copy of its baseline.
            predicate += try currentSpeakerFilter(includeQualityFallback: true)
        } else if hasLinks {
            predicate += " AND NOT EXISTS(SELECT 1 FROM speaker_refinements f WHERE f.repair_id=j.id)"
        }
        var bindings: [Binding] = [.integer(upper), .real(from.timeIntervalSince1970 - 60), .real(to.timeIntervalSince1970), .real(from.timeIntervalSince1970)]
        if let before { predicate += " AND (j.source_start,j.id)<(?,?)"; bindings += [.real(before.beforeSourceStart), .text(before.beforeID)] }
        var records = try rows(predicate, bindings, limit: limit + 1, order: "j.source_start DESC,j.id DESC", index: "jobs_speaker_time")
        let more = records.count > limit
        if more { records.removeLast() }
        var next: CompanionDeliveryCursor?
        if more, let last = records.last {
            let s = try prepare("SELECT source_start FROM jobs WHERE id=?", [.text(last.jobID)]); defer { sqlite3_finalize(s) }
            guard sqlite3_step(s) == SQLITE_ROW else { throw CompanionError.unavailable }
            next = .init(catalogID: catalogID, nativeStoreID: nativeStoreID, from: from, to: to,
                maximumSequence: upper, beforeSourceStart: sqlite3_column_double(s, 0), beforeID: last.jobID)
        }
        if hasLinks && !forEditing {
            // Page on the original conversation's stable sequence and sort key, even when a
            // better revision arrives between pages. Revalidate its current bytes on read.
            records = try records.map { original in
                let statement = try prepare("SELECT repair_id FROM speaker_refinements WHERE quality_id=? AND accepted=1", [.text(original.jobID)])
                defer { sqlite3_finalize(statement) }
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { return original }
                guard status == SQLITE_ROW, let replacement = try record(jobID: text(statement, 0), includeResult: false),
                      [.imported, .acknowledged].contains(replacement.stage) else { throw CompanionError.staleEvidence }
                return replacement
            }
        }
        try Task.checkCancellation(); return .init(records: records, nextCursor: next)
    }
    /// Bounded repair of the derived search index. Never changes retained result bytes.
    public func prepareSpeakerSearch(limit: Int = 64) throws {
        try writable(); guard (1...128).contains(limit) else { throw CompanionError.invalidPayload }
        try transaction {
            let cursor = try scalar("SELECT sequence FROM speaker_search_progress WHERE singleton=1")
            let statement = try prepare("SELECT j.sequence,j.id,r.payload,j.request FROM jobs j LEFT JOIN results r ON r.job_id=j.id WHERE j.sequence>? ORDER BY j.sequence LIMIT ?", [.integer(cursor), .integer(Int64(limit))])
            defer { sqlite3_finalize(statement) }
            var last = cursor
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw CompanionError.unavailable }
                try Task.checkCancellation()
                last = sqlite3_column_int64(statement, 0)
                let id = try text(statement, 1)
                try indexRepairOwnership(id, request(blob(statement, 3, 768 * 1024)))
                if sqlite3_column_type(statement, 2) != SQLITE_NULL {
                    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
                    let result = try decoder.decode(CompanionResult.self, from: blob(statement, 2, 2 * 1024 * 1024))
                    try indexSpeakerResult(id, result)
                }
            }
            try run("UPDATE speaker_search_progress SET sequence=? WHERE singleton=1", [.integer(last)])
        }
    }
    private func indexRepairOwnership(_ id: String, _ request: CompanionJobRequest) throws {
        for ref in request.speaker?.firstPassReferences ?? [] {
            try run("INSERT OR IGNORE INTO speaker_repair_owners(row_id,job_id) VALUES(?,?)", [.integer(ref.rowID), .text(id)])
        }
    }
    public func repairOwnerRecords(rowID: Int64) throws -> [CompanionDeliveryRecord] {
        try check()
        guard try scalar("SELECT count(*) FROM sqlite_master WHERE name='speaker_repair_owners'") == 1 else { return [] }
        return try rows("WHERE j.kind='speaker' AND j.stage!='invalidated' AND j.id IN (SELECT job_id FROM speaker_repair_owners WHERE row_id=?)", [.integer(rowID)], limit: 256)
    }
    public func publishedSpeakerOwners(rowIDs: [Int64], forEditing: Bool = false) throws -> [CompanionDeliveryRecord] {
        try check()
        guard !rowIDs.isEmpty else { return [] }
        guard rowIDs.count <= 100 else { throw CompanionError.capacityExceeded }
        guard try scalar("SELECT count(*) FROM sqlite_master WHERE name='speaker_repair_owners'") == 1 else { return [] }
        let slots = Array(repeating: "?", count: rowIDs.count).joined(separator: ",")
        let records = try rows("""
            WHERE j.kind='speaker' AND j.stage IN ('imported','acknowledged')
              AND j.id IN (SELECT job_id FROM speaker_repair_owners WHERE row_id IN (\(slots)))
              \(try currentSpeakerFilter(includeQualityFallback: forEditing))
            """, rowIDs.map(Binding.integer), limit: 257, order: "j.sequence DESC")
        guard records.count <= 256 else { throw CompanionError.capacityExceeded }
        return records
    }
    private func indexSpeakerResult(_ id: String, _ result: CompanionResult) throws {
        guard let value = result.speakerEnrichment else { return }
        let shown = try wordingProjection(for: value).enhancement
        let searchable = ([shown.enhancedText] + shown.turns.map { $0.text }).joined(separator: "\n")
        try run("DELETE FROM speaker_search WHERE job_id=?", [.text(id)])
        try run("INSERT INTO speaker_search(job_id,text) VALUES(?,?)", [.text(id), .text(searchable)])
    }
    /// Literal phrase matching, not the global query language. Results still need native revalidation.
    public func searchSpeakers(query: String, from: Date?, to: Date?, limit: Int, matchExpression: String? = nil, oldestFirst: Bool = false,
                               includeQualityFallback: Bool = false) throws -> (jobIDs: [String], incomplete: Bool) {
        try initialize()
        guard (1...100).contains(limit), !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              query.utf8.count <= 1024 else { throw CompanionError.invalidPayload }
        guard try scalar("SELECT count(*) FROM sqlite_master WHERE name='speaker_search'") == 1 else { return ([], true) }
        let phrase = matchExpression ?? ("\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\"")
        guard phrase.utf8.count <= 2048 else { throw CompanionError.invalidPayload }
        let lo = from?.timeIntervalSince1970 ?? 0, hi = to?.timeIntervalSince1970 ?? Date.distantFuture.timeIntervalSince1970
        guard lo.isFinite, hi.isFinite, lo <= hi else { throw CompanionError.invalidPayload }
        // The owner's wording check can hold a worker-accepted repair. Include
        // both candidates so the preceding quality hit remains discoverable.
        // The owner must confirm the exact matching ID before returning text.
        let scanLimit = includeQualityFallback ? 2 * limit : limit
        let statement = try prepare("SELECT j.id FROM speaker_search s JOIN jobs j ON j.id=s.job_id WHERE speaker_search MATCH ? AND j.stage IN ('imported','acknowledged') \(try currentSpeakerFilter(includeQualityFallback: includeQualityFallback)) AND j.source_start>=? AND j.source_start<? ORDER BY j.source_start \(oldestFirst ? "ASC" : "DESC"),j.id \(oldestFirst ? "ASC" : "DESC") LIMIT ?",
                                    [.text(phrase), .real(lo), .real(hi), .integer(Int64(scanLimit + 1))])
        defer { sqlite3_finalize(statement) }
        var ids: [String] = []
        while true {
            let step = sqlite3_step(statement); if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw CompanionError.unavailable }
            try Task.checkCancellation(); ids.append(try text(statement, 0))
        }
        let pending = try scalar("SELECT EXISTS(SELECT 1 FROM jobs j JOIN results r ON r.job_id=j.id WHERE j.sequence>(SELECT sequence FROM speaker_search_progress WHERE singleton=1) LIMIT 1)") != 0
        return (Array(ids.prefix(scanLimit)), ids.count > scanLimit || pending)
    }
    public func storeResult(jobID: String, payload: Data) throws {
        try writable(); try transaction { try insertResult(jobID: jobID, payload: payload) }
    }
    private func insertResult(jobID: String, payload: Data) throws {
        guard payload.count <= 2 * 1024 * 1024, let record = try record(jobID: jobID, includeResult: false) else { throw CompanionError.invalidPayload }
        let request = try request(record.requestPayload), decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        try checkAudioErasure(request,id:jobID)
        let result = try decoder.decode(CompanionResult.self, from: payload)
        guard result.version == 1, result.jobID == jobID, result.sourceStoreID == nativeStoreID, result.kind == request.kind else { throw CompanionError.invalidPayload }
        if let speaker = request.speaker {
            guard result.speakerEnrichment?.captureTrack == speaker.captureTrack else { throw CompanionError.invalidPayload }
        }
        if let old = try self.record(jobID: jobID)?.resultPayload { guard old == payload else { throw CompanionError.conflictingPublication } }
        else { try run("INSERT INTO results(job_id,payload,digest) VALUES(?,?,?)", [.text(jobID), .blob(payload), .text(Self.digest(payload))]) }
        try indexSpeakerResult(jobID, result)
        try advance(jobID, .received)
    }
    /// Replace the active quality job with its deterministic lower-priority retry in one
    /// transaction. Its object references never drop to zero, even in a full 256-job outbox.
    public func acknowledgeWithRepair(qualityID: String, payload: Data) throws {
        try writable()
        try transaction {
            guard let original = try record(jobID: qualityID), let data = original.resultPayload,
                  [.imported, .acknowledged].contains(original.stage) else { throw CompanionError.staleEvidence }
            let quality = try request(original.requestPayload)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
            guard quality.kind == .speaker, quality.processingStage != .repair,
                  let result = try decoder.decode(CompanionResult.self, from: data).speakerEnrichment,
                  let evidence = result.qualityEvidenceSHA256, result.reviewReasons?.isEmpty == false else { throw CompanionError.invalidPayload }
            var expected = quality
            expected.processingStage = .repair
            expected.repairBaselineSHA256 = Self.digest(Data(result.enhancedText.utf8))
            expected.repairQualityEvidenceSHA256 = evidence
            let repair = try request(payload), repairID = Self.digest(payload)
            guard repair == expected else { throw CompanionError.conflictingPublication }
            try checkAudioErasure(quality, id: qualityID)
            try checkAudioErasure(repair, id: repairID)
            if let existing = try record(jobID: repairID, includeResult: false) {
                guard existing.stage != .invalidated, existing.requestPayload == payload else { throw CompanionError.staleEvidence }
            } else {
                guard original.stage == .imported else { throw CompanionError.conflictingPublication }
                try insertJob(id: repairID, data: payload, request: repair)
            }
            try run("INSERT OR IGNORE INTO speaker_refinements(quality_id,repair_id) VALUES(?,?)", [.text(qualityID), .text(repairID)])
            guard try scalar("SELECT count(*) FROM speaker_refinements WHERE quality_id=? AND repair_id=?", [.text(qualityID), .text(repairID)]) == 1 else {
                throw CompanionError.conflictingPublication
            }
            try advance(qualityID, .acknowledged)
        }
    }
    /// Older read-only catalogues predate refinement links. A rejected retry and the
    /// superseded quality text are kept for exact anchors but omitted from default reads.
    /// These links express the worker's vote only. Immutable bytes, native
    /// evidence and the wording decision still need to agree on the laptop.
    public func acceptedSpeakerPair(for id: String) throws -> (quality: String, repair: String)? {
        try check()
        try CompanionBounds.digest(id)
        guard try scalar("SELECT count(*) FROM sqlite_master WHERE name='speaker_refinements'") != 0 else { return nil }
        let statement = try prepare("SELECT quality_id,repair_id FROM speaker_refinements WHERE accepted=1 AND (quality_id=? OR repair_id=?) LIMIT 2", [.text(id), .text(id)])
        defer { sqlite3_finalize(statement) }
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW else { throw CompanionError.unavailable }
        let quality = try text(statement, 0), repair = try text(statement, 1)
        guard quality != repair, sqlite3_step(statement) == SQLITE_DONE else { throw CompanionError.staleEvidence }
        return (quality, repair)
    }

    private func currentSpeakerFilter(includeQualityFallback: Bool = false) throws -> String {
        guard try scalar("SELECT count(*) FROM sqlite_master WHERE name='speaker_refinements'") != 0 else { return "" }
        let suppressQuality = " AND NOT EXISTS(SELECT 1 FROM speaker_refinements f WHERE f.quality_id=j.id AND f.accepted=1)"
        let suppressRepair = " AND NOT EXISTS(SELECT 1 FROM speaker_refinements f WHERE f.repair_id=j.id AND f.accepted=0)"
        return (includeQualityFallback ? "" : suppressQuality) + suppressRepair
    }
    public func transition(jobID: String, stage: CompanionDeliveryStage) throws { try writable(); try transaction { try advance(jobID, stage) } }
    private func advance(_ id: String, _ stage: CompanionDeliveryStage) throws {
        guard let old = try record(jobID: id, includeResult: false) else { throw CompanionError.invalidPayload }
        let order: [CompanionDeliveryStage] = [.queued, .published, .received, .imported, .acknowledged, .invalidated]
        guard let previous = order.firstIndex(of: old.stage), let next = order.firstIndex(of: stage) else { throw CompanionError.invalidPayload }
        if previous >= next { return }
        if [.received, .imported, .acknowledged].contains(stage) {
            guard try scalar("SELECT count(*) FROM results WHERE job_id=?", [.text(id)]) == 1 else { throw CompanionError.invalidPayload }
        }
        if stage == .imported, let bytes = try record(jobID: id)?.resultPayload {
            let request = try request(old.requestPayload)
            if request.processingStage == .repair {
                let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
                let result = try decoder.decode(CompanionResult.self, from: bytes)
                let accepted = result.speakerEnrichment?.publishedStage(for: request) == .repair
                try run("UPDATE speaker_refinements SET accepted=? WHERE repair_id=?", [.integer(accepted ? 1 : 0), .text(id)])
            }
        }
        try run("INSERT INTO receipts(job_id,stage) VALUES(?,?)", [.text(id), .text(stage.rawValue)])
        let sequence = try scalar("SELECT last_insert_rowid()")
        try run("UPDATE jobs SET stage=?,active=?,import_sequence=CASE WHEN ?='imported' THEN ? ELSE import_sequence END WHERE id=?",
            [.text(stage.rawValue), .integer(stage == .acknowledged || stage == .invalidated ? 0 : 1), .text(stage.rawValue), .integer(sequence), .text(id)])
    }
    public func supersede(jobID: String, markerID: UUID) throws {
        try writable()
        try transaction {
            guard let old = try record(jobID: jobID, includeResult: false), ![.imported, .acknowledged].contains(old.stage),
                  try request(old.requestPayload).context?.markerID == markerID else { throw CompanionError.conflictingPublication }
            try advance(jobID, .invalidated)
            try run("INSERT OR IGNORE INTO context_refresh(job_id,marker_id) VALUES(?,?)", [.text(jobID), .text(markerID.uuidString)])
        }
    }
    public func pendingRefreshes(afterSequence: Int64, limit: Int = 8) throws -> [CompanionRefreshCandidate] {
        try check(); guard afterSequence >= 0, (1...32).contains(limit) else { throw CompanionError.invalidPayload }
        let s = try prepare("SELECT sequence,job_id,marker_id FROM context_refresh WHERE completed=0 AND sequence>? ORDER BY sequence LIMIT ?", [.integer(afterSequence), .integer(Int64(limit))]); defer { sqlite3_finalize(s) }
        var values: [CompanionRefreshCandidate] = []
        while true {
            try Task.checkCancellation(); let status = sqlite3_step(s)
            if status == SQLITE_DONE { break }; guard status == SQLITE_ROW else { throw CompanionError.unavailable }
            guard let marker = UUID(uuidString: try text(s, 2)) else { throw CompanionError.invalidPayload }
            values.append(.init(sequence: sqlite3_column_int64(s, 0), jobID: try text(s, 1), markerID: marker))
        }
        try Task.checkCancellation(); return values
    }
    public func completeRefresh(jobID: String) throws { try writable(); try run("UPDATE context_refresh SET completed=1 WHERE job_id=?", [.text(jobID)]) }

    public func reserveObjects(_ objects: [CompanionObjectReservation], owner: UUID) throws {
        try writable(); guard objects.count <= 32, Set(objects.map(\.sha256)).count == objects.count else { throw CompanionError.invalidPayload }
        for object in objects { try CompanionBounds.digest(object.sha256); guard (1...16 * 1024 * 1024).contains(object.byteCount) else { throw CompanionError.invalidPayload } }
        try transaction {
            for object in objects {
                let existing = try scalar("SELECT count(*) FROM objects WHERE id=?", [.text(object.sha256)])
                if existing == 0 { try run("INSERT INTO objects(id,bytes,state) VALUES(?,?,'reserved')", [.text(object.sha256), .integer(Int64(object.byteCount))]) }
                guard try scalar("SELECT count(*) FROM objects WHERE id=? AND bytes=? AND state!='deleting'", [.text(object.sha256), .integer(Int64(object.byteCount))]) == 1 else { throw CompanionError.unavailable }
                try run("INSERT OR IGNORE INTO object_leases(owner,object_id) VALUES(?,?)", [.text(owner.uuidString), .text(object.sha256)])
            }
            guard try scalar("SELECT count(*) FROM objects") <= 4096,
                  try scalar("SELECT COALESCE(sum(bytes),0) FROM objects") <= 1024 * 1024 * 1024 else { throw CompanionError.capacityExceeded }
        }
    }
    public func markObjectReady(_ object: CompanionObjectReservation) throws {
        try writable(); try run("UPDATE objects SET state='ready' WHERE id=? AND bytes=? AND state!='deleting'", [.text(object.sha256), .integer(Int64(object.byteCount))])
    }
    public func releaseObjectReservation(_ owner: UUID) throws { try writable(); try releaseReservation(owner) }
    private func releaseReservation(_ owner: UUID) throws { try run("DELETE FROM object_leases WHERE owner=?", [.text(owner.uuidString)]) }
    public func claimObjectGarbage(limit: Int = 16) throws -> [CompanionObjectReservation] {
        try writable(); guard (1...32).contains(limit) else { throw CompanionError.invalidPayload }
        return try transaction {
            let s = try prepare("""
                SELECT id,bytes FROM objects o WHERE NOT EXISTS(SELECT 1 FROM object_leases l WHERE l.object_id=o.id)
                AND o.id NOT IN (SELECT r.object_id FROM jobs j INDEXED BY jobs_active JOIN job_objects r ON r.job_id=j.id WHERE j.active=1)
                ORDER BY id LIMIT ?
                """, [.integer(Int64(limit))]); defer { sqlite3_finalize(s) }
            var objects: [CompanionObjectReservation] = []
            while true {
                try Task.checkCancellation(); let status = sqlite3_step(s)
                if status == SQLITE_DONE { break }; guard status == SQLITE_ROW else { throw CompanionError.unavailable }
                objects.append(.init(sha256: try text(s, 0), byteCount: Int(sqlite3_column_int64(s, 1))))
            }
            for object in objects { try run("UPDATE objects SET state='deleting' WHERE id=?", [.text(object.sha256)]) }
            return objects
        }
    }
    public func completeObjectDeletion(sha256: String) throws { try writable(); try run("DELETE FROM objects WHERE id=? AND state='deleting'", [.text(sha256)]) }

    private func rows(_ predicate: String, _ bindings: [Binding], limit: Int, includeResult: Bool = false,
                      order: String = "j.observed DESC,j.id DESC", index: String? = nil) throws -> [CompanionDeliveryRecord] {
        let budget = beginReadBudget(); defer { endReadBudget(); withExtendedLifetime(budget) {} }
        let indexed = index.map { " INDEXED BY " + $0 } ?? ""
        let result = includeResult ? "r.payload" : "NULL"
        let s = try prepare("SELECT j.sequence,j.id,j.request,j.stage,j.observed,\(result),r.digest FROM jobs j\(indexed) LEFT JOIN results r ON r.job_id=j.id \(predicate) ORDER BY \(order) LIMIT ?", bindings + [.integer(Int64(limit))], budget: budget)
        defer { sqlite3_finalize(s) }; var values: [CompanionDeliveryRecord] = [], bytes = 0
        while true {
            try Task.checkCancellation(); guard !budget.expired else { throw CompanionError.capacityExceeded }
            let status = sqlite3_step(s)
            if status == SQLITE_DONE { try Task.checkCancellation(); return values }
            if status == SQLITE_INTERRUPT { try Task.checkCancellation(); if budget.expired || budget.exhausted { throw CompanionError.capacityExceeded } }
            guard status == SQLITE_ROW, let stage = CompanionDeliveryStage(rawValue: try text(s, 3)) else { throw CompanionError.unavailable }
            let request = try blob(s, 2, 768 * 1024), id = try text(s, 1)
            guard Self.digest(request) == id else { throw CompanionError.conflictingPublication }
            bytes += request.count; guard bytes <= 64 * 1024 * 1024 else { throw CompanionError.capacityExceeded }
            let payload = sqlite3_column_type(s, 5) == SQLITE_NULL ? nil : try blob(s, 5, 2 * 1024 * 1024)
            if let payload { guard Self.digest(payload) == (try text(s, 6)) else { throw CompanionError.conflictingPublication } }
            values.append(.init(sequence: sqlite3_column_int64(s, 0), jobID: id, requestPayload: request, resultPayload: payload,
                                stage: stage, observedAt: Date(timeIntervalSince1970: sqlite3_column_double(s, 4))))
        }
    }
    private final class ReadBudget {
        let deadline = DispatchTime.now().uptimeNanoseconds + 250_000_000
        var remaining: Int?
        var exhausted = false
        init(instructions: Int? = nil) { remaining = instructions }
        var expired: Bool { DispatchTime.now().uptimeNanoseconds >= deadline }
        func interrupt() -> Bool {
            if let remaining { self.remaining = remaining - 1; exhausted = remaining <= 1 }
            return expired || exhausted || Task<Never, Never>.isCancelled
        }
    }
    private func beginReadBudget() -> ReadBudget {
        #if DEBUG
        let instructionLimit = readInstructionLimitForTesting
        #else
        let instructionLimit: Int? = nil
        #endif
        let budget = ReadBudget(instructions: instructionLimit)
        sqlite3_progress_handler(db, instructionLimit == nil ? 1000 : 1, { raw in
            guard let raw else { return 1 }
            return Unmanaged<ReadBudget>.fromOpaque(raw).takeUnretainedValue().interrupt() ? 1 : 0
        }, Unmanaged.passUnretained(budget).toOpaque())
        return budget
    }
    private func endReadBudget() { sqlite3_progress_handler(db, 0, nil, nil) }
    private func request(_ data: Data) throws -> CompanionJobRequest {
        guard data.count <= 768 * 1024 else { throw CompanionError.invalidPayload }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let value = try decoder.decode(CompanionJobRequest.self, from: data); try value.validate()
        guard value.sourceStoreID == nativeStoreID else { throw CompanionError.nativeStoreMismatch }; return value
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func origin(_ date: Date) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try encoder.encode(decoder.decode(Date.self, from: encoder.encode(date)))
    }
    private func check() throws { guard !closed, db != nil else { throw CompanionError.closed }; try Task.checkCancellation() }
    private func writable() throws { try check(); guard !readOnly else { throw CompanionError.unavailable } }
    private enum Binding { case text(String), blob(Data), integer(Int64), real(Double), null }
    private func prepare(_ sql: String, _ bindings: [Binding] = [], budget: ReadBudget? = nil) throws -> OpaquePointer {
        guard let db else { throw CompanionError.closed }; var s: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &s, nil)
        guard status == SQLITE_OK, let s else {
            if let s { sqlite3_finalize(s) }
            if status == SQLITE_INTERRUPT {
                try Task.checkCancellation()
                if let budget, budget.expired || budget.exhausted { throw CompanionError.capacityExceeded }
            }
            throw CompanionError.unavailable
        }
        do {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in bindings.enumerated() {
                let index = Int32(offset + 1), code: Int32
                switch value {
                case .text(let text): code = sqlite3_bind_text(s, index, text, -1, transient)
                case .blob(let data): code = data.withUnsafeBytes { sqlite3_bind_blob(s, index, $0.baseAddress, Int32($0.count), transient) }
                case .integer(let value): code = sqlite3_bind_int64(s, index, value)
                case .real(let value): code = sqlite3_bind_double(s, index, value)
                case .null: code = sqlite3_bind_null(s, index)
                }
                guard code == SQLITE_OK else { throw CompanionError.unavailable }
            }; return s
        } catch { sqlite3_finalize(s); throw error }
    }
    private func execute(_ sql: String) throws { guard let db, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CompanionError.unavailable } }
    private func run(_ sql: String, _ bindings: [Binding] = []) throws { let s = try prepare(sql, bindings); defer { sqlite3_finalize(s) }; guard sqlite3_step(s) == SQLITE_DONE else { throw CompanionError.unavailable } }
    private func scalar(_ sql: String, _ bindings: [Binding] = []) throws -> Int64 { let s = try prepare(sql, bindings); defer { sqlite3_finalize(s) }; guard sqlite3_step(s) == SQLITE_ROW else { throw CompanionError.unavailable }; return sqlite3_column_int64(s, 0) }
    private func text(_ s: OpaquePointer, _ column: Int32) throws -> String { guard sqlite3_column_bytes(s, column) <= 256, let raw = sqlite3_column_text(s, column) else { throw CompanionError.invalidPayload }; return String(cString: raw) }
    private func blob(_ s: OpaquePointer, _ column: Int32, _ limit: Int) throws -> Data { let count = Int(sqlite3_column_bytes(s, column)); guard count > 0, count <= limit, let raw = sqlite3_column_blob(s, column) else { throw CompanionError.invalidPayload }; return Data(bytes: raw, count: count) }
    private func transaction<T>(admission: TranscriptCommitAdmission = { try $0() }, _ body: () throws -> T) throws -> T {
        try Task.checkCancellation(); try execute("BEGIN IMMEDIATE")
        do { let value = try body(); try Task.checkCancellation(); try admission { try execute("COMMIT") }; return value }
        catch { try? execute("ROLLBACK"); throw error }
    }
    private static let schema = """
        CREATE TABLE metadata(singleton INTEGER PRIMARY KEY,catalog_id TEXT NOT NULL,native_id TEXT NOT NULL,migrated INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE jobs(sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,request BLOB NOT NULL,kind TEXT NOT NULL,observed REAL NOT NULL,
            stage TEXT NOT NULL,active INTEGER NOT NULL,import_sequence INTEGER,source_start REAL,source_end REAL,recording_generation TEXT,continuity TEXT,origin BLOB,sample_start INTEGER,sample_end INTEGER,marker_id TEXT);
        CREATE INDEX jobs_history ON jobs(observed DESC,id DESC);
        CREATE INDEX jobs_active ON jobs(active,observed DESC,id DESC);
        CREATE INDEX jobs_active_sequence ON jobs(active,sequence DESC);
        CREATE INDEX jobs_context ON jobs(kind,active,observed DESC,id DESC);
        CREATE INDEX jobs_speaker_time ON jobs(source_start DESC,id DESC) WHERE kind='speaker' AND stage IN ('imported','acknowledged');
        CREATE INDEX jobs_source_samples ON jobs(recording_generation,continuity,origin,sample_start DESC,id DESC) WHERE kind='speaker' AND stage!='invalidated';
        CREATE TABLE results(job_id TEXT PRIMARY KEY,payload BLOB NOT NULL,digest TEXT NOT NULL);
        CREATE TABLE receipts(sequence INTEGER PRIMARY KEY AUTOINCREMENT,job_id TEXT NOT NULL,stage TEXT NOT NULL,UNIQUE(job_id,stage));
        CREATE TABLE publication_groups(id TEXT PRIMARY KEY,semantic_payload BLOB NOT NULL,receipt BLOB NOT NULL);
        CREATE TABLE batch_plans(sequence INTEGER PRIMARY KEY AUTOINCREMENT,batch_key TEXT NOT NULL,group_id TEXT NOT NULL);
        CREATE INDEX batch_plan_latest ON batch_plans(batch_key,sequence DESC);
        CREATE TRIGGER batch_plans_immutable BEFORE UPDATE ON batch_plans BEGIN SELECT RAISE(ABORT,'immutable plan'); END;
        CREATE TRIGGER batch_plans_retained BEFORE DELETE ON batch_plans BEGIN SELECT RAISE(ABORT,'retained plan'); END;
        CREATE TABLE objects(id TEXT PRIMARY KEY,bytes INTEGER NOT NULL,state TEXT NOT NULL);
        CREATE TABLE object_leases(owner TEXT NOT NULL,object_id TEXT NOT NULL,PRIMARY KEY(owner,object_id));
        CREATE INDEX object_lease_id ON object_leases(object_id);
        CREATE TABLE job_objects(job_id TEXT NOT NULL,object_id TEXT NOT NULL,PRIMARY KEY(job_id,object_id));
        CREATE INDEX object_job_ids ON job_objects(object_id,job_id);
        CREATE TABLE context_refresh(sequence INTEGER PRIMARY KEY AUTOINCREMENT,job_id TEXT NOT NULL UNIQUE,marker_id TEXT NOT NULL,completed INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX context_refresh_due ON context_refresh(completed,sequence);
        CREATE TRIGGER requests_immutable BEFORE UPDATE OF id,request,kind,observed,source_start,source_end,recording_generation,continuity,origin,sample_start,sample_end,marker_id ON jobs BEGIN SELECT RAISE(ABORT,'immutable request'); END;
        CREATE TRIGGER jobs_retained BEFORE DELETE ON jobs BEGIN SELECT RAISE(ABORT,'retained request'); END;
        CREATE TRIGGER results_immutable BEFORE UPDATE ON results BEGIN SELECT RAISE(ABORT,'immutable result'); END;
        CREATE TRIGGER results_retained BEFORE DELETE ON results BEGIN SELECT RAISE(ABORT,'retained result'); END;
        CREATE TRIGGER receipts_immutable BEFORE UPDATE ON receipts BEGIN SELECT RAISE(ABORT,'immutable receipt'); END;
        CREATE TRIGGER receipts_retained BEFORE DELETE ON receipts BEGIN SELECT RAISE(ABORT,'retained receipt'); END;
        CREATE TRIGGER groups_immutable BEFORE UPDATE ON publication_groups BEGIN SELECT RAISE(ABORT,'immutable group'); END;
        CREATE TRIGGER groups_retained BEFORE DELETE ON publication_groups BEGIN SELECT RAISE(ABORT,'retained group'); END;
        """
}

extension CompanionDeliveryDatabase {
    private static let wordingSchema = """
        CREATE TABLE IF NOT EXISTS transcript_word_edits(
          track TEXT NOT NULL,generation TEXT NOT NULL,continuity TEXT NOT NULL,rate INTEGER NOT NULL,
          lo INTEGER NOT NULL,hi INTEGER NOT NULL,payload BLOB NOT NULL,
          PRIMARY KEY(track,generation,continuity,rate,lo,hi));
        CREATE TABLE IF NOT EXISTS transcript_word_edit_receipts(
          client TEXT NOT NULL,request TEXT NOT NULL,digest TEXT NOT NULL,revision TEXT NOT NULL,
          track TEXT NOT NULL,generation TEXT NOT NULL,continuity TEXT NOT NULL,rate INTEGER NOT NULL,
          lo INTEGER NOT NULL,hi INTEGER NOT NULL,PRIMARY KEY(client,request));
        CREATE INDEX IF NOT EXISTS wording_receipt_span ON transcript_word_edit_receipts(track,generation,continuity,rate,lo,hi);
        """
    private static let wordingIntersects = "track=? AND generation=? AND continuity=? AND rate=? AND lo<? AND hi>?"
    private func wordingKey(_ source: AudioSource, _ identity: LiveAudioSampleIdentity) throws -> [Binding] {
        guard source.isNativeCaptureTrack, identity.isValid else { throw CompanionError.invalidPayload }
        return [.text(source.rawValue), .text(identity.recordingGeneration.uuidString), .text(identity.continuityID.uuidString),
                .integer(Int64(identity.sampleRate)), .integer(identity.startSample), .integer(identity.startSample + identity.sampleCount)]
    }
    private func wordingIntersections(_ key: [Binding]) -> [Binding] {
        [key[0], key[1], key[2], key[3], key[5], key[4]]
    }
    private func edits(for track: AudioSource, scope: LiveAudioSampleIdentity) throws -> [TranscriptWordingEdit] {
        let key = try wordingKey(track, scope)
        let statement = try prepare("SELECT payload FROM transcript_word_edits WHERE \(Self.wordingIntersects) ORDER BY lo,hi LIMIT 257", wordingIntersections(key))
        defer { sqlite3_finalize(statement) }
        var edits: [TranscriptWordingEdit] = []
        let decoder = JSONDecoder()
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return edits }
            guard code == SQLITE_ROW else { throw CompanionError.unavailable }
            guard edits.count < 256 else { throw CompanionError.capacityExceeded }
            let edit = try decoder.decode(TranscriptWordingEdit.self, from: blob(statement, 0, 32_768))
            guard edit.source == track, edit.samples.isValid, edit.samples.recordingGeneration == scope.recordingGeneration,
                  edit.samples.continuityID == scope.continuityID, edit.samples.sampleRate == scope.sampleRate,
                  edit.samples.startSample < scope.startSample + scope.sampleCount,
                  scope.startSample < edit.samples.startSample + edit.samples.sampleCount else { throw CompanionError.staleEvidence }
            edits.append(edit)
        }
    }
    private func publishedWordingOrigin(_ jobID: String) throws -> (CompanionSpeakerEnrichment, String) {
        guard let row = try record(jobID: jobID), [.imported, .acknowledged].contains(row.stage),
              let data = row.resultPayload else { throw CompanionError.staleEvidence }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let result = try decoder.decode(CompanionResult.self, from: data)
        guard result.sourceStoreID == nativeStoreID, result.jobID == jobID,
              let enhancement = result.speakerEnrichment else { throw CompanionError.staleEvidence }
        return (enhancement, Self.digest(data))
    }
    public func wordingProjection(for value: CompanionSpeakerEnrichment) throws -> TranscriptWordingProjection {
        try check()
        // Installed read-only stores can predate manual wording. Opening a reader never migrates them.
        guard try scalar("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='transcript_word_edits')") == 1 else { return .init(value) }
        let edits = try edits(for: value.captureTrack, scope: value.sourceIdentity)
        guard !edits.isEmpty else { return .init(value) }
        var origins: [String: CompanionSpeakerEnrichment] = [:]
        for id in Set(edits.filter { $0.text != nil }.map(\.originJobID)) {
            origins[id] = try publishedWordingOrigin(id).0
        }
        let snapshot = Self.digest(Data(edits.map { $0.revision.uuidString }.joined(separator: ",").utf8))
        return try TranscriptWordingProjection.apply(value, edits: edits, origins: origins, snapshot: snapshot)
    }

    private func affectedWordingJobs(_ samples: LiveAudioSampleIdentity, track: AudioSource) throws -> [(String, CompanionResult)] {
        // Limit temporal candidates before decoding. Separate sources occasionally share the same sample clock.
        let rows = try rows("""
          WHERE j.kind='speaker' AND j.stage!='invalidated' AND j.recording_generation=? AND j.continuity=?
          AND j.sample_start<? AND j.sample_end>?
          """, [.text(samples.recordingGeneration.uuidString), .text(samples.continuityID.uuidString),
                .integer(samples.startSample + samples.sampleCount), .integer(samples.startSample)],
             limit: 257, includeResult: true, order: "j.sample_start DESC,j.id DESC")
        guard rows.count <= 256 else { throw CompanionError.capacityExceeded }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try rows.compactMap { row in
            guard let bytes = row.resultPayload else { return nil }
            let result = try decoder.decode(CompanionResult.self, from: bytes)
            guard result.speakerEnrichment?.captureTrack == track else { return nil }
            return (row.jobID, result)
        }
    }

    /// The write, overlap check, stale-editor fence and lexical index update are one SQLite commit.
    /// The command receipt contains a digest and coordinates; it does not duplicate corrected words.
    public func correctTranscriptWording(_ reference: CompanionTurnReference, text replacement: String?,
             clientID: String, requestID: UUID, admission: TranscriptCommitAdmission = { try $0() }) throws -> UUID {
        try writable(); try reference.validate()
        guard reference.nativeStoreID == nativeStoreID, !clientID.isEmpty, clientID.utf8.count <= 128,
              !clientID.contains("\0") else { throw CompanionError.invalidPayload }
        let words = replacement?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let words {
            guard !words.isEmpty, !words.contains("\0"), words.utf8.count <= 8192 else { throw CompanionError.invalidPayload }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        struct Input: Encodable { let reference: CompanionTurnReference; let words: String? }
        let digest = Self.digest(try encoder.encode(Input(reference: reference, words: words)))
        return try transaction(admission: admission) {
            let (value, originalDigest) = try publishedWordingOrigin(reference.jobID)
            guard originalDigest == reference.resultSHA256 else { throw CompanionError.staleEvidence }
            let previous = try prepare("SELECT digest,revision FROM transcript_word_edit_receipts WHERE client=? AND request=?",
                                       [.text(clientID), .text(requestID.uuidString)])
            defer { sqlite3_finalize(previous) }
            switch sqlite3_step(previous) {
            case SQLITE_ROW:
                guard try text(previous, 0) == digest, let revision = UUID(uuidString: try text(previous, 1)) else {
                    throw CompanionError.conflictingPublication
                }
                return revision
            case SQLITE_DONE: break
            default: throw CompanionError.unavailable
            }
            let projection = try wordingProjection(for: value)
            let turns = projection.enhancement.turns, index = reference.turnIndex
            guard reference.wordingSnapshot == projection.snapshot, turns.indices.contains(index) else { throw CompanionError.staleEvidence }
            let samples = try projection.samples[index] ?? TranscriptWordingProjection.samples(of: turns[index], in: value.sourceIdentity)
            let track = value.captureTrack
            // A sentence-timed overlay cannot displace another person's simultaneous words.
            let others = turns.indices.filter { $0 != index }
            if words != nil {
                let crossed = try others.contains { i in
                    let neighbour = try projection.samples[i] ?? TranscriptWordingProjection.samples(of: turns[i], in: value.sourceIdentity)
                    return neighbour.startSample < samples.startSample + samples.sampleCount && samples.startSample < neighbour.startSample + neighbour.sampleCount
                }
                guard !crossed, turns[index].speakerStatus != .overlap else { throw CompanionError.invalidPayload }
            }
            let existing = try edits(for: track, scope: samples)
            let target = existing.first { $0.samples.startSample == samples.startSample && $0.samples.sampleCount == samples.sampleCount }
            guard !existing.contains(where: { $0.text != nil && $0.revision != target?.revision }),
                  words != nil || target?.text != nil else { throw CompanionError.staleEvidence }
            // A retained neighbour from an earlier turn layout may be edited as well.
            var originID = target?.originJobID ?? reference.jobID
            if target == nil {
                let candidates = [reference.jobID] + (try edits(for: track, scope: value.sourceIdentity).map(\.originJobID))
                guard let id = try candidates.first(where: { id in
                    let origin = try publishedWordingOrigin(id).0
                    return try TranscriptWordingProjection.matchingTurn(in: origin, range: samples, speakerID: turns[index].speakerID) != nil
                }) else { throw CompanionError.staleEvidence }
                originID = id
            }
            let revision = UUID()
            let edit = TranscriptWordingEdit(revision: revision, originJobID: originID, source: track, samples: samples, text: words)
            let key = try wordingKey(track, samples)
            // Protect current and superseded terms in the FTS shadow tables as well as core pages.
            try run("INSERT INTO speaker_search(speaker_search,rank) VALUES('secure-delete',1)")
            try run("INSERT OR REPLACE INTO transcript_word_edits VALUES(?,?,?,?,?,?,?)", key + [.blob(try encoder.encode(edit))])
            try run("INSERT INTO transcript_word_edit_receipts VALUES(?,?,?,?,?,?,?,?,?,?)",
                    [.text(clientID), .text(requestID.uuidString), .text(digest), .text(revision.uuidString)] + key)
            for (id, result) in try affectedWordingJobs(samples, track: track) { try indexSpeakerResult(id, result) }
            return revision
        }
    }

    /// Part of a confirmed erasure. Withdraw published search entries before returning; the
    /// privacy owner also fences immutable results and removes their archived media.
    public func eraseTranscriptWording(intersecting range: NativeAudioSampleRange) throws {
        try writable()
        guard range.nativeStoreID == nativeStoreID else { throw CompanionError.nativeStoreMismatch }
        let key = try wordingKey(range.source, range.identity)
        try transaction {
            try run("INSERT INTO speaker_search(speaker_search,rank) VALUES('secure-delete',1)")
            for (id, _) in try affectedWordingJobs(range.identity, track: range.source) {
                try run("DELETE FROM speaker_search WHERE job_id=?", [.text(id)])
            }
            try eraseVoiceLinks(range)
            for table in ["transcript_word_edits", "transcript_word_edit_receipts"] {
                try run("DELETE FROM \(table) WHERE \(Self.wordingIntersects)", wordingIntersections(key))
            }
            try run("INSERT INTO speaker_search(speaker_search) VALUES('optimize')")
        }
        let checkpoint = try prepare("PRAGMA wal_checkpoint(TRUNCATE)")
        defer { sqlite3_finalize(checkpoint) }
        guard sqlite3_step(checkpoint) == SQLITE_ROW, sqlite3_column_int(checkpoint, 0) == 0,
              sqlite3_column_int64(checkpoint, 1) == sqlite3_column_int64(checkpoint, 2),
              sqlite3_step(checkpoint) == SQLITE_DONE else { throw CompanionDeliveryDatabaseError.cleanupPending }
        var wal = stat()
        let code = lstat(path + "-wal", &wal)
        guard (code == 0 && wal.st_mode & S_IFMT == S_IFREG && wal.st_size == 0) ||
                (code != 0 && errno == ENOENT) else { throw CompanionDeliveryDatabaseError.cleanupPending }
    }
}

extension CompanionDeliveryDatabase {
    private static let voiceLinkSchema = """
        CREATE TABLE IF NOT EXISTS voice_links(id TEXT PRIMARY KEY,name TEXT,revision TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS voice_link_anchors(
          link TEXT NOT NULL,key TEXT NOT NULL,job TEXT NOT NULL,label TEXT NOT NULL,
          track TEXT NOT NULL,generation TEXT NOT NULL,continuity TEXT NOT NULL,rate INTEGER NOT NULL,
          lo INTEGER NOT NULL,hi INTEGER NOT NULL,PRIMARY KEY(link,key));
        CREATE INDEX IF NOT EXISTS voice_link_key ON voice_link_anchors(key,link);
        CREATE INDEX IF NOT EXISTS voice_link_source ON voice_link_anchors(track,generation,continuity,rate,lo,hi);
        CREATE TABLE IF NOT EXISTS voice_link_commands(client TEXT NOT NULL,request TEXT NOT NULL,
          digest TEXT NOT NULL,link TEXT NOT NULL,PRIMARY KEY(client,request));
        CREATE INDEX IF NOT EXISTS voice_link_command_id ON voice_link_commands(link);
        """

    /// A cluster from a single job and a label such as "Speaker A" do not identify a voice across recordings.
    private func voiceKey(_ turn: CompanionSpeakerTurn, in scope: CompanionSpeakerEnrichment) throws -> String? {
        guard turn.speakerStatus != .overlap, turn.speakerID.contains(":cluster:"), let voice = turn.continuitySpeakerID,
              let label = turn.continuitySpeakerLabel, label.hasPrefix("Speaker ") else { return nil }
        try CompanionBounds.digest(voice)
        try CompanionBounds.digest(scope.modelFingerprint)
        let source = scope.sourceIdentity
        return Self.digest(Data([nativeStoreID.uuidString, scope.captureTrack.rawValue, source.recordingGeneration.uuidString,
            source.continuityID.uuidString, scope.modelFingerprint, voice].joined(separator: "|").utf8))
    }

    private func linkedVoice(key: String) throws -> CompanionLinkedVoice? {
        let statement = try prepare("""
            WITH RECURSIVE members(key) AS (
                VALUES(?) UNION SELECT b.key FROM members m JOIN voice_link_anchors a ON a.key=m.key
                JOIN voice_links l ON l.id=a.link AND l.name IS NOT NULL JOIN voice_link_anchors b ON b.link=l.id LIMIT 129
            )
            SELECT l.id,l.revision,l.name,a.key,a.job,a.label,(SELECT count(*) FROM members)
            FROM voice_links l JOIN voice_link_anchors a ON a.link=l.id
            WHERE l.id IN (SELECT x.link FROM voice_link_anchors x JOIN members m ON x.key=m.key)
            ORDER BY l.id,a.key LIMIT 1025
            """, [.text(key)])
        defer { sqlite3_finalize(statement) }
        var signatures: [String] = [], links: [UUID: [(String,String)]] = [:]
        var origins = Set<String>(), names = Set<String>()
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, sqlite3_column_int64(statement,6) <= 128, signatures.count < 1024 else { throw CompanionError.capacityExceeded }
            let edge = try text(statement,0), revision = try text(statement,1), endpoint = try text(statement,3)
            guard let id = UUID(uuidString: edge), UUID(uuidString: revision) != nil else { throw CompanionError.invalidPayload }
            signatures.append(edge + revision + endpoint)
            guard sqlite3_column_type(statement,2) != SQLITE_NULL else { continue }
            names.insert(try text(statement,2)); origins.insert(try text(statement,4))
            links[id, default: []].append((endpoint,try text(statement,5)))
        }
        guard !signatures.isEmpty else { return nil }
        guard names.count <= 1 else { throw CompanionError.conflictingPublication }
        let direct = try links.keys.sorted(by: { $0.uuidString < $1.uuidString }).compactMap { (id: UUID) -> CompanionLinkedVoice.Link? in
            guard let endpoints = links[id], endpoints.count == 2 else { throw CompanionError.staleEvidence }
            guard endpoints.contains(where: { $0.0 == key }), let other = endpoints.first(where: { $0.0 != key }) else { return nil }
            return .init(id: id, otherLabel: other.1)
        }
        return .init(snapshot: Self.digest(Data(signatures.joined(separator: ",").utf8)), displayName: names.first, links: direct, sourceJobIDs: origins)
    }

    public func linkedVoices(for value: CompanionSpeakerEnrichment) throws -> [String: CompanionLinkedVoice] {
        try check()
        guard try scalar("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='voice_link_anchors')") == 1,
              try scalar("SELECT EXISTS(SELECT 1 FROM voice_links)") == 1 else { return [:] }
        var result = [String: CompanionLinkedVoice](), checked = Set<String>()
        for turn in value.turns where checked.insert(turn.speakerID).inserted {
            if let key = try voiceKey(turn, in: value), let alias = try linkedVoice(key: key) { result[turn.speakerID] = alias }
        }
        return result
    }

    private struct SelectedVoice {
        let key: String
        let turn: CompanionSpeakerTurn
        let track: AudioSource
        let samples: LiveAudioSampleIdentity
        let prior: CompanionLinkedVoice?
    }
    private func selectedVoice(_ reference: CompanionTurnReference) throws -> SelectedVoice {
        try reference.validate()
        let (raw,digest) = try publishedWordingOrigin(reference.jobID)
        let presentation = try wordingProjection(for: raw), turns = presentation.enhancement.turns
        guard reference.nativeStoreID == nativeStoreID, reference.resultSHA256 == digest, reference.wordingSnapshot == presentation.snapshot,
              turns.indices.contains(reference.turnIndex) else { throw CompanionError.staleEvidence }
        let turn = turns[reference.turnIndex]
        guard let key = try voiceKey(turn, in: raw) else { throw CompanionError.invalidPayload }
        let prior = try linkedVoice(key: key)
        guard prior?.snapshot == reference.speakerIdentitySnapshot else { throw CompanionError.staleEvidence }
        let samples = try presentation.samples[reference.turnIndex] ?? TranscriptWordingProjection.samples(of: turn, in: raw.sourceIdentity)
        return .init(key: key, turn: turn, track: raw.captureTrack, samples: samples, prior: prior)
    }

    public func changeVoiceLink(_ reference: CompanionTurnReference, change: CompanionVoiceLinkChange, client: String, request: UUID,
                                admission: TranscriptCommitAdmission = { try $0() }) throws -> UUID {
        try writable()
        try CompanionBounds.text(client, max: 128)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        struct Command: Encodable { let reference: CompanionTurnReference; let change: CompanionVoiceLinkChange }
        let digest = Self.digest(try encoder.encode(Command(reference: reference, change: change)))
        return try transaction(admission: admission) {
            let saved = try prepare("SELECT digest,link FROM voice_link_commands WHERE client=? AND request=?", [.text(client),.text(request.uuidString)])
            defer { sqlite3_finalize(saved) }
            switch sqlite3_step(saved) {
            case SQLITE_ROW:
                guard try text(saved,0) == digest, let id = UUID(uuidString: try text(saved,1)) else { throw CompanionError.conflictingPublication }
                return id
            case SQLITE_DONE: break
            default: throw CompanionError.unavailable
            }
            let first = try selectedVoice(reference)
            let link: UUID
            switch change {
            case .link(let second, let displayName):
                let next = try selectedVoice(second)
                let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                try CompanionBounds.text(name, max: 160)
                guard first.key != next.key, first.prior?.displayName == nil || first.prior?.displayName == name,
                      next.prior?.displayName == nil || next.prior?.displayName == name,
                      first.prior?.displayName == nil || first.prior?.snapshot != next.prior?.snapshot else { throw CompanionError.conflictingPublication }
                link = UUID()
                try run("INSERT INTO voice_links VALUES(?,?,?)",[.text(link.uuidString),.text(name),.text(UUID().uuidString)])
                for (selected, ref) in [(first,reference),(next,second)] {
                    try run("INSERT INTO voice_link_anchors VALUES(?,?,?,?,?,?,?,?,?,?)",
                            [.text(link.uuidString),.text(selected.key),.text(ref.jobID),.text(selected.turn.anonymousDisplayLabel)] + wordingKey(selected.track,selected.samples))
                }
                // Keep read and write capacities symmetric. Exceeding them rolls the entire attempted link back.
                _ = try linkedVoice(key: first.key)
            case .unlink(let id):
                guard first.prior?.links.contains(where: { $0.id == id }) == true else { throw CompanionError.staleEvidence }
                link = id
                try run("UPDATE voice_links SET name=NULL,revision=? WHERE id=? AND name IS NOT NULL",
                        [.text(UUID().uuidString),.text(id.uuidString)])
            }
            try run("INSERT INTO voice_link_commands VALUES(?,?,?,?)",
                    [.text(client),.text(request.uuidString),.text(digest),.text(link.uuidString)])
            return link
        }
    }

    private func eraseVoiceLinks(_ range: NativeAudioSampleRange) throws {
        let args = try wordingIntersections(wordingKey(range.source, range.identity))
        let affected = "SELECT link FROM voice_link_anchors WHERE " + Self.wordingIntersects
        try run("DELETE FROM voice_link_commands WHERE link IN (" + affected + ")",args)
        try run("DELETE FROM voice_links WHERE id IN (" + affected + ")",args)
        try run("DELETE FROM voice_link_anchors WHERE link NOT IN(SELECT id FROM voice_links)")
    }
}

extension CompanionDeliveryDatabase {
    /// Install a source-store tombstone before inspecting archived content. Jobs are classified using
    /// the full request (a context item can be hours from its marker); rows and FTS are one transaction.
    public func cleanConfirmedAudio(_ interval: AudioPrivacyInterval, ranges: [NativeAudioSampleRange]) throws -> Bool {
        try writable()
        guard interval.state == .deletedInterval, ranges.count <= 4096, ranges.allSatisfy({ $0.nativeStoreID == nativeStoreID }) else {
            throw CompanionError.invalidPayload
        }
        let key = Binding.text(interval.id.uuidString)
        try execute("PRAGMA secure_delete=ON")
        guard try scalar("PRAGMA secure_delete")==1 else { throw CompanionError.unavailable }
        try execute("""
            CREATE TABLE IF NOT EXISTS audio_erasure_intervals(id TEXT PRIMARY KEY,lo REAL NOT NULL,hi REAL NOT NULL,cursor INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS audio_erasure_jobs(id TEXT PRIMARY KEY,retired INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS audio_erasure_samples(interval_id TEXT NOT NULL,track TEXT NOT NULL,generation TEXT NOT NULL,
                continuity TEXT NOT NULL,lo INTEGER NOT NULL,hi INTEGER NOT NULL,PRIMARY KEY(interval_id,track,generation,continuity,lo,hi));
            CREATE TABLE IF NOT EXISTS audio_erasure_work(interval_id TEXT NOT NULL,job TEXT NOT NULL,PRIMARY KEY(interval_id,job));
            """)
        try run("INSERT OR IGNORE INTO audio_erasure_intervals(id,lo,hi) VALUES(?,?,?)",
                [key,.real(interval.start.timeIntervalSince1970),.real(interval.clickedAt.timeIntervalSince1970)])
        try execute("CREATE TABLE IF NOT EXISTS erased_wording_proofs(interval_id TEXT NOT NULL,span TEXT NOT NULL,PRIMARY KEY(interval_id,span))")
        for span in ranges {
            let source=span.identity
            try transaction {
                try run("INSERT OR IGNORE INTO audio_erasure_samples VALUES(?,?,?,?,?,?)",[key,.text(span.source.rawValue),
                        .text(source.recordingGeneration.uuidString),.text(source.continuityID.uuidString),.integer(source.startSample),
                        .integer(source.startSample+source.sampleCount)])
                if sqlite3_changes(db)>0 { try run("UPDATE audio_erasure_intervals SET cursor=0 WHERE id=?",[key]) }
            }
            let identity=[span.nativeStoreID.uuidString,span.source.rawValue,source.recordingGeneration.uuidString,source.continuityID.uuidString,
                          String(source.sampleRate),String(source.startSample),String(source.sampleCount)].joined(separator:"|")
            let proof=Binding.text(Self.digest(Data(identity.utf8)))
            if try scalar("SELECT count(*) FROM erased_wording_proofs WHERE interval_id=? AND span=?",[key,proof])==0 {
                try eraseTranscriptWording(intersecting: span)
                try run("INSERT OR IGNORE INTO erased_wording_proofs VALUES(?,?)",[key,proof])
            }
        }
        // Bounded pages resume after restart. A prior partial-boundary job is rechecked once its
        // source callback supplies more exact mappings, independently of the inventory cursor.
        try transaction {
            try run("INSERT INTO speaker_search(speaker_search,rank) VALUES('secure-delete',1)")
            let rows = try prepare("""
                SELECT j.sequence,j.id,j.request FROM jobs j WHERE j.sequence>(SELECT cursor FROM audio_erasure_intervals WHERE id=?)
                ORDER BY j.sequence LIMIT 64
                """, [key])
            defer { sqlite3_finalize(rows) }
            var high: Int64?
            while true {
                let step = sqlite3_step(rows)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw CompanionError.unavailable }
                let id = try text(rows,1), bytes = try blob(rows,2,768*1024)
                guard Self.digest(bytes)==id else { throw CompanionError.conflictingPublication }
                let incoming = try request(bytes)
                if incoming.touchesErasure(from: interval.start,to: interval.clickedAt) || incoming.hasErasedSamples(ranges, complete: false) {
                    try run("INSERT OR IGNORE INTO audio_erasure_jobs(id) VALUES(?)",[.text(id)])
                    try run("INSERT OR IGNORE INTO audio_erasure_work VALUES(?,?)",[key,.text(id)])
                    try run("DELETE FROM speaker_search WHERE job_id=?",[.text(id)])
                }
                high = sqlite3_column_int64(rows,0)
            }
            if let high { try run("UPDATE audio_erasure_intervals SET cursor=? WHERE id=?",[.integer(high),key]) }
        }
        var selected: [String] = []
        do {
            let pending = try prepare("""
                SELECT j.id,j.request FROM jobs j JOIN audio_erasure_work w ON w.job=j.id JOIN audio_erasure_jobs e ON e.id=j.id
                WHERE w.interval_id=? AND e.retired=0 ORDER BY j.sequence LIMIT 256
                """,[key]); defer { sqlite3_finalize(pending) }
            while true {
                let step = sqlite3_step(pending); if step==SQLITE_DONE { break }
                guard step==SQLITE_ROW else { throw CompanionError.unavailable }
                let id = try text(pending,0), data = try blob(pending,1,768*1024)
                guard Self.digest(data)==id else { throw CompanionError.conflictingPublication }
                let job = try request(data)
                if job.kind == .context || job.hasErasedSamples(ranges, complete:true) { selected.append(id) }
                if selected.count==32 { break }
            }
        }
        if !selected.isEmpty {
            try transaction {
                let protected = [("batch_plans","batch_plans_retained"),("publication_groups","groups_retained"),
                                 ("jobs","jobs_retained"),("results","results_retained"),("receipts","receipts_retained")]
                var triggers: [String] = []
                for (_, trigger) in protected {
                    let s = try prepare("SELECT sql FROM sqlite_schema WHERE type='trigger' AND name=?",[.text(trigger)])
                    guard sqlite3_step(s)==SQLITE_ROW, let sql=sqlite3_column_text(s,0) else { sqlite3_finalize(s); throw CompanionError.unsafeStorage }
                    triggers.append(String(cString:sql)); sqlite3_finalize(s)
                    try execute("DROP TRIGGER "+trigger)
                }
                for id in selected {
                    let j = Binding.text(id)
                    // Publication-group receipts contain immutable hashes. JSON membership is exact;
                    // neighbouring job records/objects are independently retained.
                    try run("""
                        DELETE FROM batch_plans WHERE group_id IN (SELECT g.id FROM publication_groups g
                          WHERE EXISTS(SELECT 1 FROM json_each(CAST(g.receipt AS TEXT),'$.jobIDs') WHERE value=?)
                             OR EXISTS(SELECT 1 FROM json_each(CAST(g.receipt AS TEXT),'$.coverageJobIDs') WHERE value=?))
                        """,[j,j])
                    try run("""
                        DELETE FROM publication_groups WHERE EXISTS(SELECT 1 FROM json_each(CAST(receipt AS TEXT),'$.jobIDs') WHERE value=?)
                          OR EXISTS(SELECT 1 FROM json_each(CAST(receipt AS TEXT),'$.coverageJobIDs') WHERE value=?)
                        """,[j,j])
                    try run("DELETE FROM speaker_refinements WHERE quality_id=? OR repair_id=?", [.text(id), .text(id)])
                    for table in ["speaker_search","speaker_repair_owners","context_refresh","job_objects","results","receipts"] {
                        try run("DELETE FROM "+table+" WHERE job_id=?",[j])
                    }
                    try run("DELETE FROM jobs WHERE id=?",[j])
                    try run("UPDATE audio_erasure_jobs SET retired=1 WHERE id=?",[j])
                }
                for sql in triggers { try execute(sql) }
                try run("INSERT INTO speaker_search(speaker_search) VALUES('optimize')")
            }
        }
        guard try scalar("SELECT EXISTS(SELECT 1 FROM jobs WHERE sequence>(SELECT cursor FROM audio_erasure_intervals WHERE id=?))",[key])==0,
              try scalar("SELECT EXISTS(SELECT 1 FROM audio_erasure_work w JOIN audio_erasure_jobs e ON e.id=w.job WHERE w.interval_id=? AND e.retired=0)",[key])==0,
              let db else { return false }
        try run("INSERT INTO speaker_search(speaker_search) VALUES('optimize')")
        try run("INSERT INTO speaker_search(speaker_search) VALUES('integrity-check')")
        try DatabaseManager.verifyMainWALTruncation(db)
        return true
    }

    private func checkAudioErasure(_ incoming: CompanionJobRequest, id: String) throws {
        guard try scalar("SELECT count(*) FROM sqlite_schema WHERE name='audio_erasure_intervals'")==1 else { return }
        guard try scalar("SELECT count(*) FROM audio_erasure_jobs WHERE id=?",[.text(id)])==0 else { throw CompanionError.staleEvidence }
        if let speaker=incoming.speaker {
            for source in [speaker.sourceIdentity,speaker.firstPassSourceIdentity].compactMap({ $0 }) {
                guard try scalar("""
                    SELECT EXISTS(SELECT 1 FROM audio_erasure_samples WHERE track=? AND generation=? AND continuity=? AND lo<? AND hi>?)
                    """,[.text(speaker.captureTrack.rawValue),.text(source.recordingGeneration.uuidString),.text(source.continuityID.uuidString),
                         .integer(source.startSample+source.sampleCount),.integer(source.startSample)])==0 else { throw CompanionError.staleEvidence }
            }
        }
        let s = try prepare("SELECT lo,hi FROM audio_erasure_intervals"); defer { sqlite3_finalize(s) }
        while true {
            let step = sqlite3_step(s); if step==SQLITE_DONE { return }
            guard step==SQLITE_ROW else { throw CompanionError.unavailable }
            if incoming.touchesErasure(from:Date(timeIntervalSince1970:sqlite3_column_double(s,0)),to:Date(timeIntervalSince1970:sqlite3_column_double(s,1))) {
                throw CompanionError.staleEvidence
            }
        }
    }
}

extension CompanionDeliveryDatabase {
    public func erasureRetiredJob(_ id: String) throws -> Bool {
        try check(); try CompanionBounds.digest(id)
        guard try scalar("SELECT count(*) FROM sqlite_schema WHERE name='audio_erasure_jobs'")==1 else { return false }
        return try scalar("SELECT EXISTS(SELECT 1 FROM audio_erasure_jobs WHERE id=? AND retired=1)",[.text(id)])==1
    }
}
