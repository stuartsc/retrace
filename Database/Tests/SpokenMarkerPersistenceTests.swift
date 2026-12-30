import Foundation
import SQLCipher
import Shared
import XCTest
@testable import Database

final class SpokenMarkerPersistenceTests: XCTestCase {
    private var directory: URL!
    private var database: ContextDatabase!
    private var rule: KeywordRule!
    private let nativeID = UUID()
    private let generation = UUID()
    private let continuity = UUID()
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private var path: String { directory.appendingPathComponent("context.db").path }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("spoken-store-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = ContextDatabase(databasePath: path, nativeStoreID: nativeID)
        try await database.initialize()
        rule = try await database.saveKeywordRule(.init(phrase: "remember this", name: "Remember", meaning: "Keep this moment", enabled: true), expectedRevision: nil)
    }

    override func tearDown() async throws {
        try await database.close()
        try FileManager.default.removeItem(at: directory)
    }

    func testRestoredConversationUsesWholeRecordingClocksAndNoInventedWordTimes() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let path = "audio/2026/12/08/batch_1800000000000_microphone_A3_11111111.m4a"
        let samples = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
            startSample: 80_000, sampleCount: 240_005, sampleRate: 16_000, approximateOrigin: origin)
        let original = AudioMediaManifest(nativeStoreID: nativeID, source: .microphone, relativePath: path,
            sha256: String(repeating: "a", count: 64), frameCount: samples.sampleCount,
            sourceRanges: [.init(source: samples, batchStartSample: 0)])
        _ = try await database.registerAudioManifest(original)
        try await reopen()
        func row(_ id: Int64, file: String = path, offset: Double = 0, duration: Double = 15,
                 track: AudioSource = .microphone, pass: Int = 1) -> AudioTranscription {
            .init(id: id, sessionID: nil, text: "A complete authored phrase.", startTime: start.addingTimeInterval(offset),
                  endTime: start.addingTimeInterval(offset + duration), source: track, confidence: nil, createdAt: start,
                  audioPath: file, batchAudioPath: file, transcriptionPass: pass)
        }
        let lineage = ConversationAudioLineage()
        let requests = lineage.missingRecordingRequests(for: [
            row(1), row(2, duration: 5), row(3, offset: 2), row(4, track: .system), row(5, pass: 2),
            row(6, file: "audio/2026/12/08/batch_1800000000000_microphone_B2_22222222.m4a"),
            row(7, pass: 3), row(8, pass: 4), row(9, offset: 2, pass: 2), row(10, duration: 5, pass: 3),
            row(11, offset: 11.2, duration: 0.75, pass: 2), row(12, offset: -0.01, duration: 1, pass: 3),
            row(13, offset: 14.8, duration: 0.5, pass: 2),
            .init(id: 14, sessionID: nil, text: "A rolling preview.", startTime: start, endTime: start + 5,
                  source: .microphone, confidence: nil, createdAt: start, audioPath: path,
                  transcriptStatus: "pending", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
        ])
        let result = try await database.conversationRecordingAnchors(requests)
        XCTAssertEqual(Set(result.keys), [1, 2, 5, 7, 10, 11])
        let anchor = try XCTUnwrap(result[1])
        XCTAssertEqual(anchor.storeID, nativeID)
        XCTAssertEqual(anchor.identity, samples)
        XCTAssertEqual(anchor.samples, 80_000..<320_005)
        XCTAssertTrue(anchor.recognisedRanges.isEmpty)
        XCTAssertEqual(result[5], anchor)
        XCTAssertEqual(result[7], anchor)
        XCTAssertNil(anchor.savedSentenceEnvelope)
        XCTAssertEqual(anchor.sentencePosition, .only)
        for id: Int64 in [2, 10, 11] {
            let restored = try XCTUnwrap(result[id])
            XCTAssertEqual(restored.identity, samples)
            XCTAssertEqual(restored.samples, anchor.samples)
            XCTAssertTrue(restored.recognisedRanges.isEmpty)
            XCTAssertNil(restored.excerptGrant)
            XCTAssertEqual(restored.sentencePosition, .unknown)
        }
        XCTAssertEqual(result[2]?.savedSentenceEnvelope, 80_000..<160_016)
        XCTAssertEqual(result[10]?.savedSentenceEnvelope, result[2]?.savedSentenceEnvelope)
        XCTAssertEqual(result[11]?.savedSentenceEnvelope, 259_184..<271_216)
        XCTAssertNil(ConversationAudioAnchor(storeID: nativeID, source: .microphone, identity: samples,
            samples: anchor.samples, recognisedRanges: [anchor.samples], savedSentenceEnvelope: 259_184..<271_216))
        XCTAssertNil(ConversationAudioAnchor(storeID: nativeID, source: .microphone, identity: samples,
            samples: anchor.samples, recognisedRanges: [], savedSentenceEnvelope: 79_999..<271_216))
        lineage.register(original, rawID: 123)
        XCTAssertTrue(lineage.missingRecordingRequests(for: [row(1)]).isEmpty,
                      "Current or conflicted live registrations must take precedence over recovered whole-file ranges")
    }

    func testConversationSentencePositionsComeFromTheCompleteCommit() throws {
        let path = "audio/authored-sentences.m4a"
        let samples = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
            startSample: 80_000, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: origin)
        let manifest = AudioMediaManifest(nativeStoreID: nativeID, source: .microphone, relativePath: path,
            sha256: String(repeating: "a", count: 64), frameCount: samples.sampleCount,
            sourceRanges: [.init(source: samples, batchStartSample: 0)])
        let lineage = ConversationAudioLineage()
        lineage.register(manifest, rawID: 100)

        func record(_ text: String, start: Double, pass: Int = 2, timed: Bool = true)
            -> AudioTranscriptionQueries.TranscriptionBatchRecord {
            let words = timed ? [TranscriptionWord(word: text, start: start, end: start + 1, confidence: 0.9)] : []
            return (nil, text, origin + start, origin + start + 1, .microphone, 0.9, words,
                    path, pass, path, "transcribed", "en", "raw", nil)
        }
        func row(_ id: Int64, _ record: AudioTranscriptionQueries.TranscriptionBatchRecord) -> AudioTranscription {
            AudioTranscription(id: id, sessionID: nil, text: record.text, startTime: record.startTime,
                endTime: record.endTime, source: record.source, confidence: record.confidence, createdAt: origin,
                audioPath: path, batchAudioPath: path, transcriptionPass: record.transcriptionPass)
        }
        let first = record("First.", start: 2)
        let middle = record("Middle.", start: 9)
        let last = record("Last.", start: 13)
        lineage.savedSentences([3, 1, 2], [last, first, middle])
        let expected: [(AudioTranscription, ConversationAudioAnchor.SentencePosition)] = [
            (row(1, first), .first(followingStart: 224_000)),
            (row(2, middle), .interior),
            (row(3, last), .last(precedingEnd: 240_000))
        ]
        for (entry, position) in expected {
            let anchor = try XCTUnwrap(lineage.anchors(for: [entry], storeID: nativeID)[entry.id])
            XCTAssertEqual(anchor.sentencePosition, position)
        }

        let revised = record("Revised.", start: 9, pass: 3)
        let untimedSibling = record("Untimed.", start: 13, pass: 3, timed: false)
        lineage.savedSentences([4, 5], [revised, untimedSibling])
        let revisedAnchor = try XCTUnwrap(lineage.anchors(for: [row(4, revised)], storeID: nativeID)[4])
        XCTAssertEqual(revisedAnchor.sentencePosition, .unknown)
        XCTAssertTrue(lineage.anchors(for: [row(2, middle)], storeID: nativeID).isEmpty)
    }

    func testManualTitleAndNoteSurviveRecognitionRevisionWithoutChangingVerbatimExplanation() async throws {
        let partial = try await database.applySpokenObservation(observation(status: .provisional))
        let edited = try await database.updateMarker(.init(id: partial.marker.id, expectedRevision: partial.marker.revision,
            title: "My reviewed title", note: "My separate note"))
        let final = try await database.applySpokenObservation(observation(occurrence: partial.observation.occurrenceID,
            expected: partial.observation.revision, status: .confirmed))
        XCTAssertEqual(final.marker.title, edited.title)
        XCTAssertEqual(final.marker.note, edited.note)
        XCTAssertEqual(final.marker.userEditedAt, edited.userEditedAt)
        XCTAssertEqual(final.marker.spokenObservation?.explanation, final.observation.explanation)
        XCTAssertNotEqual(final.observation.explanation, edited.note)
        XCTAssertEqual(final.observation.anchor, partial.observation.anchor)
        let deleted = try await database.setMarkerDeleted(id: final.marker.id, expectedRevision: final.marker.revision, deleted: true)
        let restored = try await database.setMarkerDeleted(id: deleted.id, expectedRevision: deleted.revision, deleted: false)
        XCTAssertEqual(restored.userEditedAt, edited.userEditedAt)
        try await reopen()
        let retained = try await database.marker(id: restored.id, includeDeleted: false)
        XCTAssertEqual(retained, restored)
    }

    func testPartialFinalRetriesPersistImmutableRevisionsAndDistinctRepeatedOccurrences() async throws {
        let command = observation(status: .provisional)
        let partial = try await database.applySpokenObservation(command)
        let retry = try await database.applySpokenObservation(command)
        XCTAssertEqual(retry, partial)
        let final = try await database.applySpokenObservation(observation(occurrence: command.occurrenceID,
            expected: partial.observation.revision, status: .confirmed, anchor: anchor(start: 16_100, end: 20_000)))
        XCTAssertEqual(final.marker.id, partial.marker.id)
        XCTAssertEqual(final.marker.spokenObservation?.status, .confirmed)
        try await reopen()
        let firstReceipt = try await database.applySpokenObservation(command)
        XCTAssertEqual(firstReceipt, partial)
        let history = try await database.spokenObservations(occurrenceID: command.occurrenceID, afterSequence: 0, limit: 20)
        XCTAssertEqual(history.map(\.revision), [partial.observation.revision, final.observation.revision])
        let repeated = try await database.applySpokenObservation(observation(status: .confirmed, anchor: final.observation.anchor))
        XCTAssertNotEqual(repeated.marker.id, final.marker.id)
        let markers = try await database.listMarkers(.init())
        XCTAssertEqual(markers.markers.count, 2)
    }

    func testRequestConflictAndStaleObservationRevisionRejectWithoutAppending() async throws {
        let command = observation(status: .provisional)
        let partial = try await database.applySpokenObservation(command)
        let conflicting = SpokenObservationCommand(clientID: command.clientID, requestID: command.requestID,
            occurrenceID: command.occurrenceID, expectedRevision: nil, status: .withdrawn, anchor: command.anchor,
            ruleSnapshot: rule, matchedPhrase: rule.phrase, explanation: "Changed request")
        await assertError(.requestConflict) { _ = try await self.database.applySpokenObservation(conflicting) }
        await assertError(.revisionConflict) {
            _ = try await self.database.applySpokenObservation(self.observation(occurrence: command.occurrenceID, expected: UUID(), status: .confirmed))
        }
        let history = try await database.spokenObservations(occurrenceID: command.occurrenceID, afterSequence: 0, limit: 20)
        XCTAssertEqual(history, [partial.observation])
    }

    func testUserUndoneOccurrenceStaysSuppressedAcrossLateFinalAndReopen() async throws {
        let partial = try await database.applySpokenObservation(observation(status: .provisional))
        let deleted = try await database.setMarkerDeleted(id: partial.marker.id, expectedRevision: partial.marker.revision, deleted: true)
        try await reopen()
        let final = try await database.applySpokenObservation(observation(occurrence: partial.observation.occurrenceID,
            expected: partial.observation.revision, status: .confirmed))
        XCTAssertTrue(final.suppressed)
        XCTAssertEqual(final.marker, deleted)
        let active = try await database.listMarkers(.init())
        XCTAssertTrue(active.markers.isEmpty)
        let state = try await database.spokenMarkerState(occurrenceID: partial.observation.occurrenceID)
        XCTAssertEqual(state?.observation.status, .confirmed)
        XCTAssertEqual(state?.marker.deletedAt, deleted.deletedAt)
    }

    func testConfirmedAnchorCannotMoveAfterWithdrawalAndContextPinRemainsIndependent() async throws {
        let final = try await database.applySpokenObservation(observation(status: .confirmed))
        let pinned = try await database.saveContextRange(markerID: final.marker.id,
            range: .init(start: origin, end: origin.addingTimeInterval(60), explanation: "Pinned by user", ownership: .pinned), expectedRevision: nil)
        await assertError(.confirmedAnchorConflict) {
            _ = try await self.database.applySpokenObservation(self.observation(occurrence: final.observation.occurrenceID,
                expected: final.observation.revision, status: .confirmed, anchor: self.anchor(start: 17_000, end: 20_000)))
        }
        let withdrawn = try await database.applySpokenObservation(observation(occurrence: final.observation.occurrenceID,
            expected: final.observation.revision, status: .withdrawn))
        XCTAssertNil(withdrawn.marker.deletedAt)
        let active = try await database.listMarkers(.init())
        XCTAssertTrue(active.markers.isEmpty)
        await assertError(.confirmedAnchorConflict) {
            _ = try await self.database.applySpokenObservation(self.observation(occurrence: final.observation.occurrenceID,
                expected: withdrawn.observation.revision, status: .confirmed, anchor: self.anchor(start: 17_000, end: 20_000)))
        }
        let restored = try await database.applySpokenObservation(observation(occurrence: final.observation.occurrenceID,
            expected: withdrawn.observation.revision, status: .confirmed))
        let ranges = try await database.listContextRanges(markerID: restored.marker.id, limit: 64)
        XCTAssertEqual(ranges, [pinned])
    }

    func testInvalidAndSystemProvenanceAndUnconfiguredRulesAreRejected() async throws {
        await assertError(.invalidInput) { _ = try await self.database.applySpokenObservation(self.observation(status: .confirmed, anchor: self.anchor(source: .system))) }
        await assertError(.invalidInput) { _ = try await self.database.applySpokenObservation(self.observation(status: .confirmed, anchor: self.anchor(storeID: UUID()))) }
        await assertError(.invalidInput) { _ = try await self.database.applySpokenObservation(self.observation(status: .confirmed, anchor: self.anchor(start: -1, end: 10))) }
        let unknown = KeywordRule(phrase: rule.phrase, name: rule.name, meaning: rule.meaning, enabled: true)
        let command = SpokenObservationCommand(occurrenceID: UUID(), status: .confirmed, anchor: anchor(), ruleSnapshot: unknown,
                                               matchedPhrase: unknown.phrase, explanation: "Unknown rule")
        await assertError(.ruleUnavailable) { _ = try await self.database.applySpokenObservation(command) }
        let page = try await database.listMarkers(.init())
        XCTAssertTrue(page.markers.isEmpty)
    }

    func testManifestRegistrationReopenIntersectionAndMediaRemainSeparateFromRecognition() async throws {
        let spoken = try await database.applySpokenObservation(observation(status: .confirmed))
        let before = try await database.audioManifests(intersecting: spoken.observation.anchor, limit: 20)
        XCTAssertTrue(before.isEmpty)
        let media = manifest(start: 0, count: 32_000)
        let saved = try await database.registerAudioManifest(media)
        let retry = try await database.registerAudioManifest(media)
        XCTAssertEqual(saved, retry)
        try await reopen()
        let found = try await database.audioManifests(intersecting: anchor(), limit: 20)
        XCTAssertEqual(found, [media])
        let exact = try await database.audioManifest(relativePath: media.relativePath)
        XCTAssertEqual(exact, media)
        let absent = try await database.audioManifest(relativePath: "audio/unregistered.m4a")
        XCTAssertNil(absent)
        let boundary = try await database.audioManifests(intersecting: anchor(start: 32_000, end: 33_000), limit: 20)
        XCTAssertTrue(boundary.isEmpty)
        let state = try await database.spokenMarkerState(occurrenceID: spoken.observation.occurrenceID)
        XCTAssertEqual(state?.observation, spoken.observation)
    }

    func testCanonicalRecoveryManifestRemainsLocalAndRejectsOtherWaveFiles() async throws {
        let source = manifest(start: 0, count: 16_000)
        let path = "audio/2027/01/15/batch_1800000000000_microphone_12345678-1234-1234-1234-123456789abc_recovery.wav"
        func recording(at path: String) -> AudioMediaManifest {
            AudioMediaManifest(nativeStoreID: nativeID, relativePath: path, sha256: source.sha256,
                               frameCount: source.frameCount, sourceRanges: source.sourceRanges)
        }
        _ = try await database.setCompanionEnrollment(enabled: true)
        let recovery = recording(at: path)
        let registered = try await database.registerAudioManifest(recovery)
        let loaded = try await database.audioManifest(relativePath: path)
        let candidate = try await database.companionBatchCandidate(manifestID: recovery.id)
        XCTAssertEqual(registered, recovery)
        XCTAssertEqual(loaded, recovery)
        XCTAssertNil(candidate)

        _ = try await database.registerAudioManifest(source)
        let normal = try await database.companionBatchCandidate(manifestID: source.id)
        XCTAssertEqual(normal?.manifest, source)

        for unsafe in ["audio/ordinary.wav", String(path.dropFirst("audio/2027/01/15/".count)),
                       path.replacingOccurrences(of: "/01/15/", with: "/../15/")] {
            await assertError(.invalidInput) { _ = try await self.database.registerAudioManifest(recording(at: unsafe)) }
        }
    }

    func testMediaOverlapConflictingRetryAndUnsafeMappingsAreRejected() async throws {
        let first = manifest(start: 0, count: 32_000)
        _ = try await database.registerAudioManifest(first)
        let conflict = AudioMediaManifest(id: first.id, nativeStoreID: nativeID, relativePath: first.relativePath,
            sha256: String(repeating: "b", count: 64), frameCount: first.frameCount, sourceRanges: first.sourceRanges)
        await assertError(.requestConflict) { _ = try await self.database.registerAudioManifest(conflict) }
        let overlappingFile = try await database.registerAudioManifest(manifest(start: 31_000, count: 16_000))
        let alternatives = try await database.audioManifests(intersecting: anchor(start: 31_000, end: 32_000), limit: 20)
        XCTAssertEqual(Set(alternatives.map(\.id)), [first.id, overlappingFile.id])
        _ = try await database.registerAudioManifest(manifest(start: 32_000, count: 16_000)) // Adjacent ranges are distinct.
        let duplicated = AudioMediaManifest(nativeStoreID: nativeID, relativePath: "audio/duplicated.m4a",
            sha256: String(repeating: "a", count: 64), frameCount: 64_000,
            sourceRanges: [first.sourceRanges[0], .init(source: first.sourceRanges[0].source, batchStartSample: 32_000)])
        await assertError(.mediaMappingConflict) { _ = try await self.database.registerAudioManifest(duplicated) }
        let unsafe = AudioMediaManifest(nativeStoreID: nativeID, relativePath: "audio/../recording.db",
            sha256: String(repeating: "a", count: 64), frameCount: 16_000, sourceRanges: first.sourceRanges)
        await assertError(.invalidInput) { _ = try await self.database.registerAudioManifest(unsafe) }
        let system = AudioMediaManifest(nativeStoreID: nativeID, source: .system, relativePath: "audio/system.m4a",
            sha256: String(repeating: "a", count: 64), frameCount: first.frameCount, sourceRanges: first.sourceRanges)
        let savedSystem = try await database.registerAudioManifest(system)
        XCTAssertEqual(savedSystem, system)
        let spokenMedia = try await database.audioManifests(intersecting: anchor(), limit: 20)
        XCTAssertEqual(spokenMedia, [first], "A spoken microphone marker cannot open the matching Mac playback clock")
        let unknown = AudioMediaManifest(nativeStoreID: nativeID, source: .unknown, relativePath: "audio/unknown.m4a",
            sha256: first.sha256, frameCount: first.frameCount, sourceRanges: first.sourceRanges)
        await assertError(.invalidInput) { _ = try await self.database.registerAudioManifest(unknown) }
    }

    func testVersionOneContextMigratesAdditivelyWithoutChangingManualMarker() async throws {
        let manual = try await database.createManualMarker(.init(anchoredAt: origin))
        try await database.close()
        // Reconstruct the actual V1 shape to exercise the additive migration on a private file.
        try sql("""
            DROP TABLE audio_session_settings_commands; DROP TABLE audio_session_settings;
            DROP TABLE companion_batch_candidates; DROP TABLE companion_enrollments;
            DROP TABLE context_range_revisions; DROP TABLE context_proposals; DROP TABLE context_proposal_heads;
            DROP INDEX context_ranges_active; ALTER TABLE marker_context_ranges DROP COLUMN active;
            DROP TABLE audio_media_ranges; DROP TABLE audio_media_manifests;
            DROP TABLE spoken_commands; DROP TABLE spoken_observations; DROP TABLE spoken_occurrences;
            ALTER TABLE timeline_markers DROP COLUMN spoken_state; PRAGMA user_version=1;
            """)
        database = ContextDatabase(databasePath: path, nativeStoreID: nativeID)
        try await database.initialize()
        let retained = try await database.marker(id: manual.id, includeDeleted: false)
        XCTAssertEqual(retained, manual)
        _ = try await database.applySpokenObservation(observation(status: .confirmed))
    }

    func testObservationHistoryRejectsInPlaceMutationAndReceiptFailureRollsBack() async throws {
        let first = try await database.applySpokenObservation(observation(status: .provisional))
        XCTAssertThrowsError(try sql("UPDATE spoken_observations SET payload=x'00'"))
        XCTAssertThrowsError(try sql("DELETE FROM spoken_observations"))
        try sql("CREATE TRIGGER reject_spoken_receipt BEFORE INSERT ON spoken_commands BEGIN SELECT RAISE(ABORT,'injected'); END")
        let final = observation(occurrence: first.observation.occurrenceID, expected: first.observation.revision, status: .confirmed)
        do { _ = try await database.applySpokenObservation(final); XCTFail("Receipt failure must roll back") } catch { }
        let state = try await database.spokenMarkerState(occurrenceID: first.observation.occurrenceID)
        XCTAssertEqual(state, first)
        try sql("DROP TRIGGER reject_spoken_receipt")
        _ = try await database.applySpokenObservation(final)
    }

    func testQualityDistinguishesTwoRepeatsInsideOneBroadLiveMarkerWithoutBackfillingLegacyRules() async throws {
        let legacy = manifest(start: 0, count: 80_000)
        let captured = manifest(start: 0, count: 80_000)
        let proof = VoiceMarkerCaptureSpan(source: captured.sourceRanges[0].source, rules: [VoiceMarkerRuleStamp(rule)])
        _ = try await database.registerAudioManifest(legacy)
        _ = try await database.registerAudioManifest(legacy, markerCoverage: [proof])
        _ = try await database.registerAudioManifest(captured, markerCoverage: [proof])
        let unproven = try await database.recoveryCaptureSpans(legacy.id)
        XCTAssertTrue(unproven.isEmpty)
        let original = try await database.applySpokenObservation(observation(status: .confirmed, anchor: anchor(start: 0, end: 65_000)))
        func match(_ start: Int64, file: UUID) -> QualitySpokenMarker {
            .init(anchor: .init(nativeStoreID: nativeID, recordingGeneration: generation, continuityID: continuity,
                        startSample: start, endSample: start+8_000, approximateOrigin: origin, timingPrecision: .phraseAligned),
                  rule: rule, phrase: rule.phrase, manifestIDs: [file])
        }
        let rejected = try await database.recoverQualityMarker(match(70_000, file: legacy.id))
        let first = try await database.recoverQualityMarker(match(8_000, file: captured.id))
        XCTAssertNil(rejected); XCTAssertNil(first)
        let left = manifest(start: 80_000, count: 2_999), right = manifest(start: 83_000, count: 20_000)
        for file in [left, right] {
            _ = try await database.registerAudioManifest(file, markerCoverage: [.init(source: file.sourceRanges[0].source, rules: [VoiceMarkerRuleStamp(rule)])])
        }
        let gap = QualitySpokenMarker(anchor: match(81_000, file: left.id).anchor, rule: rule, phrase: rule.phrase, manifestIDs: [left.id, right.id])
        let missingSample = try await database.recoverQualityMarker(gap)
        XCTAssertNil(missingSample)
        try await reopen()
        let second = try await database.recoverQualityMarker(match(40_000, file: captured.id))
        XCTAssertNotNil(second)
        _ = try await database.recoverQualityMarker(match(40_002, file: captured.id))
        _ = try await database.recoverQualityMarker(match(8_010, file: captured.id))
        let markers = try await database.listMarkers(.init()).markers
        XCTAssertEqual(markers.map(\.id), [try XCTUnwrap(second), original.marker.id])
        XCTAssertEqual(markers.last, original.marker)
    }

    private func observation(occurrence: UUID = UUID(), expected: UUID? = nil, status: SpokenRecognitionStatus,
                             anchor: SpokenMarkerAnchor? = nil) -> SpokenObservationCommand {
        .init(occurrenceID: occurrence, expectedRevision: expected, status: status, anchor: anchor ?? self.anchor(),
              ruleSnapshot: rule, matchedPhrase: rule.phrase, explanation: "Matched configured microphone phrase")
    }

    private func anchor(start: Int64 = 16_000, end: Int64 = 20_000, source: AudioSource = .microphone,
                        storeID: UUID? = nil) -> SpokenMarkerAnchor {
        .init(nativeStoreID: storeID ?? nativeID, source: source, recordingGeneration: generation, continuityID: continuity,
              startSample: start, endSample: end, approximateOrigin: origin, timingPrecision: .enclosingTimedSpan)
    }

    private func manifest(start: Int64, count: Int64) -> AudioMediaManifest {
        .init(nativeStoreID: nativeID, relativePath: "audio/\(UUID()).m4a", sha256: String(repeating: "a", count: 64), frameCount: count,
              sourceRanges: [.init(source: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: start, sampleCount: count, sampleRate: 16_000, approximateOrigin: origin), batchStartSample: 0)])
    }

    private func reopen() async throws {
        try await database.close()
        database = ContextDatabase(databasePath: path, nativeStoreID: nativeID)
        try await database.initialize()
    }

    private func assertError(_ expected: ContextStoreError, operation: () async throws -> Void,
                             file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? ContextStoreError, expected, file: file, line: line) }
    }

    private func sql(_ query: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw ContextStoreError.incompatibleDatabase }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "SQLite test", code: Int(sqlite3_errcode(db)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }
}
