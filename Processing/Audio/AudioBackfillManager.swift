import Foundation
import Shared
import Database
import Storage

/// Retroactively transcribes saved batch audio files using whisper.cpp
/// Processes batch_*.m4a files that were saved before the whisper model was available
/// Owner: PROCESSING agent
public actor AudioBackfillManager {

    private static let recentRefreshLimit = 3
    private let transcriptionService: any TranscriptionProtocol
    private let transcriptionQueries: AudioTranscriptionQueries
    private let audioWriter: AudioSegmentWriter
    private let storageRoot: URL
    private let windowedQualityReader: WindowedExcerptQualityReader?
    private var isRunning = false
    private var resumeAfterUnreadable: (milliseconds: Int64, id: Int64)?
    private var failedRecentIDs: Set<Int64> = []

    public struct BackfillResult: Sendable {
        public let attemptedCount: Int
        public let processedCount: Int
        public let silenceCount: Int
        public let keptCount: Int
        public let failedCount: Int
        public let deferredCount: Int
        public let totalSentences: Int
    }

    public init(
        transcriptionService: any TranscriptionProtocol,
        transcriptionQueries: AudioTranscriptionQueries,
        audioWriter: AudioSegmentWriter,
        storageRoot: URL,
        windowedQualityReader: WindowedExcerptQualityReader? = nil
    ) {
        self.transcriptionService = transcriptionService
        self.transcriptionQueries = transcriptionQueries
        self.audioWriter = audioWriter
        self.storageRoot = storageRoot
        self.windowedQualityReader = windowedQualityReader
    }

    /// Process all saved batch audio files that haven't been transcribed
    /// Returns a summary of what was processed
    public func processAllPendingBatches(maxBatches: Int? = nil) async -> BackfillResult {
        await processPendingBatches(maxBatches: maxBatches, recentSpeechAt: nil)
    }

    /// Refresh current drafts only. Each recording gets one reading, with
    /// enhancement left in the durable repair queue if still needed.
    public func processRecentSpeechBatches(now: Date = Date()) async -> BackfillResult {
        await processPendingBatches(maxBatches: Self.recentRefreshLimit, recentSpeechAt: now)
    }

    /// A click is permission for this exact recording only. It must never move
    /// a backlog cursor or fall back to an adjacent time, even after a race.
    package func processSelectedRecording(_ row: AudioTranscription, storeID: UUID) async -> SelectedTranscriptionResult {
        guard !isRunning, BackgroundProcessingContext.explicitRequest,
              BackgroundProcessingContext.permit != nil else { return .busy }
        isRunning = true
        defer { isRunning = false }
        do {
            try BackgroundProcessingContext.checkCancellation()
            guard let batch = try await transcriptionQueries.selectedPendingRecording(row, storeID: storeID) else {
                return .changed
            }
            switch await processSingleBatch(batch, profile: .dashboardFirstPass) {
            case .transcribed(let count): return count > 0 ? .saved : .reviewQueued
            case .retainedDraft, .queuedRepair: return .reviewQueued
            case .silence: return .noSpeechDetected
            case .unreadableVerifiedMedia: return .verificationUnavailable
            case .failed: return .failed
            case .deferred:
                try BackgroundProcessingContext.checkCancellation()
                return .changed
            }
        } catch is CancellationError { return .cancelled }
        catch { return .failed }
    }

    private func processPendingBatches(maxBatches: Int?, recentSpeechAt: Date?) async -> BackfillResult {
        guard !isRunning else {
            Log.warning("[AudioBackfill] Already running, skipping", category: .processing)
            return BackfillResult(attemptedCount: 0, processedCount: 0, silenceCount: 0,
                                  keptCount: 0, failedCount: 0, deferredCount: 1, totalSentences: 0)
        }

        let batchLimit = maxBatches.map { max($0, 0) }
        if batchLimit == 0 {
            return BackfillResult(attemptedCount: 0, processedCount: 0, silenceCount: 0,
                                  keptCount: 0, failedCount: 0, deferredCount: 0, totalSentences: 0)
        }

        isRunning = true
        defer { isRunning = false }

        var totalProcessed = 0
        var totalSilence = 0
        var totalKept = 0
        var totalFailed = 0
        var totalDeferred = 0
        var totalSentences = 0
        var attemptedBatches = 0
        var cursor = recentSpeechAt == nil ? resumeAfterUnreadable : nil
        var queryFailed = false
        var recentAttemptedIDs: [Int64] = []
        var recentFailures: [Int64] = []
        var deferredIDs: Set<Int64> = recentSpeechAt == nil ? [] : failedRecentIDs

        // Process in pages of 10 to avoid loading too many at once
        let pageSize = 10

        processingLoop: while !Task.isCancelled {
            if let batchLimit, attemptedBatches >= batchLimit { break }
            let fetchLimit = batchLimit.map { min(pageSize, max($0 - attemptedBatches, 0)) } ?? pageSize
            guard fetchLimit > 0 else { break }

            let batches: [UntranscribedBatch]
            do {
                try BackgroundProcessingContext.checkCancellation()
                if let recentSpeechAt {
                    let batch = try await transcriptionQueries.getNewestSpeechPendingBatchWithoutText(
                        now: recentSpeechAt, excluding: recentAttemptedIDs, deferring: deferredIDs)
                    batches = batch.map { [$0] } ?? []
                } else {
                    batches = try await transcriptionQueries.getUntranscribedBatches(limit: fetchLimit, after: cursor)
                }
            } catch is CancellationError {
                totalDeferred += 1
                break
            } catch {
                totalFailed += 1
                queryFailed = true
                Log.error("[AudioBackfill] Failed to query untranscribed batches", category: .processing)
                break
            }

            if batches.isEmpty {
                // Give repaired originals a turn once the rest of the day is
                // exhausted. Never repeat an ID within this button press.
                if !deferredIDs.isEmpty {
                    deferredIDs.removeAll()
                    continue
                }
                // A paced run can start after a previously unreadable original.
                // Once it reaches the end, give that older original another turn.
                if recentSpeechAt == nil, cursor != nil, attemptedBatches == 0 {
                    cursor = nil
                    resumeAfterUnreadable = nil
                    continue
                }
                break
            }

            Log.info("[AudioBackfill] Processing \(batches.count) batch(es)...", category: .processing)

            for batch in batches {
                if Task.isCancelled { break processingLoop }
                if let batchLimit, attemptedBatches >= batchLimit { break }
                attemptedBatches += 1
                if recentSpeechAt == nil { cursor = (batch.startTimeMilliseconds, batch.id) }
                else { recentAttemptedIDs.append(batch.id) }
                let result = await processSingleBatch(batch,
                    profile: recentSpeechAt == nil ? .exhaustiveRepair : .dashboardFirstPass)
                switch result {
                case .deferred:
                    totalDeferred += 1
                    break processingLoop
                case .unreadableVerifiedMedia:
                    totalFailed += 1
                    if recentSpeechAt == nil { resumeAfterUnreadable = cursor }
                    else { recentFailures.append(batch.id) }
                case .transcribed(let sentenceCount):
                    totalProcessed += 1
                    totalSentences += sentenceCount
                case .silence:
                    totalSilence += 1
                case .retainedDraft:
                    totalKept += 1
                case .queuedRepair:
                    break
                case .failed:
                    totalFailed += 1
                    if recentSpeechAt != nil { recentFailures.append(batch.id) }
                }
            }

            Log.info("[AudioBackfill] Progress: \(totalProcessed) transcribed, \(totalSilence) silence, \(totalFailed) failed, \(totalSentences) sentences", category: .processing)
        }

        Log.info("[AudioBackfill] Complete: \(totalProcessed) transcribed, \(totalSilence) silence, \(totalFailed) failed, \(totalSentences) total sentences", category: .processing)

        // A full refresh can make progress and still encounter failed rows.
        // Skip only those IDs next time. Do not skip a new arrival between
        // them, or advance on a query error, cancellation or deferral.
        if recentSpeechAt != nil, !queryFailed, !Task.isCancelled, totalDeferred == 0 {
            if recentAttemptedIDs.count == Self.recentRefreshLimit, !recentFailures.isEmpty {
                if deferredIDs.count + recentFailures.count > AudioTranscriptionQueries.recentRetryCapacity {
                    deferredIDs.removeAll()
                }
                failedRecentIDs = deferredIDs.union(recentFailures)
            } else {
                failedRecentIDs.removeAll()
            }
        }

        return BackfillResult(
            attemptedCount: attemptedBatches,
            processedCount: totalProcessed,
            silenceCount: totalSilence,
            keptCount: totalKept,
            failedCount: totalFailed,
            deferredCount: totalDeferred,
            totalSentences: totalSentences
        )
    }

    public var isCurrentlyRunning: Bool {
        return isRunning
    }

    // MARK: - Private

    private enum BatchResult {
        case deferred
        case unreadableVerifiedMedia
        case transcribed(sentenceCount: Int)
        case retainedDraft
        case queuedRepair
        case silence
        case failed
    }

    private func processSingleBatch(_ batch: UntranscribedBatch, profile: AudioTranscriptionProfile) async -> BatchResult {
        do { try BackgroundProcessingContext.checkCancellation() } catch { return .deferred }
        // 1. Resolve audio path to full URL
        let fileURL = storageRoot.appendingPathComponent(batch.audioPath)

        // 2. Decode M4A → PCM
        let decoded: AudioFileDecoder.DecodedAudio
        var verifiedMedia: UntranscribedBatch.VerifiedMedia?
        func lostSelection() -> BatchResult {
            do { try BackgroundProcessingContext.checkCancellation() } catch { return .deferred }
            if let verifiedMedia, !verifiedMedia.isCurrent() { return .unreadableVerifiedMedia }
            return .deferred
        }
        do {
            if let verified = try await WindowedExcerptQualityReader.decodeIfRegistered(
                batch, at: fileURL, using: windowedQualityReader) {
                decoded = verified.audio
                verifiedMedia = verified.media
            } else { decoded = try AudioFileDecoder.decodeToPCM(fileURL: fileURL) }
        } catch is CancellationError { return .deferred }
        catch PendingAudioCompletionError.unreadableVerifiedMedia { return .unreadableVerifiedMedia }
        catch {
            if AudioRecoveryPath.isRecording(batch.audioPath) {
                do { try BackgroundProcessingContext.checkCancellation() } catch { return .deferred }
                return .unreadableVerifiedMedia
            }
            Log.error("[AudioBackfill] Failed to decode \(batch.audioPath): \(error)", category: .processing)
            do {
                guard try await transcriptionQueries.updatePendingRawBatchOutcome(batch,
                text: batch.retainedFirstPass?.text ?? "",
                transcriptStatus: AudioTranscriptStatus.decodeFailed.rawValue,
                detectedLanguage: batch.retainedFirstPass?.language,
                audioVariant: AudioEnhancementVariant.raw.rawValue,
                qualityFlags: "decode_error",
                    cancellation: BackgroundProcessingContext.permit?.cancellation
                ) else { return .deferred }
            } catch is CancellationError { return .deferred }
            catch { return .failed }
            return .failed
        }

        // 3. Always transcribe; silence/junk is classified after the attempt.
        if let verifiedMedia, !verifiedMedia.isCurrent() { return lostSelection() }
        let decision: AudioTranscriptionDecision
        do {
            decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
                audioData: decoded.data,
                sampleRate: decoded.sampleRate,
                channels: 1,
                transcriptionService: transcriptionService,
                wordLevel: true,
                initialPrompt: nil,
                profile: profile,
                retainedFirstPass: batch.retainedFirstPass
            )
            try BackgroundProcessingContext.checkCancellation()
        } catch is CancellationError {
            return .deferred
        } catch {
            Log.error("[AudioBackfill] Transcription failed for \(batch.audioPath): \(error)", category: .processing)
            return .failed
        }
        let transcription = decision.transcription

        let overlap = FirstPassOverlap(batch, queries: transcriptionQueries)
        func retainDraftIfNeeded(_ candidate: String, confidence: Double? = nil,
                                 hasSavedTiming: Bool = false) async -> BatchResult? {
            guard decision.rejectedFirstPassRevision(of: batch, candidate: candidate, confidence: confidence,
                hasSavedTiming: hasSavedTiming, queries: transcriptionQueries, overlap: overlap) != nil else { return nil }
            do {
                guard try await preserveFirstPassDraft(batch, queries: transcriptionQueries, media: verifiedMedia) else {
                    return lostSelection()
                }
                return .retainedDraft
            } catch is CancellationError { return .deferred }
            catch { return .failed }
        }

        if profile == .dashboardFirstPass, batch.windowedExcerpt == nil,
           AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(decision) {
            if let retained = await retainDraftIfNeeded(transcription.text) { return retained }
            do {
                guard try await transcriptionQueries.updatePendingRawBatchOutcome(batch,
                    text: transcription.text, transcriptStatus: "needs_repair", detectedLanguage: transcription.language,
                    audioVariant: decision.audioVariant.rawValue,
                    qualityFlags: Self.qualityFlags(decision, appending: [AudioPreparationMetadata.firstPassRepairPending]),
                    cancellation: BackgroundProcessingContext.permit?.cancellation, verifiedExcerptMedia: verifiedMedia
                ) else { return lostSelection() }
            } catch is CancellationError { return .deferred }
            catch { return .failed }
            if TranscriptDisplayText.spokenWords(transcription.text) != nil, decision.status != .probableJunk {
                NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
                return .transcribed(sentenceCount: 0)
            }
            return .queuedRepair
        }

        guard decision.shouldStoreText else {
            if let retained = await retainDraftIfNeeded("") { return retained }
            do {
                guard try await transcriptionQueries.updatePendingRawBatchOutcome(batch,
                text: "",
                transcriptStatus: decision.status.rawValue,
                detectedLanguage: transcription.language,
                audioVariant: decision.audioVariant.rawValue,
                qualityFlags: Self.qualityFlags(decision),
                    cancellation: BackgroundProcessingContext.permit?.cancellation, verifiedExcerptMedia: verifiedMedia
                ) else { return lostSelection() }
            } catch is CancellationError { return .deferred }
            catch { return .failed }
            return .silence
        }

        // 5. Segment into sentences
        let sentences = SentenceSegmenter.segment(
            words: transcription.words,
            fullText: transcription.text,
            fallbackDuration: decoded.duration,
            wordTimingCoverage: transcription.wordTimingCoverage
        )

        guard !sentences.isEmpty else {
            if let retained = await retainDraftIfNeeded(transcription.text) { return retained }
            do {
                guard try await transcriptionQueries.updatePendingRawBatchOutcome(batch,
                text: transcription.text,
                transcriptStatus: decision.status.rawValue,
                detectedLanguage: transcription.language,
                audioVariant: decision.audioVariant.rawValue,
                qualityFlags: Self.qualityFlags(decision, appending: ["empty_sentences"]),
                    cancellation: BackgroundProcessingContext.permit?.cancellation, verifiedExcerptMedia: verifiedMedia
                ) else { return lostSelection() }
            } catch is CancellationError { return .deferred }
            catch { return .failed }
            return .silence
        }

        if let retained = await retainDraftIfNeeded(sentences.map(\.text).joined(separator: " "),
            confidence: firstPassRevisionConfidence(sentences),
            hasSavedTiming: sentences.allSatisfy { !$0.words.isEmpty }) { return retained }

        // Keep sentence timing in SQLite while retaining one canonical batch file.
        let transcriptAudioPath = AudioStoragePolicy.canonicalTranscriptPath(
            batchAudioPath: batch.audioPath
        )

        // 7. Insert sentence records with audio paths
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
                startTime: batch.startTime.addingTimeInterval(sentence.startTime),
                endTime: batch.startTime.addingTimeInterval(sentence.endTime),
                source: batch.source,
                confidence: sentence.confidence,
                words: sentence.words,
                audioPath: transcriptAudioPath,
                transcriptionPass: 1,
                batchAudioPath: batch.audioPath,
                transcriptStatus: decision.status.rawValue,
                detectedLanguage: transcription.language,
                audioVariant: decision.audioVariant.rawValue,
                qualityFlags: Self.qualityFlags(decision)
            ))
        }

        guard !transcriptionsBatch.isEmpty else {
            do {
                guard try await transcriptionQueries.updatePendingRawBatchOutcome(batch,
                text: transcription.text,
                transcriptStatus: decision.status.rawValue,
                detectedLanguage: transcription.language,
                audioVariant: decision.audioVariant.rawValue,
                qualityFlags: Self.qualityFlags(decision, appending: ["empty_transcription_batch"]),
                    cancellation: BackgroundProcessingContext.permit?.cancellation, verifiedExcerptMedia: verifiedMedia
                ) else { return lostSelection() }
            } catch is CancellationError { return .deferred }
            catch { return .failed }
            return .silence
        }

        do {
            try BackgroundProcessingContext.checkCancellation()
            guard try await transcriptionQueries.completePendingRawBatch(batch, with: transcriptionsBatch,
                cancellation: BackgroundProcessingContext.permit?.cancellation,
                verifiedExcerptMedia: overlap.rechecking(verifiedMedia, for: batch, queries: transcriptionQueries)
            ) else { return lostSelection() }
        } catch is CancellationError {
            return .deferred
        } catch {
            Log.error("[AudioBackfill] Failed to complete retained batch: \(error)", category: .processing)
            return .failed
        }

        if profile == .dashboardFirstPass {
            NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
        }
        Log.debug("[AudioBackfill] Transcribed batch \(batch.id): \(sentences.count) sentences status=\(decision.status.rawValue) variant=\(decision.audioVariant.rawValue) language=\(transcription.language ?? "unknown") attempts=\(decision.attempts)", category: .processing)
        return .transcribed(sentenceCount: sentences.count)
    }

    // MARK: - Audio Analysis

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

    /// Detect whisper hallucinations: repetitive phrases, common filler, and generic whisper noise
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
        if words.count <= 2 {
            return true
        }

        guard words.count >= 4 else { return false }

        for phraseLen in 2...min(4, words.count / 2) {
            var phraseCounts: [String: Int] = [:]
            for i in 0...(words.count - phraseLen) {
                let phrase = words[i..<(i + phraseLen)].joined(separator: " ").lowercased()
                phraseCounts[phrase, default: 0] += 1
            }
            if let maxCount = phraseCounts.values.max(), maxCount > 3 {
                return true
            }
        }

        var wordCounts: [String: Int] = [:]
        for w in words {
            wordCounts[w.lowercased(), default: 0] += 1
        }
        if let (_, count) = wordCounts.max(by: { $0.value < $1.value }) {
            if Double(count) / Double(words.count) > 0.5 && words.count > 4 {
                return true
            }
        }

        return false
    }

    private static func qualityFlags(
        _ decision: AudioTranscriptionDecision,
        appending extraFlags: [String] = []
    ) -> String? {
        let flags = decision.qualityFlags
            + ["variant:\(decision.audioVariant.rawValue)", "language_hint:\(decision.languageHint.rawValue)", "attempts:\(decision.attempts)"]
            + extraFlags
        return flags.isEmpty ? nil : flags.joined(separator: ",")
    }
}
