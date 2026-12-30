import AVFoundation
import CryptoKit
import Foundation
import Metal
import SQLCipher
import XCTest
@testable import App
@testable import Database
@testable import Processing
import Shared
import Storage

final class LocalQualityReplayTests: XCTestCase {
    func testRepeatedContextSkipsThirdPassAndPreservesSearchableAudio() async throws {
        let fixture = try loadFixture()
        try await withRecording(fixture, scenario: .repeated) { recording in
            let before = try await recording.visibleRows()
            let original = try XCTUnwrap(before.first)
            XCTAssertEqual(before.count, 1)
            XCTAssertEqual(original.transcriptionPass, 2)
            XCTAssertEqual(original.text, fixture.reference.replacingOccurrences(of: "final amount", with: "final account"))
            XCTAssertEqual(original.audioPath, recording.path)

            let service = UnexpectedQualityModel()
            let manager = AudioContextualRefinementManager(transcriptionService: service,
                transcriptionQueries: recording.queries, audioWriter: recording.writer,
                storageRoot: recording.root, mediaReader: recording.reader, power: { (true, false) })
            let governor = BackgroundProcessingGovernor(observeSystem: false)
            addTeardownBlock { await governor.close() }
            await governor.updateEnvironment(.init(idleSeconds: 12))
            let result = try await BackgroundProcessingContext.run(governor: governor, kind: .localAudioRefinement) {
                await manager.processAllPendingRefinements(runMode: .automatic, maxBatches: 1, recentSince: recording.since)
            }
            let calls = await service.calls
            XCTAssertEqual(calls, 0)
            XCTAssertEqual(result.attemptedCount, 0)
            XCTAssertEqual(result.skippedCount, 1)
            XCTAssertEqual(result.refinedCount, 0)
            XCTAssertEqual(result.keptCount, 0)
            XCTAssertEqual(result.failedCount, 0)
            XCTAssertEqual(result.deferredCount, 0)

            let after = try await recording.visibleRows()
            XCTAssertEqual(after, before)
            let hits = try await recording.queries.searchTranscriptions(query: "proposal")
            XCTAssertEqual(hits.filter { $0.batchAudioPath == recording.path }, before)
            XCTAssertEqual(try Data(contentsOf: recording.url), recording.bytes)
        }
    }

    /// Opt-in offline replay using the same authored audio for quality and context.
    func testTurboChecksRepeatedAndUnrelatedContextWithoutLosingTheOpening() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["RETRACE_LOCAL_QUALITY_REPLAY_MODEL"] else {
            throw XCTSkip("Supply the local Whisper Turbo model for the authored quality replay")
        }
        let useMetal = env["RETRACE_LOCAL_QUALITY_REPLAY_METAL"] == "1"
        if useMetal { XCTAssertNotNil(MTLCreateSystemDefaultDevice()) }
        let fixture = try loadFixture()
        func model(_ gpu: Bool) -> WhisperCppTranscriptionService {
            .init(modelPath: path, samplingStrategy: .beamSearch(beamSize: 5), useGPU: gpu,
                  modelResidency: .onDemand(idleTimeout: .seconds(45)))
        }
        let service: any TranscriptionProtocol
        if useMetal { service = LocalQualityBackend(accelerator: model(true), cpu: model(false)) }
        else { service = model(false) }
        addTeardownBlock { await service.cleanup() }

        let queueSaved = env["RETRACE_LOCAL_QUALITY_REPLAY_QUEUED"] == "1"
        for scenario in [Scenario.quality, .unrelated] {
            try await withRecording(fixture, scenario: scenario) { recording in
                // Keep idle and power readings controlled while the real model runs.
                let governor = BackgroundProcessingGovernor(observeSystem: false)
                addTeardownBlock { await governor.close() }
                let pause = BackgroundProcessingEnvironment(idleSeconds: 12)
                await governor.updateEnvironment(pause)
                let timer = ContinuousClock.now
                let permit = try await governor.acquire(.localAudioRefinement)
                XCTAssertEqual(permit.threadCount, 1)
                let saved = Task { () throws -> Duration? in
                    guard queueSaved else { return nil }
                    let queuedAt = ContinuousClock.now
                    let next = try await governor.acquire(.freshTranscription)
                    let wait = queuedAt.duration(to: .now)
                    await governor.release(next)
                    return wait
                }
                if queueSaved {
                    let limit = ContinuousClock.now.advanced(by: .seconds(3))
                    while await governor.snapshot().waitingCount == 0, ContinuousClock.now < limit {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    let state = await governor.snapshot()
                    XCTAssertEqual(state.waitingCount, 1)
                }
                let monitor = Task {
                    while queueSaved && !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(250))
                        await governor.updateEnvironment(pause)
                    }
                }
                if scenario == .quality {
                    let manager = AudioRefinementManager(transcriptionService: service, transcriptionQueries: recording.queries,
                        audioWriter: recording.writer, storageRoot: recording.root, mediaReader: recording.reader)
                    let result = await BackgroundProcessingContext.$permit.withValue(permit) {
                        await manager.processAllPendingRefinements(maxBatches: 1, recentSince: recording.since)
                    }
                    XCTAssertEqual(result.refinedCount, 1)
                } else {
                    let manager = AudioContextualRefinementManager(transcriptionService: service,
                        transcriptionQueries: recording.queries, audioWriter: recording.writer,
                        storageRoot: recording.root, mediaReader: recording.reader, power: { (true, false) })
                    let result = await BackgroundProcessingContext.$permit.withValue(permit) {
                        await manager.processAllPendingRefinements(runMode: queueSaved ? .automatic : .manual,
                            maxBatches: 1, recentSince: recording.since)
                    }
                    XCTAssertEqual(result.attemptedCount, 1)
                    XCTAssertEqual(result.failedCount, 0)
                    XCTAssertEqual(result.deferredCount, 0)
                    XCTAssertEqual(result.refinedCount, 1)
                }
                monitor.cancel()
                _ = await monitor.result
                await governor.release(permit)
                let elapsed = timer.duration(to: .now)
                let savedWait = try await saved.value
                XCTAssertFalse(permit.cancellation.isCancelled, "Saved work interrupted a real quality review")

                let rows = try await recording.visibleRows()
                let expectedPass = scenario == .quality ? 2 : 3
                XCTAssertFalse(rows.isEmpty)
                XCTAssertTrue(rows.allSatisfy { $0.transcriptionPass == expectedPass && $0.audioPath == recording.path })
                let words = rows.map(\.text).joined(separator: " ").lowercased().split { !$0.isLetter && !$0.isNumber }
                let expected = fixture.reference.lowercased().split { !$0.isLetter && !$0.isNumber }
                // Standard word edit distance against the fixed recording script.
                var distance = Array(0...words.count)
                for (i, token) in expected.enumerated() {
                    var current = [i + 1]
                    for (j, word) in words.enumerated() {
                        current.append(min(distance[j] + (token == word ? 0 : 1), distance[j + 1] + 1, current[j] + 1))
                    }
                    distance = current
                }
                let errors = distance[words.count]
                let critical = ["blue proposal", "do not approve the payment", "green proposal was approved", "final amount"]
                let plain = words.joined(separator: " ")
                let retained = critical.filter { plain.contains($0) }.count
                XCTAssertEqual(errors, 0)
                XCTAssertEqual(retained, critical.count)
                print("QUALITY_REPLAY scenario=\(scenario.rawValue) errors=\(errors)/\(expected.count) werPct=\(100.0 * Double(errors) / Double(expected.count)) critical=\(retained)/\(critical.count) words=\(words.count) pass=\(rows.first?.transcriptionPass ?? 0) reviewElapsed=\(elapsed) savedWait=\(savedWait ?? .zero)")
                let hits = try await recording.queries.searchTranscriptions(query: "proposal")
                XCTAssertTrue(hits.contains {
                    $0.batchAudioPath == recording.path && $0.text.lowercased().contains("blue proposal")
                })
                XCTAssertEqual(try Data(contentsOf: recording.url), recording.bytes)
            }
        }
    }

    private enum Scenario: String {
        case quality, repeated, unrelated
    }

    private struct Recording: Sendable {
        let queries: AudioTranscriptionQueries
        let writer: AudioSegmentWriter
        let root: URL
        let start: Date
        let path: String
        let bytes: Data
        let reader: AudioRefinementMediaReader

        var since: Date { start.addingTimeInterval(-0.5) }
        var url: URL { root.appendingPathComponent(path) }

        func visibleRows() async throws -> [AudioTranscription] {
            let page = try await queries.getContextPage(from: start, to: start.addingTimeInterval(11))
            return page.entries.filter { $0.batchAudioPath == path }.sorted { $0.startTime < $1.startTime }
        }
    }

    private func withRecording(_ fixture: (reference: String, pcm: Data), scenario: Scenario,
                               run: (Recording) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quality-replay-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        // Use the real schema without opening the installed library.
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(":memory:", &opened,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        defer {
            if let opened { XCTAssertEqual(sqlite3_close_v2(opened), SQLITE_OK) }
        }
        guard result == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        let db = try XCTUnwrap(opened)
        guard sqlite3_exec(db, "PRAGMA foreign_keys=ON", nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        try await MigrationRunner(db: db).runMigrations()
        let queries = AudioTranscriptionQueries(db: db)
        let writer = AudioSegmentWriter(storageRoot: root)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let output = try await writer.writeFullBatch(audioData: fixture.pcm, timestamp: start, source: .microphone)
        let path = output.filePath
        let url = root.appendingPathComponent(path)
        let bytes = try Data(contentsOf: url)
        let manifest = AudioMediaManifest(nativeStoreID: UUID(), source: .microphone, relativePath: path,
            sha256: digest(bytes), frameCount: Int64(fixture.pcm.count / 2), sourceRanges: [])
        let reader = AudioRefinementMediaReader { candidate, source in
            guard candidate == path, source == .microphone, try Data(contentsOf: url) == bytes else {
                throw CancellationError()
            }
            return (manifest, bytes)
        }
        func seed(_ file: String, _ date: Date, _ text: String, pass: Int = 1) async throws {
            _ = try await queries.insertTranscription(sessionID: nil, text: text, startTime: date,
                endTime: date.addingTimeInterval(1), source: .microphone, confidence: 0.4,
                words: [], audioPath: file, transcriptionPass: pass, batchAudioPath: file)
        }
        let firstPass = fixture.reference.replacingOccurrences(of: "exact document", with: "document")
        try await seed(path, start, firstPass)
        if scenario != .quality {
            let secondPass = fixture.reference.replacingOccurrences(of: "final amount", with: "final account")
            try await seed(path, start, secondPass, pass: 2)
        }
        switch scenario {
        case .quality:
            break
        case .repeated:
            try await seed("audio/batch_1799999989000_microphone_previous.m4a",
                           start.addingTimeInterval(-11), firstPass)
        case .unrelated:
            let prior = "audio/batch_1799999998000_microphone_context.m4a"
            try await seed(prior, start.addingTimeInterval(-2), "These are the two options.")
            try await seed(prior, start.addingTimeInterval(-1), "We should wait for a decision on those.")
        }
        try await run(Recording(queries: queries, writer: writer, root: root, start: start, path: path, bytes: bytes, reader: reader))
    }

    private func loadFixture() throws -> (reference: String, pcm: Data) {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords")
        let audio = fixtures.appendingPathComponent("authored.wav")
        let referenceData = try Data(contentsOf: fixtures.appendingPathComponent("reference.txt"))
        guard digest(try Data(contentsOf: audio)) == "271a49fc227c083978627f4ea436d4f5c155514542d9089390a6885182c3cd00",
              digest(referenceData) == "c9e4267ce37593ab46a3a7ce5e15ee3ceb95d39d7ce87a0481fe4ffadb7038ad" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let reference = try XCTUnwrap(String(data: referenceData, encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (reference, try readPCM(audio))
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func readPCM(_ url: URL) throws -> Data {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.length == 171_707, file.processingFormat.sampleRate == 16_000,
              file.processingFormat.channelCount == 1 else { throw TranscriptionError.audioFormatError }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        var pcm = Data()
        while pcm.count < Int(file.length) * 2 {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let data = buffer.int16ChannelData?[0] else {
                throw TranscriptionError.audioFormatError
            }
            pcm.append(Data(bytes: data, count: Int(buffer.frameLength) * 2))
        }
        guard digest(pcm) == "b1295d561ac7a320eec47d9f5e5ccb58ed4e1e20f52dc3119b445f1d88952b41" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return pcm
    }
}

private actor UnexpectedQualityModel: TranscriptionProtocol {
    private(set) var calls = 0

    func initialize() throws { throw unexpectedCall() }
    func cleanup() {}
    func transcribe(_ data: Data) throws -> TranscriptionResult { throw unexpectedCall() }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) throws -> DetailedTranscriptionResult {
        throw unexpectedCall()
    }

    private func unexpectedCall() -> CocoaError {
        calls += 1
        return CocoaError(.coderInvalidValue)
    }
}
