import Database
import Foundation
import Shared
import Storage
import XCTest
@testable import App

final class CompanionDeliveryRecoveryTests: XCTestCase {
    func testNativeDraftWithoutBatchPathBuildsExactCompanionJob() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.manifest.sourceRanges[0].source
        let id = try await fixture.audio.insertRawBatch(startTime: source.approximateOrigin,
            endTime: source.approximateOrigin.addingTimeInterval(4), source: .microphone,
            audioPath: fixture.manifest.relativePath, audioSize: Int64(fixture.bytes.count))
        let pendingValue = try await fixture.audio.getFirstPassPendingBatch(preferRecent: false)
        let pending = try XCTUnwrap(pendingValue)
        XCTAssertEqual(pending.id, id)
        let updated = try await fixture.audio.updatePendingRawBatchOutcome(pending, text: "Native draft words",
            transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.nativeFirstPassPending + "," + AudioPreparationMetadata.firstPassRepairPending)
        XCTAssertTrue(updated)
        let rows = try await fixture.audio.getContextBatchEntries(batchAudioPath: fixture.manifest.relativePath)
        XCTAssertEqual(rows.count, 1); XCTAssertNil(rows.first?.batchAudioPath)
        let plan = try CompanionBatchPlan(manifest: fixture.manifest, records: rows, nativeStoreID: fixture.native, enrollmentID: UUID())
        let request = plan.request(window: plan.identity, byteCount: fixture.bytes.count)
        try request.validate()
        XCTAssertEqual(request.speaker?.firstPassReferences.first?.rowID, id)
        XCTAssertEqual(request.speaker?.firstPassText, "Native draft words")
        try await fixture.close()
    }
    func testSurvivingPartialCoverageCannotOwnWholeFirstPassRepair() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let whole = fixture.identity(start: 0, count: 64000)
        let first = fixture.identity(start: 0, count: 16000)
        let last = fixture.identity(start: 32000, count: 32000)
        XCTAssertFalse(CompanionSpeakerCatalog.covers(whole, intervals: [first, last]))
        XCTAssertTrue(CompanionSpeakerCatalog.covers(whole, intervals: [first, fixture.identity(start: 16000, count: 16000), last]))
        try await fixture.close()
    }
    func testInteriorCoveragePublishesEveryFragmentWithOriginalFirstPassAndExactOffsets() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let rows = try await fixture.insertRows()
        let plan = try CompanionBatchPlan(manifest: fixture.manifest, records: rows, nativeStoreID: fixture.native, enrollmentID: UUID())
        let middle = fixture.identity(start: 16000, count: 16000)
        let windows = try CompanionSpeakerWindow.uncovered(plan.identity, covered: [middle])
        XCTAssertEqual(windows.map(\.startSample), [0, 32000])
        XCTAssertEqual(windows.map(\.sampleCount), [16000, 32000])
        let requests = windows.map { plan.request(window: $0, byteCount: fixture.bytes.count) }
        for request in requests { try request.validate() }
        XCTAssertEqual(requests.compactMap { $0.speaker?.media.first?.offsetSamples }, [0, 32000])
        XCTAssertTrue(requests.allSatisfy { $0.speaker?.firstPassText == "Original complete first pass" && $0.speaker?.firstPassSourceIdentity == plan.identity })
        let semantic = try plan.planPayload(dependencyIDs: [])
        let service = fixture.service()
        let receipt = try await service.publishGroup(semanticPayload: semantic, requests: requests,
            objects: [.init(sha256: fixture.manifest.sha256, data: fixture.bytes)], batchKey: plan.key)
        XCTAssertEqual(receipt.jobIDs.count, 2)
        try await service.close()
        let reopened = fixture.service()
        let retry = try await reopened.publishGroup(semanticPayload: semantic, requests: requests,
            objects: [.init(sha256: fixture.manifest.sha256, data: fixture.bytes)], batchKey: plan.key)
        XCTAssertEqual(retry, receipt)
        let retained = try await reopened.speakerCoverage(intersecting: plan.identity)
        XCTAssertEqual(retained.count, 2)
        XCTAssertEqual(retained.map { $0.1.speaker!.sourceIdentity.startSample }.sorted(), [0, 32000])
        try await reopened.close(); try await fixture.close()
    }

    func testCallbackOmissionPendingTextAndFullOutboxRetainEligibilityAcrossReopen() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let contextPath = fixture.root.appendingPathComponent("context.db").path
        let markers = TimelineMarkerService(factory: { ContextDatabase(databasePath: contextPath, nativeStoreID: fixture.native) })
        _ = try await markers.setCompanionEnrollment(enabled: true)
        _ = try await markers.registerAudioManifest(fixture.manifest)
        let service = fixture.service()
        let full = RecoveryPublicationFailure()
        let run: @Sendable (TimelineMarkerService) async throws -> Void = { owner in
            try await CompanionBatchReconciler.run(markers: owner,
                readFirstPass: { try await fixture.audio.getContextBatchEntries(batchAudioPath: $0.relativePath) },
                publish: { candidate, rows in
                    try await full.check()
                    let plan = try CompanionBatchPlan(manifest: candidate.manifest, records: rows,
                        nativeStoreID: fixture.native, enrollmentID: candidate.enrollmentID)
                    return try await service.publishGroup(semanticPayload: plan.planPayload(dependencyIDs: []),
                        requests: [plan.request(window: plan.identity, byteCount: fixture.bytes.count)],
                        objects: [.init(sha256: fixture.manifest.sha256, data: fixture.bytes)], batchKey: plan.key)
                }, checkAdmission: {}, terminalSourceFailure: { _ in false })
        }
        // No callback, and no first-pass row yet: durable waiting, no empty-text inference.
        try await run(markers)
        let empty = try await service.status(); XCTAssertTrue(empty.isEmpty)
        _ = try await fixture.insertRows()
        try await makeDue(markers, manifest: fixture.manifest)
        do { try await run(markers); XCTFail("Full outbox remains retryable") }
        catch { XCTAssertEqual(error as? CompanionError, .capacityExceeded) }
        try await markers.close()
        let resumed = TimelineMarkerService(factory: { ContextDatabase(databasePath: contextPath, nativeStoreID: fixture.native) })
        _ = try await resumed.setCompanionEnrollment(enabled: true)
        try await makeDue(resumed, manifest: fixture.manifest)
        await full.allow()
        try await run(resumed)
        let pending = try await resumed.companionBatchCandidates(now: Date().addingTimeInterval(60), limit: 8)
        XCTAssertTrue(pending.isEmpty)
        let states = try await service.status(); XCTAssertEqual(states.count, 1)
        try await run(resumed)
        let stillOne = try await service.status(); XCTAssertEqual(stillOne.count, 1)
        try await service.close(); try await resumed.close(); try await fixture.close()
    }

    func testLocalMixedRecordingCannotPublishACleanSiblingOrCycleInPendingForever() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let path = fixture.root.appendingPathComponent("context.db").path
        func makeMarkers() -> TimelineMarkerService {
            TimelineMarkerService(factory: { ContextDatabase(databasePath: path, nativeStoreID: fixture.native) })
        }
        let markers = makeMarkers()
        _ = try await markers.setCompanionEnrollment(enabled: true)
        _ = try await markers.registerAudioManifest(fixture.manifest)
        let first = fixture.manifest.sourceRanges[0].source.approximateOrigin
        func reconcile(_ store: TimelineMarkerService) async throws {
            try await CompanionBatchReconciler.run(markers: store, readFirstPass: { manifest in
                try await fixture.audio.getCompanionFirstPassEntries(batchAudioPath: manifest.relativePath)
            }, publish: { _,_ in
                XCTFail("No part of the local recording may be sent")
                throw CompanionError.invalidPayload
            }, checkAdmission: {}, terminalSourceFailure: CompanionController.isTerminalSourceFailure)
        }
        try await reconcile(markers)
        let later = Date().addingTimeInterval(3_600)
        let waiting = try await markers.companionBatchCandidates(now: later, limit: 8)
        XCTAssertEqual(waiting.count, 1, "Actual missing input stays pending")
        _ = try await fixture.insertRows()
        _ = try await fixture.audio.insertTranscription(sessionID: nil, text: "[music] No thanks. [music]",
            startTime: first.addingTimeInterval(2), endTime: first.addingTimeInterval(3), source: .microphone,
            confidence: nil, words: [], audioPath: fixture.manifest.relativePath,
            batchAudioPath: fixture.manifest.relativePath, transcriptStatus: "needs_review",
            qualityFlags: "speech_with_caption,variant:raw,language_hint:en,attempts:2")
        try await makeDue(markers, manifest: fixture.manifest)
        try await reconcile(markers)
        try await markers.close()
        let resumed = makeMarkers()
        _ = try await resumed.setCompanionEnrollment(enabled: true)
        let due = try await resumed.companionBatchCandidates(now: later, limit: 8)
        XCTAssertTrue(due.isEmpty, "A settled local-only row cannot change on another poll")
        let originals = try await fixture.audio.getContextBatchEntries(batchAudioPath: fixture.manifest.relativePath)
        XCTAssertEqual(originals.count, 2, "Retire the companion task only, never either local row")
        try await resumed.close()
        try await fixture.close()
    }

    func testRetainedWindowedDraftPublishesOneSpeakerQualityJobAcrossRecovery() async throws {
        enum PublicationInterruption: Error { case receiptLost }

        let fixture = try await Fixture.make(source: .system)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let manifest = fixture.manifest
        let path = manifest.relativePath
        let source = manifest.sourceRanges[0].source
        let draft = "Marigold wording from a retained local draft."
        let adapter = DataAdapter(retraceConnection: try await fixture.database.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: fixture.root.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: fixture.root.path), database: fixture.database)
        try await adapter.initialize()
        let recall = ProgressiveRecallService(database: fixture.database, adapter: adapter, configuration: { CaptureConfig() },
            imageReader: { _ in throw EvidenceUnavailableReason.recordingMissing })
        let reader = CompanionEvidenceReader(databasePath: fixture.root.appendingPathComponent("recording.db").path,
            nativeStoreID: fixture.native, adapter: adapter, recall: recall, admission: {}, validateSpeaker: { _, _ in })

        func markerService() -> TimelineMarkerService {
            TimelineMarkerService(factory: {
                ContextDatabase(databasePath: fixture.root.appendingPathComponent("context.db").path, nativeStoreID: fixture.native)
            })
        }
        func deliveryService() -> CompanionEnrichmentService {
            CompanionEnrichmentService(root: fixture.root.appendingPathComponent("delivery"), nativeStoreID: fixture.native,
                transport: RecoveryTransport(), revalidate: { try await reader.revalidate($0) }, importResult: { _, _, _, _ in })
        }
        func reconcile(_ markers: TimelineMarkerService, _ delivery: CompanionEnrichmentService, loseReceipt: Bool = false) async throws {
            try await CompanionBatchReconciler.run(markers: markers, readFirstPass: { try await reader.firstPassRecords(manifest: $0) },
                publish: { candidate, rows in
                    let plan = try CompanionBatchPlan(manifest: candidate.manifest, records: rows,
                        nativeStoreID: fixture.native, enrollmentID: candidate.enrollmentID)
                    let receipt = try await delivery.publishGroup(semanticPayload: plan.planPayload(dependencyIDs: []),
                        requests: [plan.request(window: plan.identity, byteCount: fixture.bytes.count)],
                        objects: [.init(sha256: manifest.sha256, data: fixture.bytes)], batchKey: plan.key)
                    if loseReceipt { throw PublicationInterruption.receiptLost }
                    return receipt
                }, checkAdmission: {}, terminalSourceFailure: { _ in false })
        }

        let markers = markerService()
        let delivery = deliveryService()
        _ = try await markers.setCompanionEnrollment(enabled: true)
        _ = try await markers.registerAudioManifest(manifest)
        let id = try await fixture.audio.insertRawBatch(startTime: source.approximateOrigin,
            endTime: source.approximateOrigin.addingTimeInterval(4), source: manifest.source,
            audioPath: path, audioSize: Int64(fixture.bytes.count))
        let pending = try await fixture.audio.getFirstPassPendingBatch(preferRecent: false)
        let raw = try XCTUnwrap(pending)
        XCTAssertEqual(raw.id, id)
        let pendingRows = try await fixture.audio.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertTrue(pendingRows.isEmpty)
        try await reconcile(markers, delivery)
        let empty = try await delivery.status()
        XCTAssertTrue(empty.isEmpty)

        let updated = try await fixture.audio.updatePendingRawBatchOutcome(raw, text: draft,
            transcriptStatus: "needs_review", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        XCTAssertTrue(updated)
        let retainedRows = try await fixture.audio.getCompanionFirstPassEntries(batchAudioPath: path)
        XCTAssertEqual(retainedRows.map(\.id), [id])
        let row = try XCTUnwrap(retainedRows.first)
        XCTAssertEqual(row.transcriptionPass, 1)
        XCTAssertEqual(row.transcriptStatus, "needs_review")
        XCTAssertEqual(row.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
        XCTAssertNil(row.batchAudioPath)
        let legacyRows = try await fixture.audio.getContextBatchEntries(batchAudioPath: path)
        XCTAssertTrue(legacyRows.isEmpty)
        XCTAssertThrowsError(try CompanionTranscriptSnapshot.reference(for: row, nativeStoreID: fixture.native))
        let marker = try await markers.createManualMarker(.init(anchoredAt: source.approximateOrigin))
        let context = try await reader.contextRequest(marker: marker, query: "marigold", verbatimExplanation: "")
        XCTAssertEqual(context.context?.evidence, [])

        try await makeDue(markers, manifest: manifest)
        do {
            try await reconcile(markers, delivery, loseReceipt: true)
            XCTFail("The delivery receipt should be lost after the job commits")
        } catch PublicationInterruption.receiptLost {}
        let queued = try await delivery.status()
        XCTAssertEqual(queued.count, 1)
        let job = try XCTUnwrap(queued.first)
        XCTAssertEqual(job.kind, .speaker)
        XCTAssertEqual(job.state, .queued)
        let stored = try await delivery.request(jobID: job.jobID)
        let request = try XCTUnwrap(stored)
        XCTAssertEqual(request.processingStage ?? .quality, .quality)
        XCTAssertEqual(request.sourceStoreID, fixture.native)
        XCTAssertEqual(job.jobID, CompanionWire.digest(try CompanionWire.encode(request)))
        let speaker = try XCTUnwrap(request.speaker)
        XCTAssertEqual(speaker.captureTrack, .system)
        XCTAssertEqual(speaker.sourceIdentity, source)
        XCTAssertEqual(speaker.firstPassSourceIdentity, source)
        XCTAssertEqual(speaker.firstPassText, draft)
        let proof = try CompanionTranscriptSnapshot.recordingReference(for: row, nativeStoreID: fixture.native)
        XCTAssertEqual(speaker.firstPassReferences, [proof])
        XCTAssertEqual(speaker.media.map(\.sha256), [CompanionWire.digest(fixture.bytes)])
        XCTAssertEqual(speaker.media.map(\.mediaID), [CompanionController.mediaID(manifest)])
        try await delivery.close()
        try await markers.close()

        let resumedMarkers = markerService()
        let resumedDelivery = deliveryService()
        try await makeDue(resumedMarkers, manifest: manifest)
        try await reconcile(resumedMarkers, resumedDelivery)
        let recovered = try await resumedDelivery.status()
        XCTAssertEqual(recovered.map(\.jobID), [job.jobID])
        let due = try await resumedMarkers.companionBatchCandidates(now: Date().addingTimeInterval(60), limit: 8)
        XCTAssertTrue(due.isEmpty)

        _ = try await fixture.audio.deleteTranscription(id: id)
        do {
            try await reader.revalidate(request)
            XCTFail("Deleting the retained first pass must revoke the queued job's source proof")
        } catch {
            XCTAssertEqual(error as? CompanionError, .staleEvidence)
        }
        try await resumedDelivery.close()
        try await resumedMarkers.close()
        await reader.close()
        await adapter.shutdown()
        try await fixture.close()
    }

    func testAcknowledgementCollectsOnlyUnreferencedStagedCopyAndKeepsOriginalAndHistory() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let rows = try await fixture.insertRows(), transport = RecoveryResultTransport()
        let plan = try CompanionBatchPlan(manifest: fixture.manifest, records: rows, nativeStoreID: fixture.native, enrollmentID: UUID())
        let first = fixture.identity(start: 0, count: 32000), second = fixture.identity(start: 32000, count: 32000)
        let requests = [plan.request(window: first, byteCount: fixture.bytes.count), plan.request(window: second, byteCount: fixture.bytes.count)]
        let original = fixture.root.appendingPathComponent("original.m4a"); try fixture.bytes.write(to: original)
        let root = fixture.root.appendingPathComponent("delivery")
        let service = CompanionEnrichmentService(root: root, nativeStoreID: fixture.native, transport: transport,
            revalidate: { _ in }, importResult: { _, _, _, _ in })
        let receipt = try await service.publishGroup(semanticPayload: plan.planPayload(dependencyIDs: []), requests: requests,
            objects: [.init(sha256: fixture.manifest.sha256, data: fixture.bytes)], batchKey: plan.key)
        let staged = root.appendingPathComponent("objects/" + fixture.manifest.sha256 + ".m4a")
        _ = try await service.synchronize(limit: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path), "Another active fragment still needs the staged AAC")
        _ = try await service.synchronize(limit: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try Data(contentsOf: original), fixture.bytes)
        for id in receipt.jobIDs { let result = try await service.retainedResult(jobID: id); XCTAssertNotNil(result) }
        try await service.close(); try await fixture.close()
    }

    func testUncertainQualityQueuesOneRepairAcrossRestartAndKeepsOneSearchableConversation() async throws {
        for disposition in [CompanionRepairDisposition.accepted, .retained] {
            let fixture = try await Fixture.make()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let rows = try await fixture.insertRows()
            let plan = try CompanionBatchPlan(manifest: fixture.manifest, records: rows, nativeStoreID: fixture.native, enrollmentID: UUID())
            let request = plan.request(window: plan.identity, byteCount: fixture.bytes.count)
            let transport = RecoveryResultTransport(repair: disposition)
            let delivery = fixture.root.appendingPathComponent("delivery")
            func service() -> CompanionEnrichmentService {
                CompanionEnrichmentService(root: delivery, nativeStoreID: fixture.native, transport: transport,
                    revalidate: { _ in }, importResult: { _, _, _, _ in })
            }
            let first = service()
            let qualityID = try await first.publish(request, objects: [.init(sha256: fixture.manifest.sha256, data: fixture.bytes)])
            _ = try await first.synchronize()
            let staged = delivery.appendingPathComponent("objects/" + fixture.manifest.sha256 + ".m4a")
            XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
            let states = try await first.status()
            XCTAssertEqual(states.count, 2)
            let retryID = try XCTUnwrap(states.first { $0.state == .queued }?.jobID)
            let retry = try await first.request(jobID: retryID)
            XCTAssertEqual(retry?.speaker, request.speaker)
            XCTAssertEqual(retry?.repairBaselineSHA256, CompanionWire.digest(Data("Authored refinement".utf8)))
            let index = CompanionDeliveryDatabase(databasePath: delivery.appendingPathComponent("delivery.db").path,
                nativeStoreID: fixture.native, readOnly: true)
            try await index.initialize()
            let before = try await index.searchSpeakers(query: "refinement", from: nil, to: nil, limit: 10)
            XCTAssertEqual(before.jobIDs, [qualityID])
            try await first.close()
            let reopened = service()
            _ = try await reopened.synchronize()
            _ = try await reopened.synchronize()
            let after = try await reopened.status()
            XCTAssertEqual(after.count, 2)
            XCTAssertTrue(after.allSatisfy { $0.state == .acknowledged })
            let old = try await index.searchSpeakers(query: "refinement", from: nil, to: nil, limit: 10)
            let updated = try await index.searchSpeakers(query: "resolution", from: nil, to: nil, limit: 10)
            XCTAssertEqual(old.jobIDs, disposition == .accepted ? [] : [qualityID])
            XCTAssertEqual(updated.jobIDs, disposition == .accepted ? [retryID] : [])
            let page = try await index.speakerPage(from: plan.identity.approximateOrigin.addingTimeInterval(-1),
                to: plan.identity.approximateOrigin.addingTimeInterval(10))
            XCTAssertEqual(page.records.map(\.jobID), [disposition == .accepted ? retryID : qualityID])
            let original = try await reopened.retainedResult(jobID: qualityID)
            XCTAssertEqual(original?.speakerEnrichment?.enhancedText, "Authored refinement")
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
            try await index.close(); try await reopened.close(); try await fixture.close()
        }
    }

    func testPagingPastANewerRecordingFollowsQualityPromotedBehindTheReadingPosition() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let rows = try await fixture.insertRows()
        let plan = try CompanionBatchPlan(manifest: fixture.manifest, records: rows, nativeStoreID: fixture.native, enrollmentID: UUID())
        let transport = RecoveryResultTransport(repair: .accepted)
        let db = CompanionDeliveryDatabase(databasePath: fixture.root.appendingPathComponent("pages.db").path, nativeStoreID: fixture.native)
        try await db.initialize()
        func retain(_ request: CompanionJobRequest) async throws -> String {
            let bytes = try CompanionWire.encode(request), id = CompanionWire.digest(bytes)
            try await transport.publishJob(id: id, data: bytes)
            let value = try await transport.result(id: id)
            let result = try XCTUnwrap(value)
            try await db.importLegacy(requestPayload: bytes, resultPayload: result, stage: .imported)
            return id
        }
        let old = plan.request(window: fixture.identity(start: 0, count: 32000), byteCount: fixture.bytes.count)
        let newer = plan.request(window: fixture.identity(start: 32000, count: 32000), byteCount: fixture.bytes.count)
        let oldID = try await retain(old), newerID = try await retain(newer)
        let start = plan.identity.approximateOrigin.addingTimeInterval(-1), end = start.addingTimeInterval(10)
        let first = try await db.speakerPage(from: start, to: end, limit: 1)
        XCTAssertEqual(first.records.map(\.jobID), [newerID])
        let cursor = try XCTUnwrap(first.nextCursor)
        var repair = old; repair.processingStage = .repair
        repair.repairBaselineSHA256 = CompanionWire.digest(Data("Authored refinement".utf8))
        repair.repairQualityEvidenceSHA256 = String(repeating: "f", count: 64)
        try await db.acknowledgeWithRepair(qualityID: oldID, payload: CompanionWire.encode(repair))
        let acceptedID = try await retain(repair)
        let next = try await db.speakerPage(from: start, to: end, before: cursor, limit: 1)
        XCTAssertEqual(next.records.map(\.jobID), [acceptedID])
        XCTAssertNil(next.nextCursor)
        try await db.close(); try await fixture.close()
    }

    func testLegacyFileMigrationPreservesImportedBytesAndDoesNotRepeatImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let native = UUID(), spool = CompanionSpool(root: root, nativeStoreID: native)
        try spool.initialize()
        let request = CompanionJobRequest(sourceStoreID: native, observedAt: Date(timeIntervalSince1970: 1_800_000_000),
            context: .init(markerID: UUID(), markerRevision: UUID(), snapshotID: UUID(), query: "Authored", verbatimExplanation: "", developing: true, incomplete: true, evidence: []))
        let bytes = try CompanionWire.encode(request), id = CompanionWire.digest(bytes), source = try XCTUnwrap(request.context)
        let result = CompanionResult(jobID: id, sourceStoreID: native, contextProposal: .init(markerID: source.markerID,
            markerRevision: source.markerRevision, snapshotID: source.snapshotID, verbatimExplanation: "", developing: true, incomplete: true, ranges: [], method: "authored"))
        let resultBytes = try CompanionWire.encode(result)
        try spool.publish(bytes, to: spool.path("requests", id))
        try spool.publish(resultBytes, to: spool.path("results", id))
        try spool.publish(Data(CompanionWire.digest(resultBytes).utf8), to: spool.path("receipts", id, suffix: ".imported"))
        let service = CompanionEnrichmentService(root: root, nativeStoreID: native, transport: RecoveryTransport(),
            revalidate: { _ in }, importResult: { _, _, _, _ in XCTFail("Already imported legacy result must not import again") })
        _ = try await service.synchronize()
        let catalog = CompanionDeliveryDatabase(databasePath: root.appendingPathComponent("delivery.db").path, nativeStoreID: native, readOnly: true)
        try await catalog.initialize()
        let stored = try await catalog.record(jobID: id)
        XCTAssertEqual(stored?.requestPayload, bytes); XCTAssertEqual(stored?.resultPayload, resultBytes)
        XCTAssertEqual(stored?.stage, .acknowledged)
        try await catalog.close(); try await service.close()
    }

    func testMarkerRefreshPressureRetainsFailedIDsAndStillDrainsDelivery() async throws {
        let dirty = Set([UUID(), UUID(), UUID()]), recent = UUID(), probe = RefreshPassProbe()
        do {
            try await CompanionRefreshPass.run(all: true, ids: dirty, recent: { [recent] },
                refresh: { id, force in try await probe.refresh(id, force: force) },
                retry: { id, force in probe.retry(id, force: force) }, retryAll: {}, drain: { await probe.drain() })
            XCTFail("Pressure remains visible while work is retained")
        } catch { XCTAssertEqual(error as? CompanionError, .capacityExceeded) }
        let state = probe.snapshot()
        XCTAssertEqual(state.retried, dirty.union([recent])); XCTAssertEqual(state.drains, 1)
        XCTAssertEqual(state.attempted, dirty.union([recent]))
    }

    private func makeDue(_ markers: TimelineMarkerService, manifest: AudioMediaManifest) async throws {
        let candidate = try await markers.companionBatchCandidate(manifestID: manifest.id)
        let current = try XCTUnwrap(candidate)
        try await markers.finishCompanionBatch(current, disposition: .waiting, groupID: nil, retryAfter: Date(timeIntervalSince1970: 1))
    }
    private struct Fixture: Sendable {
        let root: URL, native: UUID, database: DatabaseManager, audio: AudioTranscriptionQueries
        let manifest: AudioMediaManifest, bytes: Data
        static func make(source track: AudioSource = .microphone) async throws -> Fixture {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let database = DatabaseManager(databasePath: root.appendingPathComponent("recording.db").path)
            try await database.initialize()
            let connection = await database.getConnection(), audio = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            let native = try await database.activityStoreID()
            let bytes = Data("Authored staged bytes; original recording is untouched".utf8)
            let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: 64000, sampleRate: 16000, approximateOrigin: Date(timeIntervalSince1970: 1_800_000_000))
            let manifest = AudioMediaManifest(nativeStoreID: native, source: track, relativePath: "audio/batch_authored.m4a", sha256: CompanionWire.digest(bytes), frameCount: 64000,
                sourceRanges: [.init(source: identity, batchStartSample: 0)])
            return .init(root: root, native: native, database: database, audio: audio, manifest: manifest, bytes: bytes)
        }
        func identity(start: Int64, count: Int64) -> LiveAudioSampleIdentity {
            let source = manifest.sourceRanges[0].source
            return .init(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID, startSample: start,
                sampleCount: count, sampleRate: 16000, approximateOrigin: source.approximateOrigin)
        }
        func insertRows() async throws -> [AudioTranscription] {
            let source = manifest.sourceRanges[0].source
            _ = try await audio.insertTranscription(sessionID: nil, text: "Original complete first pass", startTime: source.approximateOrigin,
                endTime: source.approximateOrigin.addingTimeInterval(4), source: .microphone, confidence: nil, words: [], audioPath: manifest.relativePath,
                transcriptionPass: 1, batchAudioPath: manifest.relativePath)
            return try await audio.getContextBatchEntries(batchAudioPath: manifest.relativePath)
        }
        func service() -> CompanionEnrichmentService {
            CompanionEnrichmentService(root: root.appendingPathComponent("delivery"), nativeStoreID: native, transport: RecoveryTransport(),
                revalidate: { request in
                    if let speaker = request.speaker {
                        let rows = try await audio.getContextBatchEntries(batchAudioPath: manifest.relativePath)
                        guard try CompanionTranscriptSnapshot.firstPassReferences(for: rows, nativeStoreID: native) == speaker.firstPassReferences else { throw CompanionError.staleEvidence }
                    }
                }, importResult: { _, _, _, _ in })
        }
        func close() async throws { try await database.close() }
    }
}
private actor RecoveryPublicationFailure {
    var full = true
    func check() throws { if full { throw CompanionError.capacityExceeded } }
    func allow() { full = false }
}
private struct RecoveryTransport: CompanionTransport {
    func publishObject(sha256: String, data: Data) async throws {}
    func publishJob(id: String, data: Data) async throws {}
    func result(id: String) async throws -> Data? { nil }
    func acknowledge(id: String, resultSHA256: String) async throws {}
    func close() async {}
}

private actor RecoveryResultTransport: CompanionTransport {
    private let repair: CompanionRepairDisposition?
    init(repair: CompanionRepairDisposition? = nil) { self.repair = repair }
    var requests: [String: Data] = [:]
    func publishObject(sha256: String, data: Data) async throws {}
    func publishJob(id: String, data: Data) async throws { requests[id] = data }
    func result(id: String) async throws -> Data? {
        guard let bytes = requests[id] else { return nil }
        let request = try CompanionWire.decode(CompanionJobRequest.self, data: bytes, limit: 768 * 1024)
        guard let speaker = request.speaker else { return nil }
        let source = try JSONSerialization.jsonObject(with: CompanionWire.encode(speaker.sourceIdentity))
        var enrichment: [String: Any] = ["sourceIdentity": source, "firstPassSHA256": CompanionWire.digest(Data(speaker.firstPassText.utf8)),
            "enhancedText": "Authored refinement", "turns": [], "automaticNamesCalibrated": false, "modelFingerprint": String(repeating: "d", count: 64)]
        if let repair {
            enrichment["qualityEvidenceSHA256"] = String(repeating: "f", count: 64)
            if request.processingStage == .repair {
                enrichment["enhancedText"] = "Authored resolution"
                enrichment["repairDisposition"] = repair.rawValue
            } else {
                enrichment["reviewReasons"] = ["faint"]
            }
        }
        let result: [String: Any] = ["version": 1, "jobID": id, "kind": "speaker", "sourceStoreID": request.sourceStoreID.uuidString, "speakerEnrichment": enrichment]
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }
    func acknowledge(id: String, resultSHA256: String) async throws {}
    func close() async {}
}

private final class RefreshPassProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var attempted = Set<UUID>(), retried = Set<UUID>(), drains = 0
    func refresh(_ id: UUID, force: Bool) async throws {
        lock.withLock { attempted.insert(id) }; throw CompanionError.capacityExceeded
    }
    func retry(_ id: UUID, force: Bool) { lock.withLock { retried.insert(id) } }
    func drain() async { lock.withLock { drains += 1 } }
    func snapshot() -> (attempted: Set<UUID>, retried: Set<UUID>, drains: Int) { lock.withLock { (attempted, retried, drains) } }
}
