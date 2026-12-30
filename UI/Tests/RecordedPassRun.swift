import CryptoKit
import Darwin
import Database
import Foundation
import Processing
import Shared
import Storage
import XCTest

// Opt-in, public speech only. Each case is a separate recording and database.
// The model and the AAC/SQLite tests can run on different Macs. An unanswered
// request stops that case. Reproduction requires the same input and parameters.
struct RecordedPassRun: Sendable {
    private static let corpus = "eeb03b89b2e9cf708135d98e12d0f0295005ea644403a86670ca74bfca0774eb"
    private let index: Int
    private let readers: [ReplayReader]
    let pcm: Data
    let root: URL
    let earlier: String?
    let preview: Preview?

    // Even an identical waveform can have a different AAC container on
    // each run. A paired test can freeze the original file in the private
    // public-speech exchange, then replay that exact file on both builds.
    func pairedAudio(_ encoded: Data) throws -> Data {
        guard let mode = ProcessInfo.processInfo.environment["RETRACE_RECORDED_PAIRED_AAC"] else { return encoded }
        guard preview != nil else { throw ReplayError.input }
        let file = try replayDirectory().appendingPathComponent("public-\(index).m4a")
        return try Self.pairedAudio(encoded, file: file, mode: mode)
    }

    static func pairedAudio(_ encoded: Data, file: URL, mode: String) throws -> Data {
        let limit = 1_048_576
        guard !encoded.isEmpty, encoded.count <= limit, mode == "freeze" || mode == "reuse" else {
            throw ReplayError.input
        }
        let decoded = try AudioFileDecoder.decodeVerified(encoded, expectedFrames: 240_000)
        if mode == "freeze" {
            try encoded.write(to: file, options: .withoutOverwriting)
            guard try readBounded(file, limit: limit) == encoded else { throw ReplayError.input }
            return encoded
        }
        let frozen = try readBounded(file, limit: limit)
        let original = try AudioFileDecoder.decodeVerified(frozen, expectedFrames: 240_000)
        guard decoded.data == original.data else { throw ReplayError.changedRequest }
        return frozen
    }

    // A previously observed short-window answer. Replaying the save is
    // distinct from timing the recogniser or requesting a new answer.
    struct Preview: Decodable, Sendable {
        let index, samples: Int
        let text: String

        static func decode(_ bytes: Data, matching expected: String) throws -> [Self] {
            guard digest(bytes) == expected else { throw ReplayError.input }
            let rows = try JSONDecoder().decode([Self].self, from: bytes)
            guard rows.count == 24 else { throw ReplayError.input }
            for (ordinal, row) in rows.enumerated() {
                guard row.index == ordinal, (1...80_000).contains(row.samples),
                      (1...4096).contains(row.text.utf8.count),
                      row.text.trimmingCharacters(in: .whitespacesAndNewlines) == row.text,
                      !row.text.contains("\0"), row.text.rangeOfCharacter(from: .newlines) == nil
                else { throw ReplayError.input }
            }
            return rows
        }
    }

    func service(_ stage: Int) -> any TranscriptionProtocol {
        precondition((1...3).contains(stage))
        return readers[stage]
    }

    func record(_ witness: RecordedConversationWitness, aac: Data, attempts: Int,
                kept: Int, refined: Int, skipped: Int, failed: Int, deferred: Int) async throws -> Bool {
        let stage = witness.stage
        guard readers.indices.contains(stage) else { throw ReplayError.missingStage }
        if stage == 0 {
            guard let preview, preview.text.utf8.elementsEqual(witness.words.utf8) else { throw ReplayError.input }
        }
        let reader = readers[stage]
        if await reader.waiting { return false }
        let result = SavedReading(index: index, stage: stage, words: witness.words, attempts: attempts,
            kept: kept, refined: refined, skipped: skipped, failed: failed, deferred: deferred,
            aacSHA256: digest(aac), modelCalls: await reader.calls)
        try await reader.finish(result)
        return true
    }

    static func scoringWords(_ rows: [AudioTranscription]) -> String {
        rows.sorted {
            ($0.startTime, $0.endTime, $0.id) < ($1.startTime, $1.endTime, $1.id)
        }.map(\.text).joined(separator: " ")
    }

    static func forEachRecording(withPreview: Bool = false,
                                 _ body: (RecordedPassRun) async throws -> Void) async throws {
        let exchange = try replayDirectory()
        let bytes = try readBounded(exchange.appendingPathComponent("holdout.bin"), limit: 3_235_934)
        guard digest(bytes) == corpus else { throw ReplayError.input }
        let input = exchange.appendingPathComponent("previews.json")
        let pin = ProcessInfo.processInfo.environment["RETRACE_RECORDED_PREVIEW_SHA256"]
        let previews: [Preview]?
        if withPreview {
            guard let pin else { throw XCTSkip("Supply the separately pinned public preview fixture") }
            previews = try Preview.decode(readBounded(input, limit: 196_608), matching: pin)
            print("PREVIEW_INPUT clips=24 sha256=\(pin)")
        } else {
            guard pin == nil, !FileManager.default.fileExists(atPath: input.path) else {
                throw ReplayError.input
            }
            previews = nil
        }
        var cursor = 0, awaiting = 0
        var saved: [SavedReading] = []
        var answerDigests = Data()
        var pending: [Int: [ReplayRequest]] = [:]
        var previous: String?
        for index in 0..<24 {
            let frames = bytes.withUnsafeBytes {
                Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)))
            }
            if let previews, previews[index].samples != frames { throw ReplayError.input }
            cursor += 4
            // A new clip begins 400 ms into a separate 15 s recording.
            var pcm = Data(count: 12_800)
            pcm.append(bytes[cursor..<(cursor + 2 * frames)])
            cursor += 2 * frames
            pcm.append(Data(count: 480_000 - pcm.count))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("sentences-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            // Slot zero holds only the projected input. It cannot be a service.
            let readers = (0...3).map { ReplayReader(directory: exchange, index: index, stage: $0) }
            // No answer key in the prompt. Only an actual earlier first reading
            // by the same public speaker is eligible for this fixture.
            let job = Self(index: index, readers: readers, pcm: pcm, root: root,
                           earlier: index.isMultiple(of: 12) ? nil : previous, preview: previews?[index])
            try await body(job)
            previous = nil
            for reader in readers.dropFirst(withPreview ? 0 : 1) {
                if let request = await reader.pending {
                    pending[request.stage, default: []].append(request)
                    awaiting += 1
                    break
                }
                guard let row = await reader.saved else { throw ReplayError.missingStage }
                let consumed = await reader.answerDigests
                guard consumed.count == 32 * row.modelCalls else { throw ReplayError.changedRequest }
                answerDigests.append(consumed)
                saved.append(row)
                if row.stage == 1, row.kept == 1, !row.words.isEmpty { previous = row.words }
            }
        }
        guard cursor == bytes.count else { throw ReplayError.input }
        print("SAVED_REPLAY stages=\(saved.count) awaiting=\(awaiting)")
        for stage in 1...3 {
            let batch = try RequestBatch(directory: exchange, stage: stage)
            guard batch.requests == (pending[stage] ?? []) else { throw ReplayError.changedRequest }
            if !batch.requests.isEmpty {
                print("PUBLIC_REQUESTS stage=\(stage) count=\(batch.requests.count) sha256=\(batch.pin)")
            }
        }
        guard awaiting == 0 else { throw XCTSkip("Model requests exported. Replay still incomplete.") }
        // A stage can be saved only by consuming its verified Conversation witness.
        guard saved.count == (withPreview ? 96 : 72) else { throw ReplayError.missingStage }
        let resultBytes = try JSONEncoder().encode(saved)
        try publish(resultBytes, to: exchange)
        // Bind the comparison to the exact answers we decoded, in (clip, stage, call) order.
        print("PUBLIC_ANSWERS count=\(answerDigests.count / 32) sha256=\(digest(answerDigests))")
        print("CONVERSATION_PROJECTION stages=\(saved.count) sha256=\(digest(resultBytes))")
    }

    private static func publish(_ bytes: Data, to directory: URL) throws {
        let files = FileManager.default
        let staging = directory.appendingPathComponent("results-\(UUID())", isDirectory: true)
        let staged = staging.appendingPathComponent("results.json")
        let result = directory.appendingPathComponent("results.json")
        do {
            try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: staging) }
            try bytes.write(to: staged, options: .withoutOverwriting)
            // Linking the closed file atomically publishes it and refuses an existing destination.
            guard Darwin.link(staged.path, result.path) == 0 else { throw ReplayError.publication }
        } catch {
            throw ReplayError.publication
        }
    }
}

private struct SavedReading: Encodable, Sendable {
    let index, stage: Int
    let words: String
    let attempts, kept, refined, skipped, failed, deferred: Int
    let aacSHA256: String
    let modelCalls: Int
}

private enum ReplayError: Error { case input, model, missingStage, changedRequest, unexpectedCall, publication }

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func readBounded(_ file: URL, limit: Int) throws -> Data {
    let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
    guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
          let size = attributes.fileSize, size > 0, size <= limit else { throw ReplayError.input }
    let data = try Data(contentsOf: file)
    guard data.count == size else { throw ReplayError.input }
    return data
}

private func replayDirectory() throws -> URL {
    let env = ProcessInfo.processInfo.environment
    guard let path = env["RETRACE_RECORDED_PASS_DIR"] else { throw XCTSkip("Supply the private public-speech scratch folder") }
    let dir = URL(fileURLWithPath: path, isDirectory: true)
    let metadata = try FileManager.default.attributesOfItem(atPath: dir.path)
    guard path.hasPrefix("/"), metadata[.type] as? FileAttributeType == .typeDirectory,
          (metadata[.posixPermissions] as? NSNumber)?.intValue == 0o700,
          (metadata[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
          env["RETRACE_TEST_DISABLE_FILE_LOGGING"] == "1" else { throw ReplayError.input }
    return dir
}

private struct ReplayRequest: Codable, Equatable, Sendable {
    let index, stage, number: Int
    let input: String
    let wordLevel: Bool
    let prompt, languageHint: String?
}

/// Pass this digest directly from the trusted fixture runner to the model Mac,
/// independently of the files. Bind the prompt, options and exact audio before inference.
private struct RequestBatch {
    let requests: [ReplayRequest]
    let pin: String

    init(directory: URL, stage: Int) throws {
        var plans: [ReplayRequest] = []
        var receipt = Data()
        for index in 0..<24 {
            for number in 0..<4 {
                let prefix = "\(index)-\(stage)-\(number)"
                let plan = directory.appendingPathComponent(prefix + ".request")
                let file = directory.appendingPathComponent(prefix + ".answer")
                guard FileManager.default.fileExists(atPath: plan.path) else { break }
                if FileManager.default.fileExists(atPath: file.path) { continue }
                let bytes = try readBounded(plan, limit: 16_384)
                let request = try JSONDecoder().decode(ReplayRequest.self, from: bytes)
                guard request.index == index, request.stage == stage, request.number == number,
                      request.input.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                      request.input.utf8.count == 64 else { throw ReplayError.input }
                plans.append(request)
                receipt.append(contentsOf: SHA256.hash(data: bytes))
                break
            }
        }
        self.requests = plans
        self.pin = digest(receipt)
    }
}

private struct ReplayAnswer: Codable {
    struct Word: Codable { let text: String; let start, end: Double; let confidence: Double? }
    let request: ReplayRequest
    let modelSHA256: String
    let text: String
    let words: [Word]
    let language: String?
    let duration: Double?
    let coverage: String
}

private func requiredModel(_ stage: Int) -> String {
    stage == 1 ? "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
               : "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"
}

func verifyPublicSpeechModel(_ url: URL, stage: Int) throws {
    let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
    guard properties.isRegularFile == true, properties.isSymbolicLink == false,
          let size = properties.fileSize, (1...2_000_000_000).contains(size) else { throw ReplayError.model }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var hash = SHA256()
    while let block = try file.read(upToCount: 1_048_576), !block.isEmpty { hash.update(data: block) }
    let pin = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard pin == requiredModel(stage) else { throw ReplayError.model }
}

private actor ReplayReader: TranscriptionProtocol {
    let directory: URL
    let index, stage: Int
    private(set) var pending: ReplayRequest?
    var waiting: Bool { pending != nil }
    private(set) var calls = 0
    private(set) var answerDigests = Data()
    private(set) var saved: SavedReading?
    private var failure = false

    init(directory: URL, index: Int, stage: Int) {
        self.directory = directory
        self.index = index
        self.stage = stage
    }

    func initialize() {}
    func cleanup() {}
    func finish(_ reading: SavedReading) throws {
        guard !failure, saved == nil else { throw ReplayError.changedRequest }
        saved = reading
    }
    func transcribe(_ data: Data) throws -> TranscriptionResult {
        failure = true
        throw ReplayError.unexpectedCall
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) throws -> DetailedTranscriptionResult {
        try transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?,
                                  languageHint: String?) throws -> DetailedTranscriptionResult {
        if waiting { throw CancellationError() }
        failure = true
        guard calls < 4, data.count == 480_000 else { throw ReplayError.unexpectedCall }
        let request = ReplayRequest(index: index, stage: stage, number: calls, input: digest(data),
                                    wordLevel: wordLevel, prompt: initialPrompt, languageHint: languageHint)
        let prefix = "\(index)-\(stage)-\(calls)"
        let plan = directory.appendingPathComponent(prefix + ".request")
        let file = directory.appendingPathComponent(prefix + ".answer")
        let pcm = directory.appendingPathComponent(request.input + ".pcm")
        if !FileManager.default.fileExists(atPath: pcm.path) {
            try data.write(to: pcm, options: .withoutOverwriting)
        }
        if !FileManager.default.fileExists(atPath: plan.path) {
            try JSONEncoder().encode(request).write(to: plan, options: .withoutOverwriting)
        }
        guard try readBounded(pcm, limit: 480_000) == data,
              try JSONDecoder().decode(ReplayRequest.self, from: readBounded(plan, limit: 16_384)) == request
        else { throw ReplayError.changedRequest }
        guard FileManager.default.fileExists(atPath: file.path) else {
            pending = request
            throw CancellationError()
        }
        let bytes = try readBounded(file, limit: 131_072)
        let answer = try JSONDecoder().decode(ReplayAnswer.self, from: bytes)
        guard answer.request == request, answer.modelSHA256 == requiredModel(stage),
              let coverage = TranscriptionWordTimingCoverage(rawValue: answer.coverage) else {
            throw ReplayError.changedRequest
        }
        answerDigests.append(contentsOf: SHA256.hash(data: bytes))
        calls += 1
        failure = false
        return .init(text: answer.text, words: answer.words.map {
            .init(word: $0.text, start: $0.start, end: $0.end, confidence: $0.confidence)
        }, language: answer.language, duration: answer.duration, wordTimingCoverage: coverage,
           whisperArchitecture: stage == 1 ? .small : .largeV3Turbo)
    }
}

final class RecordedModelReplayTests: XCTestCase {
    func testMeasuredPublicReadings() async throws {
        let directory = try replayDirectory()
        let env = ProcessInfo.processInfo.environment
        guard let stageText = env["RETRACE_RECORDED_PASS_STAGE"], let stage = Int(stageText), (1...3).contains(stage),
              let model = env["RETRACE_RECORDED_PASS_MODEL"] else {
            throw XCTSkip("Select a local public-speech replay stage and its model")
        }
        let batch = try RequestBatch(directory: directory, stage: stage)
        guard !batch.requests.isEmpty else { throw XCTSkip("No new requests for this stage") }
        guard batch.pin == env["RETRACE_RECORDED_REQUEST_SHA256"] else { throw ReplayError.changedRequest }
        let modelURL = URL(fileURLWithPath: model)
        try verifyPublicSpeechModel(modelURL, stage: stage)
        let pin = requiredModel(stage)
        let service = stage == 1
            ? WhisperCppTranscriptionService(modelPath: model, useGPU: false)
            : WhisperCppTranscriptionService(modelPath: model, samplingStrategy: .beamSearch(beamSize: 5), useGPU: false)
        addTeardownBlock { await service.cleanup() }
        try await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
            var count = 0
            for request in batch.requests {
                let prefix = "\(request.index)-\(stage)-\(request.number)"
                let file = directory.appendingPathComponent(prefix + ".answer")
                let pcm = try readBounded(directory.appendingPathComponent(request.input + ".pcm"), limit: 480_000)
                guard pcm.count == 480_000, digest(pcm) == request.input else { throw ReplayError.input }
                if count == 0 { try await service.initialize() }
                let result = try await service.transcribeWithTimestamps(pcm, wordLevel: request.wordLevel,
                    initialPrompt: request.prompt, languageHint: request.languageHint)
                guard result.whisperArchitecture == (stage == 1 ? .small : .largeV3Turbo) else { throw ReplayError.model }
                let answer = ReplayAnswer(request: request, modelSHA256: pin, text: result.text,
                    words: result.words.map { .init(text: $0.word, start: $0.start, end: $0.end, confidence: $0.confidence) },
                    language: result.language, duration: result.duration, coverage: result.wordTimingCoverage.rawValue)
                try JSONEncoder().encode(answer).write(to: file, options: .withoutOverwriting)
                count += 1
            }
            guard count == batch.requests.count else { throw ReplayError.missingStage }
            print("MEASURED_PUBLIC_SPEECH stage=\(stage) readings=\(count)")
        }
    }
}
