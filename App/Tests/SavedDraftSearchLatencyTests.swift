import AVFoundation
import Database
import Foundation
import Processing
import Shared
import SQLCipher
import Storage
import XCTest
@testable import App

/// From a committed recording to the same search entry point used by Timeline.
/// Final recognition events are controlled. Audio storage, native coverage,
/// SQLite/FTS, query parsing, revision selection and exact revalidation are real.
final class SavedDraftSearchLatencyTests: XCTestCase {
    func testBothSavedDraftsReachTimelineSearchWith500WaitingAndNoQualityPermit() async throws {
        try await checkSearch(runs: 5, delayNativeInput: false)
    }

    func testDelayedNativeInputIsSearchableWith500WaitingAndNoQualityPermit() async throws {
        try await checkSearch(runs: 1, delayNativeInput: true)
    }

    #if DEBUG
    func testRegisteredAACDraftsReachSearchFromFirstCommitThroughManifestRelease() async throws {
        try await checkSearch(runs: 2, delayNativeInput: true, media: .registeredAAC)
    }

    func testRecoveryPCMDraftsReachSearchFromFirstCommitThroughManifestRelease() async throws {
        try await checkSearch(runs: 2, delayNativeInput: true, media: .recoveryPCM)
    }
    func testRegisteredDraftWaitsForItsManifestBeforeAppearingInSearch() async throws {
        try await checkSearch(runs: 1, delayNativeInput: false, media: .registeredAAC, inspectHold: true)
    }

    func testRecoveryDraftWaitsForItsManifestBeforeAppearingInSearch() async throws {
        try await checkSearch(runs: 1, delayNativeInput: false, media: .recoveryPCM, inspectHold: true)
    }
    #endif

    private enum Media: String { case ordinaryAAC, registeredAAC, recoveryPCM }

    private static func search(for source: AudioSource, at origin: Date) -> SearchQuery {
        SearchQuery(text: source == .microphone ? "courier" : "Keira",
            filters: .init(startDate: origin, endDate: origin.addingTimeInterval(15)), limit: 4)
    }

    private func checkSearch(runs: Int, delayNativeInput: Bool, media: Media = .ordinaryAAC,
                             inspectHold: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Retrace-DraftSearch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let services = ServiceContainer(databasePath: root.appendingPathComponent("test.db").path,
                                       storageConfig: .init(storageRootPath: root.path))
        let database = await services.database
        #if DEBUG
        if media != .ordinaryAAC {
            // Use the actual registration and privacy services with a private
            // store, stopping before the device and background workers start.
            await services.setInitializationBoundaryForTesting(remainder: {})
            try await services.initialize()
        } else {
            try await database.initialize()
        }
        #else
        try await database.initialize()
        #endif
        let pointer = await database.getConnection()
        let db = try XCTUnwrap(pointer)
        let queries = AudioTranscriptionQueries(db: db)
        let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
        try await adapter.initialize()
        await services.installTranscriptCommandTestAdapter(adapter)
        func closeStore() async throws {
            if media != .ordinaryAAC {
                try await services.shutdown()
            } else {
                await adapter.shutdown()
                try await database.close()
            }
        }
        let coordinator = AppCoordinator(services: services)
        let writer = AudioSegmentWriter(storageRoot: root)
        #if DEBUG
        if media == .recoveryPCM { await writer.simulateUnsupportedAACForTesting() }
        #endif
        let fixture = try DraftFixture.load()
        // Metadata creates contention for the real worker selector. Only the
        // two fresh sources under measurement need unique, real captured media.
        let firstCapture = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 300)
        let backlogStart = firstCapture.addingTimeInterval(-86_400)
        for i in 0..<500 {
            let time = backlogStart.addingTimeInterval(Double(i) * 15)
            _ = try await queries.insertRawBatch(startTime: time, endTime: time.addingTimeInterval(15),
                source: i.isMultiple(of: 2) ? .microphone : .system,
                audioPath: "audio/authored-backlog-\(i).m4a", audioSize: 1)
        }
        let before = try await queries.getPendingAudioSummary()
        XCTAssertEqual(before.pendingCountLowerBound, 500)
        let governor = OfflineDraftGovernor()
        let unavailableModel = root.appendingPathComponent("missing-test-model.bin")
        let unavailableWorker = WhisperCppTranscriptionService(modelPath: unavailableModel.path)
        do {
            try await unavailableWorker.initialize()
            XCTFail("The deliberately absent test model loaded")
        } catch TranscriptionError.modelLoadFailed { }
        var observations: [String] = []
        let trace = RawAudioCommitTrace()
        try trace.install(db)
        // Close the SQLite trace before closing its owning private connection, including on assertion failure.
        do {
            for run in 0..<runs {
                let origin = firstCapture.addingTimeInterval(Double(run) * 60)
                let order: [AudioSource] = run.isMultiple(of: 2) ? [.microphone, .system] : [.system, .microphone]
                let identities = Dictionary(uniqueKeysWithValues: order.map { ($0, LiveAudioSampleIdentity(
                    recordingGeneration: UUID(), continuityID: UUID(), startSample: 0, sampleCount: 240_000,
                    sampleRate: 16_000, approximateOrigin: origin)) })
                let ledgers = try fixture.finalized(identities)
                let receipts = DraftReceipts()
                let manager = AudioProcessingManager(transcriptionService: unavailableWorker, transcriptionQueries: queries,
                    audioWriter: writer, governor: governor, config: .init(maxBufferDuration: 15), onPersistedBatch: { receipt in
                        if !inspectHold { await receipts.set(receipt) }
                    })
                if media != .ordinaryAAC {
                    let reader = try await services.registeredAudioReader()
                    await manager.setWindowedQualityReader(services.windowedQualityReader())
                    let attached = await manager.setPersistedBatchRegistration { receipt in
                        if inspectHold {
                            // This callback has not returned the manifest yet.
                            // The insertion is durable, but it cannot publish text.
                            let row = try await queries.getRetainedFirstPassEntry(id: receipt.rawBatchID)
                            XCTAssertEqual(row?.transcriptStatus, "awaiting_media")
                            XCTAssertEqual(row?.audioPath, receipt.relativePath)
                            XCTAssertEqual(row?.text, "")
                            let page = try await coordinator.searchAudio(query: Self.search(for: receipt.source, at: origin))
                            XCTAssertTrue(page.hits.isEmpty)
                            await receipts.set(receipt)
                        }
                        return try await reader.register(receipt)
                    }
                    XCTAssertTrue(attached)
                }
                let mic = FirstPassFinalizationFixture(.pendingOnce, text: fixture.expectedText(.microphone))
                let mac = FirstPassFinalizationFixture(.pendingOnce, text: fixture.expectedText(.system))
                let live: LiveTranscriptionController? = delayNativeInput
                    ? LiveTranscriptionController(changed: {}, makeSystemRecognizer: { mac }, makeRecognizer: { mic }) : nil
                if let live {
                    await live.setNativeFirstPassEnabled(true)
                    await live.setSystemAudioEnabled(true)
                    await live.setEnabled(true)
                    await live.setRecording(true)
                }
                let registered = await manager.setNativeFirstPassProvider { proof in
                    if let live { return try await live.firstPass(for: proof) }
                    return ledgers[proof.source]?.result(for: proof)
                }
                XCTAssertTrue(registered)
                let (stream, sink) = AsyncStream<CapturedAudio>.makeStream()
                let recording = Task { await manager.startProcessing(audioStream: stream) }
                do {
                    for source in order {
                        let identity = try XCTUnwrap(identities[source])
                        let admission = NativeMutationFence()
                        let samples = try XCTUnwrap(fixture.data[source])
                        if let live {
                            try await feed(live, source: source, id: identity, route: admission, samples: samples,
                                           recognizer: source == .system ? mac : mic)
                        }
                        sink.yield(.init(timestamp: origin, audioData: samples, duration: 15,
                            source: source, sampleIdentity: identity, systemAudioAdmission: source == .system ? admission : nil,
                            microphoneRouteAdmission: source == .microphone && delayNativeInput ? admission : nil))
                        let receipt = try await receipts.awaitReceipt(source)
                        switch media {
                        case .ordinaryAAC:
                            XCTAssertTrue(receipt.relativePath.hasSuffix(".m4a"))
                            XCTAssertFalse(RegisteredAACPath.requiresManifest(receipt.relativePath))
                        case .registeredAAC:
                            XCTAssertTrue(RegisteredAACPath.requiresManifest(receipt.relativePath))
                        case .recoveryPCM:
                            XCTAssertTrue(AudioRecoveryPath.isRecording(receipt.relativePath))
                        }
                        let window = try XCTUnwrap(trace.timing(for: receipt.rawBatchID))
                        let text = fixture.expectedText(source)
                        let query = Self.search(for: source, at: origin)
                        var polls = 0
                        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                        while true {
                            polls += 1
                            let page = try await coordinator.searchAudio(query: query)
                            let seen = AudioCaptureClock.nowNanos()
                            if let hit = page.hits.first(where: { $0.record.id == receipt.rawBatchID }) {
                                XCTAssertEqual(page.hits.count, 1)
                                XCTAssertEqual(hit.record.source, source)
                                XCTAssertEqual(hit.displayText, text)
                                XCTAssertEqual(hit.transcriptRevision?.provisional, true)
                                XCTAssertEqual(hit.record.audioPath, receipt.relativePath)
                                let exact = try await coordinator.resolveAudioSearchHit(hit)
                                XCTAssertEqual(exact.id, receipt.rawBatchID)
                                XCTAssertEqual(exact.source, source)
                                let pcm = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(receipt.relativePath))
                                XCTAssertEqual(pcm.data.count, 240_000 * 2)
                                if media == .recoveryPCM { XCTAssertEqual(pcm.data, samples) }
                                XCTAssertGreaterThanOrEqual(seen, window.completed)
                                if inspectHold { break } // An intentional registration hold is not a speed sample.
                                let elapsed = Double(seen - window.completed) / 1_000_000
                                let upper = Double(seen - window.began) / 1_000_000
                                observations.append(String(format: "DRAFT_SEARCH_SAMPLE source=%@ run=%d postcommit_ms=%.3f upper_ms=%.3f polls=%d media=%@",
                                    source.rawValue, run + 1, elapsed, upper, polls, media.rawValue))
                                XCTAssertLessThan(upper, 2_000, "Upper bound includes the raw recording transaction")
                                break
                            }
                            guard ContinuousClock.now < deadline else {
                                let row = try await queries.getRetainedFirstPassEntry(id: receipt.rawBatchID)
                                XCTFail("No \(source.rawValue) hit. State \(row?.transcriptStatus ?? "missing"), " +
                                        "has text \(row?.text.isEmpty == false), search notice \(page.notice != nil)")
                                throw DraftTestError.missingHit
                            }
                            try await Task.sleep(for: .milliseconds(5))
                        }
                    }
                    if live != nil {
                        for recognizer in [mic, mac] {
                            let requests = await recognizer.requestedSamples
                            let acknowledgements = await recognizer.acknowledgedSamples
                            XCTAssertEqual(requests, [240_000, 240_000])
                            XCTAssertEqual(acknowledgements, [240_000])
                        }
                    }
                } catch {
                    sink.finish(); await manager.stopProcessing(); await recording.value
                    await live?.close()
                    throw error
                }
                sink.finish(); await recording.value
                await live?.close()
            }
            let remaining = try await queries.getPendingAudioSummary()
            XCTAssertEqual(remaining.pendingCountLowerBound, 500)
            XCTAssertEqual(Int(remaining.repairCountLowerBound), 2 * runs)
            let requested = await governor.requested
            XCTAssertGreaterThan(requested, 0)
        } catch {
            sqlite3_trace_v2(db, 0, nil, nil)
            try await closeStore()
            throw error
        }
        sqlite3_trace_v2(db, 0, nil, nil)
        try await closeStore()
        XCTAssertEqual(observations.count, inspectHold ? 0 : 2 * runs)
        print(observations.joined(separator: "\n"))
    }

    // The preview and the durable recorder see the same original 15 seconds.
    // Keep each packet below the inbox limit and advance only after delivery.
    private func feed(_ live: LiveTranscriptionController, source: AudioSource, id: LiveAudioSampleIdentity,
                      route: NativeMutationFence, samples: Data, recognizer: FirstPassFinalizationFixture) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while await live.snapshot().sources[source]?.state != .listening {
            guard ContinuousClock.now < limit else { throw DraftTestError.missingReceipt }
            try await Task.sleep(for: .milliseconds(5))
        }
        for second in 0..<15 {
            let start = second * 16_000
            let packet = LiveAudioSampleIdentity(recordingGeneration: id.recordingGeneration,
                continuityID: id.continuityID, startSample: Int64(start), sampleCount: 16_000,
                sampleRate: 16_000, approximateOrigin: id.approximateOrigin)
            live.input.offer(.init(timestamp: id.approximateOrigin.addingTimeInterval(Double(second)),
                audioData: samples.subdata(in: (2 * start)..<(2 * start + 32_000)), duration: 1, source: source,
                sampleIdentity: packet, systemAudioAdmission: source == .system ? route : nil,
                microphoneRouteAdmission: source == .microphone ? route : nil))
            // Initial digital silence can remain in lookback until voice onset.
            if second < 2 { continue }
            while await recognizer.queuedInput != packet {
                guard ContinuousClock.now < limit else { throw DraftTestError.missingReceipt }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
    }
}

private enum DraftTestError: Error { case missingHit, missingReceipt }

private struct DraftFixture {
    struct Oracle: Decodable {
        struct Utterance: Decodable { let source: AudioSource; let text: String; let onsetFrame, endFrame: Int64 }
        let frames: Int
        let fileSHA256: String
        let utterances: [Utterance]
    }
    let data: [AudioSource: Data]
    let oracle: Oracle

    static func load() throws -> Self {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/fixtures/live-preview-onset")
        let oracle = try JSONDecoder().decode(Oracle.self, from: Data(contentsOf: folder.appendingPathComponent("oracle.json")))
        let url = folder.appendingPathComponent("conversation.wav")
        XCTAssertEqual(CompanionWire.digest(try Data(contentsOf: url)), oracle.fileSHA256)
        let audio = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        XCTAssertEqual(audio.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(audio.processingFormat.channelCount, 2)
        XCTAssertEqual(Int(audio.length), oracle.frames)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(oracle.frames)))
        try audio.read(into: buffer)
        let channels = try XCTUnwrap(buffer.int16ChannelData)
        var data = [AudioSource: Data]()
        for (channel, source) in [AudioSource.microphone, .system].enumerated() {
            var track = Data(bytes: channels[channel], count: oracle.frames * 2)
            track.append(Data(repeating: 0, count: (240_000 - oracle.frames) * 2))
            data[source] = track
        }
        return .init(data: data, oracle: oracle)
    }

    func expectedText(_ source: AudioSource) -> String {
        oracle.utterances.filter { $0.source == source }.map(\.text).joined(separator: " ")
    }

    func finalized(_ identities: [AudioSource: LiveAudioSampleIdentity]) throws -> [AudioSource: NativeFirstPassCoverage] {
        var ledgers = [AudioSource: NativeFirstPassCoverage]()
        for (source, identity) in identities {
            var coverage = NativeFirstPassCoverage()
            for turn in oracle.utterances where turn.source == source {
                try coverage.receive(.update(.init(source: identity, startSample: turn.onsetFrame, endSample: turn.endFrame,
                                                   text: turn.text, tokens: [], isFinal: true)))
            }
            try coverage.receive(.finalized(recordingGeneration: identity.recordingGeneration, continuityID: identity.continuityID,
                                            throughSample: identity.sampleCount))
            ledgers[source] = coverage
        }
        return ledgers
    }
}

private actor OfflineDraftGovernor: BackgroundProcessingProtocol {
    var requested = 0
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        requested += 1
        while true { try Task.checkCancellation(); try await Task.sleep(for: .seconds(1)) }
    }
    func release(_ permit: BackgroundProcessingPermit) { XCTFail("No worker permit was granted") }
}
private actor DraftReceipts {
    var values: [AudioSource: PersistedAudioBatchReceipt] = [:]
    func set(_ value: PersistedAudioBatchReceipt) { values[value.source] = value }
    func awaitReceipt(_ source: AudioSource) async throws -> PersistedAudioBatchReceipt {
        for _ in 0..<600 {
            if let value = values[source] { return value }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw DraftTestError.missingReceipt
    }
}

private final class RawAudioCommitTrace: @unchecked Sendable {
    struct Timing { let began: UInt64; let completed: UInt64 }
    private let lock = NSLock()
    private var started: UInt64?
    private var inserted: Int64?
    private var times: [Int64: Timing] = [:]
    func timing(for id: Int64) -> Timing? { lock.withLock { times[id] } }

    // Plain AAC commits a pending row directly. Registered AAC and recovery
    // PCM first commit the original with a bound status, then publish its
    // manifest. Include that wait by timing from the earlier transaction.
    private static func isRawRecordingInsert(_ sql: String) -> Bool {
        (sql.hasPrefix("INSERT INTO audio_captures (") && sql.contains("'pending', 'raw'"))
            || (sql.hasPrefix("INSERT INTO main.audio_captures(") && sql.contains("'raw'"))
    }

    func install(_ db: OpaquePointer) throws {
        let code = sqlite3_trace_v2(db, UInt32(SQLITE_TRACE_STMT | SQLITE_TRACE_PROFILE), { kind, opaque, statement, detail in
            guard let opaque, let statement else { return 0 }
            let stmt = OpaquePointer(statement)
            guard let raw = sqlite3_sql(stmt) else { return 0 }
            let sql = String(cString: raw)
            guard let writer = sqlite3_db_handle(stmt) else { return 0 }
            let trace = Unmanaged<RawAudioCommitTrace>.fromOpaque(opaque).takeUnretainedValue()
            // Start before lock acquisition and end only on the explicit COMMIT.
            // A pending INSERT inside a transaction is not yet a visible row.
            if kind == UInt32(SQLITE_TRACE_STMT) {
                guard sql.hasPrefix("BEGIN IMMEDIATE") else { return 0 }
                guard let detail, !String(cString: detail.assumingMemoryBound(to: CChar.self)).hasPrefix("--") else { return 0 }
                trace.lock.withLock {
                    trace.started = AudioCaptureClock.nowNanos()
                    trace.inserted = nil
                }
            } else if RawAudioCommitTrace.isRawRecordingInsert(sql),
                      sqlite3_get_autocommit(writer) == 0, sqlite3_changes(writer) == 1 {
                trace.lock.withLock { trace.inserted = sqlite3_last_insert_rowid(writer) }
            } else if sql.hasPrefix("COMMIT") || sql.hasPrefix("ROLLBACK") {
                trace.lock.withLock {
                    if sql.hasPrefix("COMMIT"), sqlite3_get_autocommit(writer) == 1,
                       let began = trace.started, let id = trace.inserted {
                        trace.times[id] = .init(began: began, completed: AudioCaptureClock.nowNanos())
                    }
                    trace.started = nil
                    trace.inserted = nil
                }
            }
            return 0
        }, Unmanaged.passUnretained(self).toOpaque())
        if code != SQLITE_OK { throw DraftTestError.missingReceipt }
    }
}
