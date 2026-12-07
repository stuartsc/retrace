import Database
import Foundation
import Shared
import Storage
import XCTest
@testable import App

/// Real private spool/catalogue and AAC files; the test seam controls only remote
/// availability, reported free space, monotonic time and the expensive inference admission boundary.
final class CompanionFallbackTransportTests: XCTestCase {
    func testNewAudioWaitsBelowTheReserveAndCanBePublishedWhenSpaceRecovers() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let reserve: UInt64 = 20 * 1024 * 1024 * 1024
        let digest = CompanionWire.digest(fixture.media)
        let retained = fixture.routing.appendingPathComponent("objects/\(digest).m4a")
        let remote = LeaseRemote(), clock = TestClock()
        let execute: CompanionFallbackTransport.Execute = { _, _, _, _ in throw CompanionError.unavailable }

        let low = fixture.transport(remote: remote, clock: clock, freeBytes: reserve - 1, execute: execute)
        do {
            try await low.publishObject(sha256: digest, data: fixture.media)
            XCTFail("New speaker work must preserve the recording reserve")
        } catch CompanionError.capacityExceeded {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: retained.path))
        XCTAssertEqual(try Data(contentsOf: fixture.original), fixture.media)
        await low.close()

        let recovered = fixture.transport(remote: remote, clock: clock, freeBytes: reserve, execute: execute)
        try await recovered.publishObject(sha256: digest, data: fixture.media)
        XCTAssertEqual(try Data(contentsOf: retained), fixture.media)
        await recovered.close()
    }

    func testBrokenButReachableWorkerCannotClaimAndLocalFaultIsVisibleBeforeAnyLocalClaim() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = ReportedLeaseRemote(), clock = TestClock(), execution = ExecutionProbe()
        let transport = fixture.transport(remote: remote, clock: clock) { _, _, _, _ in
            execution.enter()
            throw CompanionLocalWorkerFault.dependencyMismatch
        }
        try await transport.bindCatalogue(UUID())
        try await transport.registerUnpublishedJob(id: fixture.id, data: fixture.request)
        try await fixture.publish(transport)
        let beforeProof = await remote.grants
        XCTAssertEqual(beforeProof, 0)
        let report = try await transport.probeWorker()
        XCTAssertEqual(report, .unavailable(.embeddingMismatch))
        _ = try await transport.result(id: fixture.id)
        clock.advance(299)
        _ = try await transport.result(id: fixture.id)
        XCTAssertFalse(execution.entered)
        clock.advance(1)
        _ = try await transport.result(id: fixture.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await transport.localWorkerFault() == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let fault = await transport.localWorkerFault()
        XCTAssertEqual(fault, .dependencyMismatch)
        XCTAssertEqual(try fixture.assignment()["local"] as? Bool, false)
        let grantsDuringFault = await remote.grants
        XCTAssertEqual(grantsDuringFault, 0)
        XCTAssertEqual(try Data(contentsOf: fixture.original), fixture.media)

        await remote.setReady()
        let authorised = try await transport.probeWorker()
        XCTAssertEqual(authorised, .ready)
        _ = try await transport.result(id: fixture.id)
        let publications = await remote.publications
        XCTAssertEqual(publications, 1)
        // A lease cannot be extended using an old positive worker receipt.
        let grantsWhileReady = await remote.grants
        clock.advance(6)
        _ = try await transport.result(id: fixture.id)
        let grantsAfterExpiry = await remote.grants
        XCTAssertEqual(grantsAfterExpiry, grantsWhileReady)
        await transport.close()
    }

    func testDeferredRepairKeepsOtherQualityWorkEligibleAndStopsReportingAfterPeerResult() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), quality = ExecutionProbe()
        var request = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.request) as? [String: Any])
        request["processingStage"] = "repair"
        request["repairBaselineSHA256"] = String(repeating: "b", count: 64)
        request["repairQualityEvidenceSHA256"] = String(repeating: "c", count: 64)
        let repair = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        let repairID = CompanionWire.digest(repair)
        let transport = fixture.transport(remote: remote, clock: clock) { root, id, admitted, admission in
            try await admitted(); try admission()
            if id == repairID { throw CompanionRepairDeferral.changedEvidence }
            try fixture.writeResult(root: root, id: id)
            quality.enter()
            return fixture.result
        }
        await remote.setOffline(true)
        try await transport.bindCatalogue(UUID())
        try await transport.registerUnpublishedJob(id: repairID, data: repair)
        try await transport.registerUnpublishedJob(id: fixture.id, data: fixture.request)
        try await fixture.publish(transport)
        try await transport.publishJob(id: repairID, data: repair)
        clock.advance(301)
        _ = try await transport.result(id: repairID)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await transport.processingStatus()?.repairNotice == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let deferred = await transport.processingStatus()?.repairNotice
        XCTAssertEqual(deferred, CompanionRepairDeferral.changedEvidence.message)
        let hostFault = await transport.localWorkerFault()
        XCTAssertNil(hostFault)
        _ = try await transport.result(id: fixture.id)
        try await eventually { quality.entered }
        XCTAssertEqual(try Data(contentsOf: fixture.original), fixture.media)
        var reply = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.result) as? [String: Any])
        var enrichment = try XCTUnwrap(reply["speakerEnrichment"] as? [String: Any])
        enrichment["repairDisposition"] = "retained"
        enrichment["qualityEvidenceSHA256"] = request["repairQualityEvidenceSHA256"]
        reply["speakerEnrichment"] = enrichment
        reply["jobID"] = repairID
        let remoteBytes = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
        try CompanionWire.validate(CompanionWire.decode(CompanionResult.self, data: remoteBytes, limit: 2 * 1024 * 1024),
                                   request: CompanionWire.decode(CompanionJobRequest.self, data: repair, limit: 768 * 1024), id: repairID)
        await remote.setOffline(false, result: remoteBytes)
        let peerResult = try await transport.result(id: repairID)
        XCTAssertEqual(peerResult, remoteBytes)
        let after = await transport.processingStatus()?.repairNotice
        XCTAssertNil(after)
        await transport.close()
    }

    func testNewCataloguePublicationFallsBackWhenRemoteWasOfflineFromStart() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), execution = ExecutionProbe()
        await remote.setOffline(true)
        let transport = fixture.transport(remote: remote, clock: clock) { root, id, admitted, admission in
            try await admitted(); try admission(); execution.enter()
            try fixture.writeResult(root: root, id: id)
            return fixture.result
        }
        // Use the actual service publication boundary to establish durable new
        // provenance, rather than treating a missing assignment as proof.
        let service = CompanionEnrichmentService(root: fixture.root.appendingPathComponent("delivery"),
            nativeStoreID: fixture.native, transport: transport, revalidate: { _ in }, importResult: { _, _, _, _ in })
        let request = try CompanionWire.decode(CompanionJobRequest.self, data: fixture.request, limit: 768 * 1024)
        _ = try await service.publish(request, objects: [.init(sha256: CompanionWire.digest(fixture.media), data: fixture.media)])
        _ = try await service.synchronize()
        XCTAssertFalse(execution.entered)
        XCTAssertEqual(try fixture.assignment()["publicationAttempted"] as? Bool, false)
        clock.advance(301)
        _ = try await service.synchronize()
        try await eventually { execution.entered && FileManager.default.fileExists(atPath: fixture.output.path) }
        _ = try await service.synchronize()
        let retained = try await service.retainedResult(jobID: fixture.id)
        XCTAssertNotNil(retained)
        let publications = await remote.publications
        XCTAssertEqual(publications, 0)
        try await service.close()
    }

    func testMatchingRemoteRepairDeferralStopsOnlyItsLeaseAndWaitsFiveQuietMinutes() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), waiting = ExecutionProbe(), claimed = ExecutionProbe(), quiet = AsyncLatch()
        let repair = try fixture.repair(), id = CompanionWire.digest(repair)
        let improved = try fixture.repairResult(repair)
        let transport = fixture.transport(remote: remote, clock: clock) { root, job, admitted, admission in
            XCTAssertEqual(job, id)
            waiting.enter(); await quiet.wait()
            try await admitted(); try admission()
            try fixture.writeResult(root: root, id: job, bytes: improved)
            claimed.enter()
            return improved
        }
        try await fixture.publish(transport)
        try await transport.publishJob(id: id, data: repair)
        await remote.deferRepair(id, reason: .missingEvidence)
        _ = try await transport.result(id: id)
        let notice = await transport.processingStatus()?.repairNotice
        XCTAssertEqual(notice, CompanionRepairDeferral.missingEvidence.message)
        let initial = await remote.grants
        clock.advance(299)
        _ = try await transport.result(id: id)
        try await transport.publishJob(id: id, data: repair)
        _ = try await transport.result(id: fixture.id)
        let before = await remote.grants
        XCTAssertEqual(before[id], initial[id])
        XCTAssertGreaterThan(before[fixture.id] ?? 0, initial[fixture.id] ?? 0)
        XCTAssertFalse(waiting.entered)
        clock.advance(1)
        _ = try await transport.result(id: id)
        try await eventually { waiting.entered }
        // A later ordinary pending poll must neither re-grant the peer nor cancel quiet-time admission.
        await remote.deferRepair(id, reason: nil)
        _ = try await transport.result(id: id)
        XCTAssertFalse(claimed.entered)
        quiet.open()
        try await eventually { claimed.entered }
        let result = try await transport.result(id: id)
        XCTAssertEqual(result, improved)
        let finalGrants = await remote.grants
        XCTAssertEqual(finalGrants[id], initial[id])
        let fault = await transport.localWorkerFault()
        XCTAssertNil(fault)
        await transport.close()
    }

    func testDeferredRemoteResultWinsWhileWaitingForLocalGovernor() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), governor = HeldGovernor(), execution = ExecutionProbe()
        let repair = try fixture.repair(), id = CompanionWire.digest(repair), improved = try fixture.repairResult(repair)
        let transport = fixture.transport(remote: remote, clock: clock) { _, _, admitted, _ in
            try await BackgroundProcessingContext.run(governor: governor, kind: .refinement) {
                try await admitted(); execution.enter()
                return improved
            }
        }
        try await fixture.publish(transport)
        try await transport.publishJob(id: id, data: repair)
        await remote.deferRepair(id, reason: .changedEvidence)
        _ = try await transport.result(id: id)
        clock.advance(300)
        _ = try await transport.result(id: id)
        try await eventually { governor.waiting }
        await remote.setOffline(false, result: improved)
        let actual = try await transport.result(id: id)
        XCTAssertEqual(actual, improved); XCTAssertTrue(governor.cancelled); XCTAssertFalse(execution.entered)
        let notice = await transport.processingStatus()?.repairNotice
        XCTAssertNil(notice)
        await transport.close()
    }

    func testLocalRepairDeferralReturnsNewGrantToReachablePeer() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock()
        let repair = try fixture.repair(), id = CompanionWire.digest(repair), improved = try fixture.repairResult(repair)
        let transport = fixture.transport(remote: remote, clock: clock) { _, _, admitted, _ in
            try await admitted(); throw CompanionRepairDeferral.changedEvidence
        }
        try await fixture.publish(transport)
        try await transport.publishJob(id: id, data: repair)
        await remote.deferRepair(id, reason: .missingEvidence)
        _ = try await transport.result(id: id)
        clock.advance(300)
        _ = try await transport.result(id: id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await transport.processingStatus()?.repairNotice != CompanionRepairDeferral.changedEvidence.message,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let localNotice = await transport.processingStatus()?.repairNotice
        XCTAssertEqual(localNotice, CompanionRepairDeferral.changedEvidence.message)
        let grants = await remote.grants
        _ = try await transport.result(id: id)
        let resumed = await remote.grants
        XCTAssertGreaterThan(resumed[id] ?? 0, grants[id] ?? 0)
        await remote.setOffline(false, result: improved)
        let actual = try await transport.result(id: id)
        XCTAssertEqual(actual, improved)
        await transport.close()
    }

    func testDeferralCannotAuthorizeWrongStoreQualityOrRepairWithoutBothHashes() async throws {
        let fixture = try await Fixture.make(), other = try await Fixture.make()
        defer { fixture.remove(); other.remove() }
        let remote = LeaseRemote(), clock = TestClock(), work = ExecutionProbe()
        let transport = fixture.transport(remote: remote, clock: clock) { _, _, _, _ in work.enter(); return Data() }
        try await fixture.publish(transport)
        try await transport.publishObject(sha256: CompanionWire.digest(other.media), data: other.media)
        for bytes in [fixture.request, try fixture.repair(hasEvidence: false), try other.repair()] {
            let id = CompanionWire.digest(bytes)
            try await transport.publishJob(id: id, data: bytes)
            await remote.deferRepair(id, reason: .missingEvidence)
            let original = await remote.grants
            _ = try await transport.result(id: id)
            clock.advance(301)
            _ = try await transport.result(id: id)
            let after = await remote.grants
            XCTAssertGreaterThan(after[id] ?? 0, original[id] ?? 0)
            let notice = await transport.processingStatus()?.repairNotice
            XCTAssertNil(notice); XCTAssertFalse(work.entered)
        }
        await transport.close()
    }

    func testRemoteDeferralCannotTurnUnknownOrLegacyExecutionIntoLeaseExpiry() async throws {
        for mode in [LeaseRemote.GrantMode.unknown, .legacy] {
            let fixture = try await Fixture.make()
            defer { fixture.remove() }
            let remote = LeaseRemote(mode: mode), clock = TestClock(), work = ExecutionProbe()
            let repair = try fixture.repair(), id = CompanionWire.digest(repair)
            let transport = fixture.transport(remote: remote, clock: clock) { _, _, admitted, _ in
                try await admitted(); work.enter(); throw CompanionRepairDeferral.changedEvidence
            }
            try await transport.bindCatalogue(UUID())
            try await transport.registerUnpublishedJob(id: id, data: repair)
            try await transport.publishObject(sha256: CompanionWire.digest(fixture.media), data: fixture.media)
            try await transport.publishJob(id: id, data: repair)
            await remote.deferRepair(id, reason: .missingEvidence)
            await remote.setJoined(false)
            _ = try await transport.result(id: id)
            clock.advance(900)
            _ = try await transport.result(id: id)
            XCTAssertFalse(work.entered)
            await remote.setJoined(true)
            _ = try await transport.result(id: id)
            XCTAssertFalse(work.entered)
            let revocations = await remote.revocations
            XCTAssertEqual(revocations, 0, "An authenticated pending receipt cannot promise a joined child")
            await transport.close()
        }
    }

    func testLostGrantReceiptIsRecoveredOnceOnActualReceiverAndExpiresWithoutRevocation() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let repair = try fixture.repair(), id = CompanionWire.digest(repair), improved = try fixture.repairResult(repair)
        let peer = try PendingRepairReceiver(root: fixture.root, repair: repair, media: fixture.original)
        defer { peer.close() }
        let remote = try LostGrantReceipts(port: peer.port), clock = TestClock(), work = ExecutionProbe()
        let transport = fixture.transport(remote: remote, clock: clock) { root, job, admitted, _ in
            try await admitted()
            try fixture.writeResult(root: root, id: job, bytes: improved)
            work.enter()
            return improved
        }
        try await transport.publishObject(sha256: CompanionWire.digest(fixture.media), data: fixture.media)
        try await transport.publishJob(id: id, data: repair) // The peer commits the first grant; its reply is lost.
        _ = try await transport.result(id: id) // The peer identifies its failed repair. A second receipt is lost.
        let notice = await transport.processingStatus()?.repairNotice
        XCTAssertEqual(notice, CompanionRepairDeferral.missingEvidence.message)
        let initially = try peer.at(0)
        XCTAssertTrue(initially.permitted); XCTAssertEqual(initially.revoked, 0)
        clock.advance(200)
        _ = try peer.at(200)
        _ = try await transport.result(id: id) // First delivered receipt, same attempt; deadline 320 plus allowances.
        let recovered = try peer.at(200)
        XCTAssertEqual(recovered.attempt, initially.attempt); XCTAssertEqual(recovered.deadline, 320)
        let grants = await remote.attempts
        XCTAssertEqual(grants, 3)
        clock.advance(100)
        XCTAssertTrue(try peer.at(300).permitted)
        _ = try await transport.result(id: id)
        XCTAssertFalse(work.entered)
        clock.advance(29)
        XCTAssertFalse(try peer.at(329).permitted)
        _ = try await transport.result(id: id)
        XCTAssertFalse(work.entered)
        clock.advance(1)
        let expired = try peer.at(330)
        XCTAssertFalse(expired.permitted); XCTAssertEqual(expired.revoked, 0)
        _ = try await transport.result(id: id)
        try await eventually { work.entered }
        let actual = try await transport.result(id: id)
        XCTAssertEqual(actual, improved)
        let total = await remote.attempts
        XCTAssertEqual(total, 3, "An acknowledged lease must not be renewed while this repair is deferred")
        await transport.close()
    }

    func testRestartKeepsDeferralAndUsesANewMonotonicWaitWithoutRenewingPeer() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), work = ExecutionProbe()
        let repair = try fixture.repair(), id = CompanionWire.digest(repair)
        let first = fixture.transport(remote: remote, clock: clock) { _, _, _, _ in throw CompanionError.unavailable }
        try await first.publishObject(sha256: CompanionWire.digest(fixture.media), data: fixture.media)
        try await first.publishJob(id: id, data: repair)
        await remote.deferRepair(id, reason: .missingEvidence)
        _ = try await first.result(id: id)
        let before = await remote.grants
        await first.close()
        clock.advance(3_600)
        await remote.deferRepair(id, reason: nil)
        let second = fixture.transport(remote: remote, clock: clock) { _, _, admitted, _ in
            try await admitted(); work.enter(); throw CompanionRepairDeferral.changedEvidence
        }
        _ = try await second.result(id: id)
        let notice = await second.processingStatus()?.repairNotice
        XCTAssertEqual(notice, CompanionRepairDeferral.missingEvidence.message)
        clock.advance(299)
        _ = try await second.result(id: id)
        XCTAssertFalse(work.entered)
        clock.advance(1)
        _ = try await second.result(id: id)
        try await eventually { work.entered }
        let after = await remote.grants
        XCTAssertEqual(after[id], before[id])
        await second.close()
    }

    func testOrdinaryPendingReplyDoesNotMaskContinuingGrantOutageForUnpublishedQuality() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(mode: .unknown), clock = TestClock(), work = ExecutionProbe()
        let transport = fixture.transport(remote: remote, clock: clock) { _, _, admitted, _ in
            try await admitted(); work.enter(); return fixture.result
        }
        try await transport.bindCatalogue(UUID())
        try await transport.registerUnpublishedJob(id: fixture.id, data: fixture.request)
        try await fixture.publish(transport)
        _ = try await transport.result(id: fixture.id)
        clock.advance(300)
        _ = try await transport.result(id: fixture.id)
        try await eventually { work.entered }
        await transport.close()
    }

    func testRemoteRecoveryCancelsWaitingLocalAdmissionWithoutBlockingDelivery() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let governor = HeldGovernor(), execution = ExecutionProbe()
        let remote = LeaseRemote(), clock = TestClock()
        let transport = fixture.transport(remote: remote, clock: clock) { root, id, admitted, admission in
            try await BackgroundProcessingContext.run(governor: governor, kind: .refinement) {
                try await admitted(); try admission(); execution.enter()
                return fixture.result
            }
        }
        try await fixture.publish(transport)
        await remote.setOffline(true)
        _ = try await transport.result(id: fixture.id)
        clock.advance(301)
        let pending = try await transport.result(id: fixture.id)
        XCTAssertNil(pending)
        try await eventually { governor.waiting }
        let waiting = await transport.processingStatus()
        XCTAssertEqual(waiting?.phase, .waitingForQuiet)
        await remote.setOffline(false, result: fixture.result)
        let recovered = try await transport.result(id: fixture.id)
        XCTAssertEqual(recovered, fixture.result)
        XCTAssertFalse(execution.entered)
        XCTAssertTrue(governor.cancelled)
        let assignment = try fixture.assignment()
        XCTAssertEqual(assignment["local"] as? Bool, false)
        try await transport.acknowledge(id: fixture.id, resultSHA256: CompanionWire.digest(fixture.result))
        let acknowledgements = await remote.acknowledgements
        XCTAssertEqual(acknowledgements, 1)
        await transport.close()
    }

    func testUnknownAndLegacyGrantCannotEnableTimeoutOnlyLocalTakeover() async throws {
        for mode in [LeaseRemote.GrantMode.unknown, .legacy] {
            let fixture = try await Fixture.make()
            let remote = LeaseRemote(mode: mode), clock = TestClock(), execution = ExecutionProbe()
            let transport = fixture.transport(remote: remote, clock: clock) { _, _, admitted, _ in
                execution.enter(); try await admitted(); return fixture.result
            }
            let catalogue = try await fixture.importResult()
            let catalogueID = try await catalogue.identity()
            try await transport.bindCatalogue(catalogueID)
            try await fixture.publish(transport)
            // An existing unknown assignment must not be relabelled fresh,
            // even if a publication callback is mistakenly replayed.
            try await transport.registerUnpublishedJob(id: fixture.id, data: fixture.request)
            XCTAssertNil(try fixture.assignment()["knownUnpublished"])
            await remote.setOffline(true)
            _ = try await transport.result(id: fixture.id)
            clock.advance(86_400)
            _ = try await transport.result(id: fixture.id)
            XCTAssertFalse(execution.entered)
            XCTAssertEqual(try fixture.assignment()["local"] as? Bool, false)
            let publishes = await remote.publications
            XCTAssertEqual(publishes, mode == .legacy ? 1 : 0,
                           "Legacy peers retain their existing remote-only processing")
            try await catalogue.close(); await transport.close(); fixture.remove()
        }
    }

    func testRecreatedCatalogueCannotReuseUnpublishedProofFromOlderCatalogue() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), execution = ExecutionProbe()
        await remote.setOffline(true)
        let firstCatalogue = try await fixture.importResult()
        let firstID = try await firstCatalogue.identity()
        let first = fixture.transport(remote: remote, clock: clock) { _, _, _, _ in
            execution.enter(); return fixture.result
        }
        try await first.bindCatalogue(firstID)
        try await first.registerUnpublishedJob(id: fixture.id, data: fixture.request)
        try await fixture.publish(first)
        await first.close(); try await firstCatalogue.close()
        let replacement = CompanionDeliveryDatabase(databasePath: fixture.root.appendingPathComponent("replacement.db").path,
            nativeStoreID: fixture.native)
        try await replacement.initialize()
        let second = fixture.transport(remote: remote, clock: clock) { _, _, _, _ in
            execution.enter(); return fixture.result
        }
        let replacementID = try await replacement.identity()
        try await second.bindCatalogue(replacementID)
        try await second.registerUnpublishedJob(id: fixture.id, data: fixture.request)
        _ = try await second.result(id: fixture.id)
        clock.advance(86_400)
        _ = try await second.result(id: fixture.id)
        XCTAssertFalse(execution.entered)
        XCTAssertEqual(try fixture.assignment()["provenanceCatalogueID"] as? String, firstID.uuidString)
        try await replacement.close(); await second.close()
    }

    func testRestartAfterLocalImportAcknowledgesPersistedOwnerWithoutRemote() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), execution = ExecutionProbe()
        let first = fixture.transport(remote: remote, clock: clock) { root, id, admitted, admission in
            try await admitted(); try admission(); execution.enter()
            try fixture.writeResult(root: root, id: id)
            return fixture.result
        }
        try await fixture.publish(first)
        try await fixture.startFailover(first, remote: remote, clock: clock)
        try await eventually { execution.entered && FileManager.default.fileExists(atPath: fixture.output.path) }
        let imported = try await fixture.importResult()
        await first.close()
        let second = fixture.transport(remote: remote, clock: clock) { _, _, _, _ in
            XCTFail("Imported local result must not run inference again")
            throw CompanionError.unavailable
        }
        try await second.acknowledge(id: fixture.id, resultSHA256: CompanionWire.digest(fixture.result))
        // Repeating the acknowledgement after collection is itself durable.
        try await second.acknowledge(id: fixture.id, resultSHA256: CompanionWire.digest(fixture.result))
        let acknowledgements = await remote.acknowledgements
        XCTAssertEqual(acknowledgements, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.object.path))
        XCTAssertEqual(try Data(contentsOf: fixture.original), fixture.media)
        let retained = try await imported.record(jobID: fixture.id)
        XCTAssertEqual(retained?.stage, .imported)
        XCTAssertEqual(retained?.resultPayload, fixture.result)
        try await imported.close(); await second.close()
    }

    func testAcknowledgingLocalQualityRetainsItsExactRetryInputsAcrossRestart() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), execution = ExecutionProbe()
        let first = fixture.transport(remote: remote, clock: clock) { root, id, admitted, admission in
            try await admitted(); try admission(); execution.enter()
            try fixture.writeResult(root: root, id: id)
            return fixture.result
        }
        try await fixture.publish(first)
        try await fixture.startFailover(first, remote: remote, clock: clock)
        try await eventually { execution.entered && FileManager.default.fileExists(atPath: fixture.output.path) }
        var retry = try CompanionWire.decode(CompanionJobRequest.self, data: fixture.request, limit: 768 * 1024)
        retry.processingStage = .repair
        retry.repairBaselineSHA256 = CompanionWire.digest(Data("working transcript".utf8))
        retry.repairQualityEvidenceSHA256 = CompanionWire.digest(Data("authored exact speaker timings".utf8))
        let bytes = try CompanionWire.encode(retry)
        let cache = fixture.routing.appendingPathComponent("audio-results/authored-baseline")
        try Data("authored private cache".utf8).write(to: cache)
        try await first.retainLocalQualityInputs(qualityID: fixture.id, repair: bytes)
        await first.close()
        let second = fixture.transport(remote: remote, clock: clock) { _, _, _, _ in throw CompanionError.unavailable }
        try await second.acknowledge(id: fixture.id, resultSHA256: CompanionWire.digest(fixture.result))
        try await second.retainLocalQualityInputs(qualityID: fixture.id, repair: bytes)
        XCTAssertEqual(try Data(contentsOf: cache), Data("authored private cache".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.object.path))
        let next = fixture.routing.appendingPathComponent("request-archive/\(CompanionWire.digest(bytes)).json")
        XCTAssertEqual(try Data(contentsOf: next), bytes)
        await second.close()
    }

    func testAcknowledgementCancelsAndJoinsLocalReaderBeforeCollectingInputs() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let remote = LeaseRemote(), clock = TestClock(), execution = ExecutionProbe()
        let readerMayExit = AsyncLatch(), acknowledgement = ExecutionProbe()
        let transport = fixture.transport(remote: remote, clock: clock) { root, id, admitted, admission in
            try await admitted(); try admission()
            let handle = try FileHandle(forReadingFrom: fixture.object)
            defer { try? handle.close(); execution.join() }
            try fixture.writeResult(root: root, id: id)
            execution.enter()
            return await withTaskCancellationHandler {
                await readerMayExit.wait()
                return fixture.result
            } onCancel: { execution.cancel() }
        }
        try await fixture.publish(transport)
        try await fixture.startFailover(transport, remote: remote, clock: clock)
        try await eventually { execution.entered }
        let imported = try await fixture.importResult()
        let ack = Task {
            try await transport.acknowledge(id: fixture.id, resultSHA256: CompanionWire.digest(fixture.result))
            acknowledgement.enter()
        }
        try await eventually { execution.cancelled }
        XCTAssertFalse(acknowledgement.entered)
        XCTAssertFalse(execution.joined)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.object.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.receipt.path))
        readerMayExit.open()
        try await ack.value
        XCTAssertTrue(execution.joined)
        XCTAssertTrue(acknowledgement.entered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.object.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.receipt.path))
        let retained = try await imported.record(jobID: fixture.id)
        XCTAssertEqual(retained?.resultPayload, fixture.result)
        XCTAssertEqual(try Data(contentsOf: fixture.original), fixture.media)
        try await imported.close(); await transport.close()
    }

    private func eventually(_ condition: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Owned asynchronous boundary did not arrive")
    }

    private struct Fixture: Sendable {
        let root: URL, native: UUID, original: URL, media: Data, request: Data, result: Data, id: String
        var routing: URL { root.appendingPathComponent("routing") }
        var object: URL { routing.appendingPathComponent("objects/\(CompanionWire.digest(media)).m4a") }
        var output: URL { routing.appendingPathComponent("execution-results/\(id).json") }
        var receipt: URL { routing.appendingPathComponent("routing-receipts/\(id).json") }
        static func make() async throws -> Self {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let start = Date(timeIntervalSince1970: 1_800_000_000), native = UUID()
            let samples = (0..<16000).map { Int16(sin(Double($0) * 2 * .pi * 220 / 16000) * 4000) }
            let saved = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(
                audioData: samples.withUnsafeBytes { Data($0) }, timestamp: start, source: .microphone)
            let original = root.appendingPathComponent(saved.filePath), media = try Data(contentsOf: original)
            let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: 16000, sampleRate: 16000, approximateOrigin: start)
            let text = "Authored draft words"
            let request = CompanionJobRequest(sourceStoreID: native, observedAt: start, speaker: .init(
                sourceIdentity: identity, firstPassText: text,
                media: [.init(sha256: CompanionWire.digest(media), byteCount: media.count,
                    mediaID: String(repeating: "a", count: 64), offsetSamples: 0, countSamples: 16000, sourceStartSample: 0)],
                firstPassReferences: [.init(nativeStoreID: native, source: .microphone, rowID: 1,
                    snapshotSHA256: String(repeating: "b", count: 64))]))
            try request.validate()
            let bytes = try CompanionWire.encode(request), id = CompanionWire.digest(bytes)
            let enhanced = CompanionSpeakerEnrichment(sourceIdentity: identity,
                firstPassSHA256: CompanionWire.digest(Data(text.utf8)), enhancedText: "Authored improved words",
                turns: [.init(start: 0, end: 1, text: "Authored improved words", speakerID: id + ":state:unknown",
                    speakerLabel: "Unknown speaker", speakerStatus: .unknown)], automaticNamesCalibrated: false,
                modelFingerprint: String(repeating: "c", count: 64))
            let object: [String: Any] = ["version": 1, "jobID": id, "kind": "speaker", "sourceStoreID": native.uuidString,
                "speakerEnrichment": try JSONSerialization.jsonObject(with: CompanionWire.encode(enhanced))]
            let result = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let decoded = try CompanionWire.decode(CompanionResult.self, data: result, limit: 2 * 1024 * 1024)
            try CompanionWire.validate(decoded, request: request, id: id)
            return .init(root: root, native: native, original: original, media: media, request: bytes, result: result, id: id)
        }
        func transport(remote: any CompanionLeaseTransport, clock: TestClock, freeBytes: UInt64 = 24 * 1024 * 1024 * 1024,
                       execute: @escaping CompanionFallbackTransport.Execute) -> CompanionFallbackTransport {
            CompanionFallbackTransport(remote: remote, root: routing, nativeStoreID: native, execute: execute,
                                       now: { clock.now }, availableBytes: { _ in freeBytes })
        }
        func publish(_ transport: CompanionFallbackTransport) async throws {
            try await transport.publishObject(sha256: CompanionWire.digest(media), data: media)
            try await transport.publishJob(id: id, data: request)
        }
        func startFailover(_ transport: CompanionFallbackTransport, remote: LeaseRemote, clock: TestClock) async throws {
            await remote.setOffline(true)
            _ = try await transport.result(id: id)
            clock.advance(301)
            _ = try await transport.result(id: id)
        }
        func repair(hasEvidence: Bool = true) throws -> Data {
            var retry = try CompanionWire.decode(CompanionJobRequest.self, data: request, limit: 768 * 1024)
            retry.processingStage = .repair
            retry.repairBaselineSHA256 = CompanionWire.digest(Data("Authored improved words".utf8))
            if hasEvidence { retry.repairQualityEvidenceSHA256 = String(repeating: "d", count: 64) }
            try retry.validate()
            return try CompanionWire.encode(retry)
        }
        func repairResult(_ bytes: Data) throws -> Data {
            let request = try CompanionWire.decode(CompanionJobRequest.self, data: bytes, limit: 768 * 1024)
            let id = CompanionWire.digest(bytes)
            var reply = try XCTUnwrap(JSONSerialization.jsonObject(with: result) as? [String: Any])
            var enrichment = try XCTUnwrap(reply["speakerEnrichment"] as? [String: Any])
            enrichment["repairDisposition"] = "retained"
            enrichment["qualityEvidenceSHA256"] = try XCTUnwrap(request.repairQualityEvidenceSHA256)
            reply["speakerEnrichment"] = enrichment
            reply["jobID"] = id
            let data = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
            try CompanionWire.validate(CompanionWire.decode(CompanionResult.self, data: data, limit: 2 * 1024 * 1024),
                                       request: request, id: id)
            return data
        }
        func writeResult(root: URL, id: String, bytes: Data? = nil) throws {
            let target = root.appendingPathComponent("execution-results/\(id).json")
            try (bytes ?? result).write(to: target, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
        func assignment() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
                routing.appendingPathComponent("assignments/\(id).json"))) as? [String: Any])
        }
        func importResult() async throws -> CompanionDeliveryDatabase {
            let catalog = CompanionDeliveryDatabase(databasePath: root.appendingPathComponent("retained.db").path, nativeStoreID: native)
            try await catalog.initialize()
            try await catalog.importLegacy(requestPayload: request, resultPayload: result, stage: .imported)
            return catalog
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}

private actor ReportedLeaseRemote: CompanionLeaseTransport, CompanionWorkerReporting {
    private var report = CompanionWorkerReadiness.unavailable(.embeddingMismatch)
    private(set) var grants = 0
    private(set) var publications = 0
    func setReady() { report = .ready }
    func probeWorker() async throws -> CompanionWorkerReadiness { report }
    func publishObject(sha256: String, data: Data) {}
    func publishJob(id: String, data: Data) { publications += 1 }
    func result(id: String) -> Data? { nil }
    func acknowledge(id: String, resultSHA256: String) {}
    func grantExecution(id: String, attempt: String) -> Bool { grants += 1; return true }
    func revokeExecution(id: String, attempt: String) -> Bool { false }
    func close() {}
}

private actor LeaseRemote: CompanionLeaseTransport {
    enum GrantMode { case supported, unknown, legacy }
    let mode: GrantMode
    private var offline = false
    private var returnedResult: Data?
    private var repairReasons: [String: CompanionRepairDeferral] = [:]
    private var joined = true
    private(set) var grants: [String: Int] = [:]
    private(set) var revocations = 0
    private(set) var publications = 0
    private(set) var acknowledgements = 0
    init(mode: GrantMode = .supported) { self.mode = mode }
    func setOffline(_ value: Bool, result: Data? = nil) { offline = value; returnedResult = result }
    func deferRepair(_ id: String, reason: CompanionRepairDeferral?) { repairReasons[id] = reason }
    func setJoined(_ value: Bool) { joined = value }
    func publishObject(sha256: String, data: Data) throws { try available() }
    func publishJob(id: String, data: Data) throws { try available(); publications += 1 }
    func result(id: String) throws -> Data? { try available(); return returnedResult }
    func pollResult(id: String) throws -> CompanionResultPoll {
        if let value = try result(id: id) { return .complete(value) }
        return repairReasons[id].map(CompanionResultPoll.deferredRepair) ?? .pending
    }
    func acknowledge(id: String, resultSHA256: String) throws { try available(); acknowledgements += 1 }
    func grantExecution(id: String, attempt: String) throws -> Bool {
        try available()
        grants[id, default: 0] += 1
        if mode == .unknown { throw CompanionError.transportRejected }
        return mode == .supported
    }
    func revokeExecution(id: String, attempt: String) throws -> Bool { try available(); revocations += 1; return joined }
    func close() {}
    private func available() throws { if offline { throw CompanionError.unavailable } }
}

/// Only the first two successful HTTP responses are lost. The receiver really
/// stores, renews and expires the grant for the sender's persisted attempt.
private actor LostGrantReceipts: CompanionLeaseTransport {
    let remote: CompanionHTTPTransport
    private(set) var attempts = 0
    init(port: UInt16) throws {
        remote = try CompanionHTTPTransport(baseURL: URL(string: "http://127.0.0.1:\(port)")!,
                                            bearerToken: String(repeating: "t", count: 32))
    }
    func publishObject(sha256: String, data: Data) async throws { try await remote.publishObject(sha256: sha256, data: data) }
    func publishJob(id: String, data: Data) async throws { try await remote.publishJob(id: id, data: data) }
    func result(id: String) async throws -> Data? { try await remote.result(id: id) }
    func pollResult(id: String) async throws -> CompanionResultPoll { try await remote.pollResult(id: id) }
    func acknowledge(id: String, resultSHA256: String) async throws { try await remote.acknowledge(id: id, resultSHA256: resultSHA256) }
    func grantExecution(id: String, attempt: String) async throws -> Bool {
        let value = try await remote.grantExecution(id: id, attempt: attempt)
        attempts += 1
        if attempts <= 2 { throw URLError(.networkConnectionLost) }
        return value
    }
    func revokeExecution(id: String, attempt: String) async throws -> Bool { try await remote.revokeExecution(id: id, attempt: attempt) }
    func close() async { await remote.close() }
}
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ seconds: Int64) { lock.withLock { instant = instant.advanced(by: .seconds(seconds)) } }
}
private final class ExecutionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var values = (entered: false, cancelled: false, joined: false)
    var entered: Bool { lock.withLock { values.entered } }
    var cancelled: Bool { lock.withLock { values.cancelled } }
    var joined: Bool { lock.withLock { values.joined } }
    func enter() { lock.withLock { values.entered = true } }
    func cancel() { lock.withLock { values.cancelled = true } }
    func join() { lock.withLock { values.joined = true } }
}
private final class AsyncLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if opened { return true }
                continuations.append(continuation); return false
            }
            if ready { continuation.resume() }
        }
    }
    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true; let values = continuations; continuations = []; return values
        }
        pending.forEach { $0.resume() }
    }
}
private final class HeldGovernor: BackgroundProcessingProtocol, @unchecked Sendable {
    private let gate = AsyncLatch(), state = ExecutionProbe()
    var waiting: Bool { state.entered }
    var cancelled: Bool { state.cancelled }
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        XCTAssertEqual(kind, .refinement); state.enter()
        await withTaskCancellationHandler { await gate.wait() } onCancel: { self.state.cancel(); self.gate.open() }
        try Task.checkCancellation()
        return .init(threadCount: 1)
    }
    func release(_ permit: BackgroundProcessingPermit) {}
}
