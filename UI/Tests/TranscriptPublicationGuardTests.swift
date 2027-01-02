import App
import AppKit
import Database
import Foundation
import Shared
import XCTest
@testable import Retrace

@MainActor
final class TranscriptPublicationGuardTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_800_000_000)

    func testRegularOpenRejectsSourceOrCorrectionAfterReadBeforePublication() async throws {
        for change in [CompanionSpeakerChange.all, .source(.init(.init(targets: [.audioRow(1)]))),
                       .correction(jobID: "changed-job", speakerID: "speaker")] {
            let db = DatabaseManager(databasePath: ":memory:"); try await db.initialize()
            let connection = await db.getConnection()
            let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            _ = try await queries.insertTranscription(sessionID: nil, text: "Private authored draft",
                startTime: time, endTime: time.addingTimeInterval(1), source: .microphone, confidence: nil, words: [])
            let events = TranscriptPublicationEvents(), hold = TranscriptPublicationHold()
            var presented = 0
            let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
            let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presented += 1 },
                loadRecordings: { timestamp in
                    let publication = events.guardBeforeRead()
                    var page = try await TranscriptRecordingLoader.load(queries: queries, at: timestamp)
                    await hold.wait()
                    publication.narrow(recordings: page.transcriptions, speakers: [])
                    page.publication = publication
                    return page
                })
            controller.currentTimestampProvider = { self.time }
            let opening = Task { await controller.open(at: time) }
            await hold.waitUntilEntered()
            events.send(change)
            await hold.release(); await opening.value
            XCTAssertEqual(presented, 0)
            XCTAssertNil(controller.window, "The revoked read must not create even a hidden panel")
            XCTAssertFalse(controller.isVisible)
            controller.hide()
            try await db.close()
        }
    }

    func testDeletingPendingRowToSaveSpeechRefreshesTheOpenPanel() async throws {
        try await checkPendingRowReplacement()
    }

    func testInvalidatedRecordingRefreshRetriesConnectionBusyOnNextTick() async throws {
        try await checkPendingRowReplacement(failures: [AudioContextReadError.connectionBusy], expectsPromptRetry: true)
    }

    func testInvalidatedRecordingRefreshRetriesStaleEvidenceOnNextTick() async throws {
        try await checkPendingRowReplacement(failures: [CompanionError.staleEvidence], expectsPromptRetry: true)
    }

    func testInvalidatedRecordingRefreshBacksOffAfterOnePromptRetry() async throws {
        try await checkPendingRowReplacement(
            failures: [AudioContextReadError.connectionBusy, AudioContextReadError.connectionBusy], expectsPromptRetry: true)
    }

    func testInvalidatedRecordingRefreshKeepsBackoffForOtherFailures() async throws {
        try await checkPendingRowReplacement(failures: [AudioContextReadError.budgetExceeded])
    }

    private func checkPendingRowReplacement(failures: [any Error] = [], expectsPromptRetry: Bool = false) async throws {
        _ = NSApplication.shared
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let connection = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let pendingID = try await queries.insertRawBatch(startTime: time, endTime: time.addingTimeInterval(10),
            source: .microphone, audioPath: "audio/batch_0001.m4a", audioSize: 32_768)
        let selected = try await queries.getRecentPendingBatch(now: time.addingTimeInterval(15))
        let batch = try XCTUnwrap(selected)
        let events = TranscriptPublicationEvents()
        let firstRefresh = AsyncStream<Void>.makeStream()
        defer { firstRefresh.continuation.finish() }
        let reads = TranscriptPublicationReads()
        var presented = 0
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presented += 1 },
            usesRefreshTimer: false, loadRecordings: { instant in
                let publication = events.guardBeforeRead()
                let attempt = await reads.begin()
                if attempt == 2 {
                    for await _ in firstRefresh.stream {}
                }
                let failureIndex = attempt - 2
                if failures.indices.contains(failureIndex) { throw failures[failureIndex] }
                var page = try await TranscriptRecordingLoader.load(queries: queries, at: instant)
                publication.narrow(recordings: page.transcriptions, speakers: [])
                page.publication = publication
                return page
            })
        defer { controller.hide(); controller.window?.close() }
        controller.currentTimestampProvider = { self.time }
        await controller.open(at: time)
        let panel = try XCTUnwrap(controller.window)
        let host = try XCTUnwrap(panel.contentView as? FirstMouseHostingView<TranscriptContentView>)
        let initialScroll = try XCTUnwrap(host.rootView.timelineScrollRequest)
        XCTAssertEqual(host.rootView.transcriptions.map(\.id), [pendingID])
        let committed = try await queries.completePendingRawBatch(batch, with: [(
            sessionID: nil, text: "The lighthouse is ready.", startTime: batch.startTime, endTime: batch.endTime,
            source: batch.source, confidence: 0.9, words: [], audioPath: batch.audioPath,
            transcriptionPass: 1, batchAudioPath: batch.audioPath, transcriptStatus: "transcribed",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil
        )])
        XCTAssertTrue(committed)
        // A delete in the pending-to-sentence transaction invalidates every
        // source dependency. It is not a revocation of all presentations.
        events.send(.source(.all))
        let startDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await reads.count < 2 {
            guard ContinuousClock.now < startDeadline else { return XCTFail("No read followed invalidation") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(host.rootView.recordingsAreUpdating)
        XCTAssertTrue(host.rootView.transcriptions.isEmpty, "The old row must be cleared before the replacement read")
        XCTAssertEqual(host.rootView.timelineScrollRequest, initialScroll)
        firstRefresh.continuation.finish()
        let finishDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while controller.isRefreshingRecordings {
            guard ContinuousClock.now < finishDeadline else { return XCTFail("Replacement read did not finish") }
            try await Task.sleep(for: .milliseconds(5))
        }

        let nextTick = Date().addingTimeInterval(1)
        let expectedEarlyReads = expectsPromptRetry ? 3 : 2
        if expectsPromptRetry {
            XCTAssertTrue(host.rootView.recordingsAreUpdating)
            XCTAssertTrue(host.rootView.transcriptions.isEmpty)
            let retry = try XCTUnwrap(controller.refreshIfNeeded(now: nextTick), "A transient failure should retry on the next tick")
            await retry.value
        }
        let earlyReads = await reads.count
        XCTAssertEqual(earlyReads, expectedEarlyReads)
        if failures.count == expectedEarlyReads - 1 {
            XCTAssertTrue(host.rootView.recordingsAreUpdating)
            XCTAssertTrue(host.rootView.transcriptions.isEmpty)
            if expectsPromptRetry {
                for seconds in 1..<15 {
                    XCTAssertNil(controller.refreshIfNeeded(now: nextTick.addingTimeInterval(Double(seconds))))
                }
            } else {
                XCTAssertNil(controller.refreshIfNeeded(now: nextTick))
            }
            let readsDuringBackoff = await reads.count
            XCTAssertEqual(readsDuringBackoff, expectedEarlyReads)
            let normalPoll = try XCTUnwrap(controller.refreshIfNeeded(now: nextTick.addingTimeInterval(15)))
            await normalPoll.value
            let readsAfterPoll = await reads.count
            XCTAssertEqual(readsAfterPoll, expectedEarlyReads + 1)
        }
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.window === panel)
        XCTAssertFalse(host.rootView.recordingsAreUpdating)
        XCTAssertEqual(host.rootView.transcriptions.map(\.text), ["The lighthouse is ready."])
        XCTAssertNotEqual(host.rootView.transcriptions.first?.id, pendingID)
        XCTAssertEqual(host.rootView.timelineScrollRequest, initialScroll)
        XCTAssertEqual(presented, 1)
        XCTAssertNil(playback.player)
        events.send(.all)
        for _ in 0..<100 where controller.isVisible { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(controller.refreshIfNeeded())
        controller.hide()
        try await db.close()
    }

    func testShowsSavedAudioBeforeSpeakerReadAndRejectsStaleUpdates() async throws {
        _ = NSApplication.shared
        enum Finish { case publish, correction, replaceProvider, privacy, close }
        for finish in [Finish.publish, .correction, .replaceProvider, .privacy, .close] {
            let events = TranscriptPublicationEvents(), hold = TranscriptPublicationHold()
            let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
            var presented = 0
            let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presented += 1 },
                loadRecordings: { time in
                    let initial = events.guardBeforeRead(), detail = events.guardBeforeRead()
                    let recording = AudioTranscription(id: 4, sessionID: nil, text: "Saved early.",
                        startTime: time, endTime: time.addingTimeInterval(10), source: .microphone,
                        confidence: nil, createdAt: time, audioPath: "audio/authored-early.m4a")
                    var page = TranscriptRecordingPage(transcriptions: [recording], isTruncated: false)
                    initial.narrow(recordings: [recording], speakers: [])
                    page.publication = initial
                    page.enriched = {
                        await hold.wait()
                        detail.narrow(recordings: [recording], speakers: [])
                        return TranscriptRecordingPage(transcriptions: [recording], isTruncated: false,
                            publication: detail, enrichmentNotice: "Additional speaker coverage")
                    }
                    return page
                })
            controller.currentTimestampProvider = { self.time }
            await controller.open(at: time)
            defer { controller.hide(); controller.window?.close() }
            let panel = try XCTUnwrap(controller.window)
            let host = try XCTUnwrap(panel.contentView as? FirstMouseHostingView<TranscriptContentView>)
            await hold.waitUntilEntered()
            XCTAssertEqual(host.rootView.transcriptions.map(\.text), ["Saved early."])
            XCTAssertNil(host.rootView.enrichmentNotice)
            let request = try XCTUnwrap(host.rootView.timelineScrollRequest)
            switch finish {
            case .publish: break
            case .correction: events.send(.correction(jobID: "changed-job", speakerID: "speaker"))
            case .replaceProvider: controller.currentTimestampProvider = { self.time }
            case .privacy: NotificationCenter.default.post(name: .retraceAudioPrivacyChanged, object: nil)
            case .close: controller.hide()
            }
            await hold.release()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            let expected = (finish == .close || finish == .privacy) ? 0 : 1
            while events.count > expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(events.count, expected)
            XCTAssertEqual(host.rootView.enrichmentNotice, finish == .publish ? "Additional speaker coverage" : nil)
            XCTAssertEqual(host.rootView.timelineScrollRequest, request)
            XCTAssertEqual(controller.isVisible, expected == 1)
            XCTAssertEqual(presented, 1)
            XCTAssertNil(playback.player)
        }
    }

    func testExactSelectionRejectsChangeAfterItsFinalRead() async throws {
        let events = TranscriptPublicationEvents(), hold = TranscriptPublicationHold()
        let publication = events.guardBeforeRead()
        let row = AudioTranscription(id: 1, sessionID: nil, text: "Exact saved draft", startTime: time,
            endTime: time.addingTimeInterval(1), source: .microphone, confidence: nil, createdAt: time)
        var presented = 0
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let controller = TranscriptWindowController(playback: playback, presentWindow: { _ in presented += 1 })
        let selection = Task {
            // Represents the final validated row already returned by App's exact reader.
            publication.narrow(recordings: [row], speakers: [])
            await hold.wait()
            try controller.showExactPreparedSearchResult([row], enrichment: nil, publication: publication)
        }
        await hold.waitUntilEntered()
        events.send(.all)
        await hold.release()
        do { try await selection.value; XCTFail("Changed policy must revoke the exact selection") }
        catch { XCTAssertEqual(error as? CompanionError, .staleEvidence) }
        XCTAssertEqual(presented, 0); XCTAssertNil(controller.window)
        controller.hide()
    }

    func testPublicationGuardRetainsObservationAndFiltersOnlyAfterPublication() throws {
        let events = TranscriptPublicationEvents()
        var publication: TranscriptPublicationGuard? = events.guardBeforeRead()
        XCTAssertEqual(events.count, 1)
        publication?.narrow(recordings: [], speakers: [])
        events.send(.source(.indexOnly))
        XCTAssertThrowsError(try publication?.withAdmission {})
        publication = nil
        XCTAssertEqual(events.count, 0)
    }

    func testFailedObservationRegistrationRejectsPublication() {
        for failure in [CompanionError.closed, .capacityExceeded] {
            let publication = TranscriptPublicationGuard(register: { _ in throw failure }, remove: { _ in
                XCTFail("A failed registration has no observation to remove")
            })
            publication.narrow(recordings: [], speakers: [])
            var presented = false
            XCTAssertThrowsError(try publication.withAdmission { presented = true }) { error in
                XCTAssertEqual(error as? CompanionError, .staleEvidence)
            }
            XCTAssertFalse(presented)
        }
    }
}

final class TranscriptPublicationEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks: [UUID: @Sendable (CompanionSpeakerChange) -> Void] = [:]
    var count: Int { lock.lock(); defer { lock.unlock() }; return callbacks.count }
    func guardBeforeRead() -> TranscriptPublicationGuard {
        TranscriptPublicationGuard(register: { callback in
            self.lock.lock(); defer { self.lock.unlock() }
            let id = UUID(); self.callbacks[id] = callback; return id
        }, remove: { id in
            self.lock.lock(); defer { self.lock.unlock() }; self.callbacks[id] = nil
        })
    }
    func send(_ change: CompanionSpeakerChange) {
        lock.lock(); let values = Array(callbacks.values); lock.unlock()
        for callback in values { callback(change) }
    }
}

private actor TranscriptPublicationReads {
    private(set) var count = 0

    func begin() -> Int {
        count += 1
        return count
    }
}

private actor TranscriptPublicationHold {
    private var waiting: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    func wait() async {
        await withCheckedContinuation { waiting = $0; entered?.resume(); entered = nil }
    }
    func waitUntilEntered() async {
        if waiting != nil { return }
        await withCheckedContinuation { entered = $0 }
    }
    func release() { waiting?.resume(); waiting = nil }
}
