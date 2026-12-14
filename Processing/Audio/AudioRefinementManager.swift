import Foundation
import Shared
import Database
import Storage

public struct AudioRefinementMediaReader: Sendable {
    private let read: @Sendable (String, AudioSource) async throws -> (AudioMediaManifest, Data)

    public init(read: @escaping @Sendable (String, AudioSource) async throws -> (AudioMediaManifest, Data)) {
        self.read = read
    }

    func decode(path: String, source: AudioSource, file: URL, version: SavedAACVersion) async throws -> AudioFileDecoder.DecodedAudio {
        try BackgroundProcessingContext.checkCancellation()
        let (manifest, bytes) = try await read(path, source)
        guard manifest.relativePath == path, manifest.source == source, manifest.sampleRate == 16_000,
              SavedAACVersion(file) == version else {
            throw AudioRefinementMediaError.changed
        }
        let audio = try AudioFileDecoder.decodeVerified(bytes, expectedFrames: manifest.frameCount)
        try BackgroundProcessingContext.checkCancellation()
        return audio
    }
}

enum AudioRefinementMediaError: Error { case changed }

enum LocalAudioRefinementDecode {
    static func comparableText(_ value: String) -> String {
        value.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    static func run(_ audio: AudioFileDecoder.DecodedAudio, service: any TranscriptionProtocol,
                    prompt: String?) async throws -> AudioTranscriptionDecision {
        try BackgroundProcessingContext.checkCancellation()
        let result = try await service.transcribeWithTimestamps(audio.data, wordLevel: true,
                                                                initialPrompt: prompt, languageHint: nil)
        try BackgroundProcessingContext.checkCancellation()
        let activity = AudioSpeechActivityPolicy.evaluate(audio.data, sampleRate: audio.sampleRate, channels: 1)
        let assessment = AudioTranscriptQualityPolicy.assess(text: result.text, language: result.language, activity: activity)
        return .init(transcription: result, status: assessment.status, audioVariant: .raw,
                     languageHint: .auto, qualityFlags: assessment.flags, attempts: 1)
    }
}

/// Refines pass-1 transcriptions using a larger whisper model with beam search
/// Processes batch audio files that already have pass-1 sentence records,
/// replacing them with higher-quality pass-2 transcriptions
/// Owner: PROCESSING agent

struct AudioRefinementSchedulingDecision: Equatable, Sendable {
    let shouldYield: Bool
    let shouldExit: Bool
    let delaySeconds: TimeInterval
}

enum AudioRefinementSchedulingPolicy {
    static func decision(
        isPass1Active: Bool,
        busyWaitDuration: TimeInterval,
        isCancelled: Bool = false
    ) -> AudioRefinementSchedulingDecision {
        if isCancelled {
            return AudioRefinementSchedulingDecision(
                shouldYield: false,
                shouldExit: true,
                delaySeconds: 0
            )
        }

        return AudioRefinementSchedulingDecision(
            shouldYield: isPass1Active,
            shouldExit: false,
            delaySeconds: isPass1Active ? busyWaitDuration : 0
        )
    }
}

/// Each pass advances through recent rows even when its newest recording cannot
/// improve. Refreshing the head periodically admits newly recorded speech.
struct AutomaticRefinementProgression {
    typealias Candidate = AudioTranscriptionQueries.AutomaticRefinementCandidate
    private var cursor: Candidate?
    private var scanTurns = 0
    private var cooldown: [String: ContinuousClock.Instant] = [:]

    var before: Candidate? { scanTurns >= 3 ? nil : cursor }

    mutating func exclusions(at now: ContinuousClock.Instant) -> [String] {
        cooldown = cooldown.filter { $0.value > now }
        return Array(cooldown.keys)
    }

    mutating func complete(_ candidate: Candidate, needsCooldown: Bool, at now: ContinuousClock.Instant = .now) {
        if before != nil || cursor == nil { cursor = candidate; scanTurns += 1 }
        else { scanTurns = 0 }
        if needsCooldown {
            if cooldown.count >= 64, let oldest = cooldown.min(by: { $0.value < $1.value }) {
                cooldown.removeValue(forKey: oldest.key)
            }
            cooldown[candidate.path] = now.advanced(by: .seconds(120))
        }
    }

    mutating func reachedEnd() {
        if before != nil { cursor = nil }
        scanTurns = 0
    }
}

public actor AudioRefinementManager {

    private let transcriptionService: any TranscriptionProtocol
    private let transcriptionQueries: AudioTranscriptionQueries
    private let audioWriter: AudioSegmentWriter
    private let storageRoot: URL
    private let mediaReader: AudioRefinementMediaReader?
    private var isRunning = false
    private var automaticProgress = AutomaticRefinementProgression()

    /// Check if pass-1 pipeline is active (set externally to yield GPU)
    private var isPass1Active: (@Sendable () async -> Bool)?

    /// Configure the pass-1 activity check callback
    public func setPass1ActiveCheck(_ check: @escaping @Sendable () async -> Bool) {
        self.isPass1Active = check
    }

    // Throttling
    private let batchesPerCycle = 5
    private let yieldDuration: TimeInterval = 10
    private let busyWaitDuration: TimeInterval = 30

    public struct RefinementResult: Sendable {
        public let attemptedCount: Int
        public let refinedCount: Int
        public let silenceCount: Int
        public let failedCount: Int
        public let totalSentences: Int
    }

    public init(
        transcriptionService: any TranscriptionProtocol,
        transcriptionQueries: AudioTranscriptionQueries,
        audioWriter: AudioSegmentWriter,
        storageRoot: URL,
        mediaReader: AudioRefinementMediaReader? = nil
    ) {
        self.transcriptionService = transcriptionService
        self.transcriptionQueries = transcriptionQueries
        self.audioWriter = audioWriter
        self.storageRoot = storageRoot
        self.mediaReader = mediaReader
    }

    /// Process all pass-1 transcriptions that can be refined
    public func processAllPendingRefinements(maxBatches: Int? = nil, recentSince: Date? = nil) async -> RefinementResult {
        guard !isRunning else {
            Log.warning("[AudioRefinement] Already running, skipping", category: .processing)
            return RefinementResult(attemptedCount: 0, refinedCount: 0, silenceCount: 0, failedCount: 0, totalSentences: 0)
        }

        let batchLimit = recentSince == nil ? maxBatches.map { max($0, 0) } : min(max(maxBatches ?? 1, 0), 1)
        if batchLimit == 0 {
            return RefinementResult(attemptedCount: 0, refinedCount: 0, silenceCount: 0, failedCount: 0, totalSentences: 0)
        }

        isRunning = true
        defer { isRunning = false }

        var totalRefined = 0
        var totalSilence = 0
        var totalFailed = 0
        var totalSentences = 0
        var batchesInCycle = 0
        var attemptedBatchPaths = Set<String>()
        var attemptedBatches = 0

        processingLoop: while !Task.isCancelled {
            if let batchLimit, attemptedBatches >= batchLimit { break }
            if recentSince == nil, await yieldToPass1IfNeeded() {
                continue
            }
            if Task.isCancelled { break }

            let batchPaths: [String]
            var automaticCandidate: AutomaticRefinementProgression.Candidate? = nil
            do {
                if let recentSince {
                    let before = automaticProgress.before
                    let excluded = automaticProgress.exclusions(at: .now)
                    guard let candidate = try await transcriptionQueries.automaticRefinementCandidate(
                        inputPass: 1, recentSince: recentSince, before: before, excluding: excluded
                    ) else {
                        automaticProgress.reachedEnd()
                        break
                    }
                    automaticCandidate = candidate
                    batchPaths = [candidate.path]
                } else {
                    let fetchLimit = batchLimit.map { min(10, max($0 - attemptedBatches, 0)) } ?? 10
                    guard fetchLimit > 0 else { break }
                    let candidates = try await transcriptionQueries.getDistinctBatchPathsForRefinement(limit: fetchLimit)
                    batchPaths = candidates.filter { !attemptedBatchPaths.contains($0) }
                }
            } catch {
                Log.error("[AudioRefinement] Failed to query refinement candidates: \(error)", category: .processing)
                break
            }

            guard !batchPaths.isEmpty else { break }

            for batchPath in batchPaths {
                if Task.isCancelled { break }
                if let batchLimit, attemptedBatches >= batchLimit { break }
                if recentSince == nil, await yieldToPass1IfNeeded() { break }
                if Task.isCancelled { break }
                attemptedBatchPaths.insert(batchPath)
                attemptedBatches += 1

                let recording: AudioTranscriptionQueries.RefinementRecording
                do {
                    guard let original = try await transcriptionQueries.recordingForRefinement(batchAudioPath: batchPath, inputPass: 1) else {
                        if let automaticCandidate, (try? BackgroundProcessingContext.checkCancellation()) != nil {
                            automaticProgress.complete(automaticCandidate, needsCooldown: true)
                        }
                        totalFailed += 1
                        continue
                    }
                    recording = original
                } catch { break processingLoop }
                let fileURL = storageRoot.appendingPathComponent(batchPath)
                let version = SavedAACVersion(fileURL)
                let mediaIsCurrent: @Sendable () -> Bool = { SavedAACVersion(fileURL) == version }
                let result = await processSingleBatch(batchPath, recording: recording, fileURL: fileURL,
                                                      fileVersion: version, automatic: recentSince != nil)
                if let automaticCandidate {
                    guard (try? BackgroundProcessingContext.checkCancellation()) != nil else { break processingLoop }
                    switch result {
                    case .deferred: break processingLoop
                    case .refined: automaticProgress.complete(automaticCandidate, needsCooldown: false)
                    default: automaticProgress.complete(automaticCandidate, needsCooldown: true)
                    }
                }
                switch result {
                case .unavailableSource:
                    totalFailed += 1
                case .deferred:
                    break processingLoop
                case .refined(let sentenceCount):
                    totalRefined += 1
                    totalSentences += sentenceCount
                case .silence(let reason):
                    totalSilence += 1
                    if automaticCandidate == nil {
                        await retireBatchCandidate(batchPath, status: .refinementSkipped, reason: reason, recording: recording, mediaIsCurrent: mediaIsCurrent)
                    }
                case .failed(let reason):
                    totalFailed += 1
                    if automaticCandidate == nil {
                        await retireBatchCandidate(batchPath, status: .refinementFailed, reason: reason, recording: recording, mediaIsCurrent: mediaIsCurrent)
                    }
                }

                batchesInCycle += 1
                if batchesInCycle >= batchesPerCycle {
                    batchesInCycle = 0
                    Log.debug("[AudioRefinement] Yielding after \(batchesPerCycle) batches (\(totalRefined) refined so far)", category: .processing)
                    try? await Task.sleep(for: .milliseconds(Int64(yieldDuration * 1_000)), clock: .continuous)
                }
            }
        }

        if attemptedBatches > 0 {
            Log.info("[AudioRefinement] Complete: \(totalRefined) refined, \(totalSilence) silence, \(totalFailed) failed, \(totalSentences) sentences", category: .processing)
        }
        return RefinementResult(
            attemptedCount: attemptedBatches,
            refinedCount: totalRefined,
            silenceCount: totalSilence,
            failedCount: totalFailed,
            totalSentences: totalSentences
        )
    }

    public var isCurrentlyRunning: Bool {
        return isRunning
    }

    // MARK: - Private

    private enum BatchResult {
        case unavailableSource
        case deferred
        case refined(sentenceCount: Int)
        case silence(reason: String)
        case failed(reason: String)
    }

    private func processSingleBatch(_ batchPath: String, recording: AudioTranscriptionQueries.RefinementRecording,
                                    fileURL: URL, fileVersion: SavedAACVersion?, automatic: Bool) async -> BatchResult {
        do { try BackgroundProcessingContext.checkCancellation() } catch { return .deferred }
        // 1. Resolve batch audio path
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            Log.warning("[AudioRefinement] Batch file missing; keeping pass-1 text for recall: \(batchPath)", category: .processing)
            return .failed(reason: "missing_file")
        }

        // 2. Decode M4A → PCM
        guard let fileVersion else { return .unavailableSource }
        let decoded: AudioFileDecoder.DecodedAudio
        do {
            if automatic {
                guard let mediaReader else { return .deferred }
                decoded = try await mediaReader.decode(path: batchPath, source: recording.source, file: fileURL, version: fileVersion)
            } else {
                decoded = try AudioFileDecoder.decodeToPCM(fileURL: fileURL)
            }
            guard SavedAACVersion(fileURL) == fileVersion else { return .unavailableSource }
        } catch is CancellationError {
            return .deferred
        } catch {
            Log.error("[AudioRefinement] Failed to decode \(batchPath): \(error)", category: .processing)
            return .failed(reason: automatic ? "unverified_refinement_media" : "decode_failed")
        }

        // 3. Get previous batch text for initial_prompt (text context only — no audio prepend,
        // which caused jumbled output because whisper got confused by audio starting mid-sentence).
        // 4. Always attempt refinement. Do not delete pass-1 unless this pass succeeds.
        let decision: AudioTranscriptionDecision
        do {
            if automatic {
                decision = try await LocalAudioRefinementDecode.run(decoded, service: transcriptionService, prompt: nil)
            } else {
                let neighbor = try? await transcriptionQueries.getNeighborBatchText(forBatchPath: batchPath)
                decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
                    audioData: decoded.data, sampleRate: decoded.sampleRate, channels: 1,
                    transcriptionService: transcriptionService, wordLevel: true, initialPrompt: neighbor?.preceding)
            }
            try BackgroundProcessingContext.checkCancellation()
        } catch is CancellationError {
            return .deferred
        } catch {
            Log.error("[AudioRefinement] Transcription failed for \(batchPath): \(error)", category: .processing)
            return .failed(reason: "transcription_failed")
        }
        let transcription = decision.transcription

        // 5. Check for empty result. Keep pass-1 for recoverability.
        guard decision.shouldStoreText else {
            return .silence(reason: "no_storable_text")
        }

        if automatic, decision.status != .transcribed ||
            LocalAudioRefinementDecode.comparableText(transcription.text) == LocalAudioRefinementDecode.comparableText(recording.inputText) {
            return .silence(reason: "no_local_improvement")
        }

        // Split only when the original recording supports every word location.
        let sentences = SentenceSegmenter.segment(
            words: transcription.words,
            fullText: transcription.text,
            fallbackDuration: decoded.duration,
            wordTimingCoverage: transcription.wordTimingCoverage
        )

        guard !sentences.isEmpty else {
            return .silence(reason: "empty_sentence_segments")
        }

        // Refinement changes text, not source audio. Reuse the raw batch.
        let transcriptAudioPath = AudioStoragePolicy.canonicalTranscriptPath(
            batchAudioPath: batchPath
        )

        // 10. Build sentence records
        var transcriptionsBatch: [(
            sessionID: String?,
            text: String,
            startTime: Date,
            endTime: Date,
            source: AudioSource,
            confidence: Double?,
            words: [TranscriptionWord],
            audioPath: String?,
            transcriptionPass: Int,
            batchAudioPath: String?,
            transcriptStatus: String,
            detectedLanguage: String?,
            audioVariant: String,
            qualityFlags: String?
        )] = []

        for sentence in sentences {
            transcriptionsBatch.append((
                sessionID: nil,
                text: sentence.text,
                startTime: recording.startTime.addingTimeInterval(sentence.startTime),
                endTime: recording.startTime.addingTimeInterval(sentence.endTime),
                source: recording.source,
                confidence: sentence.confidence,
                words: sentence.words,
                audioPath: transcriptAudioPath,
                transcriptionPass: 2,
                batchAudioPath: batchPath,
                transcriptStatus: decision.status.rawValue,
                detectedLanguage: transcription.language,
                audioVariant: decision.audioVariant.rawValue,
                qualityFlags: Self.qualityFlags(decision)
            ))
        }

        guard !transcriptionsBatch.isEmpty else {
            return .silence(reason: "empty_replacement_batch")
        }

        // 11. Atomically insert pass-2 records and remove pass-1 replacements.
        do {
            try BackgroundProcessingContext.checkCancellation()
            let inserted = try await transcriptionQueries.replacePass1RecordsForBatch(
                batchAudioPath: batchPath,
                with: transcriptionsBatch, expectedRecording: recording, mediaIsCurrent: { SavedAACVersion(fileURL) == fileVersion }
            )
            guard !inserted.isEmpty else { return .unavailableSource }
            NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
        } catch is CancellationError {
            return .deferred
        } catch {
            Log.error("[AudioRefinement] Failed to replace records for \(batchPath): \(error)", category: .processing)
            return .failed(reason: "replace_failed")
        }

        Log.debug("[AudioRefinement] Refined \(batchPath): \(transcriptionsBatch.count) sentences status=\(decision.status.rawValue) variant=\(decision.audioVariant.rawValue) language=\(transcription.language ?? "unknown") attempts=\(decision.attempts)", category: .processing)
        return .refined(sentenceCount: transcriptionsBatch.count)
    }

    private func yieldToPass1IfNeeded() async -> Bool {
        guard let isPass1Active else { return false }
        let active = await isPass1Active()
        let decision = AudioRefinementSchedulingPolicy.decision(
            isPass1Active: active,
            busyWaitDuration: busyWaitDuration,
            isCancelled: Task.isCancelled
        )
        guard !decision.shouldExit else { return false }
        guard decision.shouldYield else { return false }

        Log.debug("[AudioRefinement] Pass-1 transcription active; yielding for \(Int(decision.delaySeconds))s", category: .processing)
        do {
            try await Task.sleep(for: .milliseconds(Int64(decision.delaySeconds * 1_000)), clock: .continuous)
        } catch {
            return false
        }
        return !Task.isCancelled
    }

    private func retireBatchCandidate(
        _ batchPath: String,
        status: AudioTranscriptStatus,
        reason: String,
        recording: AudioTranscriptionQueries.RefinementRecording,
        mediaIsCurrent: @escaping @Sendable () -> Bool
    ) async {
        do {
            try BackgroundProcessingContext.checkCancellation()
            _ = try await transcriptionQueries.markBatchRefinementAttempted(
                batchAudioPath: batchPath,
                transcriptionPass: 1,
                transcriptStatus: status.rawValue,
                qualityFlag: reason, expectedRecording: recording, mediaIsCurrent: mediaIsCurrent
            )
        } catch {
            Log.error("[AudioRefinement] Failed to retire candidate \(batchPath): \(error)", category: .processing)
        }
    }

    // MARK: - Helpers

    /// Calculate RMS energy of PCM Int16 audio data
    private static func calculateRMS(_ audioData: Data) -> Double {
        let int16Count = audioData.count / 2
        guard int16Count > 0 else { return 0 }

        var sumSquares: Double = 0
        audioData.withUnsafeBytes { buffer in
            let samples = buffer.bindMemory(to: Int16.self)
            for i in 0..<int16Count {
                let normalized = Double(samples[i]) / 32768.0
                sumSquares += normalized * normalized
            }
        }
        return (sumSquares / Double(int16Count)).squareRoot()
    }

    /// Detect whisper hallucinations
    private static func isHallucination(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:"))
        let lower = trimmed.lowercased()

        let knownExact: Set<String> = [
            "thank you", "thanks", "thank", "you", "bye",
            "uh", "um", "oh", "i'm", "so", "okay", "ok"
        ]
        if knownExact.contains(lower) { return true }

        let knownSubstrings = [
            "thanks for watching", "thank you for watching",
            "please subscribe", "like and subscribe",
            "hit the like", "hit the bell",
            "subtitles by", "translated by",
            "i hope you enjoyed", "see you in the next",
            "don't forget to subscribe", "leave a comment",
            "i'll see you in the next video",
            "so i'm going to go ahead and"
        ]
        for phrase in knownSubstrings {
            if lower.contains(phrase) { return true }
        }

        let words = trimmed.split(separator: " ").map(String.init)
        if words.count <= 2 { return true }
        guard words.count >= 4 else { return false }

        for phraseLen in 2...min(4, words.count / 2) {
            var phraseCounts: [String: Int] = [:]
            for i in 0...(words.count - phraseLen) {
                let phrase = words[i..<(i + phraseLen)].joined(separator: " ").lowercased()
                phraseCounts[phrase, default: 0] += 1
            }
            if let maxCount = phraseCounts.values.max(), maxCount > 3 { return true }
        }

        var wordCounts: [String: Int] = [:]
        for w in words { wordCounts[w.lowercased(), default: 0] += 1 }
        if let (_, count) = wordCounts.max(by: { $0.value < $1.value }) {
            if Double(count) / Double(words.count) > 0.5 && words.count > 4 { return true }
        }

        return false
    }

    private static func qualityFlags(_ decision: AudioTranscriptionDecision) -> String? {
        let flags = decision.qualityFlags
            + ["variant:\(decision.audioVariant.rawValue)", "language_hint:\(decision.languageHint.rawValue)", "attempts:\(decision.attempts)"]
        return flags.isEmpty ? nil : flags.joined(separator: ",")
    }
}
