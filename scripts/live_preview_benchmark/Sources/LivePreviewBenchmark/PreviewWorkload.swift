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
    let savedExcerpts: SavedExcerptReplayReceipt?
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
    private let referencePCM: [AudioSource: Data]?
    let excerpts: WindowedExcerptReplay?
    private var lastCaptureOffer: [AudioSource: UInt64] = [:]
    private var earlySearch: [AudioSource: ExcerptSearchObservation] = [:]

    private init(root: URL, database: DatabaseManager, queries: AudioTranscriptionQueries, files: RecordedFiles,
                 input: AsyncStream<CapturedAudio>.Continuation, processing: Task<Void, Never>, initialPending: Int,
                 expectedFrames: [String: Int64], excerpts: WindowedExcerptReplay?, referencePCM: [AudioSource: Data]?) {
        self.root = root
        self.database = database
        self.queries = queries
        self.files = files
        self.input = input
        self.processing = processing
        self.initialPending = initialPending
        self.expectedFrames = expectedFrames
        self.excerpts = excerpts
        self.referencePCM = referencePCM
    }

    static func start(pcm: [Data], governor: BackgroundProcessingGovernor,
                      excerptMode: ExcerptReplayMode?) async throws -> PreviewWorkload {
        let tracks: [AudioSource] = [.microphone, .system]
        // One complete recording or one shutdown tail per source. The recorder
        // avoids writing an extra file for a carried overlap with no new input.
        guard pcm.count == tracks.count,
              pcm.allSatisfy({ !$0.isEmpty && $0.count.isMultiple(of: 2) && $0.count <= 15 * 32_000 }) else {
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
            let excerpts: WindowedExcerptReplay?
            if let excerptMode {
                guard UserDefaults.standard.bool(forKey: WindowedRecordingExcerpts.preferenceKey) else {
                    throw FixtureError.invalidInput
                }
                excerpts = try await WindowedExcerptReplay(mode: excerptMode, database: database, storageRoot: root)
            } else { excerpts = nil }
            let worker = AudioProcessingManager(transcriptionService: broken, transcriptionQueries: queries,
                audioWriter: writer, governor: governor, config: .init(maxBufferDuration: 15), onPersistedBatch: { receipt in
                    await files.add(receipt)
                })
            if let replay = excerpts {
                guard await worker.setPersistedBatchRegistration({ try await replay.media.register($0) }) else {
                    throw FixtureError.invalidInput
                }
                guard await worker.setWindowedExcerptProvider(when: {
                    replay.ledger.isEnabled && UserDefaults.standard.bool(forKey: "liveMicrophoneDraftTrialEnabled")
                }, late: { recording, pcm in replay.reserve(recording, originalPCM: pcm) },
                { recording, pcm in replay.take(recording, originalPCM: pcm) }) else { throw FixtureError.invalidInput }
            }
            let (stream, input) = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(128))
            let processing = Task {
                await worker.startProcessing(audioStream: stream)
                await files.finish()
            }
            return PreviewWorkload(root: root, database: database, queries: queries, files: files, input: input,
                                   processing: processing, initialPending: count, expectedFrames: expectedFrames, excerpts: excerpts,
                                   referencePCM: excerpts == nil ? nil : Dictionary(uniqueKeysWithValues: zip(tracks, pcm)))
        } catch {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func offer(_ packet: CapturedAudio) throws {
        if excerpts != nil { lastCaptureOffer[packet.source] = AudioCaptureClock.nowNanos() }
        guard case .enqueued = input.yield(packet) else { throw VoiceRecognitionError.droppedInput }
    }

    func finishInput() { input.finish() }

    func stopIfRequested(owner: LiveTranscriptionController) async throws {
        try await excerpts?.stopAfterDecisions(owner: owner, queries: queries)
    }

    /// Query each source independently as soon as its row contains words. An
    /// empty source gets its final read after the recording worker has joined
    /// all permitted publication. The other track cannot delay its first hit.
    func observeSavedExcerpts() async throws {
        guard let excerpts else { return }
        try await withThrowingTaskGroup(of: (AudioSource, ExcerptSearchObservation).self) { group in
            for source in [AudioSource.microphone, .system] {
                guard let offer = lastCaptureOffer[source] else { throw FixtureError.invalidInput }
                group.addTask { [files, queries] in
                    while true {
                        let (entry, finished) = await files.status(source)
                        if let entry {
                            let row = try await queries.getContextEntry(id: entry.rawBatchID)
                            if finished || row?.text.isEmpty == false {
                                return (source, try await excerpts.search(entry, queries: queries, lastCaptureOffer: offer))
                            }
                        } else if finished { throw FixtureError.incompleteRecording }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
            for try await (source, sample) in group { earlySearch[source] = sample }
        }
    }

    func finish(snapshot: LiveTranscriptionSnapshot) async throws -> PreviewWorkloadReceipt {
        finishInput()
        await processing.value
        let finalPending = try await queries.getPendingAudioSummary().pendingCountLowerBound
        let (frames, matches) = try await files.decode(referencePCM: referencePCM)
        guard frames == expectedFrames else { throw FixtureError.incompleteRecording }
        let savedExcerpts = try await excerpts?.finish(entries: await files.entries, early: earlySearch, decodedAudio: matches,
            lastCaptureOffers: lastCaptureOffer, snapshot: snapshot, queries: queries)
        let receipt = PreviewWorkloadReceipt(initialPending: initialPending, finalPending: finalPending,
                                             qualityModelLoad: "modelLoadFailed", recordedFrames: frames, savedExcerpts: savedExcerpts)
        try await excerpts?.close()
        try await database.close()
        try FileManager.default.removeItem(at: root)
        return receipt
    }

    func close() async {
        finishInput()
        await processing.value
        try? await excerpts?.close()
        try? await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    private actor RecordedFiles {
        var entries: [PersistedAudioBatchReceipt] = []
        private var joined = false
        func status(_ source: AudioSource) -> (PersistedAudioBatchReceipt?, Bool) {
            (entries.first { $0.source == source }, joined)
        }
        func finish() { joined = true }
        func add(_ receipt: PersistedAudioBatchReceipt) { entries.append(receipt) }

        func decode(referencePCM: [AudioSource: Data]?) throws -> ([String: Int64], [AudioSource: ExcerptAudioMatch]) {
            var result: [String: Int64] = [:]
            var matches: [AudioSource: ExcerptAudioMatch] = [:]
            for entry in entries {
                let file = try AVAudioFile(forReading: entry.fileURL, commonFormat: .pcmFormatInt16, interleaved: false)
                guard result[entry.source.rawValue] == nil, file.processingFormat.channelCount == 1,
                      file.processingFormat.sampleRate == 16_000, file.length > 0, file.length <= 16_000 * 15,
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(file.length)) else {
                    throw FixtureError.invalidInput
                }
                try file.read(into: buffer)
                result[entry.source.rawValue] = Int64(buffer.frameLength)
                if let referencePCM {
                    guard let channel = buffer.int16ChannelData?[0], let intended = referencePCM[entry.source],
                          let other = referencePCM[entry.source == .system ? .microphone : .system],
                          let match = ExcerptAudioMatch.compare(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)),
                                                               source: intended, other: other) else {
                        throw FixtureError.incompleteRecording
                    }
                    matches[entry.source] = match
                }
            }
            return (result, matches)
        }
    }
}
