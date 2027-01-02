import Database
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App

final class ContinuousSpeechRecoveryTests: XCTestCase {
    func testUnfinalisedNativeDraftBecomesSearchableDuringContinuousPreview() async throws {
        let finalDraft = AsyncStream<NativeFirstPassText>.makeStream()
        let releaseInference = AsyncStream<Void>.makeStream()
        let fixture = try await makeFixture(previewInitially: true, finalDraft: finalDraft, releaseInference: releaseInference)
        let queries = fixture.queries
        let governor = fixture.governor
        let input = fixture.capture(at: Date().addingTimeInterval(-2))

        let draftRequest = try await waitFor("native draft request") { await fixture.probe.draft(for: input) }
        finalDraft.continuation.finish()
        let pending = try await queries.selectPendingAudio(.fresh(excluding: []))
        let row = try XCTUnwrap(pending)
        XCTAssertEqual(row.id, draftRequest.rawBatchID)
        XCTAssertEqual(row.audioPath, draftRequest.relativePath)
        let original = fixture.root.appendingPathComponent(row.audioPath)
        let originalBytes = try Data(contentsOf: original)
        let manifest = try await fixture.markers.audioManifest(relativePath: row.audioPath, recordMetrics: false)
        XCTAssertEqual(manifest?.sha256, draftRequest.encodedSHA256)
        let unpublished = try await queries.searchTranscriptions(query: "lighthouse")
        XCTAssertTrue(unpublished.isEmpty)
        try await waitForSavedWaiter(fixture, kind: .freshTranscription, "saved speech waiting in the governor")

        for _ in 0..<25 { await fixture.previewSecond() }
        let blocked = await governor.snapshot()
        XCTAssertNil(blocked.activeKind)
        let beforeTurn = try await queries.selectPendingAudio(.reservedFirstPass(id: row.id, excluding: []))
        XCTAssertEqual(beforeTurn?.audioPath, row.audioPath)

        // The native preview never pauses. A healthy turn must be possible
        // through the authorized native update while the real worker waits.
        for _ in 0..<10 {
            await fixture.previewSecond()
            if await governor.snapshot().activeKind == .freshTranscription { break }
        }
        let active = await governor.snapshot()
        guard active.activeKind == .freshTranscription else {
            return XCTFail("Continuously deferred saved speech never received a fresh transcription turn")
        }

        let inferenceAudio = try await waitFor("CPU fallback entering inference") { await fixture.transcriber.inputs.first }
        XCTAssertEqual(inferenceAudio.count, fixture.pcm.count)
        // Keep native preview updates arriving after inference has begun.
        await fixture.previewSecond()
        releaseInference.continuation.finish()
        let commit = try await waitFor("searchable CPU fallback commit") { await fixture.probe.commits.first }
        XCTAssertEqual(commit.relativePath, row.audioPath)
        XCTAssertEqual(commit.source, .microphone)

        await fixture.manager.stopProcessing()
        let outstanding = try await queries.selectPendingAudio(.reservedFirstPass(id: row.id, excluding: []))
        XCTAssertNil(outstanding)
        let hits = try await queries.searchTranscriptions(query: "lighthouse")
        XCTAssertEqual(hits.map(\.id), commit.records.map(\.id))
        XCTAssertEqual(hits.map(\.text), [ContinuousSpeechTranscriber.text])
        XCTAssertEqual(hits.map(\.batchAudioPath), [row.audioPath])
        XCTAssertEqual(hits.map(\.transcriptionPass), [1])
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        let commits = await fixture.probe.commits
        let inputs = await fixture.transcriber.inputs
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(inputs.count, 1)
    }

    func testFreshSpeechPassesTheOlderReservationDuringContinuousPreview() async throws {
        let releaseThirdCommit = AsyncStream<Void>.makeStream()
        let fixture = try await makeFixture(releaseThirdCommit: releaseThirdCommit)
        let queries = fixture.queries
        let now = Date()
        for (ordinal, age) in [18.0, 16.0, 14.0].enumerated() {
            fixture.capture(at: now.addingTimeInterval(-age))
            _ = try await waitFor("initial fresh commit \(ordinal + 1)") {
                await fixture.probe.commit(at: ordinal)
            }
        }

        // The worker has committed its third recording but still owns its
        // permit. Establish an actual older recording and a native hold before
        // letting the same worker reserve its owed older turn.
        await fixture.previewSecond()
        let older = try await capturePending(fixture, at: now.addingTimeInterval(-3_600))
        releaseThirdCommit.continuation.finish()
        try await waitForSavedWaiter(fixture, kind: .overdueTranscription, "initial older recording reservation")

        let first = try await capturePending(fixture, at: now.addingTimeInterval(-10))
        try await waitForSavedWaiter(fixture, kind: .freshTranscription, "first fresh recording waiting in the governor")
        try await advancePreviewToCommit(fixture, at: 3, maximumSeconds: 40, expected: first.audioPath,
            failure: "The first fresh recording never passed the older reservation")
        try await waitForSavedWaiter(fixture, kind: .overdueTranscription, "older recording reserved again after the first fresh turn")

        // The first overtake has protected the next older reservation. The new
        // first-pass row must still get a turn once the native cooldown ends.
        let second = try await capturePending(fixture, at: now.addingTimeInterval(-8))
        try await waitForSavedWaiter(fixture, kind: .freshTranscription, "second fresh recording waiting in the governor")
        for _ in 0..<89 { await fixture.previewSecond() }
        let resting = await fixture.governor.snapshot()
        XCTAssertNil(resting.activeKind)
        let duringRest = try await queries.selectPendingAudio(.reservedFirstPass(id: second.id, excluding: []))
        XCTAssertEqual(duringRest?.audioPath, second.audioPath)
        try await advancePreviewToCommit(fixture, at: 4, maximumSeconds: 8, expected: second.audioPath,
            failure: "The protected older reservation starved the second fresh recording after native cooldown")

        let backlog = try await queries.selectPendingAudio(.reservedFirstPass(id: older.id, excluding: []))
        XCTAssertEqual(backlog?.audioPath, older.audioPath)
        let stillPending = try await pendingPaths(queries)
        XCTAssertEqual(stillPending, [older.audioPath])
        // A real gap in preview activity repays the reservation. It must not
        // wait out the cooldown for a fresh-only permit.
        await fixture.advanceEnvironment(by: 3, idle: 600)
        let oldCommit = try await waitFor("older recording commit after previews went quiet") {
            await fixture.probe.commit(at: 5)
        }
        XCTAssertEqual(oldCommit.relativePath, older.audioPath)
        await fixture.manager.stopProcessing()
        let remaining = try await pendingPaths(queries)
        XCTAssertTrue(remaining.isEmpty)
        let commits = await fixture.probe.commits
        let hits = try await queries.searchTranscriptions(query: "lighthouse")
        XCTAssertEqual(commits.count, 6)
        XCTAssertEqual(Set(hits.map(\.id)), Set(commits.flatMap(\.records).map(\.id)))
    }

    private func advancePreviewToCommit(_ fixture: ContinuousSpeechFixture, at ordinal: Int, maximumSeconds: Int,
                                        expected: String, failure: String) async throws {
        for _ in 0..<maximumSeconds {
            await fixture.previewSecond()
            let snapshot = await fixture.governor.snapshot()
            if snapshot.activeKind == .freshTranscription {
                let commit = try await waitFor(failure) { await fixture.probe.commit(at: ordinal) }
                XCTAssertEqual(commit.relativePath, expected)
                return
            }
            if let commit = await fixture.probe.commit(at: ordinal) {
                XCTAssertEqual(commit.relativePath, expected)
                return
            }
        }
        throw ContinuousSpeechTimeout(event: failure)
    }

    private func capturePending(_ fixture: ContinuousSpeechFixture, at date: Date) async throws -> UntranscribedBatch {
        let identity = fixture.capture(at: date)
        let proof = try await waitFor("native draft lookup for registered recording") { await fixture.probe.draft(for: identity) }
        let pending = try await fixture.queries.selectPendingAudio(.reservedFirstPass(id: proof.rawBatchID, excluding: []))
        return try XCTUnwrap(pending)
    }

    private func waitForSavedWaiter(_ fixture: ContinuousSpeechFixture, kind: BackgroundProcessingKind,
                                    _ event: String) async throws {
        let _: Bool = try await waitFor(event) {
            // The single worker awaits each acquire before requesting another. Once
            // the requested kind changes, the old waiter has already been removed.
            guard await fixture.probe.lastRequestedKind == kind else { return nil }
            let status = await fixture.governor.snapshot()
            return status.waitingCount == 1 && status.activeKind == nil && status.waitReason == .audioPacing ? true : nil
        }
    }

    private func pendingPaths(_ queries: AudioTranscriptionQueries) async throws -> [String] {
        try await queries.getUntranscribedBatches(limit: 10).map(\.audioPath)
    }

    private func makeFixture(previewInitially: Bool = false,
                             finalDraft: (stream: AsyncStream<NativeFirstPassText>, continuation: AsyncStream<NativeFirstPassText>.Continuation)? = nil,
                             releaseInference: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)? = nil,
                             releaseThirdCommit: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)? = nil
    ) async throws -> ContinuousSpeechFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("continuous-speech-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let store = try await database.activityStoreID()
        let privacy = AudioPrivacyOutput()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store },
            privacyWindows: { from, to in try await database.audioPrivacyIntervals(from: from, to: to) },
            privacyFence: { try privacy.permit() })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
            output: privacy, check: { try await database.requireAudioPrivacyAccess(to: $0) },
            registerClock: { try await database.registerAudioPrivacyClock($0) })

        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        addTeardownBlock { await governor.close() }
        let captured = AsyncStream<CapturedAudio>.makeStream()
        let probe = ContinuousSpeechProbe()
        let transcriber = ContinuousSpeechTranscriber(release: releaseInference?.stream)
        let manager = AudioProcessingManager(transcriptionService: transcriber,
            transcriptionQueries: queries, audioWriter: AudioSegmentWriter(storageRoot: root),
            governor: ObservedSpeechGovernor(governor: governor, probe: probe), config: .init(maxBufferDuration: 1))
        let registered = await manager.setPersistedBatchRegistration { try await media.register($0) }
        XCTAssertTrue(registered)
        await manager.setWindowedQualityReader(.init(privacyPermit: { try privacy.permit() },
            registeredOriginal: { path in
                let permit = try privacy.permit()
                let present = try await markers.audioManifest(relativePath: path, recordMetrics: false) != nil
                return try permit.withAdmission { present }
            }) { row in
                try await WindowedExcerptAudio.readRegistered(row, storeID: store, queries: queries,
                    markers: markers, media: media)
            })
        let nativeInstalled = await manager.setNativeDraftProvider { proof in
            await probe.recordDraftRequest(proof)
            if let finalDraft { return .pending(finalDraft.stream) }
            return .immediate(nil)
        }
        XCTAssertTrue(nativeInstalled)
        let commitInstalled = await manager.setCommittedBatchHandler { receipt in
            let ordinal = await probe.recordCommit(receipt)
            if ordinal == 3, let releaseThirdCommit {
                for await _ in releaseThirdCommit.stream {}
            }
        }
        XCTAssertTrue(commitInstalled)

        let fixture = ContinuousSpeechFixture(root: root, queries: queries, markers: markers, clock: clock,
            governor: governor, captured: captured.continuation, probe: probe, transcriber: transcriber, manager: manager)
        if previewInitially { await fixture.previewSecond() }
        else { await fixture.advanceEnvironment(by: 1) }
        let recording = Task { await manager.startProcessing(audioStream: captured.stream) }
        addTeardownBlock {
            finalDraft?.continuation.finish()
            releaseInference?.continuation.finish()
            releaseThirdCommit?.continuation.finish()
            captured.continuation.finish()
            await manager.stopProcessing()
            await recording.value
        }
        return fixture
    }

    private func waitFor<Value>(_ event: String, _ read: () async -> Value?) async throws -> Value {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        repeat {
            if let value = await read() { return value }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw ContinuousSpeechTimeout(event: event)
    }
}

private struct ContinuousSpeechFixture {
    let root: URL
    let queries: AudioTranscriptionQueries
    let markers: TimelineMarkerService
    let clock: QuietGrantClock
    let governor: BackgroundProcessingGovernor
    let captured: AsyncStream<CapturedAudio>.Continuation
    let probe: ContinuousSpeechProbe
    let transcriber: ContinuousSpeechTranscriber
    let manager: AudioProcessingManager
    let route = NativeMutationFence()
    let pcm = (0..<16_000).map { Int16(6_000 * sin(Double($0) * 0.09)) }.withUnsafeBytes { Data($0) }

    func advanceEnvironment(by seconds: TimeInterval, idle: TimeInterval = 0) async {
        clock.advance(seconds)
        await governor.updateEnvironment(.init(idleSeconds: idle, resourceUsage: .init(
            observedAt: Date(), sampleUptime: clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
    }

    func previewSecond() async {
        await advanceEnvironment(by: 1)
        await governor.livePreviewSpeechWindowArrived(requiring: route)
    }

    @discardableResult
    func capture(at start: Date) -> UUID {
        let id = UUID()
        captured.yield(.init(timestamp: start, audioData: pcm, duration: 1, source: .microphone,
            sampleIdentity: .init(recordingGeneration: id, continuityID: UUID(), startSample: 0,
                sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: start)))
        return id
    }
}

private struct ContinuousSpeechTimeout: Error {
    let event: String
}

private actor ContinuousSpeechProbe {
    private var drafts: [UUID: NativeFirstPassBatch] = [:]
    private(set) var commits: [CommittedAudioBatchReceipt] = []
    private(set) var lastRequestedKind: BackgroundProcessingKind?

    func recordRequest(_ kind: BackgroundProcessingKind) { lastRequestedKind = kind }

    func draft(for recording: UUID) -> NativeFirstPassBatch? { drafts[recording] }

    func recordDraftRequest(_ request: NativeFirstPassBatch) {
        drafts[request.range.source.recordingGeneration] = request
    }

    func recordCommit(_ receipt: CommittedAudioBatchReceipt) -> Int {
        commits.append(receipt)
        return commits.count
    }

    func commit(at ordinal: Int) -> CommittedAudioBatchReceipt? {
        commits.indices.contains(ordinal) ? commits[ordinal] : nil
    }
}

private struct ObservedSpeechGovernor: FreshTranscriptionProgressReporting {
    let governor: BackgroundProcessingGovernor
    let probe: ContinuousSpeechProbe

    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        await probe.recordRequest(kind)
        return try await governor.acquire(kind)
    }

    func tryAcquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit? {
        try await governor.tryAcquire(kind)
    }

    func isRestingPacedTranscription(_ kind: BackgroundProcessingKind) async -> Bool {
        await governor.isRestingPacedTranscription(kind)
    }

    func release(_ permit: BackgroundProcessingPermit) async { await governor.release(permit) }

    func mayContinue(_ permit: BackgroundProcessingPermit) async -> Bool { await governor.mayContinue(permit) }

    func noteFreshTranscriptionCommitted(_ permit: BackgroundProcessingPermit) async {
        await governor.noteFreshTranscriptionCommitted(permit)
    }
}

private actor ContinuousSpeechTranscriber: TranscriptionProtocol {
    static let text = "The lighthouse inspection starts before sunrise."
    private let release: AsyncStream<Void>?
    private(set) var inputs: [Data] = []

    init(release: AsyncStream<Void>?) { self.release = release }

    func initialize() {}
    func cleanup() {}

    func transcribe(_ audioData: Data) throws -> TranscriptionResult {
        throw TranscriptionError.notInitialized
    }

    func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool,
                                  initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        inputs.append(audioData)
        if let release { for await _ in release {} }
        return .init(text: Self.text, words: [], language: "en", duration: Double(audioData.count) / 32_000)
    }
}
