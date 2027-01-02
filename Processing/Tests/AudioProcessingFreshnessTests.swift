import AudioToolbox
import AVFoundation
import CryptoKit
import XCTest
import Database
import Shared
import Storage
@testable import Processing

/// Real private SQLite rows and native decoding; inference/admission are controlled
/// protocol boundaries so the schedule can be verified without running a local model.
final class AudioProcessingFreshnessTests: XCTestCase {
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var root: URL!
    private var fixture: Data!
    private var fixturePCM: Data!
    private var fixtureDuration: TimeInterval = 0
    private var fixtureExtension = "wav"

    override func setUp() async throws {
        let fixtureURL: URL
        let expectedDigest: String
        if let path = ProcessInfo.processInfo.environment["RETRACE_AUDIO_FRESHNESS_FIXTURE_AAC"] {
            // Native AAC acceptance is explicit. An enabled decode failure remains a failure.
            fixtureURL = URL(fileURLWithPath: path)
            fixtureExtension = "m4a"
            expectedDigest = "12d984dc71bad6e5bacab2f8fceb4423911a46e7ae5a23c9c1c41c349f8830dd"
        } else {
            fixtureURL = try XCTUnwrap(Bundle.module.url(forResource: "authored", withExtension: "wav",
                subdirectory: "WhisperTimedWords"))
            expectedDigest = "271a49fc227c083978627f4ea436d4f5c155514542d9089390a6885182c3cd00"
        }
        fixture = try Data(contentsOf: fixtureURL)
        let digest = SHA256.hash(data: fixture).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedDigest else {
            throw FreshnessFixtureError.wrongFixture
        }
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: fixtureURL)
        XCTAssertFalse(decoded.data.isEmpty)
        fixturePCM = decoded.data
        fixtureDuration = decoded.duration
        database = DatabaseManager(databasePath: "file:audio_freshness_\(UUID().uuidString)?mode=memory&cache=shared")
        try await database.initialize()
        let connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        root = FileManager.default.temporaryDirectory.appendingPathComponent("audio_freshness_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try await database?.close()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testIngestionPersistsQuietHintAndRestartProcessesSpeechBeforeRetainedQuietRecording() async throws {
        try await assertSpeechPrecedesRetainedQuietRecording(speech: paddedSpeechPCM())
    }

    func testIngestionPersistsFaintVoicePriorityAndRestartProcessesItBeforeRetainedQuietRecording() async throws {
        let speech = try faintVoicedPCM()
        let activity = AudioSpeechActivityPolicy.evaluate(speech, sampleRate: 16_000, channels: 1)
        XCTAssertTrue(activity.isProbablySilence, "Ordinary low-energy classification still applies to the faint signal")
        try await assertSpeechPrecedesRetainedQuietRecording(speech: speech)
    }

    /// Independent of the production encoder. A broken setting in the writer
    /// must not make the same bad setting look like a missing native codec.
    private func checkNativeRefusal(for pcm: Data) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        let file = root.appendingPathComponent("control-\(UUID()).m4a")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames = AVAudioFrameCount(pcm.count / 2)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        pcm.withUnsafeBytes { bytes in
            for (index, sample) in bytes.bindMemory(to: Int16.self).enumerated() {
                channel[index] = Float(sample) / 32_768
            }
        }
        do {
            let encoder = try AVAudioFile(forWriting: file, settings: settings)
            try encoder.write(from: buffer)
            XCTFail("A working AAC encoder must produce an AAC recording")
        } catch {
            let native = error as NSError
            guard native.domain == NSOSStatusErrorDomain || native.domain == "com.apple.coreaudio.avfaudio",
                  native.code == Int(kAudioConverterErr_FormatNotSupported) else { throw error }
        }
    }

    private func assertSpeechPrecedesRetainedQuietRecording(speech: Data) async throws {
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        let now = Date()
        let quiet = Data(count: 15 * 16_000 * 2)
        run.continuation.yield(.init(timestamp: now.addingTimeInterval(-40), audioData: quiet,
            duration: 15, source: .microphone))
        run.continuation.yield(.init(timestamp: now.addingTimeInterval(-20), audioData: speech,
            duration: Double(speech.count) / 32_000, source: .system))
        let persisted = await eventually {
            (try? await self.queries.getUntranscribedBatchCount()) == 2
        }
        XCTAssertTrue(persisted)
        await stop(run)
        let callsBeforeAdmission = await service.callCount
        let initializationsBeforeAdmission = await service.initializationCount
        XCTAssertEqual(callsBeforeAdmission, 0, "Classification must not start inference")
        XCTAssertEqual(initializationsBeforeAdmission, 0, "Classification must not load the model")
        let originals = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(originals.count, 2)
        let quietRow = try XCTUnwrap(originals.first { $0.source == .microphone })
        let speechRow = try XCTUnwrap(originals.first { $0.source == .system })
        var hashes: [String: SHA256.Digest] = [:]
        for row in originals {
            let url = root.appendingPathComponent(row.audioPath)
            let bytes = try Data(contentsOf: url)
            let pcm = row.source == .microphone ? quiet : speech
            let frames = Int64(pcm.count / 2)
            if AudioRecoveryPath.isRecording(row.audioPath) {
                // The opt-in AAC acceptance run still requires genuine AAC.
                XCTAssertNotEqual(fixtureExtension, "m4a")
                try checkNativeRefusal(for: pcm)
                let restored = try ExactAudioDecoder.decodeRecording(bytes, expectedFrames: frames)
                XCTAssertEqual(restored, pcm, "Every recovery sample must survive the encoder refusal")
            } else {
                XCTAssertEqual(url.pathExtension, "m4a")
                let restored = try ExactAudioDecoder.decodeRegisteredAAC(bytes, expectedFrames: frames)
                XCTAssertEqual(restored.count, pcm.count)
            }
            let decoded = try AudioFileDecoder.decodeToPCM(fileURL: url)
            XCTAssertEqual(decoded.duration, row.endTime.timeIntervalSince(row.startTime), accuracy: 0.1)
            hashes[row.audioPath] = SHA256.hash(data: bytes)
        }
        let fresh = try await queries.getFreshPendingBatch(now: now)
        XCTAssertEqual(fresh?.id, speechRow.id)

        let restartedService = FreshnessTestTranscriber()
        let restartedGovernor = FreshnessTestGovernor()
        let restarted = start(service: restartedService, governor: restartedGovernor)
        let requestedFresh = await eventually { await restartedGovernor.requestedKinds.last == .freshTranscription }
        XCTAssertTrue(requestedFresh, "Restart must request a fresh-speech permit for the saved row")
        let callsWhileWaiting = await restartedService.callCount
        let initializationsWhileWaiting = await restartedService.initializationCount
        XCTAssertEqual(callsWhileWaiting, 0, "The fresh request must wait for admission before inference")
        XCTAssertEqual(initializationsWhileWaiting, 0, "The fresh request must wait for admission before loading the model")
        await restartedGovernor.grantOne()
        let speechCompleted = await eventually { await restartedGovernor.releaseCount == 1 }
        XCTAssertTrue(speechCompleted)
        let writes = await restartedGovernor.freshCommits
        XCTAssertEqual(writes, 1, "A fresh grant needs evidence of a durable result")
        let remaining = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(remaining.map(\.id), [quietRow.id])
        let freshAfterSpeech = try await queries.getFreshPendingBatch(now: now)
        XCTAssertNil(freshAfterSpeech)
        let requestedQuiet = await eventually { await restartedGovernor.requestedKinds.last == .overdueTranscription }
        XCTAssertTrue(requestedQuiet, "The zero-PCM recording remains eligible for catch-up")
        await restartedGovernor.grantOne()
        let quietCompleted = await eventually { await restartedGovernor.releaseCount == 2 }
        XCTAssertTrue(quietCompleted, "Quiet audio still receives its admitted catch-up turn")
        let afterQuiet = await restartedGovernor.freshCommits
        XCTAssertEqual(afterQuiet, 1, "Older work cannot signal fresh progress")
        await stop(restarted)
        let remainingCount = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remainingCount, 0)
        for row in originals {
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent(row.audioPath))),
                           hashes[row.audioPath], "Processing must preserve both canonical recordings")
        }
    }

    func testNewSpeechInterruptsOverdueAdmissionWaitWithoutResettingOldestDebt() async throws {
        try await assertSpeechInterruptsOverdueAdmissionWaitWithoutResettingOldestDebt(speech: paddedSpeechPCM())
    }

    func testFaintVoiceInterruptsOverdueAdmissionWaitWithoutResettingOldestDebt() async throws {
        try await assertSpeechInterruptsOverdueAdmissionWaitWithoutResettingOldestDebt(speech: faintVoicedPCM())
    }

    private func assertSpeechInterruptsOverdueAdmissionWaitWithoutResettingOldestDebt(speech: Data) async throws {
        let now = Date()
        let old = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        for seconds in [90.0, 60.0, 30.0] { _ = try await seed(at: now.addingTimeInterval(-seconds)) }
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        for turn in 1...3 {
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == turn }
            XCTAssertTrue(completed)
        }
        let waiting = await eventually { await governor.requestedKinds.last == .overdueTranscription }
        XCTAssertTrue(waiting)
        run.continuation.yield(.init(timestamp: Date().addingTimeInterval(-15), audioData: speech,
            duration: Double(speech.count) / 32_000, source: .microphone))
        let requestedFresh = await eventually {
            let kinds = await governor.requestedKinds
            return kinds.count >= 5 && kinds.last == .freshTranscription
        }
        XCTAssertTrue(requestedFresh, "New saved speech passes the overdue wait after three recent turns")
        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 4 }
        XCTAssertTrue(completed)
        let pending = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(pending.map(\.id), [old])
        let returnedToOldest = await eventually { await governor.requestedKinds.last == .overdueTranscription }
        XCTAssertTrue(returnedToOldest, "Fresh arrival must not erase the owed oldest-work turn")
        await governor.grantOne()
        let oldestCompleted = await eventually { await governor.releaseCount == 5 }
        XCTAssertTrue(oldestCompleted)
        await stop(run)
        let remaining = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testFurtherSavedSpeechPreservesOwedAdmissionAndInferenceAfterTheFirstOvertake() async throws {
        try await assertOwedSpeechTurnSurvivesFurtherArrivals(allowFreshDuringRest: false)
    }

    func testFreshSpeechCanProceedDuringPacedRestWithoutExtendingTheOwedTurnAfterRest() async throws {
        try await assertOwedSpeechTurnSurvivesFurtherArrivals(allowFreshDuringRest: true)
    }

    func testSavedArrivalsRecheckRestOpeningAndClosingDuringAnOwedWait() async throws {
        try await assertOwedSpeechTurnSurvivesFurtherArrivals(allowFreshDuringRest: true, changeDuringWait: true)
    }

    private func assertOwedSpeechTurnSurvivesFurtherArrivals(allowFreshDuringRest: Bool,
                                                              changeDuringWait: Bool = false) async throws {
        let now = Date()
        let oldID = try await seed(at: now.addingTimeInterval(-3_600))
        for seconds in [180.0, 240.0, 300.0] { _ = try await seed(at: now.addingTimeInterval(-seconds)) }
        let initialRows = try await queries.getUntranscribedBatches(limit: 10)
        let old = try XCTUnwrap(initialRows.first { $0.id == oldID })
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let input = AcknowledgedFreshnessCapture()
        let manager = AudioProcessingManager(transcriptionService: service, transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: governor,
            config: .init(minimumConfidence: 0, maxQueuedLiveTranscriptionBatches: 1))
        let stream = AsyncStream<CapturedAudio>(unfolding: { await input.next() })
        let task = Task { await manager.startProcessing(audioStream: stream) }
        addTeardownBlock {
            await service.allowCompletion()
            await input.finish()
            await manager.stopProcessing()
            await task.value
        }

        for _ in 0..<3 { await governor.grantOne() }
        var requests: [BackgroundProcessingKind] = [.recentTranscription, .recentTranscription,
            .recentTranscription, .overdueTranscription]
        await assertRequests(requests, from: governor)

        let speech = try paddedSpeechPCM()
        _ = try await saveFreshSpeech(speech, through: input)
        requests.append(.freshTranscription)
        await assertRequests(requests, from: governor)
        if !changeDuringWait { await governor.setRestingPacedTranscription(allowFreshDuringRest) }
        await governor.grantOne()
        requests.append(.overdueTranscription)
        await assertRequests(requests, from: governor)

        if allowFreshDuringRest {
            if changeDuringWait { await governor.setRestingPacedTranscription(true) }
            _ = try await saveFreshSpeech(speech, through: input)
            requests.append(.freshTranscription)
            await assertRequests(requests, from: governor)
            if !changeDuringWait { await governor.setRestingPacedTranscription(false) }
            await governor.grantOne()
            requests.append(.overdueTranscription)
            await assertRequests(requests, from: governor)
            if changeDuringWait { await governor.setRestingPacedTranscription(false) }
        }

        let beforeOwedAdmission = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(beforeOwedAdmission.map(\.id), [oldID])
        let queued = try await saveFreshSpeech(speech, through: input)
        let pendingWhileWaiting = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(pendingWhileWaiting.map(\.id), [oldID, queued.id])

        await service.holdCompletion()
        await governor.grantOne()
        let completedBeforeOldest = allowFreshDuringRest ? 5 : 4
        let entered = await eventually { await service.callCount == completedBeforeOldest + 1 }
        XCTAssertTrue(entered, "The original overdue admission must reach inference")
        let requestsWhileRunning = await governor.requestedKinds
        XCTAssertEqual(requestsWhileRunning, requests, "Newly saved speech must not replace the owed admission request")

        let queuedDuringInference = try await saveFreshSpeech(speech, through: input, excluding: [queued.id])
        let cancelled = await governor.currentPermitCancelled
        XCTAssertEqual(cancelled, false, "Another durable speech arrival must not revoke the owed running inference")

        await service.allowCompletion()
        requests.append(.freshTranscription)
        await assertRequests(requests, from: governor)
        let pendingAfterOldest = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(pendingAfterOldest.map(\.id), [queued.id, queuedDuringInference.id])
        let committed = try await queries.getContextBatchEntries(batchAudioPath: old.audioPath)
        XCTAssertEqual(committed.map(\.text), ["The invoice total is twelve dollars."])

        await governor.grantOne()
        let checkedNewSpeech = await eventually { await governor.releaseCount == completedBeforeOldest + 2 }
        XCTAssertTrue(checkedNewSpeech)
        let pendingAfterFresh = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(pendingAfterFresh.map(\.id), [queuedDuringInference.id], "Fresh speech should resume in capture order")
    }

    private func assertRequests(_ expected: [BackgroundProcessingKind], from governor: FreshnessTestGovernor,
                                file: StaticString = #filePath, line: UInt = #line) async {
        let reached = await eventually { await governor.requestedKinds.count >= expected.count }
        XCTAssertTrue(reached, "Expected the next admission request", file: file, line: line)
        let requests = await governor.requestedKinds
        XCTAssertEqual(requests, expected, file: file, line: line)
    }

    private func saveFreshSpeech(_ speech: Data, through input: AcknowledgedFreshnessCapture,
                                 excluding: [Int64] = []) async throws -> UntranscribedBatch {
        let accepted = expectation(description: "Capture finished writing and queuing this input packet")
        let duration = Double(speech.count) / 32_000
        await input.send(.init(timestamp: Date().addingTimeInterval(-duration), audioData: speech,
            duration: duration, source: .microphone), thenFulfill: accepted)
        await fulfillment(of: [accepted], timeout: 5)
        let pending = try await queries.getFreshPendingBatch(excluding: excluding)
        let saved = try XCTUnwrap(pending, "The capture must produce a durable row eligible for fresh speech")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(saved.audioPath).path))
        return saved
    }

    func testNewSpeechCancelsRunningOverdueInferenceAndJoinsNativeExitBeforeFreshWork() async throws {
        try await assertSpeechCancelsRunningOverdueInferenceAndJoinsNativeExitBeforeFreshWork(speech: paddedSpeechPCM())
    }

    func testFaintVoiceCancelsRunningOverdueInferenceAndJoinsNativeExitBeforeFreshWork() async throws {
        try await assertSpeechCancelsRunningOverdueInferenceAndJoinsNativeExitBeforeFreshWork(speech: faintVoicedPCM())
    }

    private func assertSpeechCancelsRunningOverdueInferenceAndJoinsNativeExitBeforeFreshWork(speech: Data) async throws {
        let old = try await seed(at: Date().addingTimeInterval(-48 * 3_600))
        let service = FreshnessTestTranscriber(hold: true, holdCancellationCleanup: true)
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        await governor.grantOne()
        let entered = await eventually { await service.callCount == 1 }
        XCTAssertTrue(entered)
        run.continuation.yield(.init(timestamp: Date().addingTimeInterval(-15), audioData: speech,
            duration: Double(speech.count) / 32_000, source: .microphone))
        let cancellationEntered = await eventually { await service.cancellationCleanupEntered }
        XCTAssertTrue(cancellationEntered, "New saved speech revokes the running overdue inference token")
        let beforeExit = await governor.releaseCount
        XCTAssertEqual(beforeExit, 0, "The owner must join native exit before admitting the next inference")
        await service.allowCompletion()
        await service.releaseCancellationCleanup()
        let released = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(released)
        let requested = await eventually { await governor.requestedKinds.last == .freshTranscription }
        XCTAssertTrue(requested)
        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 2 }
        XCTAssertTrue(completed)
        await stop(run)
        let pending = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(pending.map(\.id), [old], "Cancelled old recording stays pending while current speech completes")
    }

    func testUncertainFirstPassQueuesDurableRepairForSeparateAdmissionAfterRestart() async throws {
        let now = Date()
        let saved = try await seed(at: now.addingTimeInterval(-30))
        let originals = try await queries.getUntranscribedBatches(limit: 10)
        let original = try XCTUnwrap(originals.first)
        let originalHash = SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent(original.audioPath)))
        let firstService = FreshnessTestTranscriber(texts: ["(fire crackling)", "Repair must not run in this turn."])
        let firstGovernor = FreshnessTestGovernor()
        let first = start(service: firstService, governor: firstGovernor)
        await firstGovernor.grantOne()
        let completed = await eventually { await firstGovernor.releaseCount == 1 }
        XCTAssertTrue(completed)
        await stop(first)
        let firstCalls = await firstService.callCount
        XCTAssertEqual(firstCalls, 1, "A fresh permit buys one native inference")
        let retained = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(retained.map(\.id), [saved], "Uncertain first-pass text must leave durable repair work")
        guard retained.count == 1 else { return }
        XCTAssertTrue(retained[0].needsFirstPassRepair)
        let fresh = try await queries.getFreshPendingBatch(now: now)
        XCTAssertNil(fresh, "Repair must not re-enter the foreground first-pass lane")

        let repairService = FreshnessTestTranscriber(texts: ["(noise)", "The invoice total is twelve dollars."])
        let repairGovernor = FreshnessTestGovernor()
        let restarted = start(service: repairService, governor: repairGovernor)
        let requested = await eventually { await repairGovernor.requestCount == 1 }
        XCTAssertTrue(requested)
        let callsBeforeAdmission = await repairService.callCount
        let requestedKinds = await repairGovernor.requestedKinds
        XCTAssertEqual(callsBeforeAdmission, 0)
        XCTAssertEqual(requestedKinds, [.recentTranscription])
        await repairGovernor.grantOne()
        let repaired = await eventually { await repairGovernor.releaseCount == 1 }
        XCTAssertTrue(repaired)
        await stop(restarted)
        let repairCalls = await repairService.callCount
        XCTAssertEqual(repairCalls, 2, "The separately admitted repair must try enhancement after another rejected result")
        let remaining = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remaining, 0)
        let text = try await queries.getTranscriptions(from: now.addingTimeInterval(-60), to: now)
        XCTAssertEqual(text.map(\.text), ["The invoice total is twelve dollars."])
        XCTAssertEqual(text.first?.audioPath, original.audioPath)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent(original.audioPath))), originalHash)
    }

    func testBlankRawPassOnFaintVoicedAACQueuesRepairAcrossRestartAndRecoversWords() async throws {
        let databasePath = root.appendingPathComponent("faint-voice.sqlite").path
        try await reopenDatabase(at: databasePath)
        let speech = try faintVoicedPCM()
        let firstService = FreshnessTestTranscriber(recognize: { audio in
            let activity = AudioSpeechActivityPolicy.evaluate(audio, sampleRate: 16_000, channels: 1)
            XCTAssertTrue(activity.isProbablySilence, "The raw inference must see the quiet recording")
            XCTAssertTrue(activity.isBackgroundNoiseLevel)
            return ""
        })
        let firstGovernor = FreshnessTestGovernor()
        let first = start(service: firstService, governor: firstGovernor)
        let now = Date()
        first.continuation.yield(.init(timestamp: now.addingTimeInterval(-20), audioData: speech,
            duration: Double(speech.count) / 32_000, source: .microphone))
        let freshRequested = await eventually { await firstGovernor.requestedKinds.last == .freshTranscription }
        guard freshRequested else {
            await stop(first)
            let requests = await firstGovernor.requestedKinds
            return XCTFail("Expected a fresh permit. Requests \(requests)")
        }
        let readsBeforeGrant = await firstService.callCount
        XCTAssertEqual(readsBeforeGrant, 0)
        guard let original = try? await queries.getFreshPendingBatch(now: now) else {
            await stop(first)
            return XCTFail("A fresh request must have a saved recording")
        }
        let media = root.appendingPathComponent(original.audioPath)
        let beforeGrant = try? Data(contentsOf: media)

        await firstGovernor.grantOne()
        let firstFinished = await eventually { await firstGovernor.releaseCount == 1 }
        await stop(first)
        XCTAssertTrue(firstFinished)
        let firstCalls = await firstService.callCount
        XCTAssertEqual(firstCalls, 1, "The fresh permit must only run the raw pass")
        let originalBytes = try XCTUnwrap(beforeGrant)
        let frameCount = Int64(speech.count / 2)
        if AudioRecoveryPath.isRecording(original.audioPath) {
            XCTAssertNotEqual(fixtureExtension, "m4a")
            try checkNativeRefusal(for: speech)
            let restored = try ExactAudioDecoder.decodeRecording(originalBytes, expectedFrames: frameCount)
            XCTAssertEqual(restored, speech)
        } else {
            XCTAssertEqual(media.pathExtension, "m4a")
            let decoded = try ExactAudioDecoder.decodeRegisteredAAC(originalBytes, expectedFrames: frameCount)
            XCTAssertEqual(decoded.count, speech.count)
        }
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: media)

        try await reopenDatabase(at: databasePath)
        let saved = try await queries.getRetainedFirstPassEntry(id: original.id)
        XCTAssertEqual(saved?.audioPath, original.audioPath)
        XCTAssertEqual(saved?.text, "")
        XCTAssertEqual(saved?.audioVariant, "raw")
        XCTAssertEqual(saved?.transcriptStatus, "needs_repair")
        XCTAssertEqual(saved?.qualityFlags, AudioPreparationMetadata.faintBlankPending)
        XCTAssertTrue(saved?.qualityFlags?.split(separator: ",")
            .contains(Substring(AudioPreparationMetadata.firstPassRepairPending)) == true)
        let recoveredWork = try await queries.getNewestRepairBatch(recentAt: now)
        XCTAssertEqual(recoveredWork?.id, original.id)
        XCTAssertTrue(recoveredWork?.hasPendingFaintBlankRepair == true)
        guard recoveredWork?.needsFirstPassRepair == true else {
            return XCTFail("The reopened queue must retain the blank raw attempt for enhancement")
        }

        let sentence = "The blue proposal is still a draft."
        let samples = decoded.data.withUnsafeBytes { buffer in
            buffer.bindMemory(to: Int16.self).map { Int16(clamping: Int($0) * 4) }
        }
        let raised = samples.withUnsafeBytes { Data($0) }
        XCTAssertNotEqual(raised, decoded.data)
        let lossless = AudioRecoveryPath.isRecording(original.audioPath)
        let repairService = FreshnessTestTranscriber(recognize: { audio in
            // Independent AVAudioConverter reads may round an AAC sample
            // differently. Require the exact frame count and 4x gain, and
            // compare against the same three-step decode bound as windowed
            // excerpts. A lossless recovery recording must match byte for byte.
            let matches = audio.count == raised.count && (lossless ? audio == raised : audio.withUnsafeBytes { bytes in
                zip(bytes.bindMemory(to: Int16.self), samples).allSatisfy { actual, expected in
                    actual.isMultiple(of: 4) && abs(Int(actual) - Int(expected)) <= 3 * 4
                }
            })
            XCTAssertTrue(matches, "Repair must lift the whole faint recording by 4x")
            return matches ? sentence : ""
        })
        let repairGovernor = FreshnessTestGovernor()
        let repair = start(service: repairService, governor: repairGovernor)
        let repairRequested = await eventually { await repairGovernor.requestedKinds.last == .recentTranscription }
        guard repairRequested else {
            await stop(repair)
            return XCTFail("The reopened recording must request its own repair permit")
        }
        let repairReadsBeforeGrant = await repairService.callCount
        XCTAssertEqual(repairReadsBeforeGrant, 0)
        await repairGovernor.grantOne()
        let repairFinished = await eventually { await repairGovernor.releaseCount == 1 }
        await stop(repair)
        XCTAssertTrue(repairFinished)
        let repairCalls = await repairService.callCount
        XCTAssertEqual(repairCalls, 1, "The retained raw attempt lets repair start directly with enhancement")
        let remaining = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(remaining, 0)
        let review = try await queries.automaticRefinementCandidate(inputPass: 1,
            recentSince: now.addingTimeInterval(-60), before: nil, excluding: [])
        XCTAssertEqual(review?.path, original.audioPath)
        let recording = try await queries.recordingForRefinement(batchAudioPath: original.audioPath, inputPass: 1)
        XCTAssertEqual(recording?.inputText, sentence)
        let entries = try await queries.getContextBatchEntries(batchAudioPath: original.audioPath)
        XCTAssertEqual(entries.map(\.text), [sentence])
        XCTAssertEqual(entries.map(\.audioVariant), ["quietVoice"])
        XCTAssertEqual(entries.first?.detectedLanguage, "en")
        XCTAssertEqual(try Data(contentsOf: media), originalBytes)
    }

    func testDeferredRepairPreservesPriorTextAcrossDatabaseReopenCancellationAndWorseResults() async throws {
        // Close and reopen an actual on-disk store, not just the manager, so the
        // retained candidate must be recovered from its durable row.
        let databasePath = root.appendingPathComponent("repair.sqlite").path
        try await reopenDatabase(at: databasePath)
        let cases: [(text: String, language: String, replacements: [String])] = [
            ("(fire crackling)", "en", ["", ""]),
            ("Please keep invoice number four seven.", "nn", ["", "(noise)"])
        ]
        for item in cases {
            let now = Date()
            let id = try await seed(at: now.addingTimeInterval(-30))
            let firstService = FreshnessTestTranscriber(texts: [item.text], language: item.language)
            let firstGovernor = FreshnessTestGovernor()
            let first = start(service: firstService, governor: firstGovernor)
            await firstGovernor.grantOne()
            let firstFinished = await eventually { await firstGovernor.releaseCount == 1 }
            XCTAssertTrue(firstFinished)
            await stop(first)
            try await reopenDatabase(at: databasePath)
            let pending = try await queries.getUntranscribedBatches(limit: 10)
            let row = try XCTUnwrap(pending.first { $0.id == id })
            XCTAssertTrue(row.needsFirstPassRepair)
            let media = root.appendingPathComponent(row.audioPath)
            let originalHash = SHA256.hash(data: try Data(contentsOf: media))

            let inferenceEntered = expectation(description: "Deferred repair entered the transcriber with decoded audio")
            let heldService = FreshnessTestTranscriber(hold: true, firstInferenceEntered: inferenceEntered)
            let heldGovernor = FreshnessTestGovernor()
            let held = start(service: heldService, governor: heldGovernor)
            await heldGovernor.grantOne()
            // Decoding and enhancement of the full fixture precede the held inference.
            // This test measures durable cancellation, not preparation latency.
            await fulfillment(of: [inferenceEntered], timeout: 20)
            await heldGovernor.cancelCurrent()
            let cancelled = await eventually { await heldGovernor.releaseCount == 1 }
            XCTAssertTrue(cancelled)
            await stop(held)
            try await reopenDatabase(at: databasePath)
            let afterCancellation = try await queries.getUntranscribedBatches(limit: 10)
            XCTAssertEqual(afterCancellation.map(\.id), [id])
            let provisional = try await queries.getTranscriptions(from: now.addingTimeInterval(-60), to: Date())
            XCTAssertEqual(provisional.first { $0.id == id }?.text, item.text)

            let repairService = FreshnessTestTranscriber(texts: item.replacements)
            let repairGovernor = FreshnessTestGovernor()
            let repair = start(service: repairService, governor: repairGovernor)
            await repairGovernor.grantOne()
            let finished = await eventually { await repairGovernor.releaseCount == 1 }
            XCTAssertTrue(finished)
            await stop(repair)
            let calls = await repairService.callCount
            XCTAssertEqual(calls, 2, "Retained raw output leaves only the two enhancement attempts")
            let remaining = try await queries.getUntranscribedBatchCount()
            XCTAssertEqual(remaining, 0, "A bounded unsuccessful repair must not loop forever")
            let rows = try await queries.getTranscriptions(from: now.addingTimeInterval(-60), to: Date(), includeActivityRows: true)
            let result = try XCTUnwrap(rows.first { $0.audioPath == row.audioPath })
            XCTAssertEqual(result.text, item.text, "Empty or worse repair output cannot erase the earlier candidate")
            XCTAssertEqual(result.detectedLanguage, item.language)
            XCTAssertEqual(result.audioVariant, "raw")
            XCTAssertEqual(result.source, row.source)
            XCTAssertFalse(result.qualityFlags?.contains(AudioPreparationMetadata.firstPassRepairPending) == true)
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: media)), originalHash)
        }
    }

    private func reopenDatabase(at path: String) async throws {
        try await database.close()
        database = DatabaseManager(databasePath: path)
        try await database.initialize()
        let connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
    }

    func testMixedStockRepairKeepsOriginalEligibleForLocalReviewOnlyAcrossRestart() async throws {
        let databasePath = root.appendingPathComponent("stock-repair.sqlite").path
        try await reopenDatabase(at: databasePath)
        let speech = "We finalised the budget and emailed the amended agreement to Morgan."
        let mixed = speech + " Thanks for watching."
        let now = Date()
        let id = try await seed(at: now.addingTimeInterval(-30))
        for texts in [[mixed], [speech, speech]] {
            let governor = FreshnessTestGovernor()
            let manager = start(service: FreshnessTestTranscriber(texts: texts), governor: governor)
            await governor.grantOne()
            let finished = await eventually { await governor.releaseCount == 1 }
            await stop(manager)
            XCTAssertTrue(finished)
            try await reopenDatabase(at: databasePath)
        }
        let entry = try await queries.getRetainedFirstPassEntry(id: id)
        let row = try XCTUnwrap(entry)
        let path = try XCTUnwrap(row.audioPath)
        XCTAssertEqual(row.text, mixed)
        XCTAssertEqual(row.transcriptStatus, "needs_review")
        XCTAssertTrue(AudioPreparationMetadata.hasMixedCaption(row.qualityFlags))
        let outstanding = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(outstanding, 0)
        let selection = try await queries.automaticRefinementCandidate(inputPass: 1,
            recentSince: now.addingTimeInterval(-60), before: nil, excluding: [])
        XCTAssertEqual(selection?.path, path)
        let recording = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        XCTAssertTrue(recording?.requiresRegisteredMedia == true)
        let context = try await queries.getContextBatchEntries(batchAudioPath: path)
        XCTAssertTrue(context.isEmpty)
        do {
            let companion = try await queries.getCompanionFirstPassEntries(batchAudioPath: path)
            XCTAssertTrue(companion.isEmpty)
        } catch EvidenceUnavailableReason.notPermitted {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), fixture)
    }

    func testUnmarkedOrContradictoryStockRowsCannotEnterLocalReview() async throws {
        let marker = AudioPreparationMetadata.speechWithCaption
        let pending = AudioPreparationMetadata.firstPassRepairPending
        let text = "We finalised the budget and emailed the amended agreement to Morgan. Thanks for watching."
        let valid = "\(marker),variant:raw,language_hint:en,attempts:1,\(pending)"
        for (language, flags) in [
            ("en", pending), ("en", "junk_pattern," + valid), ("fr", valid),
            ("en", valid.replacingOccurrences(of: "attempts:1", with: "attempts:2"))
        ] {
            let id = try await seed(at: Date().addingTimeInterval(-30))
            try await queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_repair",
                detectedLanguage: language, audioVariant: "raw", qualityFlags: flags)
            let pendingBatch = try await queries.getOldestRepairBatch()
            let row = try XCTUnwrap(pendingBatch)
            XCTAssertEqual(row.id, id)
            let finished = try await preserveFirstPassDraft(row, queries: queries, media: nil)
            XCTAssertTrue(finished)
            let review = try await queries.recordingForRefinement(batchAudioPath: row.audioPath, inputPass: 1)
            XCTAssertNil(review)
        }
    }

    func testOnlyRetainedSpokenRawDraftsBecomeReviewCandidates() async throws {
        let cases = [("(fire crackling)", false), ("[silence]", false), ("(door closes)", false),
                     ("[footsteps]", false), ("*keyboard typing*", false), ("[door slams]", false),
                     ("Unusable decoder candidate", false), ("Please read the memo.", true)]
        for (index, item) in cases.enumerated() {
            let (text, eligible) = item
            let prefix = text == "Unusable decoder candidate" ? "junk_pattern," : ""
            let id = try await seed(at: Date().addingTimeInterval(Double(index - 60)))
            try await queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_repair",
                detectedLanguage: "en", audioVariant: "raw", qualityFlags: prefix + AudioPreparationMetadata.firstPassRepairPending)
            let pending = try await queries.getOldestRepairBatch()
            let row = try XCTUnwrap(pending)
            XCTAssertEqual(row.id, id)
            let didFinish = try await preserveFirstPassDraft(row, queries: queries, media: nil)
            XCTAssertTrue(didFinish)
            let review = try await queries.recordingForRefinement(batchAudioPath: row.audioPath, inputPass: 1)
            XCTAssertEqual(review != nil, eligible)
            let saved = try await queries.getRetainedFirstPassEntry(id: id)
            XCTAssertEqual(saved?.text, text)
            XCTAssertEqual(saved?.detectedLanguage, "en")
        }
    }

    func testManualRepairPreservesRetainedTextOnEmptyInferenceAndDecodeFailure() async throws {
        for missingMedia in [false, true] {
            let now = Date()
            let id = try await seed(at: now.addingTimeInterval(-30))
            let originalText = "Keep invoice number four seven."
            try await queries.updateBatchOutcome(id: id, text: originalText, transcriptStatus: "needs_repair",
                detectedLanguage: "nn", audioVariant: "raw", qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
            let pending = try await queries.getUntranscribedBatches(limit: 1)
            let row = try XCTUnwrap(pending.first)
            let media = root.appendingPathComponent(row.audioPath)
            let hash = SHA256.hash(data: try Data(contentsOf: media))
            if missingMedia { try FileManager.default.removeItem(at: media) }
            let service = FreshnessTestTranscriber(texts: [""])
            let repair = AudioBackfillManager(transcriptionService: service, transcriptionQueries: queries,
                audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root)
            let summary = await repair.processAllPendingBatches(maxBatches: 1)
            XCTAssertEqual(summary.failedCount, missingMedia ? 1 : 0)
            XCTAssertEqual(summary.processedCount, missingMedia ? 0 : 1)
            let results = try await queries.getTranscriptions(from: now.addingTimeInterval(-60), to: Date(), includeActivityRows: true)
            let result = try XCTUnwrap(results.first { $0.audioPath == row.audioPath })
            XCTAssertEqual(result.text, originalText)
            XCTAssertEqual(result.detectedLanguage, "nn")
            XCTAssertEqual(result.source, row.source)
            XCTAssertEqual(result.transcriptStatus, missingMedia ? "decode_failed" : "language_uncertain")
            if !missingMedia {
                XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: media)), hash)
                let calls = await service.callCount
                XCTAssertGreaterThan(calls, 2, "Explicit exhaustive repair retains its separate full attempt plan")
            }
        }
    }

    func testThreeRecentFirstPassAttemptsThenOldestPendingBeforeHeavyRepair() async throws {
        let now = Date()
        let repair = try await seed(at: now.addingTimeInterval(-72 * 3_600), status: "needs_repair")
        let oldestPending = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        var recent: [Int64] = []
        for minute in 1...8 { recent.append(try await seed(at: now.addingTimeInterval(Double(-minute * 60)))) }
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        var remaining = Set(recent + [repair, oldestPending])
        for expected in [recent[0], recent[1], recent[2], oldestPending, recent[3], recent[4], recent[5], recent[7], recent[6], repair] {
            let before = remaining
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount >= 1 }
            XCTAssertTrue(completed)
            remaining = Set(try await queries.getUntranscribedBatches(limit: 100).map(\.id))
            XCTAssertEqual(before.subtracting(remaining), [expected], "Current recordings need three turns, then retained oldest work gets one")
            await governor.resetReleaseCount()
        }
        await stop(run)
        let calls = await service.callCount
        XCTAssertEqual(calls, 10)
        let threads = await service.observedThreads
        XCTAssertEqual(threads, Array(repeating: 2, count: 10), "Selection must preserve the admitted CPU limit")
        let peak = await governor.peakActivePermits
        XCTAssertEqual(peak, 1)
        let lanes = await governor.requestedKinds
        XCTAssertEqual(Array(lanes.prefix(4)), [.freshTranscription, .recentTranscription,
            .recentTranscription, .overdueTranscription], "Recent speech priority preserves the oldest-work turn")
        XCTAssertEqual(lanes.dropFirst(7).first, .recentTranscription,
            "The oldest remaining row is eight minutes old. Its place in the rotation must not slow recent speech.")
        let storedFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(storedFiles.count, 10, "Scheduling never deletes saved recordings")
    }

    func testRecentSpeechStillPrecedesOldestRepairInForegroundLane() async throws {
        // Replaces the old overdue-before-repair test: an unflagged 48 h-old pending row is now
        // outside the speech lanes and yields to repair. Recent speech still goes first.
        let now = Date()
        let repair = try await seed(at: now.addingTimeInterval(-72 * 3_600), status: "needs_repair")
        let recent = try await seed(at: now.addingTimeInterval(-3_600))
        let governor = FreshnessTestGovernor()
        let run = start(service: FreshnessTestTranscriber(), governor: governor)
        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(completed)
        await stop(run)
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(pending.map(\.id), [repair])
        let kinds = await governor.requestedKinds
        XCTAssertNotEqual(kinds.first, .ambientSpeech)
        XCTAssertNotEqual(recent, repair)
    }

    func testActiveUseKeepsOverdueBacklogAtItsNormalPaceWhenRepairCannotStart() async throws {
        // Replaces the premise of testQuietBacklogDoesNotBlockRepairAdmission: repair only
        // diverts when it can start now. Here it cannot (governor refuses the try-acquire),
        // so the quiet overdue job runs and the repair row waits.
        let now = Date()
        let repair = try await seed(at: now.addingTimeInterval(-72 * 3_600), status: "needs_repair")
        let quiet = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        try await queries.updateBatchOutcome(id: quiet, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        let governor = FreshnessTestGovernor()
        let run = start(service: FreshnessTestTranscriber(), governor: governor)
        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(completed)
        await stop(run)
        let kinds = await governor.requestedKinds
        XCTAssertEqual(kinds.first, .overdueTranscription)
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(pending.map(\.id), [repair])
    }

    func testIdleRepairCanProgressDuringAFullDayOfSpeechWithoutLosingTheOldestTurn() async throws {
        let now = Date()
        let repair = try await seed(at: now.addingTimeInterval(-40 * 3_600), status: "needs_repair")
        let oldest = try await seed(at: now.addingTimeInterval(-30 * 3_600))
        var recent: [Int64] = []
        for hour in 1...6 {
            recent.append(try await seed(at: now.addingTimeInterval(Double(-hour * 3_600))))
        }
        let governor = FreshnessTestGovernor()
        await governor.setRepairStartable(true)
        for _ in 0..<4 { await governor.grantOne() }
        let run = start(service: FreshnessTestTranscriber(), governor: governor)
        let completed = await eventually { await governor.releaseCount >= 5 }
        await stop(run)
        XCTAssertTrue(completed)
        let kinds = await governor.requestedKinds
        XCTAssertEqual(Array(kinds.prefix(5)), [.overdueTranscription, .overdueTranscription,
            .overdueTranscription, .ambientSpeech, .overdueTranscription])
        let pending = Set(try await queries.getUntranscribedBatches(limit: 100).map(\.id))
        XCTAssertFalse(pending.contains(repair))
        XCTAssertFalse(pending.contains(oldest))
        XCTAssertEqual(pending, Set(recent.dropFirst(3)))
        let peak = await governor.peakActivePermits
        XCTAssertEqual(peak, 1)
    }

    func testIdleWindowAlternatesRepairAndOverdueTurns() async throws {
        let now = Date()
        _ = try await seed(at: now.addingTimeInterval(-96 * 3_600), status: "needs_repair")
        _ = try await seed(at: now.addingTimeInterval(-95 * 3_600), status: "needs_repair")
        var quiet: [Int64] = []
        for hours in [72, 48] {
            let id = try await seed(at: now.addingTimeInterval(Double(-hours) * 3_600))
            try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "pending",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
            quiet.append(id)
        }
        let governor = FreshnessTestGovernor()
        await governor.setRepairStartable(true)
        await governor.grantOne()
        let run = start(service: FreshnessTestTranscriber(), governor: governor)
        let completed = await eventually { await governor.releaseCount >= 3 }
        XCTAssertTrue(completed)
        await stop(run)
        let allKinds = await governor.requestedKinds
        let kinds = Array(allKinds.prefix(3))
        XCTAssertEqual(kinds, [.ambientSpeech, .overdueTranscription, .ambientSpeech],
                       "Repair, then one overdue job, then repair again: neither starves")
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(pending.map(\.id), [quiet[1]], "Both repairs and the oldest quiet row are done")
    }

    func testRecentRepairGetsPacedTurnWithCompanionOwnershipAndQuietBacklog() async throws {
        let now = Date()
        let oldRepair = try await seed(at: now.addingTimeInterval(-72 * 3_600), status: "needs_repair")
        let quiet = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        try await queries.updateBatchOutcome(id: quiet, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        let localRepair = try await seed(at: now.addingTimeInterval(-3_600))
        let companionRepair = try await seed(at: now.addingTimeInterval(-1_800))
        for id in [localRepair, companionRepair] {
            try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "needs_repair",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
        }
        let governor = FreshnessTestGovernor()
        let run = start(service: FreshnessTestTranscriber(), governor: governor, repairOwner: { $0 == companionRepair })
        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 1 }
        await stop(run)
        XCTAssertTrue(completed)
        let kinds = await governor.requestedKinds
        XCTAssertEqual(kinds.first, .recentTranscription)
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(Set(pending.map(\.id)), [oldRepair, quiet, companionRepair])
    }

    func testNewSavedSpeechRevokesRecentRepairWithoutDiscardingDraft() async throws {
        let repair = try await seed(at: Date().addingTimeInterval(-3_600))
        let draft = "Keep this verified first draft."
        // A native draft still needs a CPU comparison even if its English text looks clean.
        let flags = [AudioPreparationMetadata.nativeFirstPassPending, AudioPreparationMetadata.firstPassRepairPending]
        try await queries.updateBatchOutcome(id: repair, text: draft, transcriptStatus: "needs_repair",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags.joined(separator: ","))
        let governor = FreshnessTestGovernor()
        let repairInferenceEntered = expectation(description: "Paced repair started comparing the saved native draft")
        let service = FreshnessTestTranscriber(hold: true, holdCancellationCleanup: true,
                                              firstInferenceEntered: repairInferenceEntered)
        let run = start(service: service, governor: governor)
        await governor.grantOne()
        await fulfillment(of: [repairInferenceEntered], timeout: 20)
        let admittedKinds = await governor.requestedKinds
        XCTAssertEqual(admittedKinds, [.recentTranscription])

        var speech = try XCTUnwrap(fixturePCM)
        if speech.count < 15 * 32_000 { speech.append(Data(count: 15 * 32_000 - speech.count)) }
        run.continuation.yield(.init(timestamp: Date().addingTimeInterval(-15), audioData: speech,
            duration: Double(speech.count) / 32_000, source: .microphone))
        let cancelled = await eventually { await service.cancellationCleanupEntered }
        XCTAssertTrue(cancelled)
        let releasesBeforeNativeExit = await governor.releaseCount
        XCTAssertEqual(releasesBeforeNativeExit, 0)
        await service.allowCompletion()
        await service.releaseCancellationCleanup()
        let freshRequested = await eventually { await governor.requestedKinds.last == .freshTranscription }
        XCTAssertTrue(freshRequested)
        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 2 }
        await stop(run)
        XCTAssertTrue(completed)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [repair])
        XCTAssertEqual(remaining.first?.retainedFirstPass?.text, draft)
    }

    func testInterruptedNativeDraftIsComparedAfterOneFreshOvertake() async throws {
        let draft = "The invoice total is twelve dollars."
        let repair = try await seedNativeDraft(at: Date().addingTimeInterval(-3_600), text: draft)
        let speech = try paddedSpeechPCM()
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber(hold: true, holdCancellationCleanup: true)
        let input = startAcknowledgedCapture(service: service, governor: governor)

        await governor.grantOne()
        let firstRepairStarted = await eventually(timeout: .seconds(20)) { await service.callCount == 1 }
        XCTAssertTrue(firstRepairStarted)
        await assertRequests([.recentTranscription], from: governor)

        let firstFresh = try await saveFreshSpeech(speech, through: input)
        let cancellationEntered = await eventually { await service.cancellationCleanupEntered }
        XCTAssertTrue(cancellationEntered, "The first saved speech arrival can interrupt draft comparison")
        let releasesWhileCancelling = await governor.releaseCount
        XCTAssertEqual(releasesWhileCancelling, 0)
        let retained = try await queries.getRetainedFirstPassEntry(id: repair.id)
        XCTAssertEqual(retained?.text, draft)
        XCTAssertEqual(retained?.audioPath, repair.audioPath)
        XCTAssertEqual(retained?.transcriptStatus, "needs_repair")
        XCTAssertTrue(retained?.qualityFlags?.contains(AudioPreparationMetadata.nativeFirstPassPending) == true)
        XCTAssertTrue(retained?.qualityFlags?.contains(AudioPreparationMetadata.firstPassRepairPending) == true)

        await service.allowCompletion()
        await service.releaseCancellationCleanup()
        await assertRequests([.recentTranscription, .freshTranscription], from: governor)
        await governor.grantOne()
        let firstFreshCompleted = await eventually { await governor.releaseCount == 2 }
        XCTAssertTrue(firstFreshCompleted)
        let firstFreshEntries = try await queries.getContextBatchEntries(batchAudioPath: firstFresh.audioPath)
        XCTAssertEqual(firstFreshEntries.map(\.text), [draft])

        await service.holdCompletion()
        await assertRequests([.recentTranscription, .freshTranscription, .recentTranscription], from: governor)
        await governor.grantOne()
        let retryStarted = await eventually(timeout: .seconds(20)) { await service.callCount == 3 }
        XCTAssertTrue(retryStarted, "The interrupted draft must be offered again after the fresh first pass")

        let secondFresh = try await saveFreshSpeech(speech, through: input)
        let retryCancelled = await governor.currentPermitCancelled
        XCTAssertEqual(retryCancelled, false, "A second saved speech arrival must leave the owed draft comparison running")
        await service.allowCompletion()
        let repairCompleted = await eventually { await governor.releaseCount == 3 }
        XCTAssertTrue(repairCompleted)
        let compared = try await queries.getContextBatchEntries(batchAudioPath: repair.audioPath)
        XCTAssertEqual(compared.map(\.text), [draft])
        XCTAssertEqual(compared.map(\.transcriptStatus), ["transcribed"])
        let pendingAfterRepair = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(pendingAfterRepair.map(\.id), [secondFresh.id])

        await assertRequests([.recentTranscription, .freshTranscription, .recentTranscription, .freshTranscription], from: governor)
        await governor.grantOne()
        let secondFreshCompleted = await eventually { await governor.releaseCount == 4 }
        XCTAssertTrue(secondFreshCompleted)
        let secondFreshEntries = try await queries.getContextBatchEntries(batchAudioPath: secondFresh.audioPath)
        XCTAssertEqual(secondFreshEntries.map(\.text), [draft])
    }

    func testSustainedFreshSpeechKeepsOldestTurnAndPacesNativeDraftRepair() async throws {
        let now = Date()
        let draft = "The invoice total is twelve dollars."
        let oldest = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        let repair = try await seedNativeDraft(at: now.addingTimeInterval(-3_600), text: draft)
        let companion = try await seedNativeDraft(at: now.addingTimeInterval(-1_800), text: "The companion owns these words.")
        let emptyDraft = try await seedNativeDraft(at: now.addingTimeInterval(-1_200), text: "")
        let soundDraft = try await seedNativeDraft(at: now.addingTimeInterval(-900), text: "(water running)")
        var fresh: [Int64] = []
        for seconds in 20..<31 {
            fresh.append(try await seed(at: now.addingTimeInterval(Double(seconds - 60))))
        }
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        _ = startAcknowledgedCapture(service: service, governor: governor, repairOwner: { $0 == companion.id })

        var remaining = Set(fresh + [oldest, repair.id, companion.id, emptyDraft.id, soundDraft.id])
        var freshAttempts = 0
        var finishedOldest = false
        for turn in 1...10 {
            let currentFresh = try await queries.getFreshPendingBatch()
            XCTAssertNotNil(currentFresh, "Fresh speech must be queued at every admission, including the repair turn")
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == turn }
            guard completed else { return XCTFail("Expected an admitted transcription to finish") }
            let pending = try await queries.getUntranscribedBatches(limit: 100)
            let pendingIDs = Set(pending.map(\.id))
            let cleared = remaining.subtracting(pendingIDs)
            guard cleared.count == 1, let completedID = cleared.first else {
                return XCTFail("Each admitted turn should clear exactly one raw row, cleared \(cleared)")
            }
            remaining = pendingIDs
            let kinds = await governor.requestedKinds
            if completedID == repair.id {
                XCTAssertTrue(finishedOldest, "The due repair must keep the oldest first-pass turn")
                XCTAssertLessThanOrEqual(freshAttempts, 8)
                XCTAssertEqual(kinds[turn - 1], .recentTranscription, "The draft comparison uses a paced permit")
                let compared = try await queries.getContextBatchEntries(batchAudioPath: repair.audioPath)
                XCTAssertEqual(compared.map(\.text), [draft])
                XCTAssertEqual(compared.map(\.transcriptStatus), ["transcribed"])
                let untouched = try await queries.getRetainedFirstPassEntry(id: companion.id)
                XCTAssertEqual(untouched?.text, "The companion owns these words.")
                XCTAssertEqual(untouched?.transcriptStatus, "needs_repair")
                XCTAssertEqual(pending.first { $0.id == emptyDraft.id }?.retainedFirstPass?.text, "")
                XCTAssertEqual(pending.first { $0.id == soundDraft.id }?.retainedFirstPass?.text, "(water running)")
                let stillFresh = try await queries.getFreshPendingBatch()
                XCTAssertNotNil(stillFresh, "Repair ran before the fresh backlog was exhausted")
                return
            }
            if completedID == oldest {
                XCTAssertEqual(freshAttempts, 3, "Three fresh first passes leave a turn for the oldest pending speech")
                XCTAssertEqual(kinds[turn - 1], .overdueTranscription)
                finishedOldest = true
            } else {
                XCTAssertEqual(completedID, currentFresh?.id, "Fresh speech proceeds in capture order")
                XCTAssertEqual(kinds[turn - 1], .freshTranscription)
                freshAttempts += 1
                guard freshAttempts <= 8 else {
                    return XCTFail("More than eight fresh first passes ran before draft comparison")
                }
            }
        }
        XCTFail("The native draft needs a paced comparison while fresh speech continues")
    }

    func testSustainedFreshSpeechPacesExactFaintBlankRepairAlongsideSpokenDraft() async throws {
        let now = Date()
        let faintSpeech = try faintVoicedPCM()
        let firstGovernor = FreshnessTestGovernor()
        let first = start(service: FreshnessTestTranscriber(texts: [""]), governor: firstGovernor)
        first.continuation.yield(.init(timestamp: now.addingTimeInterval(-25), audioData: faintSpeech,
            duration: Double(faintSpeech.count) / 32_000, source: .microphone))
        first.continuation.yield(.init(timestamp: now.addingTimeInterval(-20), audioData: Data(count: 15 * 32_000),
            duration: 15, source: .system))
        let savedBoth = await eventually { (try? await self.queries.getUntranscribedBatchCount()) == 2 }
        await firstGovernor.grantOne()
        let firstFinished = await eventually { await firstGovernor.releaseCount == 1 }
        await stop(first)
        guard savedBoth && firstFinished else { return XCTFail("Expected both recordings and one raw speech attempt") }
        let originals = try await queries.getUntranscribedBatches(limit: 10)
        let faint = try XCTUnwrap(originals.first { $0.source == .microphone })
        let quiet = try XCTUnwrap(originals.first { $0.source == .system })
        let faintEntry = try await queries.getRetainedFirstPassEntry(id: faint.id)
        XCTAssertEqual(faintEntry?.text, "")
        XCTAssertEqual(faintEntry?.qualityFlags, AudioPreparationMetadata.faintBlankPending)
        XCTAssertEqual(faintEntry?.transcriptStatus, "needs_repair")
        let quietEntry = try await queries.getRetainedFirstPassEntry(id: quiet.id)
        XCTAssertEqual(quietEntry?.qualityFlags, AudioPreparationMetadata.lowEnergyPending)
        XCTAssertEqual(quietEntry?.transcriptStatus, "pending")

        let words = "The invoice total is twelve dollars."
        let spoken = try await seedNativeDraft(at: now.addingTimeInterval(-10), text: words)
        let empty = try await seedNativeDraft(at: now.addingTimeInterval(-9), text: "")
        let sound = try await seedNativeDraft(at: now.addingTimeInterval(-8), text: "(water running)")
        let extraFlag = try await seed(at: now.addingTimeInterval(-7))
        try await queries.updateBatchOutcome(id: extraFlag, text: "", transcriptStatus: "needs_repair",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: AudioPreparationMetadata.faintBlankPending + ",other")
        let wrongVariant = try await seed(at: now.addingTimeInterval(-6))
        try await queries.updateBatchOutcome(id: wrongVariant, text: "", transcriptStatus: "needs_repair",
            detectedLanguage: "en", audioVariant: "quietVoice", qualityFlags: AudioPreparationMetadata.faintBlankPending)
        for second in 40..<62 {
            _ = try await seed(at: now.addingTimeInterval(-Double(second)))
        }

        let governor = FreshnessTestGovernor()
        let input = startAcknowledgedCapture(service: FreshnessTestTranscriber(), governor: governor)
        for turn in 1...18 {
            let currentFresh = try await queries.getFreshPendingBatch()
            XCTAssertNotNil(currentFresh, "Fresh speech must remain queued through both repair turns")
            if turn == 18 {
                let requested = await eventually { await governor.requestCount == turn }
                guard requested else { return XCTFail("Expected the final paced permit request") }
                let queued = try await queries.getUntranscribedBatches(limit: 100)
                _ = try await saveFreshSpeech(paddedSpeechPCM(), through: input, excluding: queued.map(\.id))
            }
            await governor.grantOne()
            let finished = await eventually { await governor.releaseCount == turn }
            guard finished else { return XCTFail("Expected admitted turn \(turn) to finish") }
            if turn == 9 {
                let spokenResult = try await queries.getContextBatchEntries(batchAudioPath: spoken.audioPath)
                XCTAssertEqual(spokenResult.map(\.text), [words])
                XCTAssertEqual(spokenResult.map(\.transcriptStatus), ["transcribed"], "The spoken draft keeps its paced comparison")
                let faintPending = try await queries.getRetainedFirstPassEntry(id: faint.id)
                XCTAssertEqual(faintPending?.qualityFlags, AudioPreparationMetadata.faintBlankPending)
            }
        }

        let repaired = try await queries.getContextBatchEntries(batchAudioPath: faint.audioPath)
        XCTAssertEqual(repaired.map(\.text), [words], "Faint speech must receive a repair turn while fresh speech is waiting")
        XCTAssertEqual(repaired.map(\.audioVariant), ["quietVoice"])
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        let pendingIDs = Set(pending.map(\.id))
        XCTAssertTrue(pendingIDs.isSuperset(of: [quiet.id, empty.id, sound.id, extraFlag, wrongVariant]))
        XCTAssertFalse(pendingIDs.contains(faint.id))
        let requests = await governor.requestedKinds
        let cycle = Array(repeating: BackgroundProcessingKind.freshTranscription, count: 8) + [.recentTranscription]
        XCTAssertEqual(Array(requests.prefix(18)), cycle + cycle)
    }

    func testProtectedDraftTurnsRevisitNewSavesAndAdvanceOlderBacklog() async throws {
        let now = Date()
        let text = "The invoice total is twelve dollars."
        let initial = try await seedNativeDraft(at: now.addingTimeInterval(-23 * 3_600), text: text)
        let older = try await seedNativeDraft(at: now.addingTimeInterval(-2 * 86_400), text: text)
        let oldestDraft = try await seedNativeDraft(at: now.addingTimeInterval(-6 * 86_400), text: text)
        for index in 0..<32 {
            _ = try await seed(at: now.addingTimeInterval(-Double(index + 10)))
        }
        for index in 0..<10 {
            _ = try await seed(at: now.addingTimeInterval(-8 * 86_400 - Double(index)))
        }
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        _ = startAcknowledgedCapture(service: service, governor: governor)

        var expectedDrafts = [initial]
        var compared = 0
        for turn in 1...32 {
            let fresh = try await queries.getFreshPendingBatch()
            XCTAssertNotNil(fresh, "Every repair must compete with queued fresh speech")
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == turn }
            guard completed else { return XCTFail("Expected an admitted transcription to finish") }
            let requests = await governor.requestedKinds
            guard requests[turn - 1] == .recentTranscription else { continue }

            let draft = expectedDrafts[compared]
            let repaired = try await queries.getContextBatchEntries(batchAudioPath: draft.audioPath)
            guard repaired.map(\.transcriptStatus) == ["transcribed"] else {
                return XCTFail("Protected turn \(compared + 1) did not compare its expected draft")
            }
            XCTAssertEqual(repaired.map(\.text), [text])
            compared += 1
            switch compared {
            case 1:
                let newlySaved = try await seedNativeDraft(at: now.addingTimeInterval(-1_800), text: text)
                expectedDrafts.append(newlySaved)
            case 2:
                // This save sits between the previous head and tail selections.
                // A cursor moved by the head lookup would select it on the tail turn.
                _ = try await seedNativeDraft(at: now.addingTimeInterval(-3_600), text: text)
                expectedDrafts.append(older)
            default:
                let stillPending = try await queries.getRetainedFirstPassEntry(id: oldestDraft.id)
                XCTAssertEqual(stillPending?.transcriptStatus, "needs_repair")
                return
            }
        }
        XCTFail("Expected three paced draft comparisons while fresh speech was still queued")
    }

    func testProtectedDraftHeadResumesBeyondAFullPageOfCompanionDrafts() async throws {
        let now = Date()
        let text = "The invoice total is twelve dollars."
        let initial = try await seedNativeDraft(at: now.addingTimeInterval(-23 * 3_600), text: text)
        let tail = try await seedNativeDraft(at: now.addingTimeInterval(-2 * 86_400), text: text)
        for index in 0..<30 {
            _ = try await seed(at: now.addingTimeInterval(-Double(index + 10)))
        }
        for index in 0..<8 {
            _ = try await seed(at: now.addingTimeInterval(-8 * 86_400 - Double(index)))
        }
        var companions: [Int64] = []
        for index in 0..<64 {
            companions.append(try await seed(at: now.addingTimeInterval(-Double(index + 300))))
        }
        let companionIDs = Set(companions)
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        _ = startAcknowledgedCapture(service: service, governor: governor, repairOwner: { companionIDs.contains($0) })

        var expectedDrafts = [initial, tail]
        var compared = 0
        for turn in 1...32 {
            let fresh = try await queries.getFreshPendingBatch()
            guard fresh != nil else { return XCTFail("Fresh speech must remain queued throughout the repairs") }
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == turn }
            guard completed else { return XCTFail("Expected an admitted transcription to finish") }
            let requests = await governor.requestedKinds
            guard requests[turn - 1] == .recentTranscription else { continue }

            let draft = expectedDrafts[compared]
            let entries = try await queries.getContextBatchEntries(batchAudioPath: draft.audioPath)
            guard entries.map(\.transcriptStatus) == ["transcribed"] else {
                return XCTFail("Protected turn \(compared + 1) did not compare its expected draft")
            }
            XCTAssertEqual(entries.map(\.text), [text])
            compared += 1
            if compared == 1 {
                // Publish the hidden draft and its newer companions after the tail cursor is set.
                expectedDrafts.append(try await seedNativeDraft(at: now.addingTimeInterval(-1_800), text: text))
                let flags = [AudioPreparationMetadata.nativeFirstPassPending, AudioPreparationMetadata.firstPassRepairPending]
                for id in companions {
                    try await queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_repair",
                        detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags.joined(separator: ","))
                }
            } else if compared == 3 {
                let pending = try await queries.getUntranscribedBatches(limit: 100)
                XCTAssertTrue(companionIDs.isSubset(of: Set(pending.map(\.id))))
                return
            }
        }
        XCTFail("The resumed head page must find the hidden newer draft after the older tail progresses")
    }

    func testReopenedOverdueTurnPrecedesDueDraftRepairWhileSpeechIsQueued() async throws {
        let now = Date()
        let text = "The invoice total is twelve dollars."
        let oldID = try await seed(at: now.addingTimeInterval(-3_600))
        let repair = try await seedNativeDraft(at: now.addingTimeInterval(-1_800), text: text)
        var freshIDs: [Int64] = []
        for seconds in 40...50 {
            freshIDs.append(try await seed(at: now.addingTimeInterval(Double(-seconds))))
        }
        let startRows = try await queries.getUntranscribedBatches(limit: 20)
        let oldest = try XCTUnwrap(startRows.first { $0.id == oldID })
        let speech = try paddedSpeechPCM()
        let governor = FreshnessTestGovernor()
        await governor.setRestingOverdueTranscription(true)
        let service = FreshnessTestTranscriber()
        let input = startAcknowledgedCapture(service: service, governor: governor)

        for _ in 0..<3 { await governor.grantOne() }
        var requests: [BackgroundProcessingKind] = [.freshTranscription, .freshTranscription,
            .freshTranscription, .overdueTranscription]
        await assertRequests(requests, from: governor)
        _ = try await saveFreshSpeech(speech, through: input, excluding: freshIDs)

        // The extra active-use rest affects overdue work alone. Keep the fresh
        // queue populated and let five more first-pass attempts reach inference.
        for turn in 4...7 {
            requests.append(.freshTranscription)
            await assertRequests(requests, from: governor)
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == turn }
            guard completed else { return XCTFail("Fresh speech should proceed during the overdue-only rest") }
        }
        await service.holdCompletion()
        requests.append(.freshTranscription)
        await assertRequests(requests, from: governor)
        await governor.grantOne()
        let eighthStarted = await eventually { await service.callCount == 8 }
        guard eighthStarted else { return XCTFail("The eighth first-pass attempt must start before the rest ends") }
        let stillFresh = try await queries.getFreshPendingBatch()
        XCTAssertNotNil(stillFresh)

        await governor.setRestingOverdueTranscription(false)
        await service.allowCompletion()
        requests.append(.overdueTranscription)
        await assertRequests(requests, from: governor)
        await service.holdCompletion()
        await governor.grantOne()
        let oldestStarted = await eventually { await service.callCount == 9 }
        guard oldestStarted else { return XCTFail("The reopened overdue turn should reach inference") }
        let queued = try await queries.getUntranscribedBatches(limit: 20)
        _ = try await saveFreshSpeech(speech, through: input, excluding: queued.map(\.id))
        let oldestCancelled = await governor.currentPermitCancelled
        XCTAssertEqual(oldestCancelled, false, "New speech must leave the original overdue turn running")

        await service.allowCompletion()
        requests.append(.recentTranscription)
        await assertRequests(requests, from: governor)
        let committed = try await queries.getContextBatchEntries(batchAudioPath: oldest.audioPath)
        XCTAssertEqual(committed.map(\.text), [text])
        let retained = try await queries.getRetainedFirstPassEntry(id: repair.id)
        XCTAssertEqual(retained?.transcriptStatus, "needs_repair")
        await governor.grantOne()
        let repaired = await eventually { await governor.releaseCount == 10 }
        XCTAssertTrue(repaired)
        let compared = try await queries.getContextBatchEntries(batchAudioPath: repair.audioPath)
        XCTAssertEqual(compared.map(\.transcriptStatus), ["transcribed"])
    }

    func testBusyRestartMakesRoomForMissedQuietWithoutSpendingLiveOrOldestGrants() async throws {
        let path = root.appendingPathComponent("busy-restart.sqlite").path
        try await reopenDatabase(at: path)
        let now = Date()
        let first = try await seedQuiet(at: now.addingTimeInterval(-90 * 86_400))
        let second = try await seedQuiet(at: now.addingTimeInterval(-89 * 86_400))
        let archivedVoice = try await seed(at: now.addingTimeInterval(-60 * 86_400))
        let stillWaiting = try await seed(at: now.addingTimeInterval(-50 * 86_400))
        let dayVoice = try await seed(at: now.addingTimeInterval(-6 * 3_600))
        let otherDayVoice = try await seed(at: now.addingTimeInterval(-3_600))
        let previousVoice = try await seed(at: now.addingTimeInterval(-36 * 3_600))
        let previousQuiet = try await seedQuiet(at: now.addingTimeInterval(-36 * 3_600 + 10))
        let recentQuiet = try await seedQuiet(at: now.addingTimeInterval(-17 * 3_600))
        let newQuiet = try await seedQuiet(at: now.addingTimeInterval(-7 * 60))
        try await reopenDatabase(at: path)

        // Keep a real first-pass backlog on each side of one day, plus a
        // nonempty live queue. Each input is a separate playable test file.
        var live = [Int64]()
        for offset in 0..<36 {
            live.append(try await seed(at: now.addingTimeInterval(Double(offset - 80))))
        }
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        _ = startAcknowledgedCapture(service: service, governor: governor)
        var before = try await pendingIDs()
        var requests = [BackgroundProcessingKind]()
        var reserved = [Int64]()
        for slot in 0..<7 {
            requests += [.freshTranscription, .freshTranscription, .freshTranscription, .overdueTranscription]
            for _ in 0..<3 { await governor.grantOne() }
            await assertRequests(requests, from: governor)
            await governor.grantOne()
            await assertFirstPassRelease(requests.count, starts: requests.count, service: service, governor: governor)
            let after = try await pendingIDs()
            let granted = before.subtracting(after)
            let current = Set(live[(3 * slot)..<(3 * slot + 3)])
            XCTAssertTrue(current.isSubset(of: granted), "Live FIFO must retain all three ordinary grants")
            let extra = granted.subtracting(current)
            XCTAssertEqual(extra.count, 1)
            reserved.append(try XCTUnwrap(extra.first))
            before = after
        }
        XCTAssertEqual(reserved[0], archivedVoice)
        XCTAssertEqual(reserved[1], first)
        XCTAssertEqual(reserved[2], recentQuiet, "New speech must not block an overdue quiet check indefinitely")
        XCTAssertEqual(reserved[3], second)
        XCTAssertEqual(reserved[4], dayVoice)
        XCTAssertEqual(reserved[6], previousVoice)
        XCTAssertTrue(before.isSuperset(of: [newQuiet, otherDayVoice, previousQuiet]))
        XCTAssertFalse(before.contains(stillWaiting)) // third unconditional oldest turn
    }

    func testFreshOvertakePreservesTheFourthReservedSpeechTurn() async throws {
        let now = Date()
        let oldestSpeech = try await seed(at: now.addingTimeInterval(-60 * 86_400))
        let secondOldestSpeech = try await seed(at: now.addingTimeInterval(-50 * 86_400))
        let otherHistoricalSpeech = try await seed(at: now.addingTimeInterval(-30 * 86_400))
        let missedSpeech = try await seed(at: now.addingTimeInterval(-28 * 3_600))
        let oldestWithinDay = try await seed(at: now.addingTimeInterval(-4 * 3_600))
        let otherSpeechWithinDay = try await seed(at: now.addingTimeInterval(-3_600))
        var quiet: [Int64] = []
        for day in (98...100).reversed() {
            let id = try await seed(at: now.addingTimeInterval(-Double(day) * 86_400))
            try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "pending",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
            quiet.append(id)
        }
        var freshIDs: [Int64] = []
        // Fresh speech is served by ascending start. The new 15-second
        // recording must start after all these rows even on a fast host.
        for seconds in (40..<64).reversed() {
            freshIDs.append(try await seed(at: now.addingTimeInterval(-Double(seconds))))
        }

        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        let input = startAcknowledgedCapture(service: service, governor: governor)
        var pendingBefore = Set(try await queries.getUntranscribedBatches(limit: 100).map(\.id))
        let precedingReservations = [oldestSpeech, quiet[0], secondOldestSpeech, quiet[1], oldestWithinDay, quiet[2]]
        let cycle: [BackgroundProcessingKind] = [.freshTranscription, .freshTranscription,
            .freshTranscription, .overdueTranscription]
        var requests: [BackgroundProcessingKind] = []
        for (index, reservation) in precedingReservations.enumerated() {
            requests += cycle
            for _ in 0..<3 { await governor.grantOne() }
            await assertRequests(requests, from: governor)
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == requests.count }
            guard completed else { return XCTFail("Expected three fresh attempts and one reserved attempt") }
            let pending = Set(try await queries.getUntranscribedBatches(limit: 100).map(\.id))
            let firstFresh = index * 3
            let expected = Set(Array(freshIDs[firstFresh..<(firstFresh + 3)]) + [reservation])
            XCTAssertEqual(pendingBefore.subtracting(pending), expected)
            pendingBefore = pending
        }

        for _ in 0..<3 { await governor.grantOne() }
        requests += cycle
        await assertRequests(requests, from: governor)
        let beforeOvertake = await governor.releaseCount
        XCTAssertEqual(beforeOvertake, 27, "The fourth speech reservation must be waiting for admission")
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        let saved = try await saveFreshSpeech(paddedSpeechPCM(), through: input, excluding: pending.map(\.id))
        requests.append(.freshTranscription)
        await assertRequests(requests, from: governor)
        await governor.grantOne()
        requests.append(.overdueTranscription)
        await assertRequests(requests, from: governor)
        let afterOvertake = Set(try await queries.getUntranscribedBatches(limit: 100).map(\.id))
        XCTAssertEqual(Set(pending.map(\.id)).subtracting(afterOvertake), [freshIDs[21]])
        XCTAssertTrue(afterOvertake.contains(missedSpeech), "The fresh grant cannot spend the reserved speech turn")

        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 29 }
        guard completed else { return XCTFail("The owed speech turn must run immediately after one fresh overtake") }
        let remaining = Set(try await queries.getUntranscribedBatches(limit: 100).map(\.id))
        XCTAssertEqual(afterOvertake.subtracting(remaining), [missedSpeech],
            "The fourth reserved speech attempt must compare the newest speech beyond one day")
        XCTAssertTrue(remaining.isSuperset(of: [otherHistoricalSpeech, otherSpeechWithinDay, saved.id]))
    }

    func testReservedSpeechPermitNeverMovesToAnotherRecordingWhileWaiting() async throws {
        let now = Date()
        let first = try await seed(at: now.addingTimeInterval(-72 * 3_600))
        let next = try await seed(at: now.addingTimeInterval(-8 * 60))
        for minute in 3...5 { _ = try await seed(at: now.addingTimeInterval(Double(-minute * 60))) }
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        let run = start(service: service, governor: governor)
        for _ in 0..<3 { await governor.grantOne() }
        let waiting = await eventually { await governor.requestedKinds.count == 4 }
        XCTAssertTrue(waiting)
        let before = await governor.requestedKinds
        XCTAssertEqual(before, [.recentTranscription, .recentTranscription, .recentTranscription, .overdueTranscription])
        // Simulate an independent deletion while the worker waits. The only
        // remaining recording is recent and must get its own budget.
        try await queries.deleteTranscription(id: first)
        await governor.grantOne()
        let requestedAgain = await eventually { await governor.requestedKinds.count >= 5 }
        let after = await governor.requestedKinds
        let pending = try await queries.getUntranscribedBatches(limit: 10)
        let calls = await service.callCount
        await stop(run)
        XCTAssertTrue(requestedAgain)
        XCTAssertEqual(after.last, .recentTranscription)
        XCTAssertEqual(pending.map(\.id), [next])
        XCTAssertEqual(calls, 3, "An old permit cannot be reused to run a newer recording")
    }

    func testOlderSpeechProgressesBeforeQuietRowsAndQuietStillGetsATurn() async throws {
        let now = Date()
        let quiet = try await seed(at: now.addingTimeInterval(-96 * 3_600))
        try await queries.updateBatchOutcome(id: quiet, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        var speech: [Int64] = []
        for hour in 30...37 {
            speech.append(try await seed(at: now.addingTimeInterval(Double(-hour * 3_600))))
        }
        let governor = FreshnessTestGovernor()
        let run = start(service: FreshnessTestTranscriber(), governor: governor)
        await governor.grantOne()
        let first = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(first)
        let afterFirst = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(Set(afterFirst.map(\.id)), Set(speech.dropFirst() + [quiet]),
                       "Ordinary turns start with the newest missed speech")
        for _ in 2...4 { await governor.grantOne() }
        let fourth = await eventually { await governor.releaseCount == 4 }
        XCTAssertTrue(fourth)
        let afterFourth = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(Set(afterFourth.map(\.id)), Set(speech.dropFirst(3).dropLast() + [quiet]),
                       "The reserved speech turn starts with the oldest eligible speech")
        for _ in 5...8 { await governor.grantOne() }
        let eighth = await eventually { await governor.releaseCount == 8 }
        await stop(run)
        XCTAssertTrue(eighth)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [speech[6]], "The quiet row gets its turn after six newest and one oldest speech reads")
    }

    func testRecentQuietGetsNinthStartWithoutTakingAReservedBacklogTurn() async throws {
        let now = Date()
        let quiet = try await seedQuiet(at: now.addingTimeInterval(-10 * 60))
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        let olderSpeech = try await reachQuietAdmission(now: now, quietIDs: [quiet], service: service, governor: governor)

        let newerQuiet = try await seedQuiet(at: now.addingTimeInterval(-5 * 60))
        await governor.grantOne()
        await assertFirstPassRelease(9, starts: 9, service: service, governor: governor)
        let pending = try await pendingIDs()
        XCTAssertEqual(pending, olderSpeech.union([newerQuiet]),
            "The ninth permit must run the quiet recording it requested while older speech is still pending")
    }

    func testRestartAfterLongGapFinishesPreviousSessionWhileOldestBacklogKeepsItsTurns() async throws {
        try await verifyRestartOrder(now: Date())
    }

    func testRestartWithNativeAACFinishesPreviousSessionWhileOldestBacklogKeepsItsTurns() async throws {
        let now = Date()
        if fixtureExtension != "m4a" {
            let audio = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(
                audioData: fixturePCM, timestamp: now.addingTimeInterval(-36 * 3_600), source: .microphone)
            guard audio.filePath.hasSuffix(".m4a") else {
                // Never copy recovery WAV bytes into files ending in .m4a.
                return XCTFail("The native restart check requires the AAC encoder")
            }
            let url = root.appendingPathComponent(audio.filePath)
            fixture = try Data(contentsOf: url)
            fixtureDuration = try AudioFileDecoder.decodeToPCM(fileURL: url).duration
            fixtureExtension = "m4a"
        }
        try await verifyRestartOrder(now: now)
    }

    private func verifyRestartOrder(now: Date) async throws {
        let sessionStart = now.addingTimeInterval(-36 * 3_600)
        // Apply the retained quiet hint to some copies of the same authored
        // speech. The hint can be wrong and must never prevent transcription.
        var sessionSpeech: [Int64] = []
        var sessionQuiet: [Int64] = []
        for offset in 0..<8 {
            let start = sessionStart.addingTimeInterval(Double(offset * 10))
            if offset.isMultiple(of: 2) {
                sessionSpeech.append(try await seed(at: start))
            } else {
                sessionQuiet.append(try await seedQuiet(at: start))
            }
        }
        let backlogStart = now.addingTimeInterval(-90 * 86_400)
        var backlog: [Int64] = []
        for offset in 0..<24 {
            backlog.append(try await seedQuiet(at: backlogStart.addingTimeInterval(Double(offset * 15))))
        }
        let originals = try await queries.getUntranscribedBatches(limit: 100)
        let sessionIDs = Set(sessionSpeech + sessionQuiet)
        var previousPending = Set(originals.map(\.id))

        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        _ = startAcknowledgedCapture(service: service, governor: governor)
        // After eight attempts, the ninth permit checks the interrupted
        // session. Turn 12 stays reserved for the oldest pending work.
        let expected = Array(sessionSpeech.reversed()) + Array(backlog.prefix(4))
            + Array(sessionQuiet.reversed().prefix(3)) + [backlog[4], sessionQuiet[0]]
        for (index, id) in expected.enumerated() {
            let turn = index + 1
            await assertRequests(Array(repeating: .overdueTranscription, count: turn), from: governor)
            await governor.grantOne()
            await assertFirstPassRelease(turn, starts: turn, service: service, governor: governor)
            let pending = try await pendingIDs()
            let consumed = previousPending.subtracting(pending)
            guard consumed == [id] else {
                return XCTFail("Paced permit \(turn) removed pending IDs \(consumed) instead of \(id)")
            }
            previousPending = pending
        }
        XCTAssertEqual(previousPending, Set(backlog.dropFirst(5)))
        for row in originals where sessionIDs.contains(row.id) {
            let entries = try await queries.getContextBatchEntries(batchAudioPath: row.audioPath)
            XCTAssertEqual(entries.map(\.transcriptStatus), ["transcribed"])
        }
    }

    func testQuietAdmissionCancelledDuringInitialisationRemainsOwed() async throws {
        let now = Date()
        let quiet = try await seedQuiet(at: now.addingTimeInterval(-10 * 60))
        let nextQuiet = try await seedQuiet(at: now.addingTimeInterval(-12 * 60))
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        let olderSpeech = try await reachQuietAdmission(now: now, quietIDs: [quiet, nextQuiet],
            service: service, governor: governor)

        let queries = try XCTUnwrap(self.queries)
        await service.setOnNextInitialization {
            let removed = try await queries.deleteTranscription(id: quiet)
            XCTAssertTrue(removed)
            BackgroundProcessingContext.permit?.cancellation.cancel()
        }
        await governor.grantOne()
        await assertFirstPassRelease(9, starts: 8, service: service, governor: governor)
        let cancelled = await governor.lastReleasedCancellation
        XCTAssertTrue(cancelled, "The revoked permit must exit before raw inference")
        let beforeRetry = try await pendingIDs()
        XCTAssertEqual(beforeRetry, olderSpeech.union([nextQuiet]))

        await assertRequests(Array(repeating: .overdueTranscription, count: 10), from: governor)
        await governor.grantOne()
        await assertFirstPassRelease(10, starts: 9, service: service, governor: governor)
        let pending = try await pendingIDs()
        XCTAssertEqual(pending, olderSpeech,
            "Cancellation before inference must leave the quiet turn owed to the next eligible recording")
    }

    func testRecentSpeechSavedDuringQuietAdmissionTakesPriority() async throws {
        let now = Date()
        let quiet = try await seedQuiet(at: now.addingTimeInterval(-10 * 60))
        let governor = FreshnessTestGovernor()
        let service = FreshnessTestTranscriber()
        let olderSpeech = try await reachQuietAdmission(now: now, quietIDs: [quiet], service: service, governor: governor)

        // Write directly to the queue without notifying the running capture stream.
        let recentSpeech = try await seed(at: now.addingTimeInterval(-5 * 60))
        await governor.grantOne()
        await assertFirstPassRelease(9, starts: 8, service: service, governor: governor)
        let beforeSpeech = try await pendingIDs()
        XCTAssertEqual(beforeSpeech, olderSpeech.union([quiet, recentSpeech]))

        let requests = Array(repeating: BackgroundProcessingKind.overdueTranscription, count: 9) + [.recentTranscription]
        await assertRequests(requests, from: governor)
        await governor.grantOne()
        await assertFirstPassRelease(10, starts: 9, service: service, governor: governor)
        let afterSpeech = try await pendingIDs()
        XCTAssertEqual(afterSpeech, olderSpeech.union([quiet]), "Recent speech must overtake the proposed quiet turn")

        await assertRequests(requests + [.overdueTranscription], from: governor)
        await governor.grantOne()
        await assertFirstPassRelease(11, starts: 10, service: service, governor: governor)
        let pending = try await pendingIDs()
        XCTAssertEqual(pending, olderSpeech, "The quiet turn remains due after serving recent speech")
    }

    private func reachQuietAdmission(now: Date, quietIDs: [Int64], service: FreshnessTestTranscriber,
                                     governor: FreshnessTestGovernor) async throws -> Set<Int64> {
        let ancientSpeech = try await seed(at: now.addingTimeInterval(-72 * 3_600))
        var speech: [Int64] = []
        for minutes in stride(from: 120, through: 600, by: 40) {
            speech.append(try await seed(at: now.addingTimeInterval(-Double(minutes) * 60)))
        }
        _ = startAcknowledgedCapture(service: service, governor: governor)
        let oldestWithinDay = try XCTUnwrap(speech.last)
        let expected = Array(speech.prefix(3)) + [ancientSpeech] + Array(speech[3..<6]) + [oldestWithinDay]
        var pendingBefore = Set(speech + [ancientSpeech] + quietIDs)
        for (index, rowID) in expected.enumerated() {
            let turn = index + 1
            await assertRequests(Array(repeating: .overdueTranscription, count: turn), from: governor)
            await governor.grantOne()
            await assertFirstPassRelease(turn, starts: turn, service: service, governor: governor)
            let pending = try await pendingIDs()
            XCTAssertEqual(pendingBefore.subtracting(pending), [rowID],
                "Turn \(turn) must process its own row, including reserved turns 4 and 8")
            pendingBefore = pending
        }
        await assertRequests(Array(repeating: .overdueTranscription, count: 9), from: governor)
        return pendingBefore.subtracting(quietIDs)
    }

    private func assertFirstPassRelease(_ releases: Int, starts: Int, service: FreshnessTestTranscriber,
                                        governor: FreshnessTestGovernor, file: StaticString = #filePath,
                                        line: UInt = #line) async {
        let completed = await eventually { await governor.releaseCount == releases }
        XCTAssertTrue(completed, "Expected permit \(releases) to finish", file: file, line: line)
        let actualStarts = await service.callCount
        XCTAssertEqual(actualStarts, starts, file: file, line: line)
    }

    private func pendingIDs() async throws -> Set<Int64> {
        Set(try await queries.getUntranscribedBatches(limit: 100).map(\.id))
    }

    private func seedQuiet(at date: Date) async throws -> Int64 {
        let id = try await seed(at: date)
        try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        return id
    }

    func testRepairRowClaimedWhileDivertedKeepsWorkerAliveForOverdueWork() async throws {
        let now = Date()
        let repair = try await seed(at: now.addingTimeInterval(-72 * 3_600), status: "needs_repair")
        let quiet = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        try await queries.updateBatchOutcome(id: quiet, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        let governor = FreshnessTestGovernor()
        await governor.setRepairStartable(true)
        let queries = try XCTUnwrap(self.queries)
        // Another owner claims the repair row after the divert decision, before execution.
        await governor.setOnTryAcquire { _ = try? await queries.deleteTranscription(id: repair) }
        await governor.grantOne()
        let run = start(service: FreshnessTestTranscriber(), governor: governor)
        let completed = await eventually { await governor.releaseCount >= 2 }
        XCTAssertTrue(completed, "The worker must not exit as if the queue were empty")
        await stop(run)
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertTrue(pending.isEmpty, "The quiet overdue row ran after the diverted turn found nothing")
    }

    func testDeferredNewestRepairLeavesRoomForAnotherRecentRecording() async throws {
        let now = Date()
        let earlier = try await seed(at: now.addingTimeInterval(-400))
        let latest = try await seed(at: now.addingTimeInterval(-300))
        for id in [earlier, latest] {
            try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "needs_repair",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.firstPassRepairPending)
        }
        let manager = AudioProcessingManager(transcriptionService: FreshnessTestTranscriber(), transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: FreshnessTestGovernor(),
            config: .init(minimumConfidence: 0, maxQueuedLiveTranscriptionBatches: 1))
        let first = try await manager.nextUnownedRepair(queries, recentAt: now)
        XCTAssertEqual(first?.id, latest)
        await manager.noteRepairFailure(latest)
        let selected = try await manager.nextUnownedRepair(queries, recentAt: now)
        XCTAssertEqual(selected?.id, earlier)
    }

    func testFailingRepairRowIsSkippedAndBackedOffWithoutBlockingOthers() async throws {
        let now = Date()
        let older = try await seed(at: now.addingTimeInterval(-96 * 3_600), status: "needs_repair")
        let newer = try await seed(at: now.addingTimeInterval(-6 * 3_600), status: "needs_repair")
        let manager = AudioProcessingManager(transcriptionService: FreshnessTestTranscriber(), transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: FreshnessTestGovernor(),
            config: .init(minimumConfidence: 0, maxQueuedLiveTranscriptionBatches: 1))
        let first = try await manager.nextUnownedRepair(queries)
        XCTAssertEqual(first?.id, older, "Oldest repair gets the historical turn")
        await manager.noteRepairFailure(older)
        let second = try await manager.nextUnownedRepair(queries)
        XCTAssertEqual(second?.id, newer, "A row in backoff is skipped so another row proceeds")
        await manager.noteRepairFailure(newer)
        let none = try await manager.nextUnownedRepair(queries)
        XCTAssertNil(none, "Every repair row in backoff leaves the lane to overdue work")
        // Backoff expires after 10 minutes but three failures last for the session.
        await manager.noteRepairFailure(newer)
        await manager.noteRepairFailure(newer)
        let stillSkipped = try await manager.nextUnownedRepair(queries)
        XCTAssertNil(stillSkipped)
        let rowCount = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(rowCount, 2, "Backoff never deletes or rewrites rows")
    }

    func testRecentSelectionStillWaitsForAdmission() async throws {
        let saved = try await seed(at: Date().addingTimeInterval(-60))
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        let requested = await eventually { await governor.requestCount == 1 }
        XCTAssertTrue(requested)
        let calls = await service.callCount
        let initializations = await service.initializationCount
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(initializations, 0)
        await stop(run)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [saved])
    }

    func testFreshSelectionInvalidatedWhileWaitingDoesNotReportProgress() async throws {
        let id = try await seed(at: Date().addingTimeInterval(-30))
        let governor = FreshnessTestGovernor()
        let run = start(service: FreshnessTestTranscriber(), governor: governor)
        let requested = await eventually { await governor.requestedKinds.last == .freshTranscription }
        XCTAssertTrue(requested)
        try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        await governor.grantOne()
        let released = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(released)
        await stop(run)
        let writes = await governor.freshCommits
        XCTAssertEqual(writes, 0)
    }

    func testRecentSpeechLosesItsPriorityWhenItsPendingRowIsReclassifiedAsQuiet() async throws {
        let now = Date()
        let speech = try await seed(at: now.addingTimeInterval(-12 * 60))
        let quiet = try await seed(at: now.addingTimeInterval(-5 * 60))
        try await queries.updateBatchOutcome(id: quiet, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        let requested = await eventually { await governor.requestedKinds.last == .recentTranscription }
        XCTAssertTrue(requested, "The older speech row earns priority ahead of the newer quiet row")
        try await queries.updateBatchOutcome(id: speech, text: "", transcriptStatus: "pending",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.lowEnergyPending)
        await governor.grantOne()
        let downgraded = await eventually { await governor.requestedKinds.last == .overdueTranscription }
        await stop(run)
        let calls = await service.callCount
        XCTAssertTrue(downgraded, "Quiet work returns to the older-audio lane")
        XCTAssertEqual(calls, 0, "A stale priority permit must not start low-energy work")
        let remaining = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(Set(remaining.map(\.id)), [speech, quiet])
    }

    func testQueueReadRecoversAndCanonicalLaneChangeRevokesStaleSelection() async throws {
        let id = try await seed(at: Date().addingTimeInterval(-60))
        let saved = try await queries.getFreshPendingBatch()
        let reader = RetainedFreshSelection(queries: queries, selected: try XCTUnwrap(saved))
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor, automaticQueueReader: reader)
        let requested = await eventually { await governor.requestCount == 1 }
        XCTAssertTrue(requested, "A transient read error retries within the recent speech window")
        let readCount = await reader.freshReads
        XCTAssertEqual(readCount, 2, "The configured reader owns automatic selection")
        try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "needs_repair",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
        await governor.grantOne()
        let released = await eventually { await governor.releaseCount == 1 }
        let advanced = await eventually { await reader.excludedStaleCandidate }
        await stop(run)
        let validationCount = await reader.validations
        XCTAssertGreaterThan(validationCount, 0, "The injected reader must also revalidate before inference")
        XCTAssertTrue(released)
        XCTAssertTrue(advanced, "A stale row must leave the next turn available to other recordings")
        let calls = await service.callCount
        XCTAssertEqual(calls, 0, "Canonical revalidation must reject a first-pass candidate now marked for repair")
        let remaining = try await queries.getOldestRepairBatch()
        XCTAssertEqual(remaining?.id, id)
    }

    func testCancellationRetainsNewestAndRestartCompletesItExactlyOnce() async throws {
        let now = Date()
        let old = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        let recent = try await seed(at: now.addingTimeInterval(-60))
        let blocked = FreshnessTestTranscriber(hold: true)
        let firstGovernor = FreshnessTestGovernor()
        let first = start(service: blocked, governor: firstGovernor)
        await firstGovernor.grantOne()
        let started = await eventually { await blocked.callCount == 1 }
        XCTAssertTrue(started)
        await firstGovernor.cancelCurrent()
        let released = await eventually { await firstGovernor.releaseCount == 1 }
        XCTAssertTrue(released)
        await stop(first)
        let retained = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(Set(retained.map(\.id)), [old, recent], "Revocation leaves both canonical raw rows durable")

        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let restarted = start(service: service, governor: governor)
        await governor.grantOne()
        let completed = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(completed)
        await stop(restarted)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [old])
        let transcripts = try await queries.getTranscriptions(from: now.addingTimeInterval(-120), to: now)
        XCTAssertEqual(transcripts.count, 1)
        let calls = await service.callCount
        XCTAssertEqual(calls, 1)
    }

    func testFailedOldestAttemptBacksOffThenRecentWorkContinues() async throws {
        let now = Date()
        let old = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        var recent: [Int64] = []
        for minute in 1...4 { recent.append(try await seed(at: now.addingTimeInterval(Double(-minute * 60)))) }
        let service = FreshnessTestTranscriber(failCalls: [4])
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        for turn in 1...4 {
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == turn }
            XCTAssertTrue(completed)
        }
        await governor.grantOne()
        try await Task.sleep(for: .milliseconds(150), clock: .continuous)
        let earlyCalls = await service.callCount
        XCTAssertEqual(earlyCalls, 4, "Existing five-second error backoff must remain in force")
        let resumed = await eventually(timeout: .seconds(7)) { await governor.releaseCount == 5 }
        XCTAssertTrue(resumed, "A failed old attempt must not repeatedly consume every recent turn")
        await stop(run)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [old])
        let calls = await service.callCount
        XCTAssertEqual(calls, 5)
    }

    func testFailedFreshRowDoesNotBlockFollowingFreshSpeech() async throws {
        let now = Date()
        let failing = try await seed(at: now.addingTimeInterval(-90))
        _ = try await seed(at: now.addingTimeInterval(-30))
        let service = FreshnessTestTranscriber(failCalls: [1])
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        await governor.grantOne()
        await governor.grantOne()
        let completed = await eventually(timeout: .seconds(7)) { await governor.releaseCount == 2 }
        await stop(run)
        XCTAssertTrue(completed)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [failing])
    }

    func testExpiredVerifiedMediaExclusionCannotTakeTheHealthyPacedTurn() async throws {
        let now = Date()
        let start = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 600)
        let pcm = try XCTUnwrap(fixturePCM)
        let frames = Int64(pcm.count / MemoryLayout<Int16>.size)
        let saved = try await AudioSegmentWriter(storageRoot: root).writeRecording(audioData: pcm,
            sampleRate: 16_000, channels: 1, timestamp: start, source: .microphone,
            requiresAACRegistration: true, makeIntent: nil)
        let fileURL = root.appendingPathComponent(saved.filePath)
        let original = try Data(contentsOf: fileURL)
        let decoded = try AudioFileDecoder.decodeOriginalAAC(original, expectedFrames: frames)
        var substitute = original
        XCTAssertEqual(substitute.subdata(in: 4..<8), Data("ftyp".utf8))
        substitute[15] ^= 1 // A same-size AAC with the same PCM and a different digest.
        XCTAssertEqual(try AudioFileDecoder.decodeOriginalAAC(substitute, expectedFrames: frames).data, decoded.data)
        let damaged = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(decoded.duration),
            source: .microphone, audioPath: saved.filePath, audioSize: saved.fileSize)
        let healthy = try await seed(at: start.addingTimeInterval(-60))
        let store = try XCTUnwrap(database)
        let samples = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: frames, sampleRate: 16_000, approximateOrigin: start)
        let manifest = AudioMediaManifest(nativeStoreID: try await store.activityStoreID(), relativePath: saved.filePath,
            sha256: SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined(),
            frameCount: frames, sourceRanges: [.init(source: samples, batchStartSample: 0)])
        let fence = NativeMutationFence()
        let reader = WindowedExcerptQualityReader(privacyPermit: { fence }, registeredOriginal: {
            $0 == manifest.relativePath
        }) { row in
            XCTAssertEqual(row.id, damaged)
            try await store.requireAudioPrivacyAccess(to: manifest)
            return (manifest, try Data(contentsOf: fileURL))
        }
        try FileManager.default.removeItem(at: fileURL)

        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = self.start(service: service, governor: governor, qualityReader: reader)
        addTeardownBlock {
            await run.manager.stopProcessing()
            run.continuation.finish()
            await run.task.value
        }
        let requested = await eventually { await governor.requestedKinds == [.recentTranscription] }
        XCTAssertTrue(requested)
        await governor.grantOne()
        let healthyTurn = await eventually { await governor.requestedKinds == [.recentTranscription, .recentTranscription] }
        XCTAssertTrue(healthyTurn, "A missing original yields its next turn to another recording")
        let callsAfterMissing = await service.callCount
        XCTAssertEqual(callsAfterMissing, 0)
        let pendingAfterMissing = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(Set(pendingAfterMissing.map(\.id)), [damaged, healthy])

        try substitute.write(to: fileURL, options: .atomic)
        try await Task.sleep(for: .seconds(5), clock: .continuous)
        await governor.grantOne()
        let releasedHealthy = await eventually { await governor.releaseCount == 2 }
        XCTAssertTrue(releasedHealthy)
        let callsAfterHealthy = await service.callCount
        XCTAssertEqual(callsAfterHealthy, 1, "The expired exclusion cannot divert the healthy recording's permit")
        let pendingAfterHealthy = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(pendingAfterHealthy.map(\.id), [damaged])

        await governor.grantOne()
        let rejectedSubstitute = await eventually { await governor.releaseCount == 3 }
        XCTAssertTrue(rejectedSubstitute)
        let callsAfterSubstitute = await service.callCount
        XCTAssertEqual(callsAfterSubstitute, 1, "Same-size replacement audio cannot reach inference")
        let retained = try await queries.getRetainedFirstPassEntry(id: damaged)
        XCTAssertEqual(retained?.transcriptStatus, "pending")
        XCTAssertEqual(retained?.text, "")

        try original.write(to: fileURL, options: .atomic)
        await governor.grantOne()
        let retried = await eventually(timeout: .seconds(13)) { await governor.releaseCount == 4 }
        XCTAssertTrue(retried, "The exact original gets another bounded retry")
        let callsAfterRestore = await service.callCount
        XCTAssertEqual(callsAfterRestore, 2)
        let pendingAfterRestore = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertTrue(pendingAfterRestore.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testDeletionDuringSelectedInferenceCannotRestoreRecentAudio() async throws {
        let now = Date()
        let old = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        let recent = try await seed(at: now.addingTimeInterval(-60))
        let service = FreshnessTestTranscriber(hold: true)
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        await governor.grantOne()
        let started = await eventually { await service.callCount == 1 }
        XCTAssertTrue(started)
        try await queries.deleteTranscription(id: recent)
        await service.allowCompletion()
        let released = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(released)
        await stop(run)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [old])
        let recentRows = try await queries.getTranscriptions(from: now.addingTimeInterval(-120), to: now, includeActivityRows: true)
        XCTAssertTrue(recentRows.isEmpty)
    }

    func testCancelledOldestAttemptConsumesItsTurnWithinSameManager() async throws {
        let now = Date()
        let old = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        for minute in 1...4 { _ = try await seed(at: now.addingTimeInterval(Double(-minute * 60))) }
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        for turn in 1...3 {
            await governor.grantOne()
            let released = await eventually { await governor.releaseCount == turn }
            XCTAssertTrue(released)
        }
        await service.holdCompletion()
        await governor.grantOne()
        let enteredOldest = await eventually { await service.callCount == 4 }
        XCTAssertTrue(enteredOldest)
        await governor.cancelCurrent()
        let cancelled = await eventually { await governor.releaseCount == 4 }
        XCTAssertTrue(cancelled)
        await service.allowCompletion()
        await governor.grantOne()
        let resumedRecent = await eventually { await governor.releaseCount == 5 }
        XCTAssertTrue(resumedRecent)
        await stop(run)
        let remaining = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(remaining.map(\.id), [old], "Cancellation retains the oldest row but does not monopolize later turns")
    }

    func testEmptyQueueReleasesPermitWithoutInitializingModel() async throws {
        let service = FreshnessTestTranscriber()
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        await governor.grantOne()
        let released = await eventually { await governor.releaseCount == 1 }
        XCTAssertTrue(released)
        await stop(run)
        let calls = await service.callCount
        let initializations = await service.initializationCount
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(initializations, 0)
    }

    func testReverseRecentWindowsAndOldLaneHopPreserveWordsTimesAndEmptyPrompt() async throws {
        // Outside the two-minute live lane, the existing recent/history catch-up
        // order remains newest-first. Live windows have their own chronological test.
        let newestStart = Date().addingTimeInterval(-180)
        let old = try await seed(at: newestStart.addingTimeInterval(-48 * 3_600))
        // These windows overlap by the production five seconds, but will be selected
        // backwards. Repeated leading/trailing words would be wrongly removed if the
        // worker reused its previous window without checking forward adjacency.
        let stride = fixtureDuration - 5
        var recent: [Int64] = []
        for offset in 0..<4 {
            recent.append(try await seed(at: newestStart.addingTimeInterval(-Double(offset) * stride)))
        }
        let originals = try await queries.getUntranscribedBatches(limit: 10)
        var words: [TranscriptionWord] = []
        for (group, start) in [0.0, stride].enumerated() {
            for (index, value) in ["Keep", "every", "captured", group == 0 ? "word" : "word."].enumerated() {
                let time = start + Double(index) * 0.45
                words.append(.init(word: value, start: time, end: time + 0.4, confidence: 0.9))
            }
        }
        let service = FreshnessTestTranscriber(words: words)
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        var previousPending = Set(originals.map(\.id))
        let order = [recent[0], recent[1], recent[2], old, recent[3]]
        for (turn, expected) in order.enumerated() {
            await governor.grantOne()
            let completed = await eventually { await governor.releaseCount == turn + 1 }
            XCTAssertTrue(completed)
            let pending = Set(try await queries.getUntranscribedBatches(limit: 10).map(\.id))
            XCTAssertEqual(previousPending.subtracting(pending), [expected])
            previousPending = pending
        }
        await stop(run)
        let rows = try await queries.getTranscriptions(from: newestStart.addingTimeInterval(-49 * 3_600),
            to: newestStart.addingTimeInterval(fixtureDuration + 1), limit: 100)
        XCTAssertEqual(rows.count, 10)
        for original in originals {
            let sentences = rows.filter { $0.batchAudioPath == original.audioPath }.sorted { $0.startTime < $1.startTime }
            XCTAssertEqual(sentences.map(\.text), ["Keep every captured word", "Keep every captured word."])
            guard sentences.count == 2 else { continue }
            for (index, expectedStart) in [0.0, stride].enumerated() {
                XCTAssertEqual(sentences[index].startTime.timeIntervalSince(original.startTime), expectedStart, accuracy: 0.002)
                XCTAssertEqual(sentences[index].endTime.timeIntervalSince(original.startTime), expectedStart + 1.75, accuracy: 0.002)
                XCTAssertEqual(sentences[index].audioPath, original.audioPath)
                XCTAssertEqual(sentences[index].source, original.source)
            }
        }
        let calls = await service.callCount
        let promptedCalls = await service.nonNilPromptCount
        XCTAssertEqual(calls, 5)
        XCTAssertEqual(promptedCalls, 0, "An old-lane hop must not feed old transcript text to the next live pass")
    }

    func testStopDuringAdmittedInferenceJoinsCancellationAndKeepsRawPending() async throws {
        let now = Date()
        let old = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        let recent = try await seed(at: now.addingTimeInterval(-60))
        let service = FreshnessTestTranscriber(hold: true, holdCancellationCleanup: true)
        let governor = FreshnessTestGovernor()
        let run = start(service: service, governor: governor)
        await governor.grantOne()
        let entered = await eventually { await service.callCount == 1 }
        XCTAssertTrue(entered)
        let returnedBeforeCleanup = expectation(description: "Stop cannot return before the inference cleanup tail")
        returnedBeforeCleanup.isInverted = true
        let stopped = FreshnessStopReceipt()
        let stopTask = Task {
            await run.manager.stopProcessing()
            await stopped.finish()
            if !(await service.cancellationCleanupReleased) { returnedBeforeCleanup.fulfill() }
        }
        let cleaningUp = await eventually { await service.cancellationCleanupEntered }
        XCTAssertTrue(cleaningUp, "Stopping must cancel admitted inference")
        await fulfillment(of: [returnedBeforeCleanup], timeout: 0.1)
        let stoppedWhileHeld = await stopped.isFinished
        let releasedWhileHeld = await governor.releaseCount
        XCTAssertFalse(stoppedWhileHeld, "stopProcessing must own the inference drain")
        XCTAssertEqual(releasedWhileHeld, 0)
        await service.releaseCancellationCleanup()
        // Keep a broken owner drainable after the join assertions have been made.
        await service.allowCompletion()
        await stopTask.value
        // Inspect the stop contract before the test itself joins the outer stream task.
        let released = await governor.releaseCount
        let cancellationSet = await governor.lastReleasedCancellation
        XCTAssertEqual(released, 1)
        XCTAssertTrue(cancellationSet, "Task shutdown must revoke the native permit as well as stop admission")
        let pending = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(Set(pending.map(\.id)), [old, recent])
        let visible = try await queries.getTranscriptions(from: now.addingTimeInterval(-49 * 3_600), to: now)
        XCTAssertTrue(visible.isEmpty)
        run.continuation.finish()
        await run.task.value
    }

    private func paddedSpeechPCM() throws -> Data {
        let minimumBytes = 15 * 16_000 * MemoryLayout<Int16>.size
        var speech = try XCTUnwrap(fixturePCM)
        if speech.count < minimumBytes { speech.append(Data(count: minimumBytes - speech.count)) }
        return speech
    }

    private func faintVoicedPCM() throws -> Data {
        // Reduce the pinned spoken fixture by 40 dB before the native AAC save.
        let samples = try paddedSpeechPCM().withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { (Int16(littleEndian: $0) / 100).littleEndian }
        }
        return samples.withUnsafeBytes { Data($0) }
    }

    private func seed(at date: Date, status: String = "pending") async throws -> Int64 {
        let path = "batch_\(UUID().uuidString)_microphone.\(fixtureExtension)"
        try fixture.write(to: root.appendingPathComponent(path))
        let id = try await queries.insertRawBatch(startTime: date, endTime: date.addingTimeInterval(fixtureDuration),
            source: .microphone, audioPath: path, audioSize: Int64(fixture.count))
        if status != "pending" {
            try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: status,
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
        }
        return id
    }

    private func seedNativeDraft(at date: Date, text: String) async throws -> UntranscribedBatch {
        let id = try await seed(at: date)
        let flags = [AudioPreparationMetadata.nativeFirstPassPending, AudioPreparationMetadata.firstPassRepairPending]
        try await queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_repair",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags.joined(separator: ","))
        let pending = try await queries.getUntranscribedBatches(limit: 100)
        return try XCTUnwrap(pending.first { $0.id == id })
    }

    private func startAcknowledgedCapture(service: FreshnessTestTranscriber, governor: FreshnessTestGovernor,
        repairOwner: AudioProcessingManager.DeferredRepairOwner? = nil) -> AcknowledgedFreshnessCapture {
        let input = AcknowledgedFreshnessCapture()
        let manager = AudioProcessingManager(transcriptionService: service, transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: governor,
            config: .init(minimumConfidence: 0, maxQueuedLiveTranscriptionBatches: 1))
        let stream = AsyncStream<CapturedAudio>(unfolding: { await input.next() })
        let task = Task {
            if let repairOwner { await manager.setDeferredRepairOwner(repairOwner) }
            await manager.startProcessing(audioStream: stream)
        }
        addTeardownBlock {
            await service.allowCompletion()
            await service.releaseCancellationCleanup()
            await input.finish()
            await manager.stopProcessing()
            await task.value
        }
        return input
    }

    private func start(service: FreshnessTestTranscriber, governor: FreshnessTestGovernor,
                       repairOwner: AudioProcessingManager.DeferredRepairOwner? = nil,
                       automaticQueueReader: (any PendingAudioQueueReading)? = nil,
                       qualityReader: WindowedExcerptQualityReader? = nil) -> FreshnessTestRun {
        let manager = AudioProcessingManager(transcriptionService: service, transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: governor,
            config: .init(minimumConfidence: 0, maxQueuedLiveTranscriptionBatches: 1),
            automaticQueueReader: automaticQueueReader)
        let (stream, continuation) = AsyncStream<CapturedAudio>.makeStream()
        let task = Task {
            if let repairOwner { await manager.setDeferredRepairOwner(repairOwner) }
            if let qualityReader { await manager.setWindowedQualityReader(qualityReader) }
            await manager.startProcessing(audioStream: stream)
        }
        return FreshnessTestRun(manager: manager, task: task, continuation: continuation)
    }

    private func stop(_ run: FreshnessTestRun) async {
        await run.manager.stopProcessing()
        run.continuation.finish()
        await run.task.value
    }

    private func eventually(timeout: Duration = .seconds(3), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
        return await condition()
    }
}

private enum FreshnessFixtureError: Error { case wrongFixture }
private actor RetainedFreshSelection: PendingAudioQueueReading {
    let queries: AudioTranscriptionQueries
    let selected: UntranscribedBatch
    private(set) var freshReads = 0
    private(set) var validations = 0
    private(set) var excludedStaleCandidate = false

    init(queries: AudioTranscriptionQueries, selected: UntranscribedBatch) {
        self.queries = queries
        self.selected = selected
    }

    func selectPendingAudio(_ selection: AudioTranscriptionQueries.PendingAudioSelection) async throws -> UntranscribedBatch? {
        if case .fresh(let excluded) = selection {
            freshReads += 1
            if freshReads == 1 { throw AudioContextReadError.connectionBusy }
            if excluded.contains(selected.id) {
                excludedStaleCandidate = true
                return nil
            }
            return selected
        }
        return try await queries.selectPendingAudio(selection)
    }

    func getPendingAudioSummary(limit: Int) async throws -> AudioPreparationStatus {
        try await queries.getPendingAudioSummary(limit: limit)
    }

    func automaticPendingRawBatchMatches(_ batch: UntranscribedBatch, isRepair: Bool) async throws -> Bool {
        validations += 1
        return try await queries.automaticPendingRawBatchMatches(batch, isRepair: isRepair)
    }

    func pendingRawBatchMatches(_ batch: UntranscribedBatch) async throws -> Bool {
        try await queries.pendingRawBatchMatches(batch)
    }

    func getRetainedFirstPassEntry(id: Int64) async throws -> AudioTranscription? {
        try await queries.getRetainedFirstPassEntry(id: id)
    }
}

private actor FreshnessStopReceipt {
    private(set) var isFinished = false
    func finish() { isFinished = true }
}
private struct FreshnessTestRun {
    let manager: AudioProcessingManager
    let task: Task<Void, Never>
    let continuation: AsyncStream<CapturedAudio>.Continuation
}

/// Capture requests the next packet only after the previous packet's accepted write has joined.
private actor AcknowledgedFreshnessCapture {
    private struct Packet {
        let audio: CapturedAudio
        let accepted: XCTestExpectation
    }

    private var queued: Packet?
    private var waiting: CheckedContinuation<Packet?, Never>?
    private var lastAccepted: XCTestExpectation?
    private var finished = false

    func send(_ audio: CapturedAudio, thenFulfill accepted: XCTestExpectation) {
        let packet = Packet(audio: audio, accepted: accepted)
        if let waiting {
            self.waiting = nil
            waiting.resume(returning: packet)
        } else {
            queued = packet
        }
    }

    func next() async -> CapturedAudio? {
        lastAccepted?.fulfill()
        let packet: Packet?
        if let queued {
            self.queued = nil
            packet = queued
        } else if finished {
            packet = nil
        } else {
            packet = await withCheckedContinuation { waiting = $0 }
        }
        lastAccepted = packet?.accepted
        return packet?.audio
    }

    func finish() {
        finished = true
        waiting?.resume(returning: nil)
        waiting = nil
    }
}

private actor FreshnessTestGovernor: FreshTranscriptionProgressReporting {
    private(set) var freshCommits = 0
    func noteFreshTranscriptionCommitted(_ permit: BackgroundProcessingPermit) {
        XCTAssertEqual(current?.id, permit.id)
        freshCommits += 1
    }
    private var grants = 0
    private var current: BackgroundProcessingPermit?
    private(set) var releaseCount = 0
    private(set) var requestCount = 0
    private(set) var peakActivePermits = 0
    private(set) var lastReleasedCancellation = false
    private(set) var requestedKinds: [BackgroundProcessingKind] = []
    var currentPermitCancelled: Bool? { current?.cancellation.isCancelled }
    private var restingPacedTranscription = false
    private var restingOverdueTranscription = false

    func setRestingPacedTranscription(_ value: Bool) { restingPacedTranscription = value }
    func setRestingOverdueTranscription(_ value: Bool) { restingOverdueTranscription = value }
    func isRestingPacedTranscription(_ kind: BackgroundProcessingKind) async -> Bool {
        (restingPacedTranscription && kind.isPacedTranscription) ||
            (restingOverdueTranscription && kind == .overdueTranscription)
    }

    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        requestCount += 1
        requestedKinds.append(kind)
        while grants == 0 || current != nil || (restingOverdueTranscription && kind == .overdueTranscription) {
            try await Task.sleep(for: .milliseconds(5), clock: .continuous)
        }
        try Task.checkCancellation()
        grants -= 1
        let permit = BackgroundProcessingPermit(threadCount: 2)
        current = permit
        peakActivePermits = max(peakActivePermits, 1)
        return permit
    }
    func release(_ permit: BackgroundProcessingPermit) {
        if current?.id == permit.id {
            lastReleasedCancellation = permit.cancellation.isCancelled
            current = nil
            releaseCount += 1
        }
    }
    private var repairStartable = false
    private var onTryAcquire: (@Sendable () async -> Void)?
    func setRepairStartable(_ value: Bool) { repairStartable = value }
    func setOnTryAcquire(_ hook: @escaping @Sendable () async -> Void) { onTryAcquire = hook }
    /// Models the idle window: succeeds only for repair (ambient) when the test says repair can start now.
    func tryAcquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit? {
        guard repairStartable, kind == .ambientSpeech, current == nil else { return nil }
        requestedKinds.append(kind)
        let permit = BackgroundProcessingPermit(threadCount: 2)
        current = permit
        peakActivePermits = max(peakActivePermits, 1)
        await onTryAcquire?()
        return permit
    }
    func grantOne() { grants += 1 }
    func resetReleaseCount() { releaseCount = 0 }
    func cancelCurrent() { current?.cancellation.cancel() }
}

private actor FreshnessTestTranscriber: TranscriptionProtocol {
    private var hold: Bool
    private let failCalls: Set<Int>
    private let words: [TranscriptionWord]
    private let texts: [String]
    private let language: String
    private let recognize: (@Sendable (Data) -> String)?
    private let firstInferenceEntered: XCTestExpectation?
    private let holdCancellationCleanup: Bool
    private var cancellationCleanupContinuation: CheckedContinuation<Void, Never>?
    private(set) var cancellationCleanupEntered = false
    private(set) var cancellationCleanupReleased = false
    private(set) var callCount = 0
    private(set) var initializationCount = 0
    private(set) var observedThreads: [Int] = []
    private(set) var nonNilPromptCount = 0

    init(hold: Bool = false, failCalls: Set<Int> = [], words: [TranscriptionWord] = [], holdCancellationCleanup: Bool = false,
         texts: [String] = [], language: String = "en", firstInferenceEntered: XCTestExpectation? = nil,
         recognize: (@Sendable (Data) -> String)? = nil) {
        self.hold = hold
        self.failCalls = failCalls
        self.words = words
        self.texts = texts
        self.language = language
        self.recognize = recognize
        self.firstInferenceEntered = firstInferenceEntered
        self.holdCancellationCleanup = holdCancellationCleanup
    }
    private var onNextInitialization: (@Sendable () async throws -> Void)?

    func setOnNextInitialization(_ hook: @escaping @Sendable () async throws -> Void) {
        onNextInitialization = hook
    }

    func initialize() async throws {
        initializationCount += 1
        let hook = onNextInitialization
        onNextInitialization = nil
        try await hook?()
    }
    func transcribe(_ audioData: Data) async throws -> TranscriptionResult {
        .init(text: "The invoice total is twelve dollars.", confidence: 0.9, language: "en", duration: 1)
    }
    func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        callCount += 1
        if initialPrompt != nil { nonNilPromptCount += 1 }
        observedThreads.append(BackgroundProcessingContext.permit?.threadCount ?? 0)
        XCTAssertFalse(audioData.isEmpty, "The admitted job must decode actual retained authored audio")
        if failCalls.contains(callCount) { throw TranscriptionError.transcriptionFailed }
        if callCount == 1 { firstInferenceEntered?.fulfill() }
        do {
            while hold {
                try BackgroundProcessingContext.checkCancellation()
                try await Task.sleep(for: .milliseconds(5), clock: .continuous)
            }
            try BackgroundProcessingContext.checkCancellation()
        } catch {
            if holdCancellationCleanup {
                cancellationCleanupEntered = true
                if !cancellationCleanupReleased {
                    await withCheckedContinuation { cancellationCleanupContinuation = $0 }
                }
            }
            throw error
        }
        let text = recognize?(audioData) ?? (texts.isEmpty
            ? (words.isEmpty ? "The invoice total is twelve dollars." : words.map(\.word).joined(separator: " "))
            : texts[min(callCount - 1, texts.count - 1)])
        return .init(text: text, words: words, language: language, duration: 1)
    }
    func allowCompletion() { hold = false }
    func holdCompletion() { hold = true }
    func releaseCancellationCleanup() {
        cancellationCleanupReleased = true
        cancellationCleanupContinuation?.resume()
        cancellationCleanupContinuation = nil
    }
    func cleanup() {}
}
