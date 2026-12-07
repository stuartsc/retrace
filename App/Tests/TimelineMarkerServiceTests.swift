import Foundation
import XCTest
import Shared
import Database
@testable import App

final class TimelineMarkerServiceTests: XCTestCase {
    private var directory: URL!
    private let nativeID = UUID()
    private let anchor = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("marker-service-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: directory) }

    func testConstructionIsLazyAndFirstActionCreatesPrivateStore() async throws {
        let root = try XCTUnwrap(directory)
        let owner = TimelineMarkerService(storageRoot: root, nativeStoreID: { self.nativeID })
        let context = root.appendingPathComponent("context")
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.path))
        let marker = try await owner.createManualMarker(.init(anchoredAt: anchor))
        XCTAssertEqual(marker.nativeStoreID, nativeID)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: context.path)[.posixPermissions] as? NSNumber
        let databaseMode = try FileManager.default.attributesOfItem(atPath: context.appendingPathComponent("context.db").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryMode?.intValue, 0o700)
        XCTAssertEqual(databaseMode?.intValue, 0o600)
        try await owner.close()
    }

    func testConcurrentCallersShareLazyInitializationAndCloseJoinsHeldFactory() async throws {
        let db = ContextDatabase(databasePath: directory.appendingPathComponent("private.db").path, nativeStoreID: nativeID)
        let entered = expectation(description: "factory entered once")
        entered.expectedFulfillmentCount = 1
        let factoryGate = MarkerServiceGate()
        let owner = TimelineMarkerService(factory: {
            entered.fulfill()
            await factoryGate.wait()
            return db
        })
        let first = Task { try await owner.listMarkers(.init()) }
        let second = Task { try await owner.listMarkers(.init()) }
        await fulfillment(of: [entered], timeout: 3)
        let closed = MarkerServiceGate()
        let close = Task { try await owner.close(); await closed.release() }
        await owner.beginClose()
        let returnedEarly = await closed.released
        XCTAssertFalse(returnedEarly)
        await factoryGate.release()
        _ = try? await first.value
        _ = try? await second.value
        try await close.value
        do { _ = try await db.contextStoreID(); XCTFail("Late acquired store must be closed") }
        catch { XCTAssertEqual(error as? ContextStoreError, .closed) }
    }

    func testDeletedCreationReplayNeverAcknowledgesAnActiveMarkerAndUndoIsCurrent() async throws {
        let owner = makeOwner()
        let command = ManualTimelineMarkerCommand(anchoredAt: anchor)
        let first = try await owner.createManualMarker(command)
        let deleted = try await owner.setMarkerDeleted(id: first.id, expectedRevision: first.revision, deleted: true)
        do { _ = try await owner.createManualMarker(command); XCTFail("Deleted replay must not look active") }
        catch { XCTAssertEqual(error as? TimelineMarkerServiceError, .inactiveMarker) }
        let restored = try await owner.setMarkerDeleted(id: first.id, expectedRevision: deleted.revision, deleted: false)
        let replay = try await owner.createManualMarker(command)
        XCTAssertEqual(replay, restored)
        try await owner.close()
    }

    func testDurableDeletionInvalidatesObserversAndJoinsPlaybackBeforeAcknowledgement() async throws {
        let owner = makeOwner()
        let marker = try await owner.createManualMarker(.init(anchoredAt: anchor))
        let signals = MarkerRuleSignals()
        let entered = expectation(description: "drain after durable delete")
        let gate = MarkerServiceGate()
        let completed = MarkerServiceGate()
        let token = try await owner.addChangeObserver(invalidate: { id in
            if id == marker.id { signals.record() }
        }, drain: { id in
            if id == marker.id { entered.fulfill(); await gate.wait() }
        })
        let deletion = Task {
            let result = try await owner.setMarkerDeleted(id: marker.id, expectedRevision: marker.revision, deleted: true)
            await completed.release()
            return result
        }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(signals.count, 1)
        let current = try await owner.marker(id: marker.id)
        let acknowledgedEarly = await completed.released
        XCTAssertNil(current)
        XCTAssertFalse(acknowledgedEarly)
        await gate.release()
        _ = try await deletion.value
        await owner.removeChangeObserver(token)
        try await owner.close()
    }

    func testFailedWriteLeavesServiceUsableAndUnsupportedScreenIsRejected() async throws {
        let owner = makeOwner()
        do { _ = try await owner.createManualMarker(.init(anchoredAt: anchor, title: "")); XCTFail("Invalid write") }
        catch { XCTAssertEqual(error as? ContextStoreError, .invalidInput) }
        let reference = ScreenEvidenceRef(storeID: nativeID, source: .native, observationID: UUID(),
                                          frameID: FrameID(value: 1), extractionRevision: 1)
        do { _ = try await owner.createManualMarker(.init(anchoredAt: anchor, screenReference: reference)); XCTFail("Unvalidated screen") }
        catch { XCTAssertEqual(error as? TimelineMarkerServiceError, .screenReferenceUnsupported) }
        let retained = try await owner.createManualMarker(.init(anchoredAt: anchor))
        let page = try await owner.listMarkers(.init())
        XCTAssertEqual(page.markers, [retained])
        try await owner.close()
    }

    func testCloseJoinsMetricTailBeforeReleasingStoreAndRejectsNewActions() async throws {
        let db = ContextDatabase(databasePath: directory.appendingPathComponent("private.db").path, nativeStoreID: nativeID)
        let metricEntered = expectation(description: "outcome metric entered")
        let metricGate = MarkerServiceGate()
        let owner = TimelineMarkerService(factory: { db }, metrics: { action, outcome in
            if action == .create && outcome == .succeeded {
                metricEntered.fulfill()
                await metricGate.wait()
            }
        })
        let action = Task { try await owner.createManualMarker(.init(anchoredAt: self.anchor)) }
        await fulfillment(of: [metricEntered], timeout: 3)
        await owner.beginClose()
        let closed = MarkerServiceGate()
        let close = Task { try await owner.close(); await closed.release() }
        do { _ = try await owner.listMarkers(.init()); XCTFail("Close must fence actions immediately") }
        catch { XCTAssertEqual(error as? ContextStoreError, .closed) }
        let early = await closed.released
        XCTAssertFalse(early)
        let stillOpen = try await db.contextStoreID()
        XCTAssertNotNil(stillOpen)
        await metricGate.release()
        do { _ = try await action.value; XCTFail("Cancelled completion must not acknowledge") } catch { }
        try await close.value
    }

    func testFailedCloseRetainsCapabilityForRetryAndRemainsTerminal() async throws {
        let db = ContextDatabase(databasePath: directory.appendingPathComponent("private.db").path, nativeStoreID: nativeID)
        let attempts = MarkerCloseAttempts()
        let owner = TimelineMarkerService(factory: { db }, closeStore: { store in
            if await attempts.isFirst() { throw MarkerTestFailure.close }
            try await store.close()
        })
        _ = try await owner.listMarkers(.init())
        do { try await owner.close(); XCTFail("Injected close failure") } catch { }
        _ = try await db.contextStoreID()
        do { _ = try await owner.listMarkers(.init()); XCTFail("Failed close still fences admission") }
        catch { XCTAssertEqual(error as? ContextStoreError, .closed) }
        try await owner.close()
        do { _ = try await db.contextStoreID(); XCTFail("Retry must close the original store") }
        catch { XCTAssertEqual(error as? ContextStoreError, .closed) }
    }

    func testWrongStoreReopenFailsWithoutAlteringPersistedMarker() async throws {
        let path = directory.appendingPathComponent("private.db").path
        let original = ContextDatabase(databasePath: path, nativeStoreID: nativeID)
        try await original.initialize()
        let retained = try await original.createManualMarker(.init(anchoredAt: anchor))
        try await original.close()
        let wrong = TimelineMarkerService(factory: { ContextDatabase(databasePath: path, nativeStoreID: UUID()) })
        do { _ = try await wrong.listMarkers(.init()); XCTFail("Wrong native store") }
        catch { XCTAssertEqual(error as? ContextStoreError, .nativeStoreMismatch) }
        try await wrong.close()
        let check = ContextDatabase(databasePath: path, nativeStoreID: nativeID)
        try await check.initialize()
        let marker = try await check.marker(id: retained.id, includeDeleted: false)
        XCTAssertEqual(marker, retained)
        try await check.close()
    }

    func testRuleChangeSignalFollowsSuccessfulSaveAndIsNotSentForRejectedWrite() async throws {
        let owner = makeOwner()
        let signals = MarkerRuleSignals()
        await owner.setRulesChangedHandler { signals.record() }
        let saved = try await owner.saveKeywordRule(.init(phrase: "remember this", name: "Remember", meaning: "Keep this moment"), expectedRevision: nil)
        XCTAssertEqual(signals.count, 1)
        let rules = try await owner.listKeywordRules()
        XCTAssertEqual(rules, [saved])
        do {
            _ = try await owner.saveKeywordRule(.init(phrase: "", name: "Invalid", meaning: ""), expectedRevision: nil)
            XCTFail("Invalid rule must not commit or signal")
        } catch { }
        XCTAssertEqual(signals.count, 1)
        try await owner.close()
    }


    func testHoldAndTombstoneRejectStaleMarkerWritesReplaysAndRangeMovesAcrossBothDatabases() async throws {
        let db = ContextDatabase(databasePath: ":memory:", nativeStoreID: nativeID)
        let recording = DatabaseManager(databasePath: "file:private-marker-\(UUID())?mode=memory&cache=shared")
        try await recording.initialize()
        let output = AudioPrivacyOutput()
        let owner = TimelineMarkerService(factory: { db },
            privacyWindows: { try await recording.audioPrivacyIntervals(from: $0, to: $1) },
            privacyFence: { try output.permit() })
        let inside = anchor.addingTimeInterval(-200), outside = anchor.addingTimeInterval(-400)
        let creation = ManualTimelineMarkerCommand(anchoredAt: inside, title: "Original")
        let hidden = try await owner.createManualMarker(creation)
        let edit = TimelineMarkerEditCommand(id: hidden.id, expectedRevision: hidden.revision, title: "Earlier edit", note: nil)
        let edited = try await owner.updateMarker(edit)
        let retired = try await owner.createManualMarker(.init(anchoredAt: inside))
        let deleted = try await owner.setMarkerDeleted(id: retired.id, expectedRevision: retired.revision, deleted: true)
        let neighbour = try await owner.createManualMarker(.init(anchoredAt: outside, title: "Independent"))
        let oldRange = try await owner.saveContextRange(markerID: neighbour.id,
            range: .init(start: inside, end: inside.addingTimeInterval(1), explanation: "Original note", ownership: .manual),
            expectedRevision: nil)
        let rule = try await owner.saveKeywordRule(.init(phrase: "purple banana", name: "Marked moment", meaning: "Keep this", enabled: true), expectedRevision: nil)
        let occurrence = UUID()
        let before = SpokenMarkerAnchor(nativeStoreID: nativeID, recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, endSample: 16_000, approximateOrigin: anchor.addingTimeInterval(-310), timingPrecision: .phraseAligned)
        let shifted = SpokenMarkerAnchor(nativeStoreID: nativeID, recordingGeneration: before.recordingGeneration, continuityID: before.continuityID,
            startSample: 320_000, endSample: 336_000, approximateOrigin: before.approximateOrigin, timingPrecision: .phraseAligned)
        let observation = SpokenObservationCommand(occurrenceID: occurrence, status: .provisional, anchor: shifted,
            ruleSnapshot: rule, matchedPhrase: rule.phrase, explanation: "Recorded phrase")
        let initial = try await owner.applySpokenObservation(observation)

        let interval = UUID()
        output.block()
        _ = try await recording.holdFiveMinutesOfAudio(id: interval, clickedAt: anchor)
        _ = try await recording.prepareAudioPrivacyMedia(id: interval)
        output.allowCheckedReads()
        func denied<T>(_ work: () async throws -> T, line: UInt = #line) async {
            do { _ = try await work(); XCTFail("A hidden marker was accepted", line: line) }
            catch { XCTAssertEqual(error as? ContextStoreError, .markerNotFound, line: line) }
        }
        for confirmed in [false, true] {
            if confirmed { _ = try await recording.confirmAudioErasure(id: interval, peer: nil) }
            await denied { try await owner.createManualMarker(creation) }
            await denied { try await owner.createManualMarker(.init(anchoredAt: inside, note: "New hidden note")) }
            await denied { try await owner.updateMarker(edit) }
            await denied { try await owner.updateMarker(.init(id: hidden.id, expectedRevision: edited.revision, title: "Late edit", note: nil)) }
            await denied { try await owner.setMarkerDeleted(id: edited.id, expectedRevision: edited.revision, deleted: true) }
            await denied { try await owner.setMarkerDeleted(id: retired.id, expectedRevision: deleted.revision, deleted: false) }
            await denied { try await owner.saveContextRange(markerID: neighbour.id,
                range: .init(start: outside, end: inside, explanation: "Crosses the hold", ownership: .manual), expectedRevision: nil) }
            await denied { try await owner.saveContextRange(markerID: neighbour.id,
                range: .init(id: oldRange.id, start: outside, end: outside.addingTimeInterval(1), explanation: "Move hidden note", ownership: .manual),
                expectedRevision: oldRange.revision) }
            await denied { try await owner.applySpokenObservation(observation) }
            await denied { try await owner.applySpokenObservation(.init(occurrenceID: occurrence, expectedRevision: initial.observation.revision,
                status: .confirmed, anchor: before, ruleSnapshot: rule, matchedPhrase: rule.phrase, explanation: "Moved phrase")) }
            let row = try await owner.marker(id: edited.id)
            let ranges = try await owner.listContextRanges(markerID: neighbour.id)
            let history = try await owner.contextRangeHistory(markerID: neighbour.id)
            XCTAssertNil(row); XCTAssertTrue(ranges.isEmpty); XCTAssertTrue(history.isEmpty)
            let page = try await owner.listMarkers(.init(limit: 1))
            XCTAssertEqual(page.markers.first?.id, neighbour.id)
            XCTAssertNil(page.nextCursor)
        }
        let stored = try await db.marker(id: hidden.id, includeDeleted: true)
        let retainedRanges = try await db.listContextRanges(markerID: neighbour.id, limit: 64)
        XCTAssertEqual(stored, edited); XCTAssertEqual(retainedRanges, [oldRange])
        let boundary = try await owner.createManualMarker(.init(anchoredAt: anchor, title: "At upper edge"))
        let independent = try await owner.updateMarker(.init(id: boundary.id, expectedRevision: boundary.revision, title: "Allowed", note: nil))
        XCTAssertEqual(independent.title, "Allowed")
        try await owner.close(); try await recording.close()
    }

    func testFirstClickBetweenRangeCheckAndCommitRollsBackAndBlockedAcknowledgementCannotPublish() async throws {
        for afterCommit in [false, true] {
            let db = ContextDatabase(databasePath: ":memory:", nativeStoreID: nativeID)
            let output = AudioPrivacyOutput(), gate = MarkerServiceGate()
            let entered = expectation(description: "Paused while checking privacy")
            let owner = TimelineMarkerService(factory: { db }, privacyWindows: { _, _ in
                if !afterCommit { entered.fulfill(); await gate.wait() }
                return []
            }, privacyFence: { try output.permit() }, metrics: { action, outcome in
                if afterCommit && action == .create && outcome == .succeeded { entered.fulfill(); await gate.wait() }
            })
            let when = anchor
            let pending = Task { try await owner.createManualMarker(.init(anchoredAt: when, title: "Stale acknowledgement")) }
            await fulfillment(of: [entered], timeout: 5)
            output.block()
            await gate.release()
            do { _ = try await pending.value; XCTFail("The old privacy permission survived the click") }
            catch is CancellationError {}
            let values = try await db.listMarkers(.init()).markers
            XCTAssertEqual(values.count, afterCommit ? 1 : 0)
            try await owner.close()
        }
    }

    private func makeOwner() -> TimelineMarkerService {
        let path = directory.appendingPathComponent("private.db").path
        let id = nativeID
        return TimelineMarkerService(factory: { ContextDatabase(databasePath: path, nativeStoreID: id) })
    }
}

private enum MarkerTestFailure: Error { case close }
private final class MarkerRuleSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func record() { lock.lock(); defer { lock.unlock() }; value += 1 }
}
private actor MarkerCloseAttempts {
    private var attempts = 0
    func isFirst() -> Bool { attempts += 1; return attempts == 1 }
}
private actor MarkerServiceGate {
    private(set) var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let pending = waiters; waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
