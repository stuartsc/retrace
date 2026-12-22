import AVFoundation
import CryptoKit
import Foundation
import Metal
import XCTest
@testable import App
import Database
import Processing
import Shared
import Storage

/// Opt-in, offline. The previous sentence is sometimes the same as the next one.
/// The saved recording and its opening must survive even when Whisper drops that opening.
final class LocalQualityReplayTests: XCTestCase {
    func testTurboChecksRepeatedAndUnrelatedContextWithoutLosingTheOpening() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["RETRACE_LOCAL_QUALITY_REPLAY_MODEL"] else {
            throw XCTSkip("Supply the local Whisper Turbo model for the authored quality replay")
        }
        let useMetal = env["RETRACE_LOCAL_QUALITY_REPLAY_METAL"] == "1"
        if useMetal { XCTAssertNotNil(MTLCreateSystemDefaultDevice()) }
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords")
        let reference = try String(contentsOf: fixtures.appendingPathComponent("reference.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pcm = try readPCM(fixtures.appendingPathComponent("authored.wav"))
        func model(_ gpu: Bool) -> WhisperCppTranscriptionService {
            .init(modelPath: path, samplingStrategy: .beamSearch(beamSize: 5), useGPU: gpu,
                  modelResidency: .onDemand(idleTimeout: .seconds(45)))
        }
        let service: any TranscriptionProtocol
        if useMetal { service = LocalQualityBackend(accelerator: model(true), cpu: model(false)) }
        else { service = model(false) }
        addTeardownBlock { await service.cleanup() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quality-replay-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let db = DatabaseManager(databasePath: root.appendingPathComponent("authored.sqlite").path)
        addTeardownBlock {
            try await db.close()
            try FileManager.default.removeItem(at: root)
        }
        try await db.initialize()
        let connection = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let writer = AudioSegmentWriter(storageRoot: root)
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        let store = UUID()

        for (index, scenario) in ["quality", "repeated", "unrelated"].enumerated() {
            let start = origin.addingTimeInterval(Double(index * 11))
            let output = try await writer.writeFullBatch(audioData: pcm, timestamp: start, source: .microphone)
            let path = output.filePath
            let url = root.appendingPathComponent(path)
            let bytes = try Data(contentsOf: url)
            let manifest = AudioMediaManifest(nativeStoreID: store, source: .microphone, relativePath: path,
                sha256: digest(bytes), frameCount: Int64(pcm.count / 2), sourceRanges: [])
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
            try await seed(path, start, reference.replacingOccurrences(of: "exact document", with: "document"))
            if scenario != "quality" {
                let imperfect = reference.replacingOccurrences(of: "final amount", with: "final account")
                try await seed(path, start, imperfect, pass: 2)
                if scenario == "unrelated" {
                    let prior = "audio/batch_1800000020000_microphone_context.m4a"
                    try await seed(prior, start.addingTimeInterval(-2), "These are the two options.")
                    try await seed(prior, start.addingTimeInterval(-1), "We should wait for a decision on those.")
                }
            }
            let since = start.addingTimeInterval(-0.5)
            // Optional wall-clock regression with a real model. Only the host's
            // idle/pressure readings are controlled. Do not touch live settings.
            let queueSaved = env["RETRACE_LOCAL_QUALITY_REPLAY_QUEUED"] == "1"
            let governor = BackgroundProcessingGovernor(observeSystem: false)
            let pause = BackgroundProcessingEnvironment(idleSeconds: 12)
            await governor.updateEnvironment(pause)
            let timer = ContinuousClock.now
            let permit = try await governor.acquire(.localAudioRefinement)
            XCTAssertEqual(permit.threadCount, 1)
            let saved = Task { () throws -> Duration? in
                if queueSaved {
                    let queuedAt = ContinuousClock.now
                    let next = try await governor.acquire(.freshTranscription)
                    let wait = queuedAt.duration(to: .now)
                    await governor.release(next)
                    return wait
                }
                return nil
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
            if scenario == "quality" {
                let manager = AudioRefinementManager(transcriptionService: service, transcriptionQueries: queries,
                    audioWriter: writer, storageRoot: root, mediaReader: reader)
                let result = await BackgroundProcessingContext.$permit.withValue(permit) {
                    await manager.processAllPendingRefinements(maxBatches: 1, recentSince: since)
                }
                XCTAssertEqual(result.refinedCount, 1)
            } else {
                let manager = AudioContextualRefinementManager(transcriptionService: service,
                    transcriptionQueries: queries, audioWriter: writer, storageRoot: root, mediaReader: reader)
                let result = await BackgroundProcessingContext.$permit.withValue(permit) {
                    await manager.processAllPendingRefinements(runMode: queueSaved ? .automatic : .manual, maxBatches: 1, recentSince: since)
                }
                XCTAssertEqual(result.attemptedCount, 1)
                XCTAssertEqual(result.failedCount, 0)
                XCTAssertEqual(result.refinedCount, 1)
            }
            monitor.cancel()
            _ = await monitor.result
            await governor.release(permit)
            let elapsed = timer.duration(to: .now)
            let savedWait = try await saved.value
            await governor.close()
            XCTAssertFalse(permit.cancellation.isCancelled, "Saved work interrupted a real quality review")
            let page = try await queries.getContextPage(from: start, to: start.addingTimeInterval(11))
            let rows = page.entries.filter { $0.batchAudioPath == path }.sorted { $0.startTime < $1.startTime }
            let text = rows.map(\.text).joined(separator: " ")
            let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
            let expected = reference.lowercased().split { !$0.isLetter && !$0.isNumber }
            // Standard word edit distance against an independent, fixed recording script.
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
            print("QUALITY_REPLAY scenario=\(scenario) errors=\(errors)/\(expected.count) werPct=\(100.0 * Double(errors) / Double(expected.count)) critical=\(retained)/\(critical.count) words=\(words.count) pass=\(rows.first?.transcriptionPass ?? 0) reviewElapsed=\(elapsed) savedWait=\(savedWait ?? .zero)")
            XCTAssertEqual(words, expected)
            let hits = try await queries.searchTranscriptions(query: "proposal")
            XCTAssertTrue(hits.contains { $0.batchAudioPath == path && $0.text.lowercased().contains("blue proposal") })
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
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
        XCTAssertEqual(digest(pcm), "b1295d561ac7a320eec47d9f5e5ccb58ed4e1e20f52dc3119b445f1d88952b41")
        return pcm
    }
}
