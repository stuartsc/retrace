import App
import AVFoundation
import Database
import Foundation
import Processing
import Shared
import Storage

struct PreviewWorkloadReceipt: Encodable {
    let initialPending: Int
    let finalPending: Int
    let qualityModelLoad: String
    let recordedFrames: [String: Int64]
}

/// The pending queue, failing model, AAC writer and preview share the normal governor.
/// All file paths belong to this run. No capture device or production database is opened.
final class PreviewWorkload {
    private let root: URL
    private let database: DatabaseManager
    private let queries: AudioTranscriptionQueries
    private let files: RecordedFiles
    private let input: AsyncStream<CapturedAudio>.Continuation
    private let processing: Task<Void, Never>
    private let initialPending: Int
    private let expectedFrames: [String: Int64]

    private init(root: URL, database: DatabaseManager, queries: AudioTranscriptionQueries, files: RecordedFiles,
                 input: AsyncStream<CapturedAudio>.Continuation, processing: Task<Void, Never>, initialPending: Int,
                 expectedFrames: [String: Int64]) {
        self.root = root
        self.database = database
        self.queries = queries
        self.files = files
        self.input = input
        self.processing = processing
        self.initialPending = initialPending
        self.expectedFrames = expectedFrames
    }

    static func start(pcm: [Data], governor: BackgroundProcessingGovernor) async throws -> PreviewWorkload {
        let tracks: [AudioSource] = [.microphone, .system]
        // The fixture fits in one shutdown-tail recording per source. Longer fixtures
        // need explicit overlap accounting before decoded counts can be compared.
        guard pcm.count == tracks.count,
              pcm.allSatisfy({ !$0.isEmpty && $0.count.isMultiple(of: 2) && $0.count < 15 * 32_000 }) else {
            throw FixtureError.invalidInput
        }
        let expectedFrames = Dictionary(uniqueKeysWithValues: zip(tracks, pcm).map {
            ($0.0.rawValue, Int64($0.1.count / 2))
        })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Retrace-Authored-Replay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let database = DatabaseManager(databasePath: ":memory:")
        do {
            try await database.initialize()
            guard let connection = await database.getConnection() else { throw FixtureError.invalidInput }
            let queries = AudioTranscriptionQueries(db: connection)
            let writer = AudioSegmentWriter(storageRoot: root)
            let yesterday = Date().addingTimeInterval(-86_400)
            for (i, source) in tracks.enumerated() {
                let media = try await writer.writeFullBatch(audioData: pcm[i], timestamp: yesterday, source: source)
                for index in 0..<250 {
                    let start = yesterday.addingTimeInterval(Double(index) * 15)
                    try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(Double(pcm[i].count) / 32_000),
                        source: source, audioPath: media.filePath, audioSize: media.fileSize)
                }
            }
            let count = try await queries.getPendingAudioSummary().pendingCountLowerBound
            guard count == 500 else { throw FixtureError.invalidInput }
            let broken = WhisperCppTranscriptionService(modelPath: root.appendingPathComponent("absent-quality-model.bin").path)
            do {
                try await broken.initialize()
                throw FixtureError.invalidInput
            } catch TranscriptionError.modelLoadFailed { }
            let files = RecordedFiles()
            let worker = AudioProcessingManager(transcriptionService: broken, transcriptionQueries: queries,
                audioWriter: writer, governor: governor, config: .init(maxBufferDuration: 15), onPersistedBatch: { receipt in
                    await files.add(receipt)
                })
            let (stream, input) = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(128))
            let processing = Task { await worker.startProcessing(audioStream: stream) }
            return PreviewWorkload(root: root, database: database, queries: queries, files: files, input: input,
                                   processing: processing, initialPending: count, expectedFrames: expectedFrames)
        } catch {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func offer(_ packet: CapturedAudio) throws {
        guard case .enqueued = input.yield(packet) else { throw VoiceRecognitionError.droppedInput }
    }

    func finishInput() { input.finish() }

    func finish() async throws -> PreviewWorkloadReceipt {
        finishInput()
        await processing.value
        let finalPending = try await queries.getPendingAudioSummary().pendingCountLowerBound
        let frames = try await files.decodedFrames()
        guard frames == expectedFrames else { throw FixtureError.incompleteRecording }
        let receipt = PreviewWorkloadReceipt(initialPending: initialPending, finalPending: finalPending,
                                             qualityModelLoad: "modelLoadFailed", recordedFrames: frames)
        try await database.close()
        try FileManager.default.removeItem(at: root)
        return receipt
    }

    func close() async {
        finishInput()
        await processing.value
        try? await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    private actor RecordedFiles {
        var entries: [PersistedAudioBatchReceipt] = []
        func add(_ receipt: PersistedAudioBatchReceipt) { entries.append(receipt) }

        func decodedFrames() throws -> [String: Int64] {
            var result: [String: Int64] = [:]
            for entry in entries {
                let file = try AVAudioFile(forReading: entry.fileURL)
                guard result[entry.source.rawValue] == nil, file.processingFormat.channelCount == 1,
                      file.processingFormat.sampleRate == 16_000, file.length > 0, file.length <= 16_000 * 15,
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(file.length)) else {
                    throw FixtureError.invalidInput
                }
                try file.read(into: buffer)
                result[entry.source.rawValue] = Int64(buffer.frameLength)
            }
            return result
        }
    }
}
