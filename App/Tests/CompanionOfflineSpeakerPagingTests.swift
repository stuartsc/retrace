import Database
import Foundation
import Shared
import Storage
import XCTest
@testable import App

final class CompanionOfflineSpeakerPagingTests: XCTestCase {
    func testLiveAllHistoryPagesRetainedTurnsWhileDisconnected() async throws {
        let fixture = try await Fixture.make()
        let older = try await fixture.publish(offset: 0, text: "An earlier conversation")
        let newer = try await fixture.publish(offset: 10, text: "A later conversation")
        try await fixture.indexAndRemoveLegacyFiles([older.jobID, newer.jobID])
        try await fixture.owner.configure(nil)

        let to = fixture.time.addingTimeInterval(20)
        let first = try await fixture.owner.speakerHistory(from: .distantPast, to: to, limit: 1)
        XCTAssertEqual(first.items.map(\.jobID), [newer.jobID])
        let next = try XCTUnwrap(first.nextCursor)
        let second = try await fixture.owner.speakerHistory(from: .distantPast, to: to, before: next, limit: 1)
        XCTAssertEqual(second.items.map(\.jobID), [older.jobID])
        XCTAssertNil(second.nextCursor)

        let empty = try await fixture.owner.speakerHistory(from: .distantPast, to: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertFalse(empty.incomplete)
        do {
            _ = try await fixture.owner.speakerPresentations(from: .distantPast, to: to)
            XCTFail("External speaker queries still require valid timestamps")
        } catch CompanionError.invalidPayload {}
        try await fixture.close()
    }

    func testSpeakerHistoryIntersectsTheExactTimestampDomain() throws {
        let epoch = Date(timeIntervalSince1970: 0)
        let upper = Date(timeIntervalSince1970: 253_402_300_000)
        let range = try XCTUnwrap(CompanionBounds.speakerHistoryInterval(from: epoch, to: upper))
        XCTAssertEqual(range.lowerBound.timeIntervalSinceReferenceDate, epoch.timeIntervalSinceReferenceDate.nextUp)
        XCTAssertEqual(range.upperBound.timeIntervalSinceReferenceDate, upper.timeIntervalSinceReferenceDate.nextDown)
        XCTAssertNoThrow(try CompanionBounds.date(range.lowerBound))
        XCTAssertNoThrow(try CompanionBounds.date(range.upperBound))
        XCTAssertNil(try CompanionBounds.speakerHistoryInterval(from: upper, to: upper))
        XCTAssertThrowsError(try CompanionBounds.speakerHistoryInterval(from: upper, to: epoch))
        XCTAssertThrowsError(try CompanionBounds.speakerHistoryInterval(from: Date(timeIntervalSinceReferenceDate: .infinity), to: upper))
        let precise = Date(timeIntervalSinceReferenceDate: 0.123456789)
        XCTAssertEqual(try CompanionBounds.speakerHistoryInterval(from: .distantPast, to: precise)?.upperBound, precise)
    }

    func testDisconnectedCompletedEnrichmentOwnsRepairButQueuedWorkDoesNot() async throws {
        let fixture = try await Fixture.make()
        let completed = try await fixture.publish(offset: 0, text: "Retained completed recording")
        let pending = try await fixture.publish(offset: 10, text: "Pending recording")
        try await fixture.indexAndRemoveLegacyFiles([completed.jobID], queuedIDs: [pending.jobID])
        try await fixture.owner.configure(nil)
        let completeOwned = await fixture.owner.ownsFirstPassRepair(rowID: completed.rowID)
        let pendingOwned = await fixture.owner.ownsFirstPassRepair(rowID: pending.rowID)
        XCTAssertTrue(completeOwned)
        XCTAssertFalse(pendingOwned)
        _ = try await fixture.audio.deleteTranscription(id: completed.rowID)
        fixture.owner.sourceChanged(refreshContext: false)
        let deletedOwned = await fixture.owner.ownsFirstPassRepair(rowID: completed.rowID)
        XCTAssertFalse(deletedOwned, "Retained ownership still requires the current exact source")
        try await fixture.close()
    }

    func testDeletedFirstImportedJobCannotStarveValidSpeakerHistoryAfterDisconnect() async throws {
        try await exerciseDeletedFirst(indexed: false)
    }

    func testIndexedRetainedSpeakerHistoryWorksAfterLegacyFilesAreRemovedAndTransportDisconnects() async throws {
        try await exerciseDeletedFirst(indexed: true)
    }

    func testEditedWordsAppearInExactTurnSearchAndRejectStalePlaybackWhenCompanionIsOffline() async throws {
        let fixture = try await Fixture.make()
        let saved = try await fixture.publish(offset: 0, text: "Authored first pass")
        try await fixture.indexAndRemoveLegacyFiles([saved.jobID])
        let before = try await fixture.owner.speakerPresentation(jobID: saved.jobID)
        let reference = try XCTUnwrap(before?.turnReferences.first)
        let original = try await fixture.owner.resolveTurn(reference)
        let revision = try await fixture.owner.correctTranscriptWording(reference, text: "Exact corrected words")
        let after = try await fixture.owner.speakerPresentation(jobID: saved.jobID)
        let correctedRef = try XCTUnwrap(after?.turnReferences.first)
        let corrected = try await fixture.owner.resolveTurn(correctedRef)
        XCTAssertNotEqual(reference, correctedRef)
        XCTAssertEqual(after?.wordingRevisions[0], revision)
        XCTAssertEqual(corrected.turn.text, "Exact corrected words")
        XCTAssertEqual(original.sourceIdentity, corrected.sourceIdentity)
        XCTAssertEqual(corrected.firstPassText, "Authored first pass")
        do { _ = try await fixture.owner.resolveTurn(reference); XCTFail("Stale editor may not play a different turn") }
        catch { XCTAssertEqual(error as? CompanionError, .staleEvidence) }
        let result = try await fixture.owner.searchSpeakerPresentations(query: "corrected words")
        XCTAssertEqual(result.items.map(\.jobID), [saved.jobID])
        _ = try await fixture.audio.deleteTranscription(id: saved.rowID)
        fixture.owner.sourceChanged(refreshContext: false)
        let hidden = try await fixture.owner.searchSpeakerPresentations(query: "corrected words")
        XCTAssertTrue(hidden.items.isEmpty)
        try await fixture.close()
    }

    func testExplicitVoiceLinksFollowProvenVoicesAcrossRecordingsAndUndoAfterRestart() async throws {
        let fixture = try await Fixture.make(), clock = (UUID(), UUID())
        let a = try await fixture.publish(offset: 0, text: "First voice", tracked: "A", clock: clock)
        let b = try await fixture.publish(offset: 10, text: "Second voice", tracked: "B", clock: clock)
        let later = try await fixture.publish(offset: 20, text: "Continuing voice", tracked: "A", clock: clock)
        let unrelated = try await fixture.publish(offset: 30, text: "Other voice", tracked: "A")
        let unknown = try await fixture.publish(offset: 35, text: "Uncertain identity")
        try await fixture.indexAndRemoveLegacyFiles([a.jobID,b.jobID,later.jobID,unrelated.jobID,unknown.jobID])
        func ref(_ owner: CompanionController, _ id: String) async throws -> CompanionTurnReference {
            let row = try await owner.speakerPresentation(jobID: id)
            return try XCTUnwrap(row?.turnReferences.first)
        }
        let first = try await ref(fixture.owner,a.jobID), second = try await ref(fixture.owner,b.jobID)
        let uncertain = try await ref(fixture.owner,unknown.jobID)
        do { _ = try await fixture.owner.changeVoiceLink(first, change: .link(with: uncertain, displayName: "Authored name")); XCTFail("Unknown voice") }
        catch { XCTAssertEqual(error as? CompanionError, .invalidPayload) }
        let request = UUID(), change = CompanionVoiceLinkChange.link(with: second, displayName: "Authored name")
        let id = try await fixture.owner.changeVoiceLink(first, change: change, request: request)
        let replay = try await fixture.owner.changeVoiceLink(first, change: change, request: request)
        XCTAssertEqual(id,replay)
        let continuing = try await fixture.owner.resolveTurn(ref(fixture.owner,later.jobID))
        XCTAssertEqual(continuing.displayLabel,"Authored name")
        XCTAssertEqual(continuing.speakerStatus,.manualName)
        let other = try await fixture.owner.resolveTurn(ref(fixture.owner,unrelated.jobID))
        XCTAssertEqual(other.displayLabel,"Speaker A")
        do { _ = try await fixture.owner.resolveTurn(first); XCTFail("Stale mapping") }
        catch { XCTAssertEqual(error as? CompanionError,.staleEvidence) }
        let fixed = CompanionSpeakerCorrectionCommand(jobID: later.jobID, speakerID: continuing.turn.speakerID, displayName: "Recording-specific name", expectedRevision: nil)
        _ = try await fixture.owner.correctSpeaker(fixed)
        let specific = try await fixture.owner.resolveTurn(ref(fixture.owner,later.jobID))
        XCTAssertEqual(specific.displayLabel,"Recording-specific name")
        try await fixture.owner.close()
        let recall = ProgressiveRecallService(database: fixture.database, adapter: fixture.adapter, configuration: { Shared.CaptureConfig() },
            imageReader: { _ in throw EvidenceUnavailableReason.recordingMissing })
        let restarted = CompanionController(storageRoot: fixture.root.appendingPathComponent("companion"), nativeStoreID: fixture.native,
            databasePath: fixture.root.appendingPathComponent("recording.db").path, adapter: fixture.adapter, recall: recall, markers: fixture.markers,
            verifiedBytes: { try await fixture.media.verifiedBytes(for: $0) }, policy: {})
        let current = try await ref(restarted,a.jobID)
        let readBack = try await restarted.resolveTurn(current)
        XCTAssertEqual(readBack.displayLabel,"Authored name")
        _ = try await restarted.changeVoiceLink(current, change: .unlink(id: id))
        let restored = try await restarted.resolveTurn(ref(restarted,b.jobID))
        XCTAssertEqual(restored.displayLabel,"Speaker B")
        let preserved = try await restarted.resolveTurn(ref(restarted,later.jobID))
        XCTAssertEqual(preserved.displayLabel,"Recording-specific name")
        try await restarted.close()
        try await fixture.close()
    }

    private func exerciseDeletedFirst(indexed: Bool) async throws {
        let fixture = try await Fixture.make()
        let older = try await fixture.publish(offset: 0, text: "Retained older recording")
        let newer = try await fixture.publish(offset: 10, text: "Deleted newer recording")
        if indexed { try await fixture.indexAndRemoveLegacyFiles([older.jobID, newer.jobID]) }
        let first = try await fixture.owner.speakerPresentations(from: fixture.time.addingTimeInterval(-1),
            to: fixture.time.addingTimeInterval(20), limit: 1)
        XCTAssertEqual(first.items.map(\.jobID), [newer.jobID])
        XCTAssertNotNil(first.nextCursor)
        _ = try await fixture.audio.deleteTranscription(id: newer.rowID)
        fixture.owner.sourceChanged(refreshContext: false)
        try await fixture.owner.configure(nil)
        let offline = try await fixture.owner.speakerPresentations(from: fixture.time.addingTimeInterval(-1),
            to: fixture.time.addingTimeInterval(20), limit: 1)
        XCTAssertEqual(offline.items.map(\.jobID), [older.jobID])
        XCTAssertEqual(offline.items.first?.firstPassText, "Retained older recording")
        XCTAssertTrue(offline.incomplete)
        XCTAssertNil(offline.nextCursor, "The deleted request must advance the bounded cursor")
        let resumed = try await fixture.owner.speakerPresentations(from: fixture.time.addingTimeInterval(-1),
            to: fixture.time.addingTimeInterval(20), before: first.nextCursor, limit: 1)
        XCTAssertEqual(resumed.items.map(\.jobID), [older.jobID])
        let state = await fixture.owner.status()
        XCTAssertEqual(state.state, .unconfigured)
        try await fixture.close()
    }

    private struct Fixture {
        let root: URL
        let database: DatabaseManager
        let adapter: DataAdapter
        let audio: AudioTranscriptionQueries
        let markers: TimelineMarkerService
        let media: MarkerAudioMediaService
        let owner: CompanionController
        let native: UUID
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        static func make() async throws -> Self {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let path = root.appendingPathComponent("recording.db").path
            let database = DatabaseManager(databasePath: path)
            try await database.initialize()
            let pointer = await database.getConnection()
            let audio = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
            let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
                retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
                retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
            try await adapter.initialize()
            let native = try await adapter.evidenceStoreID(source: .native)
            let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { native })
            let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { native })
            let recall = ProgressiveRecallService(database: database, adapter: adapter, configuration: { Shared.CaptureConfig() },
                imageReader: { _ in throw EvidenceUnavailableReason.recordingMissing })
            let owner = CompanionController(storageRoot: root.appendingPathComponent("companion"), nativeStoreID: native,
                databasePath: path, adapter: adapter, recall: recall, markers: markers,
                verifiedBytes: { try await media.verifiedBytes(for: $0) }, policy: {})
            let spool = CompanionSpool(root: root.appendingPathComponent("companion/delivery"), nativeStoreID: native)
            try spool.initialize()
            return .init(root: root, database: database, adapter: adapter, audio: audio, markers: markers, media: media, owner: owner, native: native)
        }
        func publish(offset: TimeInterval, text: String, tracked: String? = nil, clock: (UUID, UUID)? = nil) async throws -> (jobID: String, rowID: Int64) {
            let start = time.addingTimeInterval(offset)
            let samples = (0..<32000).map { Int16(sin(Double($0) * 2 * .pi * 220 / 16000) * 4000) }
            let pcm = samples.withUnsafeBytes { Data($0) }
            let saved = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(audioData: pcm, timestamp: start, source: .microphone)
            let rowID = try await audio.insertTranscription(sessionID: nil, text: text, startTime: start,
                endTime: start.addingTimeInterval(2), source: .microphone, confidence: nil, words: [],
                audioPath: saved.filePath, transcriptionPass: 1, batchAudioPath: saved.filePath)
            let sample = clock == nil ? 0 : Int64(offset * 16000)
            let identity = LiveAudioSampleIdentity(recordingGeneration: clock?.0 ?? UUID(), continuityID: clock?.1 ?? UUID(),
                startSample: sample, sampleCount: 32000, sampleRate: 16000, approximateOrigin: clock == nil ? start : time)
            let manifest = try await media.register(.init(rawBatchID: rowID, relativePath: saved.filePath,
                fileURL: root.appendingPathComponent(saved.filePath), fileSize: saved.fileSize, frameCount: 32000,
                sampleRate: 16000, channels: 1, source: .microphone, startTimestamp: start,
                endTimestamp: start.addingTimeInterval(2), sourceRanges: [.init(source: identity, batchStartSample: 0)]))
            let rows = try await audio.getContextBatchEntries(batchAudioPath: saved.filePath)
            let request = CompanionJobRequest(sourceStoreID: native, observedAt: start,
                speaker: .init(sourceIdentity: identity, firstPassText: text,
                    media: [.init(sha256: manifest.sha256, byteCount: Int(saved.fileSize),
                        mediaID: CompanionWire.digest(Data(manifest.id.uuidString.lowercased().utf8)),
                        offsetSamples: 0, countSamples: 32000, sourceStartSample: sample)],
                    firstPassReferences: try CompanionTranscriptSnapshot.firstPassReferences(for: rows, nativeStoreID: native)))
            let bytes = try CompanionWire.encode(request), id = CompanionWire.digest(bytes)
            let sourceObject = try JSONSerialization.jsonObject(with: CompanionWire.encode(identity))
            var turn: [String: Any] = ["start": 0, "end": 2, "text": text, "speakerID": id + ":state:unknown",
                                       "speakerLabel": "Unknown speaker", "speakerStatus": "unknown"]
            if let tracked {
                turn["speakerID"] = id + ":cluster:" + tracked
                turn["speakerLabel"] = "Speaker " + tracked
                turn["continuitySpeakerID"] = CompanionWire.digest(Data(tracked.utf8))
                turn["continuitySpeakerLabel"] = "Speaker " + tracked
            }
            let result: [String: Any] = ["version": 1, "jobID": id, "kind": "speaker", "sourceStoreID": native.uuidString,
                "speakerEnrichment": ["sourceIdentity": sourceObject, "firstPassSHA256": CompanionWire.digest(Data(text.utf8)),
                    "enhancedText": text, "automaticNamesCalibrated": false, "modelFingerprint": String(repeating: "a", count: 64),
                    "turns": [turn]]]
            let resultBytes = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            let spool = CompanionSpool(root: root.appendingPathComponent("companion/delivery"), nativeStoreID: native)
            try spool.publish(bytes, to: spool.path("requests", id))
            try spool.publish(resultBytes, to: spool.path("results", id))
            try spool.publish(Data(CompanionWire.digest(resultBytes).utf8), to: spool.path("receipts", id, suffix: ".imported"))
            return (id, rowID)
        }
        func indexAndRemoveLegacyFiles(_ ids: [String], queuedIDs: [String] = []) async throws {
            let spool = CompanionSpool(root: root.appendingPathComponent("companion/delivery"), nativeStoreID: native)
            let index = CompanionDeliveryDatabase(databasePath: spool.root.appendingPathComponent("delivery.db").path, nativeStoreID: native)
            try await index.initialize()
            for id in ids {
                try await index.importLegacy(requestPayload: spool.read(spool.path("requests", id), limit: 768 * 1024),
                    resultPayload: spool.read(spool.path("results", id), limit: 2 * 1024 * 1024), stage: .imported)
            }
            for id in queuedIDs {
                try await index.importLegacy(requestPayload: spool.read(spool.path("requests", id), limit: 768 * 1024),
                    resultPayload: nil, stage: .queued)
            }
            try await index.completeLegacyMigration(); try await index.close()
            for id in ids {
                try FileManager.default.removeItem(at: spool.path("requests", id))
                try FileManager.default.removeItem(at: spool.path("results", id))
                try FileManager.default.removeItem(at: spool.path("receipts", id, suffix: ".imported"))
            }
        }
        func close() async throws {
            try await owner.close(); try await markers.close(); await adapter.shutdown(); try await database.close()
            try FileManager.default.removeItem(at: root)
        }
    }
}
