import Foundation
import CryptoKit
import Darwin
import Shared
import Database
import Storage

enum PendingAudioCompletionError: Error { case staleRow, modelUnavailable, unreadableVerifiedMedia(Int64) }

public protocol PendingAudioQueueReading: Sendable {
    func automaticPendingRawBatchMatches(_ batch: UntranscribedBatch, isRepair: Bool) async throws -> Bool
    func pendingRawBatchMatches(_ batch: UntranscribedBatch) async throws -> Bool
    func getRetainedFirstPassEntry(id: Int64) async throws -> AudioTranscription?
    func selectPendingAudio(_ selection: AudioTranscriptionQueries.PendingAudioSelection) async throws -> UntranscribedBatch?
    func getPendingAudioSummary(limit: Int) async throws -> AudioPreparationStatus
}

extension AudioTranscriptionQueries: PendingAudioQueueReading {}

/// Recheck the same regular file at SQLite commit after decoding and hashing its
/// bytes. A changed inode, length or nanosecond change time invalidates the read.
package struct SavedAACVersion: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let changedSeconds: Int
    let changedNanos: Int

    package init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

/// Only a running, opted-in local owner may stage a handoff while warming.
public enum StandaloneExcerptReviewAvailability: Sendable {
    case unavailable, warming, ready
}

extension UntranscribedBatch {
    var requiresRegisteredFirstPassMedia: Bool {
        windowedExcerpt != nil || requiresVerifiedRecoveryMedia || requiresVerifiedRecoveryPCM
    }
}

/// Read registered media for a pending recording, a tagged excerpt or a
/// privacy replacement. The App supplies bytes checked against its durable digest.
public struct WindowedExcerptQualityReader: Sendable {
    public typealias Read = @Sendable (UntranscribedBatch) async throws -> (manifest: AudioMediaManifest, bytes: Data)
    private let read: Read
    private let registeredOriginal: (@Sendable (String) async throws -> Bool)?
    private let privacyPermit: @Sendable () throws -> NativeMutationFence?
    let agreement: ExcerptReadingAgreement?

    public init(agreement: ExcerptReadingAgreement? = nil,
                privacyPermit: @escaping @Sendable () throws -> NativeMutationFence? = { nil },
                registeredOriginal: (@Sendable (String) async throws -> Bool)? = nil,
                read: @escaping Read) {
        self.registeredOriginal = registeredOriginal
        self.agreement = agreement
        self.privacyPermit = privacyPermit
        self.read = read
    }

    /// Capture the existing privacy generation before suspending for a save.
    /// Refusal suppresses comparison only. Recording never depends on a grant.
    fileprivate func originalPermit() -> NativeMutationFence? {
        guard agreement != nil else { return nil }
        return try? privacyPermit()
    }

    /// An AAC can be registered before any words arrive. A lookup failure is
    /// distinct from a confirmed legacy recording with no registration.
    func shouldVerify(_ batch: UntranscribedBatch) async throws -> Bool {
        if batch.requiresRegisteredFirstPassMedia || batch.selectedPendingRow != nil
                || RegisteredAACPath.requiresManifest(batch.audioPath) { return true }
        guard AudioRecoveryPath.isRecording(batch.audioPath) || batch.audioPath.hasSuffix(".m4a"),
              let registeredOriginal else { return false }
        try BackgroundProcessingContext.checkCancellation()
        return try await registeredOriginal(batch.audioPath)
    }

    /// Only a successful negative lookup may take the legacy decoder path.
    /// Both queues must retry catalogue outages and changed originals without
    /// marking the recording as corrupt or replacing its existing words.
    static func decodeIfRegistered(_ batch: UntranscribedBatch, at url: URL?,
                                   using reader: Self?) async throws
        -> (audio: AudioFileDecoder.DecodedAudio, media: UntranscribedBatch.VerifiedMedia)? {
        do {
            let required = batch.requiresRegisteredFirstPassMedia || batch.selectedPendingRow != nil
                || RegisteredAACPath.requiresManifest(batch.audioPath)
            guard try await reader?.shouldVerify(batch) ?? required else { return nil }
            guard let reader, let url else { throw PendingAudioCompletionError.staleRow }
            return try await reader.decode(batch, at: url)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try BackgroundProcessingContext.checkCancellation()
            throw PendingAudioCompletionError.unreadableVerifiedMedia(batch.id)
        }
    }

    func decode(_ batch: UntranscribedBatch, at url: URL) async throws
        -> (audio: AudioFileDecoder.DecodedAudio, media: UntranscribedBatch.VerifiedMedia) {
        try BackgroundProcessingContext.checkCancellation()
        let isPrivacySuccessor = batch.requiresVerifiedRecoveryMedia
        let originalPCM = AudioRecoveryPath.isRecording(batch.audioPath)
        let rawAAC = !batch.requiresRegisteredFirstPassMedia && batch.audioPath.hasSuffix(".m4a")
        guard batch.requiresRegisteredFirstPassMedia || originalPCM || rawAAC, let before = SavedAACVersion(url) else {
            throw PendingAudioCompletionError.staleRow
        }
        let fence = try privacyPermit()
        if isPrivacySuccessor || originalPCM || rawAAC, fence == nil {
            throw PendingAudioCompletionError.staleRow
        }
        let (manifest, bytes) = try await read(batch)
        try BackgroundProcessingContext.checkCancellation()
        try fence?.withAdmission {}
        guard manifest.source == batch.source, manifest.relativePath.utf8.elementsEqual(batch.audioPath.utf8),
              Int64(bytes.count) == (isPrivacySuccessor ? before.size : batch.audioSize),
              SavedAACVersion(url) == before else { throw PendingAudioCompletionError.staleRow }
        let audio: AudioFileDecoder.DecodedAudio
        if isPrivacySuccessor || originalPCM {
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard manifest.sampleRate == 16_000, digest == manifest.sha256 else {
                throw PendingAudioCompletionError.staleRow
            }
            if isPrivacySuccessor {
                guard AudioPrivacySuccessorPath.generation(batch.audioPath) == manifest.id else {
                    throw PendingAudioCompletionError.staleRow
                }
                // Both origins publish the same lossless successor format.
                // The App and writer separately check its saved origin.
                audio = try AudioFileDecoder.decodeVerifiedALAC(bytes, expectedFrames: manifest.frameCount)
            } else {
                guard manifest.hasRecoveryPCMOrigin else { throw PendingAudioCompletionError.staleRow }
                audio = try AudioFileDecoder.decodeRecoveryPCM(bytes, expectedFrames: manifest.frameCount)
            }
        } else if rawAAC {
            guard manifest.sampleRate == 16_000, !manifest.hasRecoveryPCMOrigin,
                  before.size == batch.audioSize,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == manifest.sha256 else {
                throw PendingAudioCompletionError.staleRow
            }
            audio = try AudioFileDecoder.decodeOriginalAAC(bytes, expectedFrames: manifest.frameCount)
        } else {
            audio = try AudioFileDecoder.decodeVerified(bytes, expectedFrames: manifest.frameCount)
        }
        try BackgroundProcessingContext.checkCancellation()
        let media = UntranscribedBatch.VerifiedMedia(rowID: batch.id, manifest: manifest, privacyFence: fence,
            selectedRecording: batch.selectedPendingRow, isCurrent: {
                SavedAACVersion(url) == before && AudioRefinementMediaReader.accessIsCurrent(fence)
            })
        guard media.isCurrent() else { throw PendingAudioCompletionError.staleRow }
        return (audio, media)
    }
}

/// The review and the SQLite commit must agree about which adjacent
/// recordings have already published words. A change is a stale selection,
/// never a decoder failure or a reason to mark good media unreadable.
struct FirstPassOverlap: Equatable, Sendable {
    let linked: Bool
    let shared: NeighbouringSpeech?

    init(_ batch: UntranscribedBatch, queries: AudioTranscriptionQueries) {
        linked = queries.hasLinkedOpening(batch)
        shared = queries.neighbouringSpeech(for: batch)
    }

    func complete(_ batch: UntranscribedBatch, with sentences: [AudioTranscriptionQueries.TranscriptionBatchRecord],
                  media: UntranscribedBatch.VerifiedMedia?, queries: AudioTranscriptionQueries) async throws {
        let proof = rechecking(media, for: batch, queries: queries)
        guard try await queries.completePendingRawBatch(batch, with: sentences,
            cancellation: BackgroundProcessingContext.permit?.cancellation, verifiedExcerptMedia: proof) else {
            // Selection lost a race with another caption. The row and the
            // original recording are still available. Reselect normally,
            // without spending a repair retry or delaying this file.
            if batch.windowedExcerpt != nil, let media, media.isCurrent(),
               self != FirstPassOverlap(batch, queries: queries) { throw CancellationError() }
            throw PendingAudioCompletionError.staleRow
        }
    }

    func rechecking(_ media: UntranscribedBatch.VerifiedMedia?, for batch: UntranscribedBatch,
                    queries: AudioTranscriptionQueries) -> UntranscribedBatch.VerifiedMedia? {
        guard let media, batch.windowedExcerpt != nil else { return media }
        return .init(rowID: media.rowID, manifest: media.manifest, privacyFence: media.privacyFence,
                     selectedRecording: media.selectedRecording) {
            media.isCurrent() && self == FirstPassOverlap(batch, queries: queries)
        }
    }
}

extension AudioTranscriptionDecision {
    func rejectedFirstPassRevision(of batch: UntranscribedBatch, candidate: String,
                                   confidence: Double?, hasSavedTiming: Bool,
                                   queries: AudioTranscriptionQueries,
                                   overlap: FirstPassOverlap? = nil,
                                   publishedWords: [TranscriptionWord]? = nil) -> TranscriptRevisionQuality? {
        let earlier = batch.windowedExcerpt?.text ?? batch.retainedFirstPass?.text ?? ""
        let saved = earlier.trimmingCharacters(in: .whitespacesAndNewlines)
        // First observations have no reference. Record the model signal, never
        // infer an accuracy percentage or block a first save from that signal.
        if saved.isEmpty {
            if !candidate.isEmpty {
                let initial = TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: "", candidate: candidate,
                    confidence: confidence, candidateIsClean: status == .transcribed)
                Log.info("[AudioRevision] " + initial.measurement, category: .processing)
            }
            return nil
        }
        // The repair pipeline can select the original raw result again. Keep
        // its original status and follow normal completion when no words changed.
        if batch.windowedExcerpt == nil, saved == candidate.trimmingCharacters(in: .whitespacesAndNewlines) { return nil }
        let baseline = batch.windowedExcerpt == nil && Self.isStandaloneNonSpeechCue(saved) ? "" : saved
        let review: TranscriptRevisionQuality
        // A prefix can support individual words without locating the whole
        // passage. Only a publishable full alignment can settle an equivalent
        // excerpt without independent evidence from the repair path.
        let hasCompleteTiming = hasSavedTiming && transcription.wordTimingCoverage == .complete
            && TranscriptionWordTimingCoverage.comparing(transcription.text, with: transcription.words) == .complete
        if batch.windowedExcerpt?.rawAttempted == true && !hasCompleteTiming {
            review = .evaluateExcerptRepair(saved: saved, candidate: candidate, confidence: confidence,
                                            candidateIsClean: status == .transcribed)
        } else {
            review = .evaluate(stage: .firstPass, saved: baseline, candidate: candidate,
                               confidence: confidence, candidateIsClean: status == .transcribed)
        }
        // Judge the sentences we would actually publish. Segmentation can
        // retain a trimmed timed reading or discard unusable intervals.
        let published = overlap ?? FirstPassOverlap(batch, queries: queries)
        if review.accept, !hasSavedTiming, batch.windowedExcerpt != nil, published.linked,
           let hold = TranscriptRevisionQuality.holdLinkedOpening(saved: saved, candidate: candidate, confidence: confidence) {
            Log.info("[AudioRevision] \(hold.diagnostic)", category: .processing)
            return hold
        }
        let placement: DetailedTranscriptionResult
        if hasCompleteTiming, let publishedWords {
            // A verified prefix may have been removed before segmentation.
            // Never compare the trimmed sentence against the untrimmed times.
            placement = .init(text: candidate, words: publishedWords, wordTimingCoverage: .complete)
        } else {
            placement = transcription
        }
        let checked = review.checkingSharedAudio(published.shared,
            stage: .firstPass, saved: saved, candidate: candidate, reading: placement, timed: hasCompleteTiming)
        Log.info("[AudioRevision] " + checked.diagnostic, category: .processing)
        return checked.accept ? nil : checked
    }

    private static func isStandaloneNonSpeechCue(_ text: String) -> Bool {
        guard (text.first == "(" && text.last == ")") || (text.first == "[" && text.last == "]") else { return false }
        switch text.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "fire crackling", "silence", "blank audio", "blank_audio", "no audio", "no sound", "no speech",
             "background noise", "music", "applause": return true
        default: return false
        }
    }
}

func firstPassRevisionConfidence(_ sentences: [SentenceSegmenter.Sentence]) -> Double? {
    let measured = sentences.compactMap(\.confidence)
    return measured.count == sentences.count ? measured.min() : nil
}

func preserveFirstPassDraft(_ batch: UntranscribedBatch, queries: AudioTranscriptionQueries,
                            media: UntranscribedBatch.VerifiedMedia?) async throws -> Bool {
    try BackgroundProcessingContext.checkCancellation()
    let cancellation = BackgroundProcessingContext.permit?.cancellation
    let committed: Bool
    if batch.windowedExcerpt != nil {
        // An empty result for an excerpt advances to its one verified repair
        // or retains the reviewed excerpt. Keep its distinct media rules.
        committed = try await queries.updatePendingRawBatchOutcome(batch, text: "",
            transcriptStatus: AudioTranscriptStatus.needsReview.rawValue, detectedLanguage: nil,
            audioVariant: "raw", qualityFlags: nil, cancellation: cancellation, verifiedExcerptMedia: media)
    } else {
        guard let draft = batch.retainedFirstPass else { return false }
        // Do the lexical work before acquiring the writer. The transaction
        // verifies the same words and uses only the current flags and variant.
        let words = TranscriptDisplayText.spokenWords(draft.text)
        let reviewable = words.map { AudioTranscriptQualityPolicy.canReviewRetainedWords($0, flags: []) } ?? false
        // Only a first reading classified from active English speech can
        // keep a suspected stock phrase for a local check. Recheck the
        // actual marker on the current row, never on a stale repair copy.
        let needsMixedEvidence = !reviewable && draft.language == "en" && words.map {
            AudioTranscriptQualityPolicy.canReviewRetainedWords($0, flags: [AudioPreparationMetadata.speechWithCaption])
        } == true
        committed = try await queries.finishRetainedRepair(batch, cancellation: cancellation, media: media) { retained in
            var flags = retained.qualityFlags?.split(separator: ",").map(String.init) ?? []
            let marked = needsMixedEvidence && flags == [
                AudioPreparationMetadata.speechWithCaption, "variant:raw", "language_hint:en",
                "attempts:1", AudioPreparationMetadata.firstPassRepairPending
            ]
            if reviewable || marked, retained.audioVariant == "raw",
               flags.contains(AudioPreparationMetadata.firstPassRepairPending),
               !flags.contains(AudioPreparationMetadata.nativeFirstPassPending),
               !flags.contains(AudioPreparationMetadata.retainedLocalDraft),
               AudioTranscriptQualityPolicy.canReviewRetainedFlags(flags) {
                flags.append(AudioPreparationMetadata.retainedLocalDraft)
            }
            flags.removeAll { $0 == AudioPreparationMetadata.firstPassRepairPending }
            return flags.isEmpty ? nil : flags.joined(separator: ",")
        }
    }
    if committed { NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil) }
    return committed
}

/// A committed recording plus its original PCM lineage. This receipt does not
/// itself prove an AAC seek mapping; the context owner verifies the retained file.
public struct PersistedAudioBatchReceipt: Sendable {
    public let rawBatchID: Int64
    public let relativePath: String
    public let fileURL: URL
    public let fileSize: Int64
    public let frameCount: Int64
    public let sampleRate: Int
    public let channels: Int
    public let source: AudioSource
    public let startTimestamp: Date
    public let endTimestamp: Date
    public let sourceRanges: [AudioBatchSourceRange]
    public let sourceMappingIncomplete: Bool
    public let privacySampleMap: AudioPrivacySampleMap?
    public let originalZeroCoverage: OriginalZeroAudioCoverage?

    public init(rawBatchID: Int64, relativePath: String, fileURL: URL, fileSize: Int64,
                frameCount: Int64, sampleRate: Int, channels: Int, source: AudioSource,
                startTimestamp: Date, endTimestamp: Date, sourceRanges: [AudioBatchSourceRange], sourceMappingIncomplete: Bool = false,
                originalZeroCoverage: OriginalZeroAudioCoverage? = nil, privacySampleMap: AudioPrivacySampleMap? = nil) {
        self.privacySampleMap = privacySampleMap
        self.originalZeroCoverage = originalZeroCoverage
        self.rawBatchID = rawBatchID; self.relativePath = relativePath; self.fileURL = fileURL
        self.fileSize = fileSize; self.frameCount = frameCount; self.sampleRate = sampleRate
        self.channels = channels; self.source = source
        self.startTimestamp = startTimestamp; self.endTimestamp = endTimestamp; self.sourceRanges = sourceRanges
        self.sourceMappingIncomplete = sourceMappingIncomplete
    }
}

/// Canonical first-pass rows after a successful commit. Text remains verbatim; optional enrichment
/// cannot replace these rows or delay the next capture write with a network request.
public struct CommittedAudioBatchReceipt: Sendable {
    public let relativePath: String
    public let source: AudioSource
    public let records: [AudioTranscription]
    public var firstPassText: String { records.map(\.text).joined(separator: "\n") }
    public init(relativePath: String, source: AudioSource, records: [AudioTranscription]) {
        self.relativePath = relativePath; self.source = source; self.records = records
    }
}

private struct RegisteredWindowedExcerpt: Sendable {
    let excerpt: WindowedRecordingExcerpt
    let manifest: AudioMediaManifest
}

private struct AwaitingWindowedExcerpt: Sendable {
    let recording: NativeFirstPassBatch
    let manifest: AudioMediaManifest
    let version: SavedAACVersion
    let arrival: WindowedExcerptArrival
}

private extension NativeFirstPassBatch {
    func recordSave(_ outcome: NativeDraftReceipt.Save) {
        NativeDraftReceipt.save(outcome, source: source)
    }
}

private struct PersistedAudioBatch: Sendable {
    let batch: AudioBatch
    let rawBatchID: Int64?
    let savedBatchPath: String?
    let savedBatchURL: URL?
    var pendingRecord: UntranscribedBatch?
    var hasSpeechPriority = true
    var windowedExcerpt: RegisteredWindowedExcerpt?
    var awaitingWindow: AwaitingWindowedExcerpt?
    var verifiedQualityMedia: UntranscribedBatch.VerifiedMedia?

    var isSpooledToDisk: Bool {
        batch.audioData.isEmpty && savedBatchURL != nil
    }

    func spooledToDisk() -> PersistedAudioBatch {
        guard savedBatchPath != nil else { return self }
        return PersistedAudioBatch(
            batch: AudioBatch(
                audioData: Data(),
                source: batch.source,
                startTimestamp: batch.startTimestamp,
                endTimestamp: batch.endTimestamp,
                duration: batch.duration,
                sampleRate: batch.sampleRate,
                channels: batch.channels
            ),
            rawBatchID: rawBatchID,
            savedBatchPath: savedBatchPath,
            savedBatchURL: savedBatchURL,
            pendingRecord: pendingRecord,
            hasSpeechPriority: hasSpeechPriority, windowedExcerpt: windowedExcerpt, awaitingWindow: awaitingWindow
        )
    }
}

/// Coordinates audio capture → batch buffering → transcription → database storage pipeline
/// Accumulates PCM into bounded batches per source before calling whisper.cpp.
public actor AudioProcessingManager {
    public typealias PersistedBatchHandler = @Sendable (PersistedAudioBatchReceipt) async throws -> Void
    public typealias PersistedBatchRegistration = @Sendable (PersistedAudioBatchReceipt) async throws -> AudioMediaManifest?
    public typealias CommittedBatchHandler = @Sendable (CommittedAudioBatchReceipt) async throws -> Void

    private var transcriptionService: any TranscriptionProtocol
    private var transcriptionQueries: AudioTranscriptionQueries?
    private var automaticQueueReader: (any PendingAudioQueueReading)?
    private let blankStorageEnabledSince: @Sendable () -> Double
    private var audioWriter: AudioSegmentWriter?
    private var windowedQualityReader: WindowedExcerptQualityReader?
    package typealias ExcerptReviewAccess = (state: StandaloneExcerptReviewAvailability, authority: NativeMutationFence?)
    private var standaloneExcerptReviewAccess: (@Sendable (AudioMediaManifest) async -> ExcerptReviewAccess)?
    private lazy var standaloneExcerptSmallWordTimingEnabled: Bool = {
        let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
        return defaults.object(forKey: "standaloneExcerptSmallWordTimingEnabled") as? Bool ?? true
    }()
    private var isProcessing = false
    private let governor: (any BackgroundProcessingProtocol)?
    private var ingestionTask: Task<Void, Never>?
    private var acceptedCaptureWrite: Task<Void, Never>?
    private var admissionTask: Task<BackgroundProcessingPermit, Error>?
    private var mediaRetryWait: Task<Void, Error>?
    private var admissionKind: BackgroundProcessingKind?
    private var activeAutomaticPermit: BackgroundProcessingPermit?
    private var activeAutomaticKind: BackgroundProcessingKind?
    private var pendingGeneration: UInt64 = 0
    /// Attempt budget survives quiet-time revocation for this manager's lifetime. Durable
    /// rows remain the queue; a new process starts by giving current recordings a turn.
    private var consecutiveRecentAutomaticAttempts = 0
    // A quiet hint can be wrong. Give a missed recent voice a paced
    // opportunity without taking an oldest turn or a fresh-speech permit.
    private static let quietCheckSpacing = 8
    private var firstPassAttemptsSinceQuietCheck = 0
    private var preferSpeechOnOldestTurn = true
    // Three fresh turns, then a backlog turn. Half of backlog turns take
    // the oldest row including quiet recordings. Share only the other half
    // between older speech, one missed quiet check and both sides of one day.
    private static let speechBacklogOrders: [AudioTranscriptionQueries.BacklogSpeechOrder] = [
        .oldest, .missedQuiet, .oldestInPastDay, .newestBeforePastDay
    ]
    private var speechBacklogIndex = 0
    private var ordinaryReachedPreviousQuiet = false
    private var freshArrivalPending = false
    // A new saved batch can pass an owed recording once. Repeated saves
    // alone must not keep cancelling it. Real live speech and all governor
    // cancellations remain independent of this queue ordering decision.
    private enum SavedArrivalPolicy: Equatable {
        case ordinary, yieldReservation, yieldRepair(Int64), keepReservation
    }
    private var savedArrivalPolicy: SavedArrivalPolicy = .ordinary
    private var reservationOvertaken = false
    // A saved preview cannot progress to quality while its first comparison
    // is pending. Remember only one interrupted row ID, never its words or PCM.
    private var interruptedRepairID: Int64?
    private static let repairSpacing = 8
    private var firstPassAttemptsSinceRepair = 0
    public private(set) var preparationStatus: AudioPreparationStatus?
    private var nextPreparationStatusRead = ContinuousClock.now
    public private(set) var isTranscribing = false
    public private(set) var hasPersistenceFailure = false
    /// Wall time of the last canonical file and row committed by this process, per source.
    /// The capture timestamp can predate the commit when a buffer drains after a pause.
    public private(set) var recordingSaves: (dates: [AudioSource: Date], failures: Set<AudioSource>) = ([:], [])
    public private(set) var uncompressedSources: Set<AudioSource> = []
    public private(set) var recoveryRegistrationPending = false
    private var recoveryRegistrationEpoch: UInt64 = 0
    private var recoveryRetry: Task<Void, Never>?
    /// Sticky disclosure: canonical recordings survive a failed optional context registration.
    public private(set) var hasPersistedBatchCallbackFailure = false
    public typealias NativeFirstPassProvider = @Sendable (NativeFirstPassBatch) async throws -> NativeFirstPassText?
    package typealias NativeDraftProvider = @Sendable (NativeFirstPassBatch) async throws -> NativeDraftReply
    private var nativeFirstPassProvider: NativeDraftProvider?
    // Waiting for a final Apple event must never hold up the next
    // publication, an admitted transcription, or the audio writer.
    private var lateNativeTasks: [Int64: Task<Void, Never>] = [:]
    private var committingNative: Set<Int64> = []
    private var nativeWriteRevision: UInt64 = 0
    /// Snapshot already decoded windows. Never start a model or wait for a hypothesis here.
    public typealias WindowedExcerptProvider = @Sendable (NativeFirstPassBatch, Data) -> WindowedRecordingExcerpt?
    public typealias AwaitWindowedExcerpt = @Sendable (NativeFirstPassBatch, Data) -> WindowedExcerptArrival?
    private var windowedExcerptProvider: WindowedExcerptProvider?
    private var awaitWindowedExcerpt: AwaitWindowedExcerpt?
    private var latePublications: [Int64: (source: AudioSource, task: Task<Void, Never>)] = [:]
    private var publishingLate: [Int64: AsyncStream<Void>] = [:]
    /// One entry per active quiet retry, discarded on every exit. Live can
    /// publish throughout inference. Only the final compare and commit are
    /// serialised with later arrivals on that same recording.
    private struct QuietRetry {
        var publication: WindowedRecordingExcerpt?
        var finishing: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
    }
    private var quietRetries: [Int64: QuietRetry] = [:]
    private var windowedDraftsRequested: @Sendable () -> Bool = { false }
    private var pendingWindowPublications = Set<Int64>()
    private var nativeDraftsRequested: @Sendable () -> Bool = { true }
    /// Optimisation metadata only. SQLite and AAC remain the recoverable queue.
    private var nativeFirstPassBatches: [Int64: NativeFirstPassBatch] = [:]
    private var nativeFirstPassOrder: [Int64] = []
    /// Bounded, disk-backed publication attempts. They do not load Whisper or
    /// acquire an inference permit. Only one AAC decode/provider wait runs at a time.
    private var nativePublicationTasks: [Int64: Task<Void, Never>] = [:]
    private var nativePublicationTail: Task<Void, Never>?
    public typealias DeferredRepairOwner = @Sendable (Int64) async -> Bool
    private var deferredRepairOwner: DeferredRepairOwner?
    private var deferredRepairCursor: (startTimeMilliseconds: Int64, id: Int64)?
    private var recentRepairCursor: (startTimeMilliseconds: Int64, id: Int64)?
    /// Walk past the last protected repair even as new work arrives.
    private var protectedRepairCursor: (startTimeMilliseconds: Int64, id: Int64)?
    // Separate continuation for a page of newer ineligible recordings.
    private var protectedRepairHeadCursor: (startTimeMilliseconds: Int64, id: Int64)?
    private var seekProtectedRepairHead = false
    private var hasMoreRepairCandidates = false
    /// Alternates repair and overdue turns when both can start (idle window open).
    private var lastAutomaticTurnWasRepair = false
    private var lastRepairWasRecent = false
    /// In-memory only: repair row id -> failure count and next eligible time. Bounded.
    private var repairFailures: [Int64: (attempts: Int, retryAt: Date)] = [:]
    private struct MediaRetry {
        let deadline: ContinuousClock.Instant
        let verificationFailures: Int
    }
    private var mediaRetries: [Int64: MediaRetry] = [:]
    private static let verifiedMediaRetryDelays: [Duration] = [
        .seconds(5), .seconds(10), .seconds(20), .seconds(40), .seconds(80), .seconds(120),
    ]
    private var activePendingRowID: Int64?
    private var activeRepairRowID: Int64?
    private static let repairFailureBackoff: TimeInterval = 600
    private static let repairFailureSessionLimit = 3
    private static let repairFailureTableLimit = 256
    private var onPersistedBatch: PersistedBatchHandler?
    private var registerPersistedBatch: PersistedBatchRegistration?
    private var onCommittedBatch: CommittedBatchHandler?
    public private(set) var hasCommittedBatchCallbackFailure = false
    #if DEBUG
    private(set) var acceptedAudioSampleCountForTesting = 0
    var waitingToRetryMediaForTesting: Bool { mediaRetryWait != nil }
    #endif

    /// A bounded previous committed hypothesis for each independent native track.
    private var previousOverlap: [AudioSource: AudioWordOverlap] = [:]

    // Batch buffering
    private var bufferManager: AudioBufferManager

    // Live transcription queue. Ingestion must keep draining capture even when Whisper is slow.
    private var liveTranscriptionQueue: [PersistedAudioBatch] = []
    private var liveTranscriptionWorker: Task<Void, Never>?

    // Configuration
    private var config: AudioProcessingConfig

    // Statistics
    private var statistics = AudioProcessingStatistics(
        totalAudioSamplesProcessed: 0,
        totalTranscriptionsGenerated: 0,
        totalWordsTranscribed: 0,
        totalProcessingTime: 0,
        averageConfidence: 0,
        lastProcessedAt: nil
    )

    public init(
        transcriptionService: any TranscriptionProtocol,
        transcriptionQueries: AudioTranscriptionQueries? = nil,
        audioWriter: AudioSegmentWriter? = nil,
        governor: (any BackgroundProcessingProtocol)? = nil,
        config: AudioProcessingConfig = .default,
        blankStorageEnabledSince: @escaping @Sendable () -> Double = { 0 },
        automaticQueueReader: (any PendingAudioQueueReading)? = nil,
        onPersistedBatch: PersistedBatchHandler? = nil
    ) {
        self.blankStorageEnabledSince = blankStorageEnabledSince
        self.transcriptionService = transcriptionService
        self.transcriptionQueries = transcriptionQueries
        self.audioWriter = audioWriter
        self.config = config
        self.governor = governor
        self.automaticQueueReader = automaticQueueReader
        self.onPersistedBatch = onPersistedBatch
        self.bufferManager = AudioBufferManager(maxBufferDuration: config.maxBufferDuration)
    }

    /// Configure before recording starts. Active accepted writes retain their
    /// observer until its joined callback completes.
    @discardableResult
    public func setPersistedBatchHandler(_ handler: PersistedBatchHandler?) -> Bool {
        guard !isProcessing else { return false }
        onPersistedBatch = handler
        return true
    }

    /// The existing registration owner returns the immutable manifest it actually
    /// committed. Observing a raw row alone cannot authorise a saved excerpt.
    @discardableResult
    public func setPersistedBatchRegistration(_ register: PersistedBatchRegistration?) -> Bool {
        guard !isProcessing else { return false }
        registerPersistedBatch = register
        return true
    }

    public func setWindowedQualityReader(_ reader: WindowedExcerptQualityReader) {
        windowedQualityReader = reader
    }

    /// The App checks the current standalone review owner and opt-in.
    public func setStandaloneExcerptReviewAvailability(
        _ available: @escaping @Sendable (AudioMediaManifest) async -> StandaloneExcerptReviewAvailability
    ) {
        standaloneExcerptReviewAccess = { manifest in (await available(manifest), nil) }
    }

    package func setStandaloneExcerptReviewAccess(
        _ access: @escaping @Sendable (AudioMediaManifest) async -> ExcerptReviewAccess
    ) {
        standaloneExcerptReviewAccess = access
    }

    @discardableResult
    public func setCommittedBatchHandler(_ handler: CommittedBatchHandler?) -> Bool {
        guard !isProcessing else { return false }
        onCommittedBatch = handler
        return true
    }

    @discardableResult
    public func setNativeFirstPassProvider(when enabled: @escaping @Sendable () -> Bool = { true },
                                           _ provider: NativeFirstPassProvider?) -> Bool {
        guard let provider else { return setNativeDraftProvider(when: enabled, nil) }
        return setNativeDraftProvider(when: enabled) { proof in .immediate(try await provider(proof)) }
    }

    @discardableResult
    package func setNativeDraftProvider(when enabled: @escaping @Sendable () -> Bool = { true },
                                        _ provider: NativeDraftProvider?) -> Bool {
        guard !isProcessing else { return false }
        nativeFirstPassProvider = provider
        nativeDraftsRequested = enabled
        nativeFirstPassBatches.removeAll(); nativeFirstPassOrder.removeAll()
        return true
    }

    @discardableResult
    public func setWindowedExcerptProvider(when enabled: @escaping @Sendable () -> Bool = { true },
                                          late: AwaitWindowedExcerpt? = nil, _ provider: WindowedExcerptProvider?) -> Bool {
        guard !isProcessing else { return false }
        windowedExcerptProvider = provider
        awaitWindowedExcerpt = late
        windowedDraftsRequested = enabled
        return true
    }

    /// An exact, currently valid companion job may own repair. Configuration
    /// alone is not ownership. The original row remains unchanged and recoverable.
    @discardableResult
    public func setDeferredRepairOwner(_ owner: DeferredRepairOwner?) -> Bool {
        guard !isProcessing else { return false }
        deferredRepairOwner = owner
        deferredRepairCursor = nil
        recentRepairCursor = nil
        protectedRepairCursor = nil
        protectedRepairHeadCursor = nil
        seekProtectedRepairHead = false
        interruptedRepairID = nil
        hasMoreRepairCandidates = false
        return true
    }

    private func isRepairInBackoff(_ id: Int64, now: Date = Date()) -> Bool {
        if let retry = mediaRetries[id], retry.deadline > .now { return true }
        guard let failure = repairFailures[id] else { return false }
        return failure.retryAt > now
    }

    private func deferAudioRetry(_ id: Int64, delay: Duration, verificationFailures: Int = 0) {
        // Keep expired failure counts until success or eviction so recurring
        // failures progressively yield more turns to other recordings.
        if mediaRetries[id] == nil, mediaRetries.count >= Self.repairFailureTableLimit,
           let first = mediaRetries.min(by: { $0.value.deadline < $1.value.deadline })?.key {
            mediaRetries[first] = nil
        }
        mediaRetries[id] = MediaRetry(deadline: .now.advanced(by: delay), verificationFailures: verificationFailures)
    }

    private func deferVerifiedMediaRetry(_ id: Int64) {
        let delays = Self.verifiedMediaRetryDelays
        let previous = min(mediaRetries[id]?.verificationFailures ?? 0, delays.count - 1)
        deferAudioRetry(id, delay: delays[previous], verificationFailures: previous + 1)
    }

    private func deferredMedia() -> (ids: [Int64], nextRetry: ContinuousClock.Instant?) {
        let now = ContinuousClock.now
        let deferred = mediaRetries.filter { $0.value.deadline > now }
        return (Array(deferred.keys), deferred.values.map(\.deadline).min())
    }

    func noteRepairFailure(_ id: Int64, now: Date = Date()) {
        if repairFailures.count >= Self.repairFailureTableLimit, repairFailures[id] == nil {
            repairFailures = repairFailures.filter { $0.value.retryAt > now }
            if repairFailures.count >= Self.repairFailureTableLimit, let victim = repairFailures.keys.first {
                repairFailures[victim] = nil
            }
        }
        let attempts = (repairFailures[id]?.attempts ?? 0) + 1
        let retryAt = attempts >= Self.repairFailureSessionLimit
            ? Date.distantFuture : now.addingTimeInterval(Self.repairFailureBackoff)
        repairFailures[id] = (attempts, retryAt)
    }

    private static func hasSpokenDraft(_ row: UntranscribedBatch) -> Bool {
        let text = row.retainedFirstPass?.text ?? row.windowedExcerpt?.text ?? ""
        return TranscriptDisplayText.spokenWords(text) != nil
    }

    private static func qualifiesForProtectedRepair(_ row: UntranscribedBatch) -> Bool {
        hasSpokenDraft(row) || row.hasPendingFaintBlankRepair
    }

    enum RepairScan {
        case anyEligible, protectedTail, protectedHead
    }

    func nextUnownedRepair(_ reader: any PendingAudioQueueReading, recentAt now: Date? = nil,
                           scan: RepairScan = .anyEligible) async throws -> UntranscribedBatch? {
        hasMoreRepairCandidates = false
        let isRecent = now != nil
        var cursor: (startTimeMilliseconds: Int64, id: Int64)? = switch scan {
        case .anyEligible: isRecent ? recentRepairCursor : deferredRepairCursor
        case .protectedTail: protectedRepairCursor
        case .protectedHead: protectedRepairHeadCursor
        }
        func resume(at value: (startTimeMilliseconds: Int64, id: Int64)?) {
            switch scan {
            case .anyEligible:
                if isRecent { recentRepairCursor = value }
                else { deferredRepairCursor = value }
            case .protectedTail: protectedRepairCursor = value
            case .protectedHead: protectedRepairHeadCursor = value
            }
        }
        // Keep scanning past companion-owned or deferred rows across turns.
        for _ in 0..<64 {
            try BackgroundProcessingContext.checkCancellation()
            let selection = now.map { AudioTranscriptionQueries.PendingAudioSelection.recentRepair(before: cursor, now: $0) }
                ?? .oldestRepair(after: cursor)
            let candidate = try await reader.selectPendingAudio(selection)
            guard let row = candidate else {
                resume(at: nil)
                return nil
            }
            if (!isRecent || row.needsFirstPassRepair || row.windowedExcerpt?.rawAttempted == true),
               (scan == .anyEligible || Self.qualifiesForProtectedRepair(row)),
               !isRepairInBackoff(row.id), await deferredRepairOwner?(row.id) != true {
                return row
            }
            cursor = (row.startTimeMilliseconds, row.id)
        }
        resume(at: cursor)
        hasMoreRepairCandidates = true
        return nil
    }

    private func localRecentRepair(_ id: Int64, from reader: any PendingAudioQueueReading) async throws -> UntranscribedBatch? {
        guard !isRepairInBackoff(id),
              let row = try await reader.selectPendingAudio(.reservedRepair(id: id)), row.id == id,
              (0...AudioTranscriptionQueries.missedReviewWindow).contains(Date().timeIntervalSince(row.startTime)),
              row.needsFirstPassRepair || row.windowedExcerpt?.rawAttempted == true,
              await deferredRepairOwner?(id) != true else { return nil }
        return row
    }

    /// Repay a save interruption after its fresh batch gets a turn. Even if
    /// fresh rows never run out, look for a comparison after two 3:1 cycles.
    /// A paced CPU rest must never keep a fresh recording waiting behind it.
    private func owedRecentRepair(_ reader: any PendingAudioQueueReading, freshWaiting: Bool) async throws
        -> (row: UntranscribedBatch, advancesCursor: Bool)? {
        guard interruptedRepairID != nil || firstPassAttemptsSinceRepair >= Self.repairSpacing else { return nil }
        if freshWaiting {
            guard !freshArrivalPending, !lastAutomaticTurnWasRepair,
                  await governor?.isRestingPacedTranscription(.recentTranscription) != true else { return nil }
        }
        if let id = interruptedRepairID {
            if let row = try await localRecentRepair(id, from: reader), Self.hasSpokenDraft(row) {
                return (row, false)
            }
            interruptedRepairID = nil
        }
        guard firstPassAttemptsSinceRepair >= Self.repairSpacing else { return nil }
        // Revisit new repairs above the cursor every other protected turn.
        // Each lookup can scan one bounded page and the tail keeps its position.
        let scan: RepairScan = seekProtectedRepairHead ? .protectedHead : .protectedTail
        if let candidate = try await nextUnownedRepair(reader, recentAt: Date(), scan: scan) {
            return (candidate, scan == .protectedTail)
        }
        seekProtectedRepairHead = scan == .protectedTail && hasMoreRepairCandidates
        if scan == .protectedTail, !hasMoreRepairCandidates { firstPassAttemptsSinceRepair = 0 }
        return nil
    }

    /// Join accepted capture writes, pending admission and the native inference callback.
    public func stopProcessing() async {
        guard let task = ingestionTask else { return }
        task.cancel()
        for waiter in lateNativeTasks.values { waiter.cancel() }
        await task.value
    }

    // MARK: - Initialization

    /// Initialize the audio processing manager and transcription service
    public func initialize(
        transcriptionQueries: AudioTranscriptionQueries? = nil,
        audioWriter: AudioSegmentWriter? = nil,
        automaticQueueReader: (any PendingAudioQueueReading)? = nil
    ) async throws {
        if let queries = transcriptionQueries {
            self.transcriptionQueries = queries
        }
        if let writer = audioWriter {
            self.audioWriter = writer
        }
        if let automaticQueueReader {
            self.automaticQueueReader = automaticQueueReader
            deferredRepairCursor = nil
            recentRepairCursor = nil
            protectedRepairCursor = nil
            protectedRepairHeadCursor = nil
            seekProtectedRepairHead = false
            interruptedRepairID = nil
            firstPassAttemptsSinceRepair = 0
        }
        guard governor == nil else { return }
        do {
            try await transcriptionService.initialize()
        } catch {
            Log.warning("[AudioProcessingManager] Transcription service init failed (model may not be downloaded yet): \(error)", category: .processing)
        }
    }

    /// Hot-swap the transcription service (e.g., after downloading whisper model)
    public func updateTranscriptionService(_ service: any TranscriptionProtocol) {
        self.transcriptionService = service
        if isProcessing { startLiveTranscriptionWorkerIfNeeded() }
        Log.info("[AudioProcessingManager] Transcription service updated to \(type(of: service))", category: .processing)
    }

    // MARK: - Processing Pipeline

    /// Start processing audio stream with batch accumulation
    public func startProcessing(audioStream: AsyncStream<CapturedAudio>) async {
        guard !isProcessing, !Task.isCancelled else { return }
        isProcessing = true
        bufferManager = AudioBufferManager(maxBufferDuration: config.maxBufferDuration)
        previousOverlap.removeAll()
        let task = Task { await self.ingest(audioStream) }
        ingestionTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
    }

    private func ingest(_ audioStream: AsyncStream<CapturedAudio>) async {
        defer { isProcessing = false; ingestionTask = nil }
        // The recovery reader owns a separate, bounded set of inputs. A held
        // SQLite transaction must not stop consumption of fresh capture frames.
        let recovery = Task(priority: .utility) { await self.resumeInterruptedRecordings() }
        if governor != nil { startLiveTranscriptionWorkerIfNeeded() }
        if let writer = audioWriter, let queries = transcriptionQueries, registerPersistedBatch != nil {
            for recording in await writer.pendingBlankRecordings() {
                do { try await commitBlank(recording, writer: writer, queries: queries) }
                catch { Log.warning("[Audio] Verified blank recovery remains pending", category: .processing) }
            }
        }
        for await audio in audioStream {
            guard !Task.isCancelled else { break }
            let batch = await bufferManager.addSample(audio)
            #if DEBUG
            acceptedAudioSampleCountForTesting += 1
            #endif
            // Once accepted into the buffer, a completed batch belongs to the durable writer,
            // even when stop arrives during the buffer actor hop.
            if let batch { await persistAcceptedBatchJoined(batch) }
        }
        let remaining = await bufferManager.flush()
        for batch in remaining { await persistAcceptedBatchJoined(batch) }
        if Task.isCancelled { recovery.cancel() }
        await recovery.value
        if let recoveryRetry {
            recoveryRetry.cancel()
            await recoveryRetry.value
        }
        if governor != nil || Task.isCancelled {
            await cancelLiveTranscriptionQueue()
        } else {
            await waitForLiveTranscriptionQueueToDrain()
        }
    }

    private func persistAcceptedBatchJoined(_ batch: AudioBatch) async {
        // Unstructured solely to keep accepted capture writes uncancelled; always joined.
        let write = Task {
            await self.acceptBatch(batch)
            self.acceptedCaptureWrite = nil
        }
        acceptedCaptureWrite = write
        await write.value
    }

    /// Persist a completed raw batch before any model work. This keeps recall lossless
    /// even when live transcription is delayed or skipped under backpressure.
    private func acceptBatch(_ batch: AudioBatch) async {
        if let proof = batch.originalZeroCoverage, !batch.sourceMappingIncomplete, let writer = audioWriter, let queries = transcriptionQueries,
           registerPersistedBatch != nil, AudioBlankStoragePolicy.allows(batch.startTimestamp, enabledSince: blankStorageEnabledSince()) {
            do {
                if let prepared = try await writer.prepareProspectiveBlank(audio: batch.audioData, source: batch.source,
                    start: batch.startTimestamp, end: batch.endTimestamp, proof: proof, ranges: batch.sourceRanges,
                    enabledSince: blankStorageEnabledSince(), privacySampleMap: batch.privacySampleMap) {
                    // Once the file has a journalled path it must not also enter the ordinary writer.
                    do { try await commitBlank(prepared, writer: writer, queries: queries) }
                    catch { recordingSaves.failures.insert(batch.source); Log.warning("[Audio] Verified blank publication pending", category: .processing) }
                    return
                }
            } catch { Log.warning("[Audio] Unavailable blank-storage optimisation; preserving raw capture", category: .processing) }
        }
        let persistedBatch = await persistRawBatch(batch)
        if persistedBatch.pendingRecord == nil, transcriptionQueries != nil,
           let path = persistedBatch.savedBatchPath,
           AudioRecoveryPath.isRecording(path) || RegisteredAACPath.journalID(path) != nil {
            // A journal owns this recording until its exact SQLite registration
            // is known. The rowless fallback would publish it a second time.
            recoveryRegistrationEpoch &+= 1
            scheduleRecoveryRetry()
            return
        }
        scheduleNativePublication(persistedBatch)
        scheduleLateWindow(persistedBatch)
        await enqueueLiveTranscription(persistedBatch)
    }

    private func scheduleRecoveryRetry() {
        recoveryRegistrationPending = true
        guard recoveryRetry == nil, !Task.isCancelled else { return }
        recoveryRetry = Task(priority: .utility) {
            defer { self.recoveryRetry = nil }
            var delay = 5
            while self.recoveryRegistrationPending && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay), clock: .continuous) }
                catch { return }
                guard self.acceptedCaptureWrite == nil else { continue }
                await self.resumeInterruptedRecordings()
                delay = min(delay * 2, 60)
            }
        }
    }

    /// Check private receipts only. Once its registration is complete, the
    /// ordinary transcription queue owns the job even if no model is ready.
    private func resumeInterruptedRecordings() async {
        guard let writer = audioWriter, let queries = transcriptionQueries else { return }
        guard acceptedCaptureWrite == nil else {
            scheduleRecoveryRetry()
            return
        }
        let epoch = recoveryRegistrationEpoch
        var needsRetry = false
        do {
            let page = try await writer.nextRecoveryRecordings()
            needsRetry = page.incomplete
            for item in page.ready {
                guard !Task.isCancelled else { needsRetry = true; break }
                do { try await resumeRecording(item, writer: writer, queries: queries) }
                catch { needsRetry = true }
            }
            if !needsRetry {
                needsRetry = try await queries.hasOutstandingRecoveryRegistration()
            }
        } catch { needsRetry = true }
        if needsRetry || epoch != recoveryRegistrationEpoch {
            if !recoveryRegistrationPending {
                Log.warning("[Audio] Interrupted recording registration remains pending", category: .processing)
            }
            scheduleRecoveryRetry()
        } else {
            recoveryRegistrationPending = false
        }
    }

    /// Both the fresh and restarted writer require the very same audio.
    /// The catalogue may omit a fragmented clock, never substitute a different one.
    private static func matchesRecovery(_ manifest: AudioMediaManifest, _ item: RecoveryRecording) -> Bool {
        manifest.sha256 == item.sha256 && manifest.relativePath == item.relativePath &&
        manifest.source == item.source && manifest.frameCount == item.frameCount && manifest.sampleRate == 16_000 &&
        manifest.sourceRanges == item.sourceRanges && manifest.originalZeroCoverage == item.originalZeroCoverage &&
        (manifest.privacySampleMap == nil || (!item.sourceMappingIncomplete && manifest.privacySampleMap == item.privacySampleMap))
    }

    private func resumeRecording(_ item: RecoveryRecording, writer: AudioSegmentWriter,
                                 queries: AudioTranscriptionQueries) async throws {
        let mapped = !item.sourceRanges.isEmpty
        if let id = try await queries.commitRecoveryRecording(item, awaitingManifest: mapped) {
            if mapped {
                guard let registerPersistedBatch else { throw PendingAudioCompletionError.staleRow }
                let receipt = PersistedAudioBatchReceipt(rawBatchID: id, relativePath: item.relativePath,
                    fileURL: writer.storageRoot.appendingPathComponent(item.relativePath),
                    fileSize: item.bytes, frameCount: item.frameCount, sampleRate: 16_000, channels: 1,
                    source: item.source, startTimestamp: item.start, endTimestamp: item.end,
                    sourceRanges: item.sourceRanges, sourceMappingIncomplete: item.sourceMappingIncomplete,
                    originalZeroCoverage: item.originalZeroCoverage, privacySampleMap: item.privacySampleMap)
                guard let manifest = try await registerPersistedBatch(receipt),
                      Self.matchesRecovery(manifest, item) else { throw PendingAudioCompletionError.staleRow }
                try await queries.acknowledgeRecoveryManifest(item, rawID: id)
            }
            pendingGeneration &+= 1
            mediaRetryWait?.cancel()
            if governor != nil { startLiveTranscriptionWorkerIfNeeded() }
        }
        try await writer.finishRecoveryRecording(item)
    }

    private func commitBlank(_ recording: ProspectiveBlankRecording, writer: AudioSegmentWriter,
                             queries: AudioTranscriptionQueries) async throws {
        guard let registerPersistedBatch else { throw PendingAudioCompletionError.staleRow }
        let rowID = try await queries.commitProspectiveBlank(recording)
        try await writer.publishRegisteredBlank(recording)
        let proof = recording.proof
        let receipt = PersistedAudioBatchReceipt(rawBatchID: rowID, relativePath: recording.relativePath,
            fileURL: writer.storageRoot.appendingPathComponent(recording.relativePath), fileSize: recording.bytes, frameCount: proof.samples.sampleCount,
            sampleRate: proof.samples.sampleRate, channels: 1, source: proof.track, startTimestamp: recording.start, endTimestamp: recording.end,
            sourceRanges: [.init(source: proof.samples, batchStartSample: 0)], originalZeroCoverage: proof, privacySampleMap: recording.privacySampleMap)
        try await onPersistedBatch?(receipt)
        guard let manifest = try await registerPersistedBatch(receipt), manifest.sha256 == recording.sha256, manifest.originalZeroCoverage == proof else { throw PendingAudioCompletionError.staleRow }
        recordingSaves.dates[proof.track] = Date()
        recordingSaves.failures.remove(proof.track)
        uncompressedSources.remove(proof.track)
        let result = try await writer.finishProspectiveBlank(recording)
        try await queries.noteBlankRetirement(recording, receipt: result)
    }

    /// A failed registration check does not establish that the audio is
    /// undecodable. Keep this classification local to the verified read.
    static func nativeReadFailure(_ error: any Error) -> NativeDraftReceipt.Save {
        switch error {
        case is CancellationError: return .cancelled
        case AudioContextReadError.connectionBusy: return .readerBusy
        case AudioContextReadError.budgetExceeded: return .readBudget
        case AudioContextReadError.closed: return .readerMissing
        case is AudioPrivacyIntervalError: return .privacyCheck
        case PendingAudioCompletionError.staleRow: return .staleRow
        case is ExactAudioDecodeError: return .decodeFailed
        default: return .verificationFailed
        }
    }

    private func scheduleNativePublication(_ persisted: PersistedAudioBatch) {
        guard governor != nil, let id = persisted.rawBatchID,
              persisted.windowedExcerpt != nil || nativeFirstPassBatches[id] != nil,
              nativePublicationTasks[id] == nil else { return }
        guard nativePublicationTasks.count < 64 else {
            // The fallback can still consume this proof. Queue pressure is
            // independent of its eventual save or expiry.
            if let proof = nativeFirstPassBatches[id] { NativeDraftReceipt.queueFull(source: proof.source) }
            return
        }
        let predecessor = nativePublicationTail
        // Never retain captured PCM in a deferred publication task.
        let saved = persisted.spooledToDisk()
        if saved.windowedExcerpt != nil { pendingWindowPublications.insert(id) }
        let task = Task(priority: .utility) {
            if let predecessor { await predecessor.value }
            let outcome = await BackgroundProcessingContext.$permit.withValue(nil) {
                var outcome: NativeDraftReceipt.Save = .staleRow
                do {
                    try Task.checkCancellation()
                    guard let proof = saved.windowedExcerpt?.excerpt.recording ?? self.nativeFirstPassBatches[id]
                    else { throw PendingAudioCompletionError.staleRow }
                    guard let url = saved.savedBatchURL, Self.nativeFileDigest(url) == proof.encodedSHA256 else {
                        outcome = .mediaChanged
                        throw PendingAudioCompletionError.staleRow
                    }
                    let version = saved.windowedExcerpt == nil ? nil : SavedAACVersion(url)
                    // A capture-time native result can arrive before any quality
                    // permit. Carry the same verified media into its short commit
                    // that a first pass after restart would need.
                    var publicationBatch = saved
                    let decoded: AudioBatch
                    outcome = .decodeFailed
                    if let row = saved.pendingRecord,
                       row.requiresVerifiedRecoveryPCM || RegisteredAACPath.requiresManifest(row.audioPath),
                       self.nativeFirstPassBatches[id] != nil {
                        guard let reader = self.windowedQualityReader else {
                            outcome = .readerMissing
                            throw PendingAudioCompletionError.staleRow
                        }
                        let verified: (audio: AudioFileDecoder.DecodedAudio, media: UntranscribedBatch.VerifiedMedia)
                        do {
                            verified = try await reader.decode(row, at: url)
                        } catch {
                            outcome = Self.nativeReadFailure(error)
                            throw error
                        }
                        publicationBatch.verifiedQualityMedia = verified.media
                        decoded = AudioBatch(audioData: verified.audio.data, source: row.source,
                            startTimestamp: row.startTime, endTimestamp: row.endTime, duration: verified.audio.duration,
                            sampleRate: verified.audio.sampleRate, channels: 1)
                    } else { decoded = try self.loadBatchForTranscription(saved) }
                    outcome = saved.windowedExcerpt == nil ? .staleRow : .windowed
                    if try await !self.reuseNativeFirstPass(publicationBatch, decoded: decoded),
                       let publication = saved.windowedExcerpt, let row = saved.pendingRecord,
                       let queries = self.transcriptionQueries, self.windowedDraftsRequested(),
                       decoded.source == proof.source, decoded.sampleRate == proof.range.source.sampleRate,
                       decoded.channels == 1, decoded.audioData.count == proof.frameCount * 2,
                       let version, version.size == row.audioSize, Self.nativeFileDigest(url) == proof.encodedSHA256,
                       try await queries.publishWindowedExcerpt(publication.excerpt, for: row, registeredMedia: publication.manifest, mediaIsCurrent: {
                           SavedAACVersion(url) == version
                       }) {
                        // Notify local readers. Untimed excerpts never enter the
                        // completed-first-pass callback used for speaker enrichment.
                        NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
                    }
                } catch is CancellationError {
                    // The canonical pending row remains available after restart.
                    outcome = .cancelled
                } catch {
                    Log.warning("Native draft publication deferred; saved audio retains CPU fallback", category: .processing)
                }
                return outcome
            }
            self.pendingWindowPublications.remove(id)
            self.nativePublicationTasks[id] = nil
            self.removeNativeDraft(id)?.recordSave(outcome)
        }
        nativePublicationTasks[id] = task
        nativePublicationTail = task
    }

    /// Wait only for a window already verified against the recording's original PCM.
    /// A window stays with the first file that proved it across later overlapping
    /// commits. Eight waiters per track cover the 60 s lifetime at a ten-second cadence.
    private func scheduleLateWindow(_ saved: PersistedAudioBatch) {
        guard let row = saved.pendingRecord else { return }
        guard let pending = saved.awaitingWindow else { return }
        let previous = latePublications.values.filter { $0.source == row.source }
        guard previous.count < 8, let url = saved.savedBatchURL, let queries = transcriptionQueries else {
            pending.arrival.cancel()
            return
        }
        let task = Task(priority: .utility) {
            defer { self.latePublications[row.id] = nil }
            await pending.arrival.withResults { updates in
                var lastPublished: WindowedRecordingExcerpt?
                for await excerpt in updates {
                    guard !Task.isCancelled, self.windowedDraftsRequested(), excerpt.recording == pending.recording,
                          excerpt.matchesRegisteredMedia(pending.manifest) else { return }
                    if let lastPublished {
                        // The producer may extend a hypothesis that was declined here.
                        // Only the last SQLite commit is the baseline for the next write.
                        guard Self.acceptsLateExcerpt(excerpt, replacing: lastPublished) else { continue }
                    } else {
                        // Decode once away from the recorder actor. Every subsequent
                        // revision rechecks this same file version in its transaction.
                        let check = Task.detached(priority: .utility) {
                            guard !Task.isCancelled, SavedAACVersion(url) == pending.version,
                                  Self.nativeFileDigest(url) == pending.recording.encodedSHA256,
                                  let decoded = try? AudioFileDecoder.decodeToPCM(fileURL: url),
                                  decoded.sampleRate == pending.recording.range.source.sampleRate,
                                  decoded.data.count == pending.recording.frameCount * 2 else { return false }
                            return !Task.isCancelled && SavedAACVersion(url) == pending.version
                        }
                        let valid = await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
                        guard valid else { return }
                    }
                    guard await self.publishLateExcerpt(excerpt, replacing: lastPublished, row: row, pending: pending,
                                                        url: url, queries: queries) else { return }
                    lastPublished = excerpt
                }
            }
        }
        latePublications[row.id] = (row.source, task)
    }

    private static func acceptsLateExcerpt(_ excerpt: WindowedRecordingExcerpt, replacing previous: WindowedRecordingExcerpt) -> Bool {
        guard excerpt.extends(previous) else { return false }
        func acceptsChange(from saved: String, to candidate: String) -> Bool {
            if saved.utf8.elementsEqual(candidate.utf8) { return true }
            let review = TranscriptRevisionQuality.evaluate(stage: .preview, saved: saved, candidate: candidate,
                confidence: nil, candidateIsClean: true)
            Log.info("[AudioRevision] \(review.diagnostic)", category: .processing)
            return review.accept
        }
        guard let saved = windowWording(previous), let candidate = windowWording(excerpt) else {
            return acceptsChange(from: previous.text, to: excerpt.text)
        }
        // New independent passages are additions. Compare each earlier passage
        // with its own replacement so words on other samples cannot hide losses.
        return saved.allSatisfy { start, words in
            guard let replacement = candidate[start] else { return false }
            return acceptsChange(from: words, to: replacement)
        }
    }

    private static func windowWording(_ excerpt: WindowedRecordingExcerpt) -> [Int64: String]? {
        guard excerpt.sourceUTF8Lengths.count == excerpt.sourceWindows.count else { return nil }
        let bytes = Array(excerpt.text.utf8)
        var offset = 0
        var words = [Int64: String]()
        for (window, length) in zip(excerpt.sourceWindows, excerpt.sourceUTF8Lengths) {
            if offset > 0 {
                guard offset < bytes.count, bytes[offset] == 0x20 else { return nil }
                offset += 1
            }
            let end = offset + length
            guard end <= bytes.count, let passage = String(bytes: bytes[offset..<end], encoding: .utf8) else { return nil }
            words[window.lowerBound] = passage
            offset = end
        }
        return offset == bytes.count ? words : nil
    }

    private func publishLateExcerpt(_ excerpt: WindowedRecordingExcerpt, replacing previous: WindowedRecordingExcerpt?,
                                    row: UntranscribedBatch, pending: AwaitingWindowedExcerpt,
                                    url: URL, queries: AudioTranscriptionQueries) async -> Bool {
        if let finishing = quietRetries[row.id]?.finishing {
            for await _ in finishing.stream {}
        }
        guard !Task.isCancelled, windowedDraftsRequested(), Date() < excerpt.expiresAt else { return false }
        let commit = AsyncStream<Void>.makeStream()
        publishingLate[row.id] = commit.stream
        defer { publishingLate[row.id] = nil; commit.continuation.finish() }
        let published = (try? await queries.publishWindowedExcerpt(excerpt, for: row, registeredMedia: pending.manifest,
            replacing: previous, mediaIsCurrent: { SavedAACVersion(url) == pending.version })) == true
        if published {
            quietRetries[row.id]?.publication = excerpt
            NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
        }
        return published
    }

    private func persistRawBatch(_ batch: AudioBatch) async -> PersistedAudioBatch {
        var rawBatchID: Int64?
        var interruptedSave: RecoveryRecording?
        var savedBatchPath: String?
        var savedBatchURL: URL?
        var savedBatchSize: Int64?
        var pendingRecord: UntranscribedBatch?
        var hasSpeechPriority = true
        var windowedExcerpt: RegisteredWindowedExcerpt?
        var awaitingWindow: AwaitingWindowedExcerpt?
        let originalReader = windowedDraftsRequested() ? windowedQualityReader : nil
        let originalPermit = originalReader?.originalPermit()
        var original: (NativeFirstPassBatch, AudioMediaManifest)?
        if let writer = audioWriter {
            do {
                let shouldPrioritise = AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(
                    batch.audioData, sampleRate: batch.sampleRate, channels: batch.channels)
                let makeIntent: AudioSegmentWriter.RecoveryBuilder = { id, path, bytes, digest in
                    batch.recoveryIntent(id: id, path: path, bytes: bytes, digest: digest,
                        deferForLowEnergy: !shouldPrioritise)
                }
                let (batchPath, batchSize, recovery) = try await writer.writeRecording(
                    audioData: batch.audioData,
                    sampleRate: batch.sampleRate,
                    channels: batch.channels,
                    timestamp: batch.startTimestamp,
                    source: batch.source,
                    requiresAACRegistration: registerPersistedBatch != nil && windowedQualityReader != nil
                        && batch.source.isNativeCaptureTrack && !batch.sourceRanges.isEmpty,
                    makeIntent: transcriptionQueries == nil ? nil : makeIntent
                )
                interruptedSave = recovery
                savedBatchPath = batchPath
                savedBatchURL = writer.storageRoot.appendingPathComponent(batchPath)
                savedBatchSize = batchSize
                Log.debug("[AudioProcessingManager] Saved raw batch: \(batchPath) (\(batchSize) bytes)", category: .processing)

                // Insert DB record for the raw batch
                if let queries = transcriptionQueries {
                    do {
                        // Prioritization only. Quiet speech can be misclassified, so
                        // every original remains pending and eligible for catch-up.
                        hasSpeechPriority = shouldPrioritise
                        if let recovery {
                            rawBatchID = try await queries.commitRecoveryRecording(recovery, awaitingManifest: !recovery.sourceRanges.isEmpty)
                        } else {
                            rawBatchID = try await queries.insertRawBatch(
                                startTime: batch.startTimestamp, endTime: batch.endTimestamp, source: batch.source,
                                audioPath: batchPath, audioSize: batchSize, deferForLowEnergy: !hasSpeechPriority)
                        }
                        if let rawBatchID {
                            recordingSaves.dates[batch.source] = Date()
                            recordingSaves.failures.remove(batch.source)
                            if AudioRecoveryPath.isRecording(batchPath) {
                                if uncompressedSources.insert(batch.source).inserted {
                                    Log.warning("[Audio] AAC unavailable. Saving original PCM on this Mac.", category: .processing)
                                }
                            } else if uncompressedSources.remove(batch.source) != nil {
                                Log.info("[Audio] AAC recording resumed.", category: .processing)
                            }
                            pendingRecord = UntranscribedBatch(id: rawBatchID,
                                startTime: batch.startTimestamp, endTime: batch.endTimestamp,
                                source: batch.source, audioPath: batchPath, audioSize: batchSize,
                                requiresVerifiedRecoveryPCM: recovery?.isRegisteredAAC == false && recovery?.sourceRanges.isEmpty == false)
                        }
                    } catch {
                        Log.error("[AudioProcessingManager] Failed to insert raw batch DB record: \(error)", category: .processing)
                    }
                }
            } catch let failure as InterruptedRecordingWrite {
                savedBatchPath = failure.recording.relativePath
                Log.warning("[Audio] Original recording awaiting durable publication", category: .processing)
            } catch {
                Log.error("[AudioProcessingManager] Failed to save raw batch audio: \(error)", category: .processing)
            }
        }

        if rawBatchID == nil { recordingSaves.failures.insert(batch.source) }

        // The existing native reuse trial is independent of media registration.
        let (outcome, proof) = Self.nativeDraftProof(for: batch, providerAvailable: nativeFirstPassProvider != nil,
            enabled: nativeDraftsRequested, rawBatchID: rawBatchID, savedPath: savedBatchPath,
            audioDigest: { savedBatchURL.flatMap(Self.nativeFileDigest) })
        NativeDraftReceipt.proof(outcome, source: batch.source)
        if let proof {
            nativeFirstPassBatches[proof.rawBatchID] = proof
            nativeFirstPassOrder.append(proof.rawBatchID)
            while nativeFirstPassOrder.count > 64 {
                let expired = nativeFirstPassBatches.removeValue(forKey: nativeFirstPassOrder.removeFirst())
                if governor != nil { expired?.recordSave(.proofExpired) }
            }
        }

        var registered = batch.sourceRanges.isEmpty
        if let rawBatchID, let path = savedBatchPath, let fileURL = savedBatchURL,
           let fileSize = savedBatchSize, !batch.sourceRanges.isEmpty || batch.sourceMappingIncomplete,
           onPersistedBatch != nil || registerPersistedBatch != nil {
            let receipt = PersistedAudioBatchReceipt(rawBatchID: rawBatchID, relativePath: path,
                fileURL: fileURL, fileSize: fileSize, frameCount: Int64(batch.audioData.count / (max(batch.channels, 1) * 2)),
                sampleRate: batch.sampleRate, channels: batch.channels, source: batch.source,
                startTimestamp: batch.startTimestamp, endTimestamp: batch.endTimestamp, sourceRanges: batch.sourceRanges,
                sourceMappingIncomplete: batch.sourceMappingIncomplete,
                originalZeroCoverage: interruptedSave == nil ? batch.originalZeroCoverage : interruptedSave?.originalZeroCoverage,
                privacySampleMap: interruptedSave == nil ? batch.privacySampleMap : interruptedSave?.privacySampleMap)
            do {
                try await onPersistedBatch?(receipt)
                let media = try await registerPersistedBatch?(receipt)
                if let interruptedSave, let media {
                    guard Self.matchesRecovery(media, interruptedSave) else { throw PendingAudioCompletionError.staleRow }
                    registered = true
                }
                // Use the digest already computed at registration. A missing or
                // failed registration leaves the original queued.
                if let manifest = media, windowedDraftsRequested(),
                   let recorded = Self.makeNativeFirstPassProof(for: batch, id: rawBatchID, path: path, digest: manifest.sha256) {
                    if originalPermit != nil { original = (recorded, manifest) }
                    if governor != nil, let version = SavedAACVersion(fileURL), version.size == fileSize,
                       let arrival = awaitWindowedExcerpt?(recorded, batch.audioData) {
                        awaitingWindow = .init(recording: recorded, manifest: manifest, version: version, arrival: arrival)
                    } else if let candidate = windowedExcerptProvider?(recorded, batch.audioData),
                              candidate.recording == recorded, candidate.matchesRegisteredMedia(manifest) {
                        windowedExcerpt = .init(excerpt: candidate, manifest: manifest)
                    }
                }
            } catch {
                hasPersistedBatchCallbackFailure = true
                Log.warning("[AudioProcessingManager] Saved audio context registration failed; recording remains available", category: .processing)
            }
        }

        if let interruptedSave, let rawBatchID, let audioWriter, let transcriptionQueries {
            do {
                guard registered else { throw PendingAudioCompletionError.staleRow }
                if !interruptedSave.sourceRanges.isEmpty {
                    try await transcriptionQueries.acknowledgeRecoveryManifest(interruptedSave, rawID: rawBatchID)
                }
                try await audioWriter.finishRecoveryRecording(interruptedSave)
            } catch {
                pendingRecord = nil
                let removed = removeNativeDraft(rawBatchID)
                if governor != nil {
                    switch error {
                    case is CancellationError: removed?.recordSave(.cancelled)
                    case PendingAudioCompletionError.staleRow: removed?.recordSave(.staleRow)
                    default: removed?.recordSave(.writeFailed)
                    }
                }
                Log.warning("[Audio] Recording registration receipt remains pending", category: .processing)
            }
        }

        if pendingRecord != nil, let (recorded, manifest) = original, let originalPermit,
           let agreement = originalReader?.agreement, windowedDraftsRequested(),
           windowedQualityReader?.agreement === agreement, windowedQualityReader?.originalPermit() === originalPermit {
            agreement.endings.rememberOriginal(recorded, manifest: manifest, pcm: batch.audioData, fence: originalPermit)
        }

        return PersistedAudioBatch(
            batch: batch,
            rawBatchID: rawBatchID,
            savedBatchPath: savedBatchPath,
            savedBatchURL: savedBatchURL,
            pendingRecord: pendingRecord,
            hasSpeechPriority: hasSpeechPriority, windowedExcerpt: windowedExcerpt, awaitingWindow: awaitingWindow
        )
    }

    private func enqueueLiveTranscription(_ persistedBatch: PersistedAudioBatch) async {
        pendingGeneration &+= 1
        mediaRetryWait?.cancel()
        if let governor, persistedBatch.pendingRecord != nil {
            // The legacy SQLite pending row is the queue. No deferred PCM or metadata array.
            if savedArrivalPolicy == .keepReservation {
                // The quiet window or CPU rest can change while we wait behind
                // another job. Only withdraw this exact waiting request, never
                // a replacement or an already running inference.
                guard persistedBatch.hasSpeechPriority, let request = admissionTask,
                      let kind = admissionKind, kind.isPacedTranscription,
                      await governor.isRestingPacedTranscription(kind),
                      admissionTask == request, admissionKind == kind else { return }
                freshArrivalPending = true
                request.cancel()
                return
            }
            if persistedBatch.hasSpeechPriority {
                switch savedArrivalPolicy {
                case .yieldReservation: reservationOvertaken = true
                case .yieldRepair(let id): interruptedRepairID = id
                case .ordinary, .keepReservation: break
                }
            }
            if admissionKind == .ambientSpeech ||
                (admissionKind?.isPacedTranscription == true && persistedBatch.hasSpeechPriority) {
                freshArrivalPending = freshArrivalPending || persistedBatch.hasSpeechPriority
                admissionTask?.cancel()
            }
            if (activeAutomaticKind?.isPacedTranscription == true || activeAutomaticKind == .ambientSpeech),
               persistedBatch.hasSpeechPriority {
                freshArrivalPending = true
                activeAutomaticPermit?.cancellation.cancel()
            }
            startLiveTranscriptionWorkerIfNeeded()
            return
        }
        if governor != nil {
            // Keep the previous immediate fallback when a raw write fails. It must not
            // sit behind a five-minute idle gate accumulating captured PCM in memory.
            hasPersistenceFailure = true
            admissionTask?.cancel()
            Log.error("[AudioProcessingManager] Raw audio persistence failed; using immediate legacy fallback", category: .processing)
        }
        let shouldSpool = persistedBatch.rawBatchID != nil &&
            config.maxQueuedLiveTranscriptionBatches > 0 &&
            liveTranscriptionQueue.count >= config.maxQueuedLiveTranscriptionBatches
        liveTranscriptionQueue.append(shouldSpool ? persistedBatch.spooledToDisk() : persistedBatch)
        startLiveTranscriptionWorkerIfNeeded()
    }

    private func startLiveTranscriptionWorkerIfNeeded() {
        guard liveTranscriptionWorker == nil else { return }
        if governor != nil, liveTranscriptionQueue.isEmpty,
           transcriptionService is MockTranscriptionService { return }
        liveTranscriptionWorker = Task(priority: .utility) { await self.processLiveTranscriptionQueue() }
    }

    private static func isRecentFirstPass(_ row: UntranscribedBatch) -> Bool {
        row.hasSpeechPriority && (0...900).contains(Date().timeIntervalSince(row.startTime))
    }

    private func processLiveTranscriptionQueue() async {
        defer { liveTranscriptionWorker = nil }
        var queueReadFailures = 0
        while !Task.isCancelled {
            // Do not race a freshly inserted row before its native publication
            // attempt has been registered by the durable capture writer.
            if let write = acceptedCaptureWrite { await write.value; continue }
            if !liveTranscriptionQueue.isEmpty {
                let persisted = liveTranscriptionQueue.removeFirst()
                do { try await processPersistedBatch(persisted) }
                catch is CancellationError { break }
                catch { Log.error("[AudioProcessingManager] Immediate batch transcription failed: \(error)", category: .processing) }
                continue
            }
            guard let governor, let queries = transcriptionQueries, let writer = audioWriter,
                  !(transcriptionService is MockTranscriptionService) else { return }
            let queueReader = automaticQueueReader ?? queries
            if ContinuousClock.now >= nextPreparationStatusRead {
                nextPreparationStatusRead = ContinuousClock.now.advanced(by: .seconds(30))
                do { preparationStatus = try await queueReader.getPendingAudioSummary(limit: 1_000) }
                catch { Log.warning("Audio queue summary unavailable; retaining last successful observation", category: .processing) }
            }
            let generation = pendingGeneration
            let preferRecent = consecutiveRecentAutomaticAttempts < 3
            let preferSpeech = preferRecent || preferSpeechOnOldestTurn
            let backlogOrder: AudioTranscriptionQueries.BacklogSpeechOrder
            if preferRecent && firstPassAttemptsSinceQuietCheck >= Self.quietCheckSpacing {
                backlogOrder = .recentQuietCheck
            } else if ordinaryReachedPreviousQuiet, case .missedQuiet = Self.speechBacklogOrders[speechBacklogIndex] {
                // When ordinary work is already reaching quiet recordings
                // beyond one day, give the reservation back to older speech.
                backlogOrder = .oldest
            } else {
                backlogOrder = Self.speechBacklogOrders[speechBacklogIndex]
            }
            var fresh: UntranscribedBatch?
            var kind: BackgroundProcessingKind
            var recentRepair = false
            var protectRepair = false
            var protectedRepairAdvancesCursor = false
            var divertedPermit: BackgroundProcessingPermit?
            // Keep request-time exclusions for this permit, even if their
            // deadlines pass while admission is paced. The live selection can
            // still promote fresh speech and validate the chosen row.
            let (deferred, nextMediaRetry) = deferredMedia()
            do {
                let currentSpeech = try await queueReader.selectPendingAudio(.fresh(excluding: deferred))
                if (freshArrivalPending || preferRecent), let currentSpeech {
                    fresh = currentSpeech
                } else {
                    fresh = try await queueReader.selectPendingAudio(.firstPass(preferRecent: preferRecent,
                        excluding: deferred, preferSpeech: preferSpeech, order: backlogOrder))
                }
                if let fresh {
                    if currentSpeech?.id == fresh.id {
                        kind = .freshTranscription
                    } else if Self.isRecentFirstPass(fresh) {
                        kind = .recentTranscription
                    } else {
                        kind = .overdueTranscription
                    }
                } else {
                    kind = .ambientSpeech
                }
                // Never hold newly saved speech behind the extra 30–90 s
                // cooldown for older audio. Keep the debt until a real attempt.
                if !preferRecent, kind.isPacedTranscription, reservationOvertaken, let currentSpeech,
                   await governor.isRestingPacedTranscription(kind) {
                    fresh = currentSpeech
                    kind = .freshTranscription
                }
                let repairDue: Bool
                if fresh == nil {
                    repairDue = true
                } else if currentSpeech == nil, !lastAutomaticTurnWasRepair {
                    if preferRecent {
                        repairDue = try await queueReader.selectPendingAudio(.speech(excluding: deferred)) == nil
                    } else {
                        repairDue = true
                    }
                } else {
                    repairDue = false
                }
                let oldestReserved = !preferRecent && kind.isPacedTranscription
                if !oldestReserved, let owed = try await owedRecentRepair(queueReader, freshWaiting: currentSpeech != nil) {
                    fresh = owed.row
                    recentRepair = true
                    protectRepair = true
                    protectedRepairAdvancesCursor = owed.advancesCursor
                    kind = .recentTranscription
                } else if repairDue {
                    let recent = try await nextUnownedRepair(queueReader, recentAt: Date())
                    let recentScanIncomplete = hasMoreRepairCandidates
                    // Saved drafts use a paced one-thread turn even while the Mac is active.
                    // At idle, an older repair can still take a turn between recent repairs.
                    if (fresh != nil || recent != nil), (recent == nil || lastRepairWasRecent),
                       let oldest = try await nextUnownedRepair(queueReader),
                       recent.map({ oldest.startTime < $0.startTime }) ?? true,
                       let repairPermit = try await governor.tryAcquire(.ambientSpeech) {
                        divertedPermit = repairPermit
                        fresh = nil
                        kind = .ambientSpeech
                    } else if let recent {
                        fresh = recent
                        recentRepair = true
                        kind = .recentTranscription
                    } else if fresh == nil {
                        if recentScanIncomplete { continue }
                        if let nextMediaRetry, try await nextUnownedRepair(queueReader) == nil, !hasMoreRepairCandidates {
                            guard generation == pendingGeneration else { continue }
                            let delay = ContinuousClock.now.duration(to: nextMediaRetry)
                            if delay > .zero { await waitToRetryAudio(for: delay) }
                            continue
                        }
                    }
                }
                guard generation == pendingGeneration else {
                    if let divertedPermit { await governor.release(divertedPermit) }
                    continue
                }
                freshArrivalPending = false
            }
            catch {
                if Task.isCancelled { break }
                let delay = Self.queueReadBackoff(error, failures: &queueReadFailures)
                if generation == pendingGeneration { await waitToRetryAudio(for: delay) }
                continue
            }
            if let fresh, let publication = nativePublicationTasks[fresh.id] {
                await publication.value
                continue // Reread status; a native draft now belongs to repair.
            }
            // A reserved selection may have advanced past a whole quiet page.
            // Keep the chosen identity with this permit request and revalidate
            // it against current privacy, media and priority before inference.
            let reserved = !preferRecent && kind.isPacedTranscription && !recentRepair ? fresh : nil
            // A quiet arrival alone must not replace the quiet recording we
            // picked before a long wait. Unlike a reserved oldest turn, this
            // normal turn still yields to live speech and priority changes.
            let quietRequest = preferRecent && kind == .overdueTranscription &&
                fresh?.hasSpeechPriority == false ? fresh : nil
            if protectRepair {
                savedArrivalPolicy = .keepReservation
            } else if recentRepair, let fresh, Self.hasSpokenDraft(fresh) {
                savedArrivalPolicy = .yieldRepair(fresh.id)
            } else if reserved != nil {
                savedArrivalPolicy = reservationOvertaken ? .keepReservation : .yieldReservation
            }
            defer { savedArrivalPolicy = .ordinary }
            let permit: BackgroundProcessingPermit
            if let divertedPermit {
                permit = divertedPermit
            } else {
                let request = Task { try await governor.acquire(kind) }
                admissionKind = kind
                admissionTask = request
                do {
                    permit = try await withTaskCancellationHandler {
                        try await request.value
                    } onCancel: { request.cancel() }
                } catch {
                    admissionTask = nil
                    admissionKind = nil
                    if Task.isCancelled { break }
                    if !liveTranscriptionQueue.isEmpty { continue }
                    // New durable audio deliberately interrupts a historical wait.
                    // Re-evaluate its lane immediately; this is not a model failure.
                    if error is CancellationError, generation != pendingGeneration { continue }
                    try? await Task.sleep(for: .seconds(5), clock: .continuous)
                    continue
                }
            }
            admissionTask = nil
            admissionKind = nil
            if Task.isCancelled || !liveTranscriptionQueue.isEmpty ||
               (generation != pendingGeneration && (divertedPermit != nil || freshArrivalPending)) {
                await governor.release(permit)
                continue
            }
            activeAutomaticPermit = permit
            activeAutomaticKind = kind
            let wasDiverted = divertedPermit != nil
            var retryDelay: Duration?
            var wasEmpty = false
            var readingQueue = true
            var validatingSelection = false
            do {
                wasEmpty = try await withTaskCancellationHandler {
                    try await BackgroundProcessingContext.$permit.withValue(permit) {
                        try BackgroundProcessingContext.checkCancellation()
                        let row: UntranscribedBatch
                        if recentRepair {
                            guard let selected = fresh else { return false }
                            if !protectRepair, try await queueReader.selectPendingAudio(.fresh(excluding: deferred)) != nil {
                                if Self.hasSpokenDraft(selected) { interruptedRepairID = selected.id }
                                return false
                            }
                            guard let repair = try await localRecentRepair(selected.id, from: queueReader),
                                  !protectRepair || Self.qualifiesForProtectedRepair(repair),
                                  repair.source == selected.source,
                                  repair.startTimeMilliseconds == selected.startTimeMilliseconds,
                                  repair.endTimeMilliseconds == selected.endTimeMilliseconds,
                                  repair.audioPath == selected.audioPath,
                                  repair.audioSize == selected.audioSize else { return false }
                            row = repair
                        } else if kind.isFirstPass {
                            let selection: AudioTranscriptionQueries.PendingAudioSelection
                            if let reserved {
                                selection = .reservedFirstPass(id: reserved.id, excluding: deferred)
                            } else if kind == .freshTranscription {
                                selection = .fresh(excluding: deferred)
                            } else {
                                selection = .firstPass(preferRecent: preferRecent, excluding: deferred,
                                    preferSpeech: preferSpeech, order: backlogOrder)
                            }
                            var selected = try await queueReader.selectPendingAudio(selection)
                            var expected = reserved
                            if let quietRequest, let latest = selected, !latest.hasSpeechPriority {
                                expected = quietRequest
                                if latest.id != quietRequest.id {
                                    selected = try await queueReader.selectPendingAudio(
                                        .reservedFirstPass(id: quietRequest.id, excluding: deferred))
                                }
                            }
                            guard let firstPass = selected else { return false }
                            if let reserved = expected {
                                guard firstPass.id == reserved.id,
                                      firstPass.source == reserved.source,
                                      firstPass.startTimeMilliseconds == reserved.startTimeMilliseconds,
                                      firstPass.endTimeMilliseconds == reserved.endTimeMilliseconds,
                                      firstPass.audioPath == reserved.audioPath,
                                      firstPass.audioSize == reserved.audioSize,
                                      firstPass.hasSpeechPriority == reserved.hasSpeechPriority else { return false }
                            }
                            if kind.isPacedTranscription {
                                let current = try await queueReader.selectPendingAudio(.fresh(excluding: deferred))
                                if current?.id == firstPass.id { return false }
                                // Recheck the selected row itself. The reserved oldest turn
                                // can have other, newer speech waiting behind it.
                                guard (kind == .recentTranscription) == Self.isRecentFirstPass(firstPass) else { return false }
                            }
                            row = firstPass
                        } else if let repair = try await nextUnownedRepair(queueReader) {
                            row = repair
                        } else {
                            // A diverted turn means overdue backlog still waits: keep the worker looping
                            // (false = not empty) when the repair row was claimed while we waited.
                            return wasDiverted ? false : !hasMoreRepairCandidates
                        }
                        let isRepair = recentRepair || kind == .ambientSpeech
                        validatingSelection = true
                        let revision = nativeWriteRevision
                        let isCurrent = try await queueReader.automaticPendingRawBatchMatches(row, isRepair: isRepair)
                        queueReadFailures = 0
                        readingQueue = false
                        // Capture can publish while admission or the row read is
                        // suspended. Recheck before starting any CPU work.
                        guard isCurrent else {
                            // A changed row or incomplete legacy media identity
                            // must not win every subsequent admission.
                            deferAudioRetry(row.id, delay: .seconds(5))
                            return false
                        }
                        guard acceptedCaptureWrite == nil, nativePublicationTasks[row.id] == nil,
                              revision == nativeWriteRevision, !committingNative.contains(row.id) else { return false }
                        try BackgroundProcessingContext.checkCancellation()
                        // Do not wait on a recogniser that has already used
                        // its first second. CPU now owns this exact row.
                        if !isRepair { lateNativeTasks[row.id]?.cancel() }
                        lastAutomaticTurnWasRepair = isRepair
                        if isRepair {
                            lastRepairWasRecent = recentRepair
                            activeRepairRowID = row.id
                            if recentRepair {
                                recentRepairCursor = nil
                                if Self.hasSpokenDraft(row) || (protectRepair && row.hasPendingFaintBlankRepair) {
                                    firstPassAttemptsSinceRepair = 0
                                    if protectRepair, interruptedRepairID != row.id {
                                        if protectedRepairAdvancesCursor {
                                            protectedRepairCursor = (row.startTimeMilliseconds, row.id)
                                        } else {
                                            protectedRepairHeadCursor = nil
                                        }
                                        seekProtectedRepairHead = protectedRepairAdvancesCursor
                                    }
                                }
                                if interruptedRepairID == row.id { interruptedRepairID = nil }
                            }
                        } else {
                            activePendingRowID = row.id
                            firstPassAttemptsSinceRepair = min(Self.repairSpacing, firstPassAttemptsSinceRepair + 1)
                            // Charge actual attempts, including failures. Every other oldest turn
                            // includes low-energy recordings so their eligibility is preserved.
                            if kind == .freshTranscription || preferRecent {
                                if !row.hasSpeechPriority {
                                    let age = Date().timeIntervalSince(row.startTime)
                                    if age > 86_400, age <= AudioTranscriptionQueries.missedReviewWindow {
                                        ordinaryReachedPreviousQuiet = true
                                    }
                                }
                                consecutiveRecentAutomaticAttempts = min(3, consecutiveRecentAutomaticAttempts + 1)
                            } else {
                                consecutiveRecentAutomaticAttempts = 0
                                reservationOvertaken = false
                                if preferSpeechOnOldestTurn {
                                    if case .missedQuiet = Self.speechBacklogOrders[speechBacklogIndex] {
                                        ordinaryReachedPreviousQuiet = false
                                    }
                                    speechBacklogIndex = (speechBacklogIndex + 1) % Self.speechBacklogOrders.count
                                }
                                preferSpeechOnOldestTurn.toggle()
                            }
                        }
                        let queueAge = Date().timeIntervalSince(row.endTime)
                        if queueAge.isFinite && queueAge >= 0 {
                            Log.recordLatency("audio_queue_wait", valueMs: queueAge * 1_000, category: .processing)
                        }
                        let pending = PersistedAudioBatch(
                            batch: AudioBatch(audioData: Data(), source: row.source,
                                startTimestamp: row.startTime, endTimestamp: row.endTime,
                                duration: max(0, row.endTime.timeIntervalSince(row.startTime)),
                                sampleRate: 16_000, channels: 1),
                            rawBatchID: row.id, savedBatchPath: row.audioPath,
                            savedBatchURL: writer.storageRoot.appendingPathComponent(row.audioPath),
                            pendingRecord: row)
                        try await processPersistedBatch(pending)
                        if isRepair { repairFailures[row.id] = nil }
                        mediaRetries[row.id] = nil
                        return false
                    }
                } onCancel: { permit.cancellation.cancel() }
            } catch is CancellationError {
                retryDelay = .milliseconds(100)
            } catch PendingAudioCompletionError.unreadableVerifiedMedia(let id) {
                if activeRepairRowID == id {
                    noteRepairFailure(id)
                } else {
                    deferVerifiedMediaRetry(id)
                }
            } catch where readingQueue {
                retryDelay = Self.queueReadBackoff(error, failures: &queueReadFailures, validating: validatingSelection)
            } catch {
                retryDelay = .seconds(5)
                if let failedRepairID = activeRepairRowID { noteRepairFailure(failedRepairID) }
                if let failedPendingID = activePendingRowID { deferAudioRetry(failedPendingID, delay: .seconds(60)) }
                Log.error("[AudioProcessingManager] Pending transcription retained for retry: \(error)", category: .processing)
            }
            activePendingRowID = nil
            activeRepairRowID = nil
            activeAutomaticPermit = nil
            activeAutomaticKind = nil
            await governor.release(permit)
            if wasEmpty && generation == pendingGeneration { return }
            if let retryDelay, generation == pendingGeneration { await waitToRetryAudio(for: retryDelay) }
        }
    }

    private static func queueReadBackoff(_ error: any Error, failures: inout Int, validating: Bool = false) -> Duration {
        let reason: String
        switch error {
        case AudioContextReadError.connectionBusy: reason = "busy"
        case AudioContextReadError.budgetExceeded: reason = "read timing budget exceeded"
        case AudioContextReadError.closed: reason = "reader closed"
        case AudioPrivacyIntervalError.unavailable: reason = "privacy check unavailable"
        case let error as DatabaseError: reason = error.errorCode
        default: reason = "reader unavailable"
        }
        if failures < 4 {
            let phase = validating ? "validation" : "selection"
            Log.warning("[AudioProcessingManager] Pending audio queue check deferred (\(reason)) phase=\(phase)", category: .processing)
        }
        let delay = Duration.milliseconds(250 << min(failures, 3))
        failures = min(4, failures + 1)
        return delay
    }

    private func waitToRetryAudio(for delay: Duration) async {
        let wait = Task { try await Task.sleep(for: delay, clock: .continuous) }
        mediaRetryWait = wait
        await withTaskCancellationHandler { _ = try? await wait.value } onCancel: { wait.cancel() }
        mediaRetryWait = nil
    }

    private func waitForLiveTranscriptionQueueToDrain() async {
        while let worker = liveTranscriptionWorker {
            await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        }
    }

    private func cancelLiveTranscriptionQueue() async {
        let late = latePublications.values.map(\.task)
        let pendingNative = Array(lateNativeTasks.values)
        for task in pendingNative { task.cancel() }
        let publications = nativePublicationTasks
        for (id, task) in publications where Task.isCancelled || !pendingWindowPublications.contains(id) {
            task.cancel()
        }
        let worker = liveTranscriptionWorker
        worker?.cancel()
        admissionTask?.cancel()
        if Task.isCancelled { for task in late { task.cancel() } }
        await withTaskCancellationHandler {
            for task in publications.values { await task.value }
            for task in pendingNative { await task.value }
            for task in late { await task.value }
        } onCancel: {
            for task in publications.values { task.cancel() }
            for task in late { task.cancel() }
        }
        pendingWindowPublications.removeAll()
        nativePublicationTasks.removeAll()
        nativePublicationTail = nil
        nativeFirstPassBatches.removeAll()
        nativeFirstPassOrder.removeAll()
        await worker?.value
        liveTranscriptionQueue.removeAll()
    }

    private func queueRetainedExcerpt(_ pending: UntranscribedBatch, queries: AudioTranscriptionQueries,
                                      media: UntranscribedBatch.VerifiedMedia) async throws -> Bool {
        try BackgroundProcessingContext.checkCancellation()
        guard let excerpt = pending.windowedExcerpt else { throw PendingAudioCompletionError.staleRow }
        return try await queries.updatePendingRawBatchOutcome(pending, text: excerpt.text,
                  transcriptStatus: AudioTranscriptStatus.needsReview.rawValue, detectedLanguage: nil,
                  audioVariant: AudioEnhancementVariant.raw.rawValue,
                  qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt,
                  cancellation: BackgroundProcessingContext.permit?.cancellation,
                  verifiedExcerptMedia: media)
    }

    private func noteFreshCommit() async {
        guard activeAutomaticKind == .freshTranscription,
              let permit = BackgroundProcessingContext.permit, activeAutomaticPermit?.id == permit.id,
              let reporter = governor as? any FreshTranscriptionProgressReporting else { return }
        await reporter.noteFreshTranscriptionCommitted(permit)
    }

    private func resumeExcerptReview(_ batch: PersistedAudioBatch) async throws -> Bool {
        guard let pending = batch.pendingRecord, let excerpt = pending.windowedExcerpt, excerpt.rawAttempted,
              let media = batch.verifiedQualityMedia, let agreement = windowedQualityReader?.agreement,
              let queries = transcriptionQueries, let standaloneExcerptReviewAccess,
              let windows = queries.excerptWindows(rowID: pending.id, manifest: media.manifest, saved: excerpt.text),
              let id = agreement.waitingID(media: media, start: pending.startTime, saved: excerpt.text, windows: windows),
              await standaloneExcerptReviewAccess(media.manifest).state == .ready else { return false }
        try BackgroundProcessingContext.checkCancellation()
        // The writer can be busy long enough to lose the comparison. Its
        // existing media fence runs inside the transaction and again before
        // commit. The lineage lookup is memory-only and does not enter SQLite.
        let proof = UntranscribedBatch.VerifiedMedia(rowID: pending.id, manifest: media.manifest,
            privacyFence: media.privacyFence, isCurrent: {
                guard let current = queries.excerptWindows(rowID: pending.id, manifest: media.manifest,
                                                           saved: excerpt.text) else { return false }
                return agreement.waitingID(media: media, start: pending.startTime,
                                           saved: excerpt.text, windows: current) == id
            })
        guard try await queueRetainedExcerpt(pending, queries: queries, media: proof) else {
            try BackgroundProcessingContext.checkCancellation()
            guard !proof.isCurrent(), media.isCurrent(), try await queries.pendingRawBatchMatches(pending)
            else { throw PendingAudioCompletionError.staleRow }
            return false
        }
        agreement.activate(rowID: pending.id, waitingID: id)
        NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
        await noteFreshCommit()
        return true
    }

    private struct ExcerptTimingAdmission {
        let agreement: ExcerptReadingAgreement
        let media: UntranscribedBatch.VerifiedMedia
        let privacy: NativeMutationFence
        let authority: NativeMutationFence
        let saved: String
        let windows: [Range<Int64>]

        func matches(agreement: ExcerptReadingAgreement, media: UntranscribedBatch.VerifiedMedia,
                     saved: String, windows: [Range<Int64>], authority: NativeMutationFence?) -> Bool {
            self.agreement === agreement && self.media.rowID == media.rowID && self.media.manifest == media.manifest &&
                privacy === media.privacyFence && self.authority === authority && self.saved.utf8.elementsEqual(saved.utf8) &&
                self.windows == windows
        }
    }

    private func excerptTimingAdmission(_ batch: PersistedAudioBatch,
        profile: AudioTranscriptionProfile, reader: (any PendingAudioQueueReading)?) async -> ExcerptTimingAdmission? {
        guard !BackgroundProcessingContext.explicitRequest,
              let permit = BackgroundProcessingContext.permit, activeAutomaticPermit?.id == permit.id,
              let pending = batch.pendingRecord, pending.source.isNativeCaptureTrack,
              pending.source == batch.batch.source, !pending.needsFirstPassRepair,
              let excerpt = pending.windowedExcerpt,
              profile == .liveFirstPass || (profile == .deferredFirstPassRepair && excerpt.rawAttempted),
              let words = TranscriptDisplayText.spokenWords(excerpt.text),
              AudioTranscriptQualityPolicy.canReviewRetainedWords(words, flags: []),
              let media = batch.verifiedQualityMedia, media.rowID == pending.id,
              media.manifest.sampleRate == 16_000, let privacy = media.privacyFence, media.isCurrent(),
              let agreement = windowedQualityReader?.agreement, let standaloneExcerptReviewAccess,
              let queries = transcriptionQueries,
              let windows = queries.excerptWindows(rowID: pending.id, manifest: media.manifest, saved: excerpt.text),
              (6...256).contains(windows.count),
              standaloneExcerptSmallWordTimingEnabled,
              let reader else { return nil }
        let access = await standaloneExcerptReviewAccess(media.manifest)
        guard access.state != .unavailable, let authority = access.authority, authority !== privacy,
              AudioRefinementMediaReader.accessIsCurrent(authority), AudioRefinementMediaReader.accessIsCurrent(privacy),
              (try? await reader.automaticPendingRawBatchMatches(pending, isRepair: excerpt.rawAttempted)) == true,
              !BackgroundProcessingContext.isCancelled, activeAutomaticPermit?.id == permit.id,
              windowedQualityReader?.agreement === agreement, media.isCurrent(),
              queries.excerptWindows(rowID: pending.id, manifest: media.manifest, saved: excerpt.text) == windows,
              AudioRefinementMediaReader.accessIsCurrent(authority), AudioRefinementMediaReader.accessIsCurrent(privacy)
        else { return nil }
        return ExcerptTimingAdmission(agreement: agreement, media: media, privacy: privacy, authority: authority,
                                     saved: excerpt.text, windows: windows)
    }

    /// Process a single persisted batch of accumulated audio (~30s)
    private func processPersistedBatch(_ original: PersistedAudioBatch) async throws {
        var persistedBatch = original
        try BackgroundProcessingContext.checkCancellation()
        let service = transcriptionService
        isTranscribing = true
        defer { isTranscribing = false }
        let startTime = Date()
        let batch: AudioBatch
        let requiresVerifiedMedia = persistedBatch.pendingRecord?.requiresRegisteredFirstPassMedia == true
        if !requiresVerifiedMedia, let id = persistedBatch.rawBatchID,
           let proof = nativeFirstPassBatches[id],
           let url = persistedBatch.savedBatchURL, Self.nativeFileDigest(url) != proof.encodedSHA256 {
            let removed = removeNativeDraft(id)
            if governor != nil { removed?.recordSave(.mediaChanged) }
        }
        do {
            if let pending = persistedBatch.pendingRecord,
               let verified = try await WindowedExcerptQualityReader.decodeIfRegistered(
                    pending, at: persistedBatch.savedBatchURL, using: windowedQualityReader) {
                persistedBatch.verifiedQualityMedia = verified.media
                batch = AudioBatch(audioData: verified.audio.data, source: pending.source,
                    startTimestamp: pending.startTime, endTimestamp: pending.endTime, duration: verified.audio.duration,
                    sampleRate: verified.audio.sampleRate, channels: 1)
            } else { batch = try loadBatchForTranscription(persistedBatch) }
        } catch is CancellationError { throw CancellationError() }
        catch let failed as PendingAudioCompletionError { throw failed }
        catch {
            if let row = persistedBatch.pendingRecord, AudioRecoveryPath.isRecording(row.audioPath) {
                try BackgroundProcessingContext.checkCancellation()
                throw PendingAudioCompletionError.unreadableVerifiedMedia(row.id)
            }
            Log.error("[AudioProcessingManager] Failed to load queued batch audio: \(error)", category: .processing)
            if persistedBatch.pendingRecord != nil {
                try await updatePendingOutcome(persistedBatch,
                    text: persistedBatch.pendingRecord?.retainedFirstPass?.text ?? "",
                    transcriptStatus: AudioTranscriptStatus.decodeFailed.rawValue,
                    detectedLanguage: persistedBatch.pendingRecord?.retainedFirstPass?.language,
                    audioVariant: AudioEnhancementVariant.raw.rawValue,
                    qualityFlags: "decode_error"
                )
            }
            return
        }
        let nativeRange: LiveAudioSampleIdentity? = {
            guard persistedBatch.pendingRecord?.requiresVerifiedRecoveryMedia != true else { return nil }
            if let id = persistedBatch.rawBatchID, let proof = nativeFirstPassBatches[id],
               proof.source == batch.source, proof.frameCount * 2 == batch.audioData.count { return proof.range.source }
            guard !persistedBatch.isSpooledToDisk, !batch.sourceMappingIncomplete, batch.sourceRanges.count == 1,
                  let range = batch.sourceRanges.first, range.batchStartSample == 0, range.source.isValid,
                  range.source.sampleCount * 2 == batch.audioData.count else { return nil }
            return range.source
        }()
        if try await reuseNativeFirstPass(persistedBatch, decoded: batch) { return }
        let preflightReader: (any PendingAudioQueueReading)? = automaticQueueReader ?? transcriptionQueries
        guard governor == nil || !(service is MockTranscriptionService) else {
            throw PendingAudioCompletionError.modelUnavailable
        }
        if governor != nil {
            if try await resumeExcerptReview(persistedBatch) { return }
            try await service.initialize()
            try BackgroundProcessingContext.checkCancellation()
            if awaitWindowedExcerpt != nil, let row = persistedBatch.pendingRecord {
                // Only join a SQLite write already in progress. The full recogniser
                // never waits for a preview model.
                if let commit = publishingLate[row.id] { for await _ in commit {} }
                try BackgroundProcessingContext.checkCancellation()
                if let preflightReader, try await !preflightReader.pendingRawBatchMatches(row) { return }
            }
        }
        let savedBatchPath = persistedBatch.savedBatchPath
        let canDeferRepair = governor != nil && persistedBatch.pendingRecord != nil
        let profile: AudioTranscriptionProfile = canDeferRepair && persistedBatch.pendingRecord?.needsFirstPassRepair != true &&
            persistedBatch.pendingRecord?.windowedExcerpt?.rawAttempted != true
            ? .liveFirstPass : .deferredFirstPassRepair

        var nativeFirstPassNeedsCPU = false
        var retainedFaintBlank = false
        if let pending = persistedBatch.pendingRecord, pending.needsFirstPassRepair,
           let preflightReader,
           let current = try await preflightReader.getRetainedFirstPassEntry(id: pending.id),
           current.audioPath == pending.audioPath, current.source == pending.source,
           current.text == pending.retainedFirstPass?.text {
            let flags = current.qualityFlags?.split(separator: ",") ?? []
            nativeFirstPassNeedsCPU = flags.contains(Substring(AudioPreparationMetadata.nativeFirstPassPending))
            // Do not shorten the retry plan of legacy blanks or partials.
            retainedFaintBlank = current.id == pending.id && current.audioVariant == "raw" &&
                current.startTime == pending.startTime && current.endTime == pending.endTime &&
                current.transcriptionPass == 1 && current.transcriptStatus == "needs_repair" &&
                current.qualityFlags == AudioPreparationMetadata.faintBlankPending
        }
        if let media = persistedBatch.verifiedQualityMedia, !media.isCurrent() {
            throw PendingAudioCompletionError.unreadableVerifiedMedia(media.rowID)
        }
        let retryID = retainedFaintBlank ? persistedBatch.pendingRecord?.id : nil
        if let retryID {
            guard quietRetries[retryID] == nil else { return }
            quietRetries[retryID] = QuietRetry()
        }
        defer {
            if let retryID {
                quietRetries.removeValue(forKey: retryID)?.finishing?.continuation.finish()
            }
        }
        do {
            // Step 1: Always attempt transcription. Silence/junk detection is metadata,
            // never a pre-transcription gate, because missed speech is worse than junk.
            let timingAdmission = await excerptTimingAdmission(
                persistedBatch, profile: profile, reader: preflightReader)
            let (decision, excerptReading) = try await AudioTranscriptionRetryPipeline.transcribeBestWithExcerptReading(
                audioData: batch.audioData,
                sampleRate: batch.sampleRate,
                channels: batch.channels,
                transcriptionService: service,
                wordLevel: config.enableWordLevelTimestamps,
                initialPrompt: nil,
                profile: profile,
                retainedFirstPass: persistedBatch.pendingRecord?.retainedFirstPass,
                retainedFirstPassRequiresRawInference: nativeFirstPassNeedsCPU,
                retainedFaintBlank: retainedFaintBlank,
                compareEnhancedSilence: persistedBatch.pendingRecord?.windowedExcerpt?.rawAttempted == true,
                collectExcerptWordTiming: timingAdmission != nil
            )
            try BackgroundProcessingContext.checkCancellation()
            // Charge this opportunity only after the model actually answers.
            // Decode errors, native reuse, failed startup and withdrawn permits
            // leave it due. An old quiet row cannot use the recent check.
            if let row = persistedBatch.pendingRecord, row.id == activePendingRowID {
                if !row.hasSpeechPriority, (0...900).contains(Date().timeIntervalSince(row.startTime)) {
                    firstPassAttemptsSinceQuietCheck = 0
                } else {
                    firstPassAttemptsSinceQuietCheck = min(Self.quietCheckSpacing, firstPassAttemptsSinceQuietCheck + 1)
                }
            }
            let transcription = decision.transcription
            if awaitWindowedExcerpt != nil, let row = persistedBatch.pendingRecord {
                // Join the current write first. A subsequent arrival waits
                // for the short commit only, never for model inference.
                if let retryID { quietRetries[retryID]?.finishing = AsyncStream<Void>.makeStream() }
                if let commit = publishingLate[row.id] { for await _ in commit {} }
                try BackgroundProcessingContext.checkCancellation()
                if let preflightReader, try await !preflightReader.pendingRawBatchMatches(row) {
                    // Live must not wait behind this inference. Reuse the result
                    // only for the same blank and its authenticated original.
                    // Any other change invalidates the completed attempt.
                    guard profile == .deferredFirstPassRepair,
                          let arrival = quietRetries[row.id]?.publication,
                          let updated = row.replacingBlank(with: arrival),
                          try await preflightReader.pendingRawBatchMatches(updated) else { return }
                    if let proof = persistedBatch.verifiedQualityMedia {
                        guard proof.rowID == updated.id, proof.isCurrent(),
                              arrival.matchesRegisteredMedia(proof.manifest) else { return }
                    } else {
                        // A native AAC row may have been read as plain pending
                        // audio. Require the registered bytes and identical PCM
                        // before using its result against the new excerpt.
                        guard let windowedQualityReader, let url = persistedBatch.savedBatchURL else { return }
                        let verified = try await windowedQualityReader.decode(updated, at: url)
                        guard verified.media.isCurrent(), arrival.matchesRegisteredMedia(verified.media.manifest),
                              batch.channels == 1,
                              verified.audio.sampleRate == batch.sampleRate,
                              verified.audio.data == batch.audioData else { return }
                        persistedBatch.verifiedQualityMedia = verified.media
                    }
                    try BackgroundProcessingContext.checkCancellation()
                    persistedBatch.pendingRecord = updated
                }
            }

            let overlap = persistedBatch.pendingRecord.flatMap { pending in
                transcriptionQueries.map { FirstPassOverlap(pending, queries: $0) }
            }
            func preserveDraftIfNeeded(_ candidate: String, confidence: Double? = nil,
                                       hasSavedTiming: Bool = false, allowDirectReview: Bool = false,
                                       publishedWords: [TranscriptionWord]? = nil) async throws -> Bool {
                guard let pending = persistedBatch.pendingRecord, let queries = transcriptionQueries,
                      let rejection = decision.rejectedFirstPassRevision(of: pending, candidate: candidate,
                         confidence: confidence, hasSavedTiming: hasSavedTiming, queries: queries,
                         overlap: overlap, publishedWords: publishedWords) else {
                    return false
                }
                if allowDirectReview, governor != nil, decision.attempts == 1,
                   decision.status == .transcribed, decision.audioVariant == .raw, decision.qualityFlags.isEmpty,
                   TranscriptDisplayText.spokenWords(candidate) != nil,
                   let excerpt = pending.windowedExcerpt,
                   profile == .liveFirstPass || (profile == .deferredFirstPassRepair && excerpt.rawAttempted),
                   let words = TranscriptDisplayText.spokenWords(excerpt.text),
                   AudioTranscriptQualityPolicy.canReviewRetainedWords(words, flags: []),
                   let media = persistedBatch.verifiedQualityMedia, let standaloneExcerptReviewAccess {
                    let access = await standaloneExcerptReviewAccess(media.manifest)
                    let state = access.state
                    // Deferred repair starts with the very same unprompted English
                    // samples and exits on a clean result, before enhancement.
                    // A linked opening, missing words or protected terms need an
                    // independent review. Keep the draft even if that reader is
                    // still loading or disabled. A later review is still eligible.
                    let repeatedRaw = rejection.requiresIndependentReading && decision.languageHint == .english &&
                        transcription.whisperArchitecture == .small && transcription.language == "en"
                    let direct = !excerpt.rawAttempted && (state == .ready || repeatedRaw)
                    if direct {
                        guard try await queueRetainedExcerpt(pending, queries: queries, media: media)
                        else { throw PendingAudioCompletionError.staleRow }
                    } else {
                        // Ordinary repair remains available on a cold start. If we
                        // just completed that repair, the row itself can supply the
                        // first usable independent reading. Only use the latest
                        // clean, unprompted result as evidence for that comparison.
                        guard try await preserveFirstPassDraft(pending, queries: queries, media: media)
                        else { throw PendingAudioCompletionError.staleRow }
                    }
                    if state != .unavailable, let agreement = windowedQualityReader?.agreement,
                       let windows = queries.excerptWindows(rowID: pending.id, manifest: media.manifest, saved: excerpt.text) {
                        let authority = timingAdmission.flatMap { admission in
                            admission.matches(agreement: agreement, media: media, saved: excerpt.text,
                                              windows: windows, authority: access.authority) ? admission.authority : nil
                        }
                        agreement.remember(media: media, start: pending.startTime, saved: excerpt.text,
                                           windows: windows, reading: transcription,
                                           waiting: !direct && !excerpt.rawAttempted && state == .warming,
                                           interiorReading: excerptReading, reviewAuthority: authority)
                        if let authority, let excerptReading, decision.languageHint == .english,
                           excerptReading.text.utf8.elementsEqual(transcription.text.utf8),
                           let grant = queries.excerptGrant(for: pending.id, manifest: media.manifest, saved: excerpt.text) {
                            agreement.endings.remember(excerptReading, pcm: batch.audioData, rowID: pending.id,
                                saved: excerpt.text,
                                media: media, authority: authority, excerptGrant: grant)
                        }
                    }
                    if direct {
                        NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
                    }
                    await noteFreshCommit()
                    return true
                }
                guard try await preserveFirstPassDraft(pending, queries: queries, media: persistedBatch.verifiedQualityMedia) else {
                    throw PendingAudioCompletionError.staleRow
                }
                await noteFreshCommit()
                return true
            }

            if profile == .liveFirstPass, AudioTranscriptionRetryPipeline.needsDeferredFirstPassRepair(decision) {
                if try await preserveDraftIfNeeded(transcription.text) { return }
                // Preserve the raw identity and provisional result in the durable
                // queue. A later historical permit owns enhancement; it cannot
                // consume this fresh turn or loop back into the live lane.
                try await updatePendingOutcome(persistedBatch, text: transcription.text,
                    transcriptStatus: "needs_repair", detectedLanguage: transcription.language,
                    audioVariant: decision.audioVariant.rawValue,
                    qualityFlags: Self.qualityFlags(decision,
                        appending: [AudioPreparationMetadata.firstPassRepairPending]))
                return
            }

            guard decision.shouldStoreText else {
                if try await preserveDraftIfNeeded("") { return }
                if persistedBatch.pendingRecord != nil {
                    let checkedBlank = retainedFaintBlank && decision.attempts == 1 &&
                        decision.audioVariant == .raw &&
                        transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    try await updatePendingOutcome(persistedBatch,
                        text: "",
                        transcriptStatus: decision.status.rawValue,
                        detectedLanguage: transcription.language,
                        audioVariant: decision.audioVariant.rawValue,
                        qualityFlags: checkedBlank ? AudioPreparationMetadata.faintBlankChecked : Self.qualityFlags(decision)
                    )
                }
                return
            }

            let recordedDuration = batch.sampleRate > 0 && batch.channels > 0
                ? Double(batch.audioData.count / 2 / batch.channels) / Double(batch.sampleRate) : nil
            let fullyTimed = SentenceSegmenter.hasCompleteTiming(transcription.words, text: transcription.text,
                coverage: transcription.wordTimingCoverage, duration: recordedDuration)
            var mergedWords = fullyTimed ? transcription.words : []
            var mergedText = transcription.text
            if fullyTimed, let nativeRange, let previous = previousOverlap[batch.source] {
                mergedWords = previous.removingPreviouslySaved(mergedWords, identity: nativeRange, pcm: batch.audioData)
                if mergedWords.isEmpty {
                    try await updatePendingOutcome(persistedBatch, text: "", transcriptStatus: decision.status.rawValue,
                        detectedLanguage: transcription.language, audioVariant: decision.audioVariant.rawValue,
                        qualityFlags: Self.qualityFlags(decision, appending: ["overlap_already_transcribed"]))
                    return
                }
                if mergedWords.count < transcription.words.count { mergedText = mergedWords.map(\.word).joined(separator: " ") }
            }

            guard !mergedText.trimmingCharacters(in: .whitespaces).isEmpty else {
                if try await preserveDraftIfNeeded("") { return }
                if persistedBatch.pendingRecord != nil {
                    try await updatePendingOutcome(persistedBatch,
                        text: transcription.text,
                        transcriptStatus: decision.status.rawValue,
                        detectedLanguage: transcription.language,
                        audioVariant: decision.audioVariant.rawValue,
                        qualityFlags: Self.qualityFlags(decision, appending: ["empty_merged_words"])
                    )
                }
                return
            }

            // Segment merged transcription into sentences
            let sentences = SentenceSegmenter.segment(
                words: mergedWords,
                fullText: mergedText,
                fallbackDuration: recordedDuration,
                wordTimingCoverage: transcription.wordTimingCoverage
            )

            guard !sentences.isEmpty else {
                if try await preserveDraftIfNeeded(mergedText) { return }
                if persistedBatch.pendingRecord != nil {
                    try await updatePendingOutcome(persistedBatch,
                        text: mergedText,
                        transcriptStatus: decision.status.rawValue,
                        detectedLanguage: transcription.language,
                        audioVariant: decision.audioVariant.rawValue,
                        qualityFlags: Self.qualityFlags(decision, appending: ["empty_sentences"])
                    )
                }
                return
            }

            if try await preserveDraftIfNeeded(sentences.map(\.text).joined(separator: " "),
                confidence: firstPassRevisionConfidence(sentences),
                hasSavedTiming: sentences.allSatisfy { !$0.words.isEmpty }, allowDirectReview: true,
                publishedWords: mergedWords.count < transcription.words.count ? sentences.flatMap(\.words) : nil) { return }

            // Step 3: Save to database
            guard let queries = transcriptionQueries else {
                Log.warning("[AudioProcessingManager] Audio storage not configured, skipping save", category: .processing)
                return
            }

            // Sentence clips duplicate the raw batch. Store sentence timing in SQLite
            // and resolve playback against the canonical batch file instead.
            let transcriptAudioPath = AudioStoragePolicy.canonicalTranscriptPath(
                batchAudioPath: savedBatchPath
            )

            // Step 5: Build and batch insert all sentences with audio paths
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
                    startTime: batch.startTimestamp.addingTimeInterval(sentence.startTime),
                    endTime: batch.startTimestamp.addingTimeInterval(sentence.endTime),
                    source: batch.source,
                    confidence: sentence.confidence,
                    words: sentence.words,
                    audioPath: transcriptAudioPath,
                    transcriptionPass: 1,
                    batchAudioPath: savedBatchPath,
                    transcriptStatus: decision.status.rawValue,
                    detectedLanguage: transcription.language,
                    audioVariant: decision.audioVariant.rawValue,
                    qualityFlags: Self.qualityFlags(decision)
                ))
            }

            guard !transcriptionsBatch.isEmpty else {
                if persistedBatch.pendingRecord != nil {
                    try await updatePendingOutcome(persistedBatch,
                        text: mergedText,
                        transcriptStatus: decision.status.rawValue,
                        detectedLanguage: transcription.language,
                        audioVariant: decision.audioVariant.rawValue,
                        qualityFlags: Self.qualityFlags(decision, appending: ["empty_transcription_batch"])
                    )
                }
                return
            }

            try BackgroundProcessingContext.checkCancellation()
            if let pending = persistedBatch.pendingRecord {
                let approved = overlap ?? FirstPassOverlap(pending, queries: queries)
                try await approved.complete(pending, with: transcriptionsBatch,
                    media: persistedBatch.verifiedQualityMedia, queries: queries)
                // Only after the real commit. Never manufacture an ID from
                // the pending row or reuse an enhanced or prompted read.
                if profile == .liveFirstPass, decision.attempts == 1, decision.status == .transcribed,
                   decision.audioVariant == .raw, decision.languageHint == .english, decision.qualityFlags.isEmpty,
                   transcription.hasUnpromptedSmallSpeech, transcriptionsBatch.count == 1,
                   let row = transcriptionsBatch.first, row.words.isEmpty, pending.windowedExcerpt == nil,
                   let media = persistedBatch.verifiedQualityMedia, media.rowID == pending.id,
                   (80_001..<224_000).contains(media.manifest.frameCount),
                   let endings = windowedQualityReader?.agreement?.endings,
                   let id = queries.firstUntimedSentence(replacing: pending.id, manifest: media.manifest) {
                    endings.remember(transcription, pcm: batch.audioData, rowID: id, saved: row.text,
                                     media: media, authority: nil)
                }
            } else {
                _ = try await queries.insertTranscriptionsBatch(transcriptionsBatch)
            }

            if persistedBatch.pendingRecord != nil { await noteFreshCommit() }
            await publishCommittedBatch(persistedBatch)

            // Step 6: Update statistics
            let processingTime = Date().timeIntervalSince(startTime)
            updateStatistics(
                transcription: transcription,
                processingTime: processingTime
            )

            // Step 7: Invoke callback if configured
            if let callback = config.transcriptionCallback {
                let syntheticAudio = CapturedAudio(
                    timestamp: batch.startTimestamp,
                    audioData: batch.audioData,
                    duration: batch.duration,
                    source: batch.source,
                    sampleRate: batch.sampleRate,
                    channels: batch.channels
                )
                await callback(syntheticAudio, transcription)
            }

            previousOverlap[batch.source] = fullyTimed ? nativeRange.map { AudioWordOverlap(identity: $0, words: mergedWords) } : nil

            Log.info("[AudioProcessingManager] Batch transcribed: \(sentences.count) sentences, \(transcription.words.count) words from \(batch.source.rawValue) status=\(decision.status.rawValue) variant=\(decision.audioVariant.rawValue) language=\(transcription.language ?? "unknown") attempts=\(decision.attempts) (\(String(format: "%.1f", batch.duration))s)", category: .processing)

        } catch {
            try BackgroundProcessingContext.checkCancellation()
            if let media = persistedBatch.verifiedQualityMedia, !media.isCurrent() {
                throw PendingAudioCompletionError.unreadableVerifiedMedia(media.rowID)
            }
            throw error
        }
    }

    private static func makeNativeFirstPassProof(for batch: AudioBatch, id: Int64, path: String, digest: String) -> NativeFirstPassBatch? {
        NativeFirstPassBatch(rawBatchID: id, relativePath: path, encodedSHA256: digest,
            frameCount: Int64(batch.audioData.count / (max(batch.channels, 1) * 2)),
            source: batch.source, sampleRate: batch.sampleRate, channels: batch.channels,
            ranges: batch.sourceRanges, mappingIncomplete: batch.sourceMappingIncomplete)
    }

    static func nativeDraftProof(for batch: AudioBatch, providerAvailable: Bool, enabled: () -> Bool,
                                 rawBatchID: Int64?, savedPath: String?, audioDigest: () -> String?)
        -> (NativeDraftReceipt.Proof, NativeFirstPassBatch?) {
        guard providerAvailable else { return (.providerMissing, nil) }
        guard enabled() else { return (.disabled, nil) }
        guard let rawBatchID, let savedPath else { return (.saveMissing, nil) }
        guard let digest = audioDigest() else { return (.audioMissing, nil) }
        if let proof = makeNativeFirstPassProof(for: batch, id: rawBatchID, path: savedPath, digest: digest) {
            return (.eligible, proof)
        }
        guard !batch.sourceMappingIncomplete else { return (.mappingIncomplete, nil) }
        guard let range = batch.sourceRanges.first else { return (.mappingMissing, nil) }
        guard batch.sourceRanges.count == 1 else { return (.mappingSplit, nil) }
        if batch.sampleRate == 16_000, batch.channels == 1, range.source.isValid,
           range.batchStartSample != 0 || range.source.sampleCount != batch.audioData.count / 2 {
            return (.mappingIncomplete, nil)
        }
        return (.ineligible, nil)
    }

    private func removeNativeDraft(_ id: Int64) -> NativeFirstPassBatch? {
        guard let draft = nativeFirstPassBatches.removeValue(forKey: id) else { return nil }
        nativeFirstPassOrder.removeAll { $0 == id }
        return draft
    }

    private static func nativeFileDigest(_ url: URL) -> String? {
        // Bounded even if the path has been replaced since registration.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0, size <= 2 * 1_024 * 1_024,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count == size else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func reuseNativeFirstPass(_ persisted: PersistedAudioBatch, decoded: AudioBatch) async throws -> Bool {
        guard governor != nil, let pending = persisted.pendingRecord, pending.windowedExcerpt == nil,
              !pending.requiresVerifiedRecoveryMedia, !pending.needsFirstPassRepair,
              let proof = removeNativeDraft(pending.id) else { return false }
        var outcome: NativeDraftReceipt.Save? = .providerFailed
        defer { if let outcome { proof.recordSave(outcome) } }
        guard let provider = nativeFirstPassProvider else { return false }
        outcome = .mediaChanged
        guard let url = persisted.savedBatchURL else { return false }
        outcome = .staleRow
        guard pending.audioPath == proof.relativePath, pending.source == proof.source else { return false }
        outcome = .decodeFailed
        guard decoded.source == proof.source, decoded.sampleRate == 16_000, decoded.channels == 1,
              decoded.audioData.count == proof.frameCount * 2 else { return false }
        outcome = .mediaChanged
        guard Self.nativeFileDigest(url) == proof.encodedSHA256 else { return false }
        // Decoding and file identity must both agree with the capture-time proof.
        // This bounded wait belongs to the independent publication task, not
        // capture ingestion or CPU admission. Cancellation preserves the row.
        let version = SavedAACVersion(url)
        let reply: NativeDraftReply
        do { reply = try await provider(proof) }
        catch {
            outcome = .cancelled
            try BackgroundProcessingContext.checkCancellation()
            if !(error is CancellationError) { outcome = .providerFailed }
            return false
        }
        outcome = .cancelled
        try BackgroundProcessingContext.checkCancellation()
        switch reply {
        case .immediate(let result):
            guard let result else { outcome = .noResult; return false }
            outcome = nil
            return try await commitNativeFirstPass(result, proof: proof, persisted: persisted, url: url,
                                                   grant: result.publicationGrant)
        case .pending(let stream):
            guard let version, version.size == pending.audioSize, SavedAACVersion(url) == version else {
                outcome = .mediaChanged
                return false
            }
            // The PCM was already decoded above. Keep only its verified
            // identity while awaiting an ordered finalisation event.
            var saved = persisted.spooledToDisk()
            saved.awaitingWindow = nil
            saved.verifiedQualityMedia = persisted.verifiedQualityMedia
            outcome = .staleRow
            guard saved.isSpooledToDisk, scheduleLateNative(stream, proof: proof, saved: saved,
                                                            url: url, version: version) else { return false }
            outcome = nil // The joined waiter owns the final receipt.
            return false
        }
    }

    private static func lateAnswer(_ stream: AsyncStream<NativeFirstPassText>,
                                   until expiry: ContinuousClock.Instant) async -> NativeFirstPassText? {
        await withTaskGroup(of: NativeFirstPassText?.self) { group in
            group.addTask {
                var replies = stream.makeAsyncIterator()
                return await replies.next()
            }
            group.addTask {
                try? await Task.sleep(until: expiry, clock: .continuous)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    private func scheduleLateNative(_ stream: AsyncStream<NativeFirstPassText>, proof: NativeFirstPassBatch,
                                    saved: PersistedAudioBatch, url: URL, version: SavedAACVersion) -> Bool {
        let id = proof.rawBatchID
        guard let owner = ingestionTask, !owner.isCancelled, !Task.isCancelled,
              nativeDraftsRequested(), lateNativeTasks.count < 4,
              lateNativeTasks[id] == nil, activePendingRowID != id, activeRepairRowID != id else { return false }
        let expiry = ContinuousClock.now.advanced(by: .seconds(4))
        lateNativeTasks[id] = Task(priority: .utility) {
            defer { self.lateNativeTasks[id] = nil }
            let result = await Self.lateAnswer(stream, until: expiry)
            guard !Task.isCancelled, !owner.isCancelled, self.nativeDraftsRequested() else {
                proof.recordSave(.cancelled)
                return
            }
            guard let result, ContinuousClock.now < expiry else {
                proof.recordSave(.noResult)
                return
            }
            guard result.batch == proof, let grant = result.publicationGrant,
                  !result.recognisedRanges.isEmpty, result.recognisedRanges.count <= 128 else {
                proof.recordSave(.invalid)
                return
            }
            guard self.activePendingRowID != id, self.activeRepairRowID != id,
                  self.publishingLate[id] == nil, self.committingNative.insert(id).inserted else {
                proof.recordSave(.staleRow)
                return
            }
            defer { self.finishNativeWrite(id) }
            let live = self.nativeDraftsRequested
            let checked = grant.checkingLateOriginal {
                !owner.isCancelled && ContinuousClock.now < expiry && live() && SavedAACVersion(url) == version
            }
            // The shared writer verifies the original digest and guarded row
            // and reports any failure. CPU fallback retains an unchanged row.
            _ = try? await self.commitNativeFirstPass(result, proof: proof, persisted: saved, url: url, grant: checked)
        }
        return true
    }

    private func finishNativeWrite(_ id: Int64) {
        if committingNative.remove(id) != nil { nativeWriteRevision &+= 1 }
    }

    private func commitNativeFirstPass(_ result: NativeFirstPassText, proof: NativeFirstPassBatch,
                                       persisted: PersistedAudioBatch, url: URL, grant: NativeFirstPassGrant?) async throws -> Bool {
        var outcome: NativeDraftReceipt.Save? = .cancelled
        defer { if let outcome { proof.recordSave(outcome) } }
        try BackgroundProcessingContext.checkCancellation()
        guard result.batch == proof else { outcome = .invalid; return false }
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { outcome = .empty; return false }
        guard result.text.utf8.count <= 32_768 else { outcome = .invalid; return false }
        guard Self.nativeFileDigest(url) == proof.encodedSHA256 else { outcome = .mediaChanged; return false }
        do {
            try await updatePendingOutcome(persisted, text: result.text, transcriptStatus: "needs_repair",
                detectedLanguage: nil, audioVariant: AudioEnhancementVariant.raw.rawValue,
                qualityFlags: AudioPreparationMetadata.nativeFirstPassPending + "," + AudioPreparationMetadata.firstPassRepairPending,
                nativeSpeechRanges: result.recognisedRanges, nativeUpdateRanges: result.nativeUpdateRanges,
                nativePublicationGrant: grant, nativeDraft: proof)
            outcome = nil // The writer has already reported its outcome.
        } catch {
            switch error {
            case is CancellationError: outcome = .cancelled
            case PendingAudioCompletionError.staleRow: outcome = .staleRow
            default: outcome = .writeFailed
            }
            throw error
        }
        return true
    }

    private func updatePendingOutcome(_ persisted: PersistedAudioBatch, text: String,
        transcriptStatus: String, detectedLanguage: String?, audioVariant: String, qualityFlags: String?,
        nativeSpeechRanges: [Range<Int64>] = [], nativeUpdateRanges: [Range<Int64>] = [],
        nativePublicationGrant: NativeFirstPassGrant? = nil, nativeDraft: NativeFirstPassBatch? = nil) async throws {
        try BackgroundProcessingContext.checkCancellation()
        guard let pending = persisted.pendingRecord, let queries = transcriptionQueries else {
            nativeDraft?.recordSave(.writeFailed)
            return
        }
        guard try await queries.updatePendingRawBatchOutcome(pending, text: text,
            transcriptStatus: transcriptStatus, detectedLanguage: detectedLanguage,
            audioVariant: audioVariant, qualityFlags: qualityFlags,
            cancellation: BackgroundProcessingContext.permit?.cancellation,
            verifiedExcerptMedia: persisted.verifiedQualityMedia, nativeSpeechRanges: nativeSpeechRanges,
            nativeUpdateRanges: nativeUpdateRanges, nativePublicationGrant: nativePublicationGrant) else {
            throw PendingAudioCompletionError.staleRow
        }
        // Optional companion enrichment happens after the durable commit.
        // It must not hold the row away from the next quality pass.
        if nativePublicationGrant?.requiresUntouchedRecording == true { finishNativeWrite(pending.id) }
        nativeDraft?.recordSave(.committed)
        switch transcriptStatus {
        case "needs_repair", AudioTranscriptStatus.transcribed.rawValue, AudioTranscriptStatus.needsReview.rawValue,
             AudioTranscriptStatus.probableSilence.rawValue, AudioTranscriptStatus.probableJunk.rawValue,
             AudioTranscriptStatus.languageUncertain.rawValue:
            await noteFreshCommit()
        default: break
        }
        // An uncertain but retained first pass is still evidence. Later repair may improve it.
        if !text.isEmpty { await publishCommittedBatch(persisted) }
    }

    private func publishCommittedBatch(_ persisted: PersistedAudioBatch) async {
        // Local text publication must never wait for optional companion enrichment.
        NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
        let latency = Date().timeIntervalSince(persisted.batch.endTimestamp)
        if latency.isFinite && latency >= 0 {
            Log.recordLatency(persisted.pendingRecord?.needsFirstPassRepair == true
                ? "audio_repair_capture_to_text" : "audio_first_pass_capture_to_text",
                valueMs: latency * 1_000, category: .processing)
        }
        guard let callback = onCommittedBatch, let path = persisted.savedBatchPath,
              let queries = transcriptionQueries else { return }
        do {
            let rows = try await queries.getContextBatchEntries(batchAudioPath: path)
            guard !rows.isEmpty else { return }
            try await callback(.init(relativePath: path, source: persisted.batch.source, records: rows))
        } catch {
            hasCommittedBatchCallbackFailure = true
            Log.warning("Optional companion publication failed; committed audio and text are retained", category: .processing)
        }
    }

    private func updateStatistics(transcription: DetailedTranscriptionResult, processingTime: TimeInterval) {
        let wordCount = transcription.words.count
        let totalConfidence = transcription.words.reduce(0.0) { $0 + ($1.confidence ?? 0) }
        let avgConfidence = wordCount > 0 ? totalConfidence / Double(wordCount) : 0

        let prevTotalSamples = Double(statistics.totalAudioSamplesProcessed)
        let prevAvgConfidence = statistics.averageConfidence

        statistics = AudioProcessingStatistics(
            totalAudioSamplesProcessed: statistics.totalAudioSamplesProcessed + 1,
            totalTranscriptionsGenerated: statistics.totalTranscriptionsGenerated + 1,
            totalWordsTranscribed: statistics.totalWordsTranscribed + wordCount,
            totalProcessingTime: statistics.totalProcessingTime + processingTime,
            averageConfidence: (prevAvgConfidence * prevTotalSamples + avgConfidence) / (prevTotalSamples + 1),
            lastProcessedAt: Date()
        )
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

        // Common single-word/short whisper hallucinations (exact match)
        let knownExact: Set<String> = [
            "thank you", "thanks", "thank", "you", "bye",
            "uh", "um", "oh", "i'm", "so", "okay", "ok"
        ]
        if knownExact.contains(lower) {
            return true
        }

        // Phrases that indicate whisper hallucination (substring match)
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
            if lower.contains(phrase) {
                return true
            }
        }

        // Very short text (< 4 real words) is likely not meaningful speech
        let words = trimmed.split(separator: " ").map(String.init)
        if words.count <= 2 {
            return true
        }

        guard words.count >= 4 else { return false }

        // Check if any 2-4 word phrase repeats more than 3 times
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

        // Check if text is mostly a single repeated word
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

    private func loadBatchForTranscription(_ persistedBatch: PersistedAudioBatch) throws -> AudioBatch {
        guard persistedBatch.isSpooledToDisk else {
            return persistedBatch.batch
        }
        guard let savedBatchURL = persistedBatch.savedBatchURL else {
            return persistedBatch.batch
        }

        let decoded = try AudioFileDecoder.decodeToPCM(
            fileURL: savedBatchURL
        )
        return AudioBatch(
            audioData: decoded.data,
            source: persistedBatch.batch.source,
            startTimestamp: persistedBatch.batch.startTimestamp,
            endTimestamp: persistedBatch.batch.endTimestamp,
            duration: decoded.duration,
            sampleRate: decoded.sampleRate,
            channels: 1
        )
    }

    // MARK: - Configuration

    public func updateConfig(_ config: AudioProcessingConfig) {
        self.config = config
    }

    public func getConfig() -> AudioProcessingConfig {
        return config
    }

    // MARK: - Statistics

    public func getStatistics() -> AudioProcessingStatistics {
        return statistics
    }

    public func resetStatistics() {
        statistics = AudioProcessingStatistics(
            totalAudioSamplesProcessed: 0,
            totalTranscriptionsGenerated: 0,
            totalWordsTranscribed: 0,
            totalProcessingTime: 0,
            averageConfidence: 0,
            lastProcessedAt: nil
        )
    }

    // MARK: - State

    public var isCurrentlyProcessing: Bool {
        return isProcessing
    }
}

// MARK: - Configuration

public struct AudioProcessingConfig: Sendable {
    /// Enable word-level timestamps (more expensive but more accurate)
    public let enableWordLevelTimestamps: Bool

    /// Minimum confidence threshold (0-1) to store transcription
    public let minimumConfidence: Double

    /// Maximum audio buffer size before forcing transcription (seconds).
    /// Shorter live batches reduce silence dilution and dashboard latency.
    public let maxBufferDuration: Double

    /// Maximum number of persisted batches to hold in memory for immediate live transcription.
    /// When this saturates, the raw batch remains pending on disk/DB for backfill.
    public let maxQueuedLiveTranscriptionBatches: Int

    /// Callback invoked after each transcription
    public let transcriptionCallback: (@Sendable (CapturedAudio, DetailedTranscriptionResult) async -> Void)?

    public init(
        enableWordLevelTimestamps: Bool = true,
        minimumConfidence: Double = 0.5,
        maxBufferDuration: Double = 15.0,
        maxQueuedLiveTranscriptionBatches: Int = 12,
        transcriptionCallback: (@Sendable (CapturedAudio, DetailedTranscriptionResult) async -> Void)? = nil
    ) {
        self.enableWordLevelTimestamps = enableWordLevelTimestamps
        self.minimumConfidence = minimumConfidence
        self.maxBufferDuration = maxBufferDuration
        self.maxQueuedLiveTranscriptionBatches = max(0, maxQueuedLiveTranscriptionBatches)
        self.transcriptionCallback = transcriptionCallback
    }

    public static let `default` = AudioProcessingConfig()
}

// MARK: - Statistics

public struct AudioProcessingStatistics: Sendable {
    public let totalAudioSamplesProcessed: Int
    public let totalTranscriptionsGenerated: Int
    public let totalWordsTranscribed: Int
    public let totalProcessingTime: TimeInterval
    public let averageConfidence: Double
    public let lastProcessedAt: Date?

    public var averageProcessingTimePerSample: TimeInterval {
        guard totalAudioSamplesProcessed > 0 else { return 0 }
        return totalProcessingTime / Double(totalAudioSamplesProcessed)
    }

    public var averageWordsPerTranscription: Double {
        guard totalTranscriptionsGenerated > 0 else { return 0 }
        return Double(totalWordsTranscribed) / Double(totalTranscriptionsGenerated)
    }
}

extension AudioBatch {
    package func recoveryIntent(id: UUID, path: String, bytes: Int64, digest: String,
                                deferForLowEnergy: Bool) -> RecoveryRecording {
        let frames = Int64(audioData.count / 2)
        let aac = RegisteredAACPath.journalID(path) != nil
        // Showing the review control is optional. The tap clock is still
        // needed to distinguish new speech from a previously erased interval.
        // Never substitute a civil timestamp for missing hardware samples.
        let map = recoverySampleMap.flatMap { candidate in
            candidate.frames(in: 0..<UInt64.max, boot: candidate.boot, frameCount: frames) == 0..<frames
                ? candidate : nil
        }
        return RecoveryRecording(id: id, relativePath: path, bytes: bytes, start: startTimestamp,
            end: endTimestamp, source: source, frameCount: frames, sha256: digest, sourceRanges: sourceRanges,
            sourceMappingIncomplete: sourceMappingIncomplete, privacySampleMap: map,
            deferForLowEnergy: deferForLowEnergy,
            originalZeroCoverage: aac && !sourceMappingIncomplete ? originalZeroCoverage : nil)
    }
}
