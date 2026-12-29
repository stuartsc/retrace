import Darwin
import Database
import Foundation
import Shared

/// Reads only atomically published immutable objects. It never acquires the delivery writer
/// lease, creates a directory, changes receipts, configures transport or starts inference.
struct CompanionSpeakerCatalog: Sendable {
    let spool: CompanionSpool
    let reader: CompanionEvidenceReader

    struct IndexedPage: Sendable { let jobIDs: [String]; let nextCursor: String? }
    private struct IndexedCursor: Codable { let version: Int; let catalog: CompanionDeliveryCursor }

    /// A bounded fixed-receipt keyset page. A missing/unpublished database falls back
    /// to the bounded legacy catalog; a ready database is always authoritative.
    func indexedPage(from: Date, to: Date, before: String?, limit: Int) async throws -> IndexedPage? {
        guard let index = try await openIndex() else { return nil }
        do {
            let cursor: CompanionDeliveryCursor?
            if let before {
                guard before.utf8.count <= 4096, let bytes = Data(base64Encoded: before),
                      let value = try? CompanionWire.decode(IndexedCursor.self, data: bytes, limit: 3072),
                      value.version == 1 else { throw CompanionError.staleEvidence }
                cursor = value.catalog
            } else { cursor = nil }
            let page = try await index.speakerPage(from: from, to: to, before: cursor, limit: limit)
            let next = try page.nextCursor.map { try CompanionWire.encode(IndexedCursor(version: 1, catalog: $0)).base64EncodedString() }
            try await index.close()
            return .init(jobIDs: page.records.map(\.jobID), nextCursor: next)
        } catch { try? await index.close(); throw error }
    }

    func indexedSearch(query: String, from: Date?, to: Date?, limit: Int, matchExpression: String? = nil, oldestFirst: Bool = false) async throws -> (jobIDs: [String], incomplete: Bool) {
        guard let index = try await openIndex() else { return ([], true) }
        do {
            let page = try await index.searchSpeakers(query: query, from: from, to: to, limit: limit,
                matchExpression: matchExpression, oldestFirst: oldestFirst, includeQualityFallback: true)
            try await index.close(); return page
        } catch { try? await index.close(); throw error }
    }

    func ownsFirstPassRepair(rowID: Int64, includePending: Bool = true) async throws -> Bool {
        guard let index = try await openIndex() else { return false }
        do {
            let records = try await index.repairOwnerRecords(rowID: rowID)
            try await index.close()
            var scope: LiveAudioSampleIdentity?
            var intervals: [LiveAudioSampleIdentity] = []
            guard records.count < 256 else { return false }
            for record in records where record.stage != .invalidated {
                let completed = record.stage == .imported || record.stage == .acknowledged
                guard completed || includePending else { continue }
                // Retained improvements protect their original proof even after remote
                // delivery is disconnected, but only while both result and sources validate.
                if completed, try await selected(record.jobID, mode: .exactHit) == nil { continue }
                let request = try CompanionWire.decode(CompanionJobRequest.self, data: record.requestPayload, limit: 768 * 1024)
                guard let speaker = request.speaker, speaker.firstPassReferences.contains(where: { $0.rowID == rowID }) else { continue }
                try await reader.revalidate(request)
                let original = speaker.firstPassSourceIdentity ?? speaker.sourceIdentity
                if let scope, scope != original { return false }
                scope = original; intervals.append(speaker.sourceIdentity)
            }
            if let scope { return Self.covers(scope, intervals: intervals) }
            return false
        } catch { try? await index.close(); throw error }
    }

    func publishedOwnerIDs(rowIDs: Set<Int64>) async throws -> [String] {
        if let index = try await openIndex() {
            do {
                let records = try await index.publishedSpeakerOwners(rowIDs: Array(rowIDs))
                try await index.close()
                return records.map(\.jobID)
            } catch { try? await index.close(); throw error }
        }
        // Older stores publish imported result receipts beside immutable requests.
        return try requests().filter { _, request in
            request.speaker?.firstPassReferences.contains(where: { rowIDs.contains($0.rowID) }) == true
        }.map(\.0)
    }

    static func covers(_ scope: LiveAudioSampleIdentity, intervals: [LiveAudioSampleIdentity]) -> Bool {
        guard scope.isValid else { return false }
        var end = scope.startSample
        for value in intervals.sorted(by: { $0.startSample < $1.startSample }) {
            guard value.isValid, value.recordingGeneration == scope.recordingGeneration,
                  value.continuityID == scope.continuityID, value.approximateOrigin == scope.approximateOrigin,
                  value.startSample <= end, value.startSample >= scope.startSample,
                  value.startSample + value.sampleCount <= scope.startSample + scope.sampleCount else { return false }
            end = max(end, value.startSample + value.sampleCount)
        }
        return end == scope.startSample + scope.sampleCount
    }

    func requests() throws -> [(String, CompanionJobRequest)] {
        guard try available() else { return [] }
        let files = try spool.entries("requests")
        guard files.count <= 256 else { throw CompanionError.capacityExceeded }
        return try files.compactMap { file -> (String, CompanionJobRequest)? in
            guard file.pathExtension == "json" else { throw CompanionError.unsafeStorage }
            let id = file.deletingPathExtension().lastPathComponent
            if try invalidated(id) { return nil }
            let request = try loadRequest(id)
            guard request.speaker != nil else { return nil }
            return (id, request)
        }.sorted { $0.1.observedAt == $1.1.observedAt ? $0.0 < $1.0 : $0.1.observedAt > $1.1.observedAt }
    }

    typealias Retained = (request: CompanionJobRequest, result: CompanionResult, resultSHA256: String,
                          wording: TranscriptWordingProjection?, linked: [String: CompanionLinkedVoice],
                          pair: (quality: String, repair: String)?)

    enum ReadingMode: Sendable {
        case preferred   // a failed repair may fall back to its earlier quality reading
        case exactHit    // search and ownership must match the actual winning ID
        case reference   // an explicit recording/turn reference must never be redirected
    }

    func selected(_ id: String, mode: ReadingMode) async throws -> Retained? {
        guard let proposed = try await retained(id, includeWording: true) else { return nil }
        if mode == .reference { return proposed }
        func eligible(_ reading: Retained, after prior: CompanionSpeakerEnrichment? = nil) -> Bool {
            guard let source = reading.request.speaker, let value = reading.result.speakerEnrichment else { return false }
            // A user can replace a rejected hypothesis explicitly. One edit
            // must never unlock a different automatic turn in the same job.
            if let wording = reading.wording, wording.pending.isEmpty, !wording.revisions.isEmpty,
               wording.revisions.count == wording.enhancement.turns.count,
               wording.enhancement.turns.count == value.turns.count,
               (source.firstPassSourceIdentity ?? source.sourceIdentity) == source.sourceIdentity,
               value.turns.enumerated().allSatisfy({ index, turn in
                   guard let expected = try? TranscriptWordingProjection.samples(of: turn, in: source.sourceIdentity)
                   else { return false }
                   return wording.revisions[index] != nil && wording.samples[index] == expected
               }) { return true }
            return CompanionTranscriptSelection.admits(value, for: source, after: prior)
        }
        guard let pair = proposed.pair else {
            // No linked repair may promote itself, even via a legacy receipt.
            guard proposed.request.processingStage != .repair, eligible(proposed) else { return nil }
            return proposed
        }
        let otherID = id == pair.quality ? pair.repair : pair.quality
        guard let other = try await retained(otherID, includeWording: true),
              other.pair?.quality == pair.quality, other.pair?.repair == pair.repair else {
            throw CompanionError.staleEvidence
        }
        let quality = id == pair.quality ? proposed : other
        let repair = id == pair.quality ? other : proposed
        guard quality.request.processingStage != .repair,
              let original = quality.result.speakerEnrichment,
              let resolution = repair.result.speakerEnrichment,
              let evidence = original.qualityEvidenceSHA256 else { throw CompanionError.staleEvidence }
        var expected = quality.request
        expected.processingStage = .repair
        expected.repairBaselineSHA256 = CompanionWire.digest(Data(original.enhancedText.utf8))
        expected.repairQualityEvidenceSHA256 = evidence
        guard repair.request == expected, resolution.publishedStage(for: expected) == .repair else {
            throw CompanionError.staleEvidence
        }
        let keepQuality = eligible(quality)
        let winner: Retained?
        if eligible(repair, after: keepQuality ? original : nil) {
            winner = repair
        } else {
            winner = keepQuality ? quality : nil
        }
        if mode == .exactHit, winner?.result.jobID != id { return nil }
        return winner
    }

    func retained(_ id: String, includeWording: Bool = false) async throws -> Retained? {
        try CompanionBounds.digest(id)
        if let index = try await openIndex() {
            do {
                guard let record = try await index.record(jobID: id),
                      [.imported, .acknowledged].contains(record.stage), let bytes = record.resultPayload else {
                    try await index.close(); return nil
                }
                let request = try CompanionWire.decode(CompanionJobRequest.self, data: record.requestPayload, limit: 768 * 1024)
                try request.validate()
                guard request.sourceStoreID == spool.nativeStoreID else { throw CompanionError.nativeStoreMismatch }
                guard request.speaker != nil else { try await index.close(); return nil }
                let result = try CompanionWire.decode(CompanionResult.self, data: bytes, limit: 2 * 1024 * 1024)
                try CompanionWire.validate(result, request: request, id: id)
                try await reader.revalidate(request)
                guard try available(), let current = try await index.record(jobID: id),
                      [.imported, .acknowledged].contains(current.stage),
                      current.requestPayload == record.requestPayload, current.resultPayload == bytes else { throw CompanionError.staleEvidence }
                var wording: TranscriptWordingProjection?
                if includeWording, let enhancement = result.speakerEnrichment { wording = try await index.wordingProjection(for: enhancement) }
                let linked: [String: CompanionLinkedVoice]
                if let wording { linked = try await index.linkedVoices(for: wording.enhancement) } else { linked = [:] }
                let pair = includeWording ? try await index.acceptedSpeakerPair(for: id) : nil
                try Task.checkCancellation(); try await index.close()
                return (request, result, CompanionWire.digest(bytes), wording, linked, pair)
            } catch { try? await index.close(); throw error }
        }
        guard try available(), try invalidated(id) == false else { return nil }
        let imported = try spool.path("receipts", id, suffix: ".imported")
        guard spool.exists(imported) else { return nil }
        let request = try loadRequest(id)
        guard request.speaker != nil else { return nil }
        let bytes = try spool.read(spool.path("results", id), limit: 2 * 1024 * 1024)
        let digest = Data(CompanionWire.digest(bytes).utf8)
        guard try spool.read(imported, limit: 64) == digest else { throw CompanionError.conflictingPublication }
        let result = try CompanionWire.decode(CompanionResult.self, data: bytes, limit: 2 * 1024 * 1024)
        try CompanionWire.validate(result, request: request, id: id)
        try await reader.revalidate(request)
        guard try available(), try invalidated(id) == false, try spool.read(imported, limit: 64) == digest else { throw CompanionError.staleEvidence }
        try Task.checkCancellation()
        return (request, result, CompanionWire.digest(bytes), nil, [:], nil)
    }

    func correctWording(_ reference: CompanionTurnReference, text: String?, clientID: String, requestID: UUID,
                        admission: @escaping TranscriptCommitAdmission) async throws -> UUID {
        guard let index = try await openIndex(readOnly: false) else { throw CompanionError.unavailable }
        do {
            let revision = try await index.correctTranscriptWording(reference, text: text, clientID: clientID,
                                                                   requestID: requestID, admission: admission)
            try await index.close()
            return revision
        } catch { try? await index.close(); throw error }
    }

    func changeVoiceLink(_ reference: CompanionTurnReference, change: CompanionVoiceLinkChange, client: String, request: UUID,
                         admission: @escaping TranscriptCommitAdmission) async throws -> UUID {
        guard let index = try await openIndex(readOnly: false) else { throw CompanionError.unavailable }
        do {
            let link = try await index.changeVoiceLink(reference, change: change, client: client, request: request, admission: admission)
            try await index.close()
            return link
        } catch { try? await index.close(); throw error }
    }

    private func openIndex(readOnly: Bool = true) async throws -> CompanionDeliveryDatabase? {
        guard try available() else { return nil }
        let path = spool.root.appendingPathComponent("delivery.db").path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            guard errno == ENOENT else { throw CompanionError.unsafeStorage }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw CompanionError.unsafeStorage }
        // The writer creates its private empty file before publishing SQLite metadata.
        if info.st_size == 0 { return nil }
        let index = CompanionDeliveryDatabase(databasePath: path,
            nativeStoreID: spool.nativeStoreID, readOnly: readOnly)
        do {
            try await index.initialize()
            guard try await index.migrationComplete() else { try await index.close(); return nil }
            return index
        } catch CompanionDeliveryDatabaseError.unpublished {
            try? await index.close(); return nil
        } catch { try? await index.close(); throw error }
    }

    private func loadRequest(_ id: String) throws -> CompanionJobRequest {
        let data = try spool.read(spool.path("requests", id), limit: 768 * 1024)
        guard CompanionWire.digest(data) == id else { throw CompanionError.conflictingPublication }
        let request = try CompanionWire.decode(CompanionJobRequest.self, data: data, limit: 768 * 1024)
        try request.validate()
        guard request.sourceStoreID == spool.nativeStoreID else { throw CompanionError.nativeStoreMismatch }
        return request
    }
    private func invalidated(_ id: String) throws -> Bool {
        let path = try spool.path("receipts", id, suffix: ".invalidated")
        guard spool.exists(path) else { return false }
        guard try spool.read(path, limit: 64) == Data(id.utf8) else { throw CompanionError.conflictingPublication }
        return true
    }
    private func available() throws -> Bool {
        var info = stat()
        guard lstat(spool.root.path, &info) == 0 else {
            guard errno == ENOENT else { throw CompanionError.unsafeStorage }
            return false
        }
        for path in [spool.root, spool.root.appendingPathComponent("requests"), spool.root.appendingPathComponent("results"), spool.root.appendingPathComponent("receipts")] {
            // The writer publishes these directories and its store binding in
            // order. An offline read can race that first initialization; absent
            // components mean no published catalog yet, not corrupt ownership.
            guard lstat(path.path, &info) == 0 else {
                guard errno == ENOENT else { throw CompanionError.unsafeStorage }
                return false
            }
            guard info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw CompanionError.unsafeStorage }
        }
        let binding = spool.root.appendingPathComponent("native-store")
        guard lstat(binding.path, &info) == 0 else {
            guard errno == ENOENT else { throw CompanionError.unsafeStorage }
            return false
        }
        guard try spool.read(binding, limit: 64) == Data(spool.nativeStoreID.uuidString.utf8) else { throw CompanionError.nativeStoreMismatch }
        return true
    }
}
