import Foundation
import Shared
import SQLCipher

extension ContextDatabase {
    /// An optional side table keeps old manifest hashes and rollback readers compatible.
    /// Its first registration owns the receipt. An idempotent re-registration can never
    /// attach today's rule configuration to an older recording.
    func storeRecoverySpans(_ spans: [VoiceMarkerCaptureSpan], for manifest: AudioMediaManifest) throws {
        guard !spans.isEmpty else { return }
        guard manifest.source == .microphone, spans.count <= 128 else { throw ContextStoreError.invalidInput }
        for span in spans {
            let s = span.source
            guard s.isValid, (1...128).contains(span.rules.count), Set(span.rules).count == span.rules.count,
                  manifest.sourceRanges.contains(where: {
                    let m = $0.source
                    return m.recordingGeneration == s.recordingGeneration && m.continuityID == s.continuityID &&
                        m.approximateOrigin == s.approximateOrigin && m.sampleRate == s.sampleRate &&
                        m.startSample <= s.startSample && m.startSample + m.sampleCount >= s.startSample + s.sampleCount
                  }) else { throw ContextStoreError.invalidInput }
        }
        // An unusually fragmented optional receipt must never interrupt original audio registration.
        guard let encoded = try? encode(spans), encoded.count <= 32_768 else { return }
        try MarkerPrivacyAdmission.require(spans.map { span in
            DateInterval(start: span.source.approximateOrigin.addingTimeInterval(Double(span.source.startSample) / 16_000),
                         duration: Double(span.source.sampleCount) / 16_000)
        })
        try run("""
            CREATE TABLE IF NOT EXISTS voice_marker_capture_spans(
                manifest_id TEXT PRIMARY KEY REFERENCES audio_media_manifests(id) ON DELETE CASCADE, payload BLOB NOT NULL
            ) WITHOUT ROWID
            """, [])
        try run("INSERT INTO voice_marker_capture_spans(manifest_id,payload) VALUES(?,?)",
                [.text(manifest.id.uuidString), .blob(encoded)])
    }

    public func recoveryCaptureSpans(_ manifest: UUID) throws -> [VoiceMarkerCaptureSpan] {
        try requireInitialized()
        guard try scalar("SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='voice_marker_capture_spans')") != 0 else { return [] }
        return try readOne([VoiceMarkerCaptureSpan].self, sql: "SELECT payload FROM voice_marker_capture_spans WHERE manifest_id=?",
                           bindings: [.text(manifest.uuidString)]) ?? []
    }

    /// The SQLite transaction rechecks the complete phrase range under one captured rule
    /// revision. A silent gap, playback, rule change or missing provenance denies recovery.
    public func recoverQualityMarker(_ match: QualitySpokenMarker) throws -> UUID? {
        try requireInitialized()
        let anchor = match.anchor
        guard anchor.nativeStoreID == nativeStoreID, anchor.source == .microphone, anchor.sampleRate == 16_000, anchor.timingPrecision == .phraseAligned,
              (1...32).contains(match.manifestIDs.count), Set(match.manifestIDs).count == match.manifestIDs.count,
              anchor.startSample >= 0, anchor.endSample > anchor.startSample, anchor.endSample - anchor.startSample <= 960_000,
              anchor.approximateOrigin.timeIntervalSince1970.isFinite else { throw ContextStoreError.invalidInput }
        return try transaction {
            let stamp = VoiceMarkerRuleStamp(match.rule)
            guard let rule = try readOne(KeywordRule.self, sql: "SELECT payload FROM keyword_rules WHERE id=?",
                                         bindings: [.text(stamp.id.uuidString)]), rule == match.rule, rule.enabled,
                    ([rule.phrase] + rule.aliases).contains(match.phrase) else { return nil }
            let coverage = try match.manifestIDs.flatMap { try recoveryCaptureSpans($0) }.filter {
                let s = $0.source
                return s.recordingGeneration == anchor.recordingGeneration && s.continuityID == anchor.continuityID &&
                    s.approximateOrigin == anchor.approximateOrigin && s.sampleRate == anchor.sampleRate && $0.rules.contains(stamp)
            }.sorted { $0.source.startSample < $1.source.startSample }
            var through = anchor.startSample
            for span in coverage where span.source.startSample <= through {
                through = max(through, span.source.startSample + span.source.sampleCount)
            }
            guard through >= anchor.endSample else { return nil }
            try MarkerPrivacyAdmission.require([MarkerPrivacyAdmission.interval(anchor)])
            let candidates = try overlappingSpokenMarkers(anchor, rule: rule)
            // Two coarse earlier occurrences cannot be reassigned uniquely to a later precise turn.
            guard candidates.count <= 1 else { return nil }
            let prior = candidates.first
            if let prior {
                try MarkerPrivacyAdmission.require([MarkerPrivacyAdmission.interval(prior.observation.anchor),
                                                    MarkerPrivacyAdmission.interval(prior.marker)])
                guard !prior.suppressed else { return nil }
                if prior.observation.status == .confirmed {
                    // The user's original confirmed marker is immutable. A broad Live utterance
                    // can contain two real repetitions; associate the first precise match once.
                    if prior.observation.anchor.timingPrecision == .enclosingTimedSpan {
                        try run("""
                            CREATE TABLE IF NOT EXISTS spoken_quality_ranges(
                                occurrence_id TEXT PRIMARY KEY REFERENCES spoken_occurrences(occurrence_id) ON DELETE CASCADE,
                                start_sample INTEGER NOT NULL, end_sample INTEGER NOT NULL
                            ) WITHOUT ROWID
                            """)
                        try run("INSERT OR IGNORE INTO spoken_quality_ranges(occurrence_id,start_sample,end_sample) VALUES(?,?,?)",
                                [.text(prior.observation.occurrenceID.uuidString), .int64(anchor.startSample), .int64(anchor.endSample)])
                    }
                    return nil
                }
            }
            let command = SpokenObservationCommand(clientID: "local-quality-recovery",
                occurrenceID: prior?.observation.occurrenceID ?? UUID(), expectedRevision: prior?.observation.revision,
                status: .confirmed, anchor: anchor, ruleSnapshot: rule, matchedPhrase: match.phrase,
                explanation: prior?.observation.explanation ?? "")
            return try persistSpokenObservation(command, quality: true).marker.id
        }
    }

    /// Every stored spoken anchor is at most 60 seconds long. Use the chronological marker
    /// index for the bounded candidate set, then intersect exact samples on the original clock.
    func overlappingSpokenMarkers(_ anchor: SpokenMarkerAnchor, rule: KeywordRule) throws -> [SpokenMarkerReceipt] {
        let earliest = anchor.approximateStart.timeIntervalSince1970 - 60.001
        let latest = anchor.approximateOrigin.timeIntervalSince1970 + Double(anchor.endSample) / 16_000 + 0.001
        let hasPrecise = try scalar("SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='spoken_quality_ranges')") != 0
        let bounds = hasPrecise ? "q.start_sample,q.end_sample" : "NULL,NULL"
        let precisionJoin = hasPrecise ? "LEFT JOIN spoken_quality_ranges q ON q.occurrence_id=c.occurrence_id" : ""
        let stmt = try prepare("""
            SELECT c.occurrence_id,\(bounds) FROM timeline_markers m JOIN spoken_occurrences c ON c.marker_id=m.id
            \(precisionJoin)
            WHERE m.anchored_at>=? AND m.anchored_at<=? ORDER BY m.anchored_at,m.id LIMIT 513
            """, [.real(earliest), .real(latest)])
        defer { sqlite3_finalize(stmt) }
        var items: [SpokenMarkerReceipt] = [], scanned = 0
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return items }
            guard step == SQLITE_ROW, let id = UUID(uuidString: try textColumn(stmt, 0)),
                  let row = try spokenMarkerState(occurrenceID: id) else { throw ContextStoreError.incompatibleDatabase }
            scanned += 1
            guard scanned <= 512 else { throw ContextStoreError.capacityExceeded }
            let prior = row.observation.anchor
            let start = sqlite3_column_type(stmt, 1) == SQLITE_NULL ? prior.startSample : sqlite3_column_int64(stmt, 1)
            let end = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? prior.endSample : sqlite3_column_int64(stmt, 2)
            if row.observation.ruleSnapshot.id == rule.id && row.observation.ruleSnapshot.revision == rule.revision &&
                prior.source == anchor.source && prior.recordingGeneration == anchor.recordingGeneration &&
                prior.continuityID == anchor.continuityID && prior.approximateOrigin == anchor.approximateOrigin &&
                start < anchor.endSample && anchor.startSample < end { items.append(row) }
        }
    }
}
