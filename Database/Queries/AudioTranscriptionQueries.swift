import CryptoKit
import Foundation
import SQLCipher
import Shared

/// Current pipeline version — bump this whenever transcription logic changes
/// (sentence segmentation thresholds, overlap merge, whisper params, etc.)
/// Records with pipeline_version < CURRENT_PIPELINE_VERSION are auto-reset
/// to pass-1 at startup so they get re-processed with the current logic.
///
/// Version history:
/// - 1: Initial (pre-overlap-merge, pre-suppress_nst-fix)
/// - 2: Audio overlap merge in pass-2/pass-3 + suppress_nst=false + relaxed sentence segmentation
///      (REGRESSED: audio overlap prepend in refinement caused jumbled output)
/// - 3: Text-only initial_prompt in pass-2/pass-3, no audio prepend (fixes jumbling)
/// - 4: Recall-first transcription: no pre-transcription silence gate, metadata status/provenance
/// - 5: Recall-first whisper params: decoder no-speech gate disabled for quiet speech
/// - 6: Auto language maps to multilingual transcription, not detect-language-only mode
/// - 7: Sound-effect captions stay out of live transcripts; refinement skips noise/review rows
/// - 8: Short wrapped ambient captions like "(fire crackling)" are treated as repair artifacts
/// - 9: Punctuation-only decoder artifacts like "[" and "]" are treated as junk
public let CURRENT_PIPELINE_VERSION: Int = 9

/// Content-free failures for bounded context reads. Busy means the connection
/// mutex was unavailable or SQLite could not acquire a lock for automatic refinement.
public enum AudioContextReadError: Error, Sendable, Equatable {
    case connectionBusy
    case budgetExceeded
    case invalidContinuation
    case closed
}

/// Database queries for audio transcription storage and retrieval
/// Owner: DATABASE agent
public actor AudioTranscriptionQueries {
    /// Only automatic local review carries this revocable enrolment authority.
    @TaskLocal package static var automaticReviewAdmission: NativeMutationFence?
    @TaskLocal package static var olderCaptionReview: (@Sendable (String) -> Bool)?

    private static var olderCaptionClassifier: (@Sendable (String) -> Bool)? {
        guard automaticReviewAdmission != nil, !automaticRecoveryOnly, earlierReview == nil,
              !BackgroundProcessingContext.explicitRequest else { return nil }
        return olderCaptionReview
    }

    /// Includes the unconsumed lookahead row. No request drains old history to
    /// prove that a long recording cannot overlap the selected interval.
    public nonisolated static let contextCandidateLimit = 512
    private static let conversationCandidateLimit = 32_768

    private let db: OpaquePointer
    private let conversationLineage: ConversationAudioLineage?

    package nonisolated func excerptGrant(for rowID: Int64, manifest: AudioMediaManifest,
                                          saved: String) -> ConversationExcerptGrant? {
        conversationLineage?.excerptGrant(for: rowID, manifest: manifest, saved: saved)
    }

    package nonisolated func firstUntimedSentence(replacing rawID: Int64, manifest: AudioMediaManifest) -> Int64? {
        conversationLineage?.firstUntimedSentence(replacing: rawID, manifest: manifest)
    }

    package nonisolated func hasLinkedOpening(_ batch: UntranscribedBatch) -> Bool {
        conversationLineage?.hasLinkedOpening(batch) == true
    }

    package nonisolated func neighbouringSpeech(for batch: UntranscribedBatch) -> NeighbouringSpeech? {
        guard let excerpt = batch.windowedExcerpt else { return nil }
        return conversationLineage?.neighbouringSpeech(id: batch.id, path: batch.audioPath,
                                                       source: batch.source, saved: excerpt.text)
    }

    package nonisolated func neighbouringSpeech(for recording: RefinementRecording,
                                                 confirmedEnding: Bool = false) -> NeighbouringSpeech? {
        guard let path = recording.rows.first?.audioPath, recording.rows.allSatisfy({ $0.audioPath == path })
        else { return nil }
        return conversationLineage?.neighbouringSpeech(id: recording.retainedWindowedExcerptID, path: path,
            source: recording.source, saved: recording.inputText, ids: recording.orderedInput.map(\.id),
            pass: recording.inputPass, confirmedEnding: confirmedEnding)
    }

    public nonisolated func excerptWindows(rowID: Int64, manifest: AudioMediaManifest, saved: String) -> [Range<Int64>]? {
        conversationLineage?.excerptWindows(rowID: rowID, manifest: manifest, saved: saved)
    }

    public nonisolated func liveReadingWindows(for recording: RefinementRecording,
                                              manifest: AudioMediaManifest) -> [Range<Int64>?]? {
        guard recording.hasLiveWordOrigin, recording.source == manifest.source else { return nil }
        if let rawID = recording.retainedWindowedExcerptID {
            return excerptWindows(rowID: rawID, manifest: manifest, saved: recording.inputText)?.map(Optional.some)
        }
        return conversationLineage?.readingWindows(ids: recording.orderedInput.map(\.id), pass: recording.inputPass,
                                                    manifest: manifest, saved: recording.inputText)
    }
    private let contextReaderID = UUID()
    // Selection and publication own different database connections. The
    // comparison key is process-local, shared by those two readers only in memory.
    private static let olderCaptionSelectionKey = SymmetricKey(size: .bits256)
    #if DEBUG
    private var pendingTransactionWillCommitForTesting: (@Sendable () -> Void)?
    func setPendingTransactionWillCommitForTesting(_ hook: (@Sendable () -> Void)?) {
        pendingTransactionWillCommitForTesting = hook
    }
    #endif

    public init(db: OpaquePointer, conversationLineage: ConversationAudioLineage? = nil) {
        self.db = db
        self.conversationLineage = conversationLineage
    }

    public typealias TranscriptionBatchRecord = (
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
    )

    private static func hasProtectedWordingFlag(_ flags: String?) -> Bool {
        flags?.split(separator: ",").contains {
            $0 == AudioPreparationMetadata.spellingRevisionToken || $0 == AudioPreparationMetadata.localConfirmedWording ||
                $0.hasPrefix(olderCaptionPromotionToken)
        } == true
    }

    /// Replace an exact, still-pending raw row once. No transaction suspension or schema change.
    public func completePendingRawBatch(
        _ batch: UntranscribedBatch,
        with transcriptions: [TranscriptionBatchRecord],
        cancellation: BackgroundProcessingCancellation? = nil,
        verifiedExcerptMedia: UntranscribedBatch.VerifiedMedia? = nil
    ) throws -> Bool {
        guard !transcriptions.isEmpty else { return false }
        guard transcriptions.count <= 1_024, transcriptions.allSatisfy({
            $0.batchAudioPath == batch.audioPath && $0.audioPath == batch.audioPath &&
            $0.source == batch.source && $0.transcriptionPass == 1
        }) else {
            throw DatabaseError.queryExecutionFailed("Pending audio completion must retain its canonical media/source")
        }
        // Completing a full untimed reading can retire the raw row. Preserve
        // the need to check the location of its live words, including after
        // the in-memory source windows expire. The marker grants no access.
        let inheritedLiveWords = batch.windowedExcerpt != nil &&
            transcriptions.count == 1 && transcriptions[0].words.isEmpty
        var inserted = [Int64]()
        let committed = try mutatePendingRawBatch(batch, cancellation: cancellation, verifiedExcerptMedia: verifiedExcerptMedia) {
            for item in transcriptions {
                let flags = inheritedLiveWords
                    ? [item.qualityFlags, AudioPreparationMetadata.untimedLiveOrigin]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ",")
                    : item.qualityFlags
                let id = try insertTranscription(sessionID: item.sessionID, text: item.text,
                    startTime: item.startTime, endTime: item.endTime, source: item.source,
                    confidence: item.confidence, words: item.words, audioPath: item.audioPath,
                    transcriptionPass: item.transcriptionPass, batchAudioPath: item.batchAudioPath,
                    transcriptStatus: item.transcriptStatus, detectedLanguage: item.detectedLanguage,
                    audioVariant: item.audioVariant, qualityFlags: flags)
                inserted.append(id)
            }
            guard try deleteTranscription(id: batch.id) else {
                throw DatabaseError.queryExecutionFailed("Original pending audio row was not deleted")
            }
            if batch.needsFirstPassRepair {
                recordPreparationMetric(outcome: "repair_completed", source: batch.source)
            }
        }
        if committed { conversationLineage?.savedSentences(inserted, transcriptions, replacing: batch) }
        return committed
    }

    /// An expensive repair already ran. Read its retained metadata inside the
    /// same fenced writer transaction that retires the pending flag. A brief
    /// busy foreground read must not turn this into another inference job.
    package func finishRetainedRepair(_ batch: UntranscribedBatch,
        cancellation: BackgroundProcessingCancellation?, media: UntranscribedBatch.VerifiedMedia?,
        flags: @Sendable (AudioTranscription) -> String?) throws -> Bool {
        guard let draft = batch.retainedFirstPass, batch.windowedExcerpt == nil else { return false }
        do {
            return try mutatePendingRawBatch(batch, cancellation: cancellation, verifiedExcerptMedia: media) {
                guard let row = try readContextEntry(id: batch.id, latestOnly: false),
                      row.batchAudioPath == nil, row.transcriptStatus == "needs_repair",
                      row.source == batch.source, row.audioPath?.utf8.elementsEqual(batch.audioPath.utf8) == true,
                      row.text.utf8.elementsEqual(draft.text.utf8), row.detectedLanguage == draft.language
                else { throw RetainedRepairConflict.changedRow }
                try updateBatchOutcome(id: row.id, text: row.text, transcriptStatus: "needs_review",
                    detectedLanguage: row.detectedLanguage, audioVariant: row.audioVariant ?? "raw",
                    qualityFlags: flags(row), requireChangedRow: true)
                recordPreparationMetric(outcome: "repair_completed", source: batch.source)
            }
        } catch RetainedRepairConflict.changedRow { return false }
    }

    private enum RetainedRepairConflict: Error { case changedRow }

    /// Classify only the same pending row; deleted/completed audio cannot be resurrected.
    public func updatePendingRawBatchOutcome(
        _ batch: UntranscribedBatch, text: String, transcriptStatus: String,
        detectedLanguage: String?, audioVariant: String, qualityFlags: String?,
        cancellation: BackgroundProcessingCancellation? = nil,
        verifiedExcerptMedia: UntranscribedBatch.VerifiedMedia? = nil,
        nativeSpeechRanges: [Range<Int64>] = [],
        nativeUpdateRanges: [Range<Int64>] = [],
        nativePublicationGrant: NativeFirstPassGrant? = nil
    ) throws -> Bool {
        // A failed decode did not examine the full recording. The manager's
        // ordinary failure backoff retains the exact row and audio for retry.
        if batch.windowedExcerpt != nil || batch.requiresVerifiedRecoveryMedia || batch.requiresVerifiedRecoveryPCM,
           transcriptStatus == "decode_failed" { return false }
        let committed = try mutatePendingRawBatch(batch, cancellation: cancellation,
                verifiedExcerptMedia: verifiedExcerptMedia, nativePublicationGrant: nativePublicationGrant) {
            if let excerpt = batch.windowedExcerpt, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // A blank raw attempt can still require normal enhanced repair.
                // Once quality finishes without words, retain the partial text
                // for review without retrying it or declaring the whole file silent.
                let retry = !excerpt.rawAttempted
                try updateBatchOutcome(id: batch.id, text: excerpt.text,
                    transcriptStatus: retry ? "needs_repair" : "needs_review", detectedLanguage: nil,
                    audioVariant: "raw", qualityFlags: retry ? AudioPreparationMetadata.windowedExcerpt
                        : AudioPreparationMetadata.reviewedWindowedExcerpt, requireChangedRow: true)
                recordPreparationMetric(outcome: retry ? "windowed_excerpt_repair_queued" : "windowed_excerpt_retained", source: batch.source)
                return
            }
            try updateBatchOutcome(id: batch.id, text: text, transcriptStatus: transcriptStatus,
                detectedLanguage: detectedLanguage, audioVariant: audioVariant, qualityFlags: qualityFlags,
                requireChangedRow: true)
            if transcriptStatus == "needs_repair",
               qualityFlags?.split(separator: ",").contains(Substring(AudioPreparationMetadata.firstPassRepairPending)) == true {
                recordPreparationMetric(outcome: "repair_queued", source: batch.source)
            } else if batch.needsFirstPassRepair {
                recordPreparationMetric(outcome: transcriptStatus == "decode_failed"
                    ? "repair_decode_failed" : "repair_completed", source: batch.source)
            }
        }
        if committed, !batch.needsFirstPassRepair, batch.windowedExcerpt == nil,
           transcriptStatus == "needs_repair",
           qualityFlags?.split(separator: ",").contains(Substring(AudioPreparationMetadata.nativeFirstPassPending)) == true,
           !nativeSpeechRanges.isEmpty || !nativeUpdateRanges.isEmpty {
            conversationLineage?.savedNativeRanges(nativeSpeechRanges, updateRanges: nativeUpdateRanges, text: text, for: batch)
        }
        return committed
    }

    /// Only the original empty placeholder or the exact prior draft from this
    /// publication can change. A full pass, edit or privacy change wins the race.
    public func publishWindowedExcerpt(_ excerpt: WindowedRecordingExcerpt, for batch: UntranscribedBatch,
                                       registeredMedia: AudioMediaManifest, replacing previous: WindowedRecordingExcerpt? = nil,
                                       mediaIsCurrent: @escaping @Sendable () -> Bool) throws -> Bool {
        let proof = excerpt.recording
        guard excerpt.matchesRegisteredMedia(registeredMedia),
              proof.rawBatchID == batch.id, proof.relativePath == batch.audioPath, proof.source == batch.source,
              batch.windowedExcerpt == nil, batch.retainedFirstPass == nil else { return false }
        if let previous, !excerpt.extends(previous) { return false }
        let media = UntranscribedBatch.VerifiedMedia(rowID: batch.id, manifest: registeredMedia, isCurrent: mediaIsCurrent)
        // A first read or its one quiet retry can finish before Live delivers
        // the words. Classify the row inside the same writer transaction. A
        // foreground read between transactions can fail busy and lose the draft.
        let committed = try mutatePendingRawBatch(batch, cancellation: nil, excerpt: excerpt,
                verifiedExcerptMedia: media, mediaIsCurrent: mediaIsCurrent) {
            let prior: String
            if previous != nil {
                // Do not absorb edits, independent reviews or other passages.
                prior = """
                    detected_language IS NULL AND audio_variant='raw'
                    AND ((transcript_status IN ('pending','needs_repair')
                          AND quality_flags='\(AudioPreparationMetadata.windowedExcerpt)')
                      OR (transcript_status='needs_review'
                          AND quality_flags='\(AudioPreparationMetadata.reviewedWindowedExcerpt)'))
                    """
            } else {
                prior = """
                    audio_variant='raw' AND (
                      (transcript_status='pending' AND detected_language IS NULL AND
                       (quality_flags IS NULL OR quality_flags='\(AudioPreparationMetadata.lowEnergyPending)'))
                      OR (transcript_status='needs_repair' AND quality_flags='\(AudioPreparationMetadata.faintBlankPending)')
                      OR (transcript_status IN ('probable_silence','needs_review')
                          AND quality_flags='\(AudioPreparationMetadata.faintBlankChecked)'))
                    """
            }
            // A completed empty recheck must neither erase confirmed Live
            // words nor charge another repair. A queued repair stays queued.
            try PipelineSQL.execute(db, """
                UPDATE audio_captures SET text=?, detected_language=NULL,
                    quality_flags=CASE WHEN transcript_status IN ('needs_review','probable_silence')
                                       THEN ? ELSE ? END,
                    transcript_status=CASE WHEN transcript_status='probable_silence'
                                           THEN 'needs_review' ELSE transcript_status END
                WHERE id=? AND text=? AND transcription_pass=1
                AND batch_audio_path IS NULL AND session_id IS NULL AND confidence IS NULL
                AND (\(prior))
                AND NOT EXISTS (SELECT 1 FROM audio_captures other
                    WHERE other.batch_audio_path=? AND other.id != audio_captures.id)
                """, [.text(excerpt.text), .text(AudioPreparationMetadata.reviewedWindowedExcerpt),
                      .text(AudioPreparationMetadata.windowedExcerpt), .integer(batch.id),
                      .text(previous?.text ?? ""), .text(batch.audioPath)])
            guard sqlite3_changes(db) == 1 else { throw WindowedExcerptConflict.changedRow }
            if previous == nil {
                recordPreparationMetric(outcome: "windowed_excerpt_saved", source: batch.source)
            }
        }
        if committed { conversationLineage?.savedExcerpt(excerpt, manifest: registeredMedia) }
        return committed
    }

    private enum WindowedExcerptConflict: Error { case changedRow }

    private func recordPreparationMetric(outcome: String, source: AudioSource) {
        // Categorical accounting must not prevent durable recording or expose
        // captured text, timestamps, names or media paths.
        do {
            try DailyMetricsQueries.recordEvent(db: db, metricType: .audioPreparation,
                metadata: "{\"outcome\":\"\(outcome)\",\"source\":\"\(source.rawValue)\"}")
        } catch {
            Log.warning("[AudioTranscriptionQueries] Preparation metric could not be recorded", category: .database)
        }
    }

    private func mutatePendingRawBatch(_ batch: UntranscribedBatch,
        cancellation: BackgroundProcessingCancellation?, excerpt: WindowedRecordingExcerpt? = nil,
        verifiedExcerptMedia: UntranscribedBatch.VerifiedMedia? = nil,
        nativePublicationGrant: NativeFirstPassGrant? = nil,
        mediaIsCurrent: () -> Bool = { true }, operation: () throws -> Void) throws -> Bool {
        func checkCancellation() throws {
            try Task.checkCancellation()
            if cancellation?.isCancelled == true { throw CancellationError() }
        }
        try checkCancellation()
        // FULLMUTEX serializes individual SQLite calls. Keep its recursive mutex for
        // the complete transaction so another actor sharing this pointer cannot write
        // into a transaction whose cancellation may roll back.
        guard let mutex = sqlite3_db_mutex(db) else {
            throw DatabaseError.queryExecutionFailed("Pending audio requires a serialized SQLite connection")
        }
        sqlite3_mutex_enter(mutex)
        defer { sqlite3_mutex_leave(mutex) }
        try checkCancellation()
        try executeStatement("BEGIN IMMEDIATE TRANSACTION;")
        var committed = false
        defer { if !committed { try? executeStatement("ROLLBACK;") } }
        if let excerpt {
            // The Live update compares its own exact prior state. It also
            // needs the same privacy-filtered recording identity as a worker.
            guard try rawRecordingMatches(batch), try RecallSQL.nativeStore(db) == excerpt.storeID else { return false }
        } else {
            guard try pendingRawBatchMatches(batch) else { return false }
            if nativePublicationGrant?.requiresUntouchedRecording == true {
                // A late response has already yielded priority to other
                // writers. It may fill only the original empty slot.
                guard try rawRecordingMatches(batch, predicate: """
                    AND text='' AND transcription_pass=1 AND transcript_status='pending'
                    AND batch_audio_path IS NULL AND session_id IS NULL AND confidence IS NULL
                    AND audio_variant='raw' AND detected_language IS NULL
                    AND (quality_flags IS NULL OR quality_flags='\(AudioPreparationMetadata.lowEnergyPending)')
                    """), try localWordingOwnsPath(batch.audioPath, rawID: batch.id) else { return false }
            }
        }
        let original = try RecoveryReviewSources.needsOriginalProof(db, id: batch.id, path: batch.audioPath)
        let registeredOriginal = verifiedExcerptMedia != nil && AudioRecoveryPath.isRecording(batch.audioPath)
        let needsRecoveryProof = batch.requiresVerifiedRecoveryMedia || batch.requiresVerifiedRecoveryPCM || original || registeredOriginal
        let verifiesRegisteredAAC = excerpt == nil && batch.windowedExcerpt == nil && !needsRecoveryProof
        // The native and queue paths both carry the registered media. A
        // recogniser grant alone does not prove which recording it belongs to.
        if verifiesRegisteredAAC, RegisteredAACPath.requiresManifest(batch.audioPath),
           verifiedExcerptMedia == nil { return false }
        if let selected = batch.selectedPendingRow, verifiedExcerptMedia?.selectedRecording != selected { return false }
        if let media = verifiedExcerptMedia, let row = media.selectedRecording {
            guard verifiesRegisteredAAC ||
                  (excerpt == nil && batch.windowedExcerpt == nil && (registeredOriginal || batch.requiresVerifiedRecoveryMedia)),
                  let current = try readSelectedPendingRecording(row, storeID: media.manifest.nativeStoreID),
                  current.id == batch.id, current.audioPath.utf8.elementsEqual(batch.audioPath.utf8),
                  current.source == batch.source, current.startTimeMilliseconds == batch.startTimeMilliseconds,
                  current.endTimeMilliseconds == batch.endTimeMilliseconds, current.audioSize == batch.audioSize else { return false }
        }
        if batch.windowedExcerpt != nil || needsRecoveryProof {
            guard let media = verifiedExcerptMedia, media.rowID == batch.id,
                  media.manifest.relativePath.utf8.elementsEqual(batch.audioPath.utf8),
                  media.manifest.source == batch.source, try RecallSQL.nativeStore(db) == media.manifest.nativeStoreID,
                  media.isCurrent() else { return false }
            if needsRecoveryProof {
                // A draft or a revision of the same live excerpt already holds
                // the capture owner's publication fence through COMMIT.
                guard media.privacyFence != nil || excerpt != nil,
                      try recoveryManifestMatches(batch, manifest: media.manifest) else { return false }
            }
        }
        if verifiesRegisteredAAC, let media = verifiedExcerptMedia {
            guard media.privacyFence != nil, media.rowID == batch.id, media.isCurrent(),
                  try registeredPendingAACMatches(batch, manifest: media.manifest) else { return false }
            do { try AudioPrivacySQL.requireAccessibleManifest(db, manifest: media.manifest) }
            catch AudioPrivacyIntervalError.conflict { return false }
            catch AudioPrivacyIntervalError.unavailable { return false }
        }
        do { try operation() } catch WindowedExcerptConflict.changedRow { return false }
        #if DEBUG
        pendingTransactionWillCommitForTesting?()
        #endif
        try checkCancellation()
        if let media = verifiedExcerptMedia, !media.isCurrent() { return false }
        func commit() throws -> Bool {
            try commitAudioTransaction(privacyFence: verifiedExcerptMedia?.privacyFence)
        }
        if let excerpt {
            guard mediaIsCurrent() else { return false }
            committed = try excerpt.withPublicationAdmission(commit)
        } else if let nativePublicationGrant {
            // A finished recogniser result can outlive its source. Join the
            // commit only, never the AAC decode or any SQLite writer wait.
            committed = try nativePublicationGrant.withPublicationAdmission(commit)
        } else {
            committed = try commit()
        }
        return committed
    }

    /// The sidecar registers native sample ranges. The verified decoder checks
    /// the AAC container and byte count, while this writer checks the raw row's
    /// saved size and the registered sample mapping before accepting the result.
    private func registeredPendingAACMatches(_ batch: UntranscribedBatch, manifest: AudioMediaManifest) throws -> Bool {
        guard batch.audioSize > 0,
              Self.isCanonicalPendingAACPath(batch.audioPath, source: batch.source, start: batch.startTimeMilliseconds),
              !manifest.hasRecoveryPCMOrigin, manifest.source == batch.source,
              manifest.relativePath.utf8.elementsEqual(batch.audioPath.utf8),
              try RecallSQL.nativeStore(db) == manifest.nativeStoreID,
              manifest.sampleRate == 16_000, (1...1_920_000).contains(manifest.frameCount),
              (1...256).contains(manifest.sourceRanges.count), (try? CompanionBounds.digest(manifest.sha256)) != nil,
              try rawRecordingMatches(batch, predicate: "AND transcription_pass=1 AND batch_audio_path IS NULL")
        else { return false }

        var mappedEnd: Int64 = 0
        for range in manifest.sourceRanges {
            guard range.source.isValid, range.source.sampleRate == manifest.sampleRate,
                  range.batchStartSample >= mappedEnd, range.batchStartSample < manifest.frameCount,
                  range.source.sampleCount <= manifest.frameCount - range.batchStartSample else { return false }
            mappedEnd = range.batchStartSample + range.source.sampleCount
        }
        // The packet table and native sample ranges establish duration.
        // Wall time can jump between buffers. Check the stored timestamps
        // against the selected row, never against an approximate clock origin.
        return true
    }

    private static func isCanonicalPendingAACPath(_ path: String, source: AudioSource, start: Int64) -> Bool {
        guard source.isNativeCaptureTrack, start > 0, path.utf8.count <= 2_048,
              !path.utf8.contains(0), !path.contains("\\") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "audio", parts[1].utf8.count == 4,
              parts[2].utf8.count == 2, parts[3].utf8.count == 2,
              parts[1...3].allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return false }
        let prefix = "batch_\(start)_\(source.rawValue)_"
        return parts[4].hasPrefix(prefix) && parts[4].hasSuffix(".m4a") && parts[4].utf8.count > prefix.utf8.count + 4
    }

    package func pendingRecoveryMediaMatches(_ batch: UntranscribedBatch, manifest: AudioMediaManifest) throws -> Bool {
        try withContextReadDeadline(automaticRefinement: true) { _ in
            try (batch.requiresVerifiedRecoveryMedia || AudioRecoveryPath.isRecording(batch.audioPath)) &&
                pendingRawBatchMatches(batch) && recoveryManifestMatches(batch, manifest: manifest)
        }
    }

    /// Compare the registered bytes against the original publication or the
    /// surviving media mapping. A sentence's own ID is not the raw receipt ID.
    package func recoveryReviewMediaMatches(_ manifest: AudioMediaManifest) throws -> Bool {
        try withContextReadDeadline(automaticRefinement: true) { _ in
            guard manifest.hasRecoveryPCMOrigin, manifest.sampleRate == 16_000, manifest.frameCount > 0,
                  try RecallSQL.nativeStore(db) == manifest.nativeStoreID else { return false }
            let path = manifest.relativePath
            if AudioRecoveryPath.isRecording(path) {
                return try RecoveryReviewSources.originalManifestMatches(db, manifest: manifest)
            }
            guard RecoveryReviewSources.isSuccessorPath(path), try RecoveryReviewSources.installed(db) else { return false }
            return try PipelineSQL.integers(db, """
                SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources m
                    JOIN main.retrace_audio_erasure_playback p ON p.row_id=m.raw_id
                    WHERE m.path=p.new_path AND m.digest=p.sha AND m.is_successor=1
                      AND m.path=? AND m.source=? AND m.digest=? AND p.frames=?)
                """, [.text(path), .text(manifest.source.rawValue), .text(manifest.sha256),
                      .integer(manifest.frameCount)]) == [1]
        }
    }

    private func recoveryManifestMatches(_ batch: UntranscribedBatch, manifest: AudioMediaManifest) throws -> Bool {
        guard manifest.relativePath.utf8.elementsEqual(batch.audioPath.utf8), manifest.source == batch.source,
              manifest.sampleRate == 16_000, try RecallSQL.nativeStore(db) == manifest.nativeStoreID else { return false }
        if AudioRecoveryPath.isRecording(batch.audioPath) {
            guard manifest.hasRecoveryPCMOrigin else { return false }
            return try RecoveryReviewSources.originalManifestMatches(db, manifest: manifest,
                pending: (batch.id, batch.startTimeMilliseconds, batch.audioSize))
        }
        guard batch.requiresVerifiedRecoveryMedia, batch.audioSize == 0 else { return false }
        if !manifest.hasRecoveryPCMOrigin {
            guard try RecoveryReviewSources.aacSuccessorIsCurrent(db, id: batch.id, path: batch.audioPath, source: batch.source,
                start: batch.startTimeMilliseconds, end: batch.endTimeMilliseconds, manifest: manifest) else { return false }
            do { try AudioPrivacySQL.requireAccessibleManifest(db, manifest: manifest) }
            catch AudioPrivacyIntervalError.conflict { return false }
            catch AudioPrivacyIntervalError.unavailable { return false }
            return true
        }
        guard try RecoveryReviewSources.installed(db) else { return false }
        return try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources m
                JOIN main.retrace_audio_erasure_playback p ON p.row_id=m.raw_id
                WHERE m.raw_id=? AND m.path=p.new_path AND m.digest=p.sha
                  AND m.path=? AND m.digest=? AND p.frames=? AND m.is_successor=1)
            """, [.integer(batch.id), .text(batch.audioPath), .text(manifest.sha256),
                  .integer(manifest.frameCount)]) == [1]
    }

    public func pendingRawBatchMatches(_ batch: UntranscribedBatch) throws -> Bool {
        try pendingRawBatchMatches(batch, automaticStatus: nil)
    }

    /// Check an admitted candidate on the canonical writer without joining an
    /// unrelated transaction or waiting behind another owner's connection mutex.
    public func automaticPendingRawBatchMatches(_ batch: UntranscribedBatch, isRepair: Bool) throws -> Bool {
        try withContextReadDeadline(automaticRefinement: true) { _ in
            try pendingRawBatchMatches(batch, automaticStatus: isRepair ? "needs_repair" : "pending")
        }
    }

    private func pendingRawBatchMatches(_ batch: UntranscribedBatch, automaticStatus: String?) throws -> Bool {
        try rawRecordingMatches(batch, predicate: """
            AND transcript_status IN ('pending', 'needs_repair')
            AND (transcript_status = 'needs_repair' AND
                 instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.firstPassRepairPending),') > 0) = ?
            AND (CASE WHEN quality_flags = '\(AudioPreparationMetadata.windowedExcerpt)' THEN text END) IS ?
            \(batch.windowedExcerpt == nil ? "" : "AND transcript_status = ?9")
            \(batch.retainedFirstPass == nil ? "" : "AND text = ?10 AND detected_language IS ?11")
            \(automaticStatus == nil ? "" : "AND transcript_status = ?12")
            \(batch.hasPendingFaintBlankRepair ? "AND (\(Self.pendingFaintBlankRepairSQL))" : "")
            """) { statement in
            sqlite3_bind_int(statement, 7, batch.needsFirstPassRepair ? 1 : 0)
            if let excerpt = batch.windowedExcerpt {
                sqlite3_bind_text(statement, 8, excerpt.text, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 9, excerpt.rawAttempted ? "needs_repair" : "pending", -1, SQLITE_TRANSIENT)
            } else { sqlite3_bind_null(statement, 8) }
            if let retained = batch.retainedFirstPass {
                sqlite3_bind_text(statement, 10, retained.text, -1, SQLITE_TRANSIENT)
                if let language = retained.language {
                    sqlite3_bind_text(statement, 11, language, -1, SQLITE_TRANSIENT)
                } else {
                    sqlite3_bind_null(statement, 11)
                }
            }
            if let automaticStatus { sqlite3_bind_text(statement, 12, automaticStatus, -1, SQLITE_TRANSIENT) }
        }
    }

    private func rawRecordingMatches(_ batch: UntranscribedBatch, predicate: String = "",
                                     bind: (OpaquePointer) -> Void = { _ in }) throws -> Bool {
        let size = try RecoveryReviewSources.isSuccessorPath(batch.audioPath) && RecoveryReviewSources.installed(db)
            ? "COALESCE(audio_size, CASE WHEN \(RecoveryReviewSources.isPendingSuccessorSQL) THEN 0 END)" : "audio_size"
        let sql = """
            SELECT 1 FROM audio_captures WHERE id = ? AND audio_path = ? AND source = ?
            AND start_time = ? AND end_time = ? AND \(size) = ?
            \(predicate)
            LIMIT 1;
            """
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, batch.id)
        sqlite3_bind_text(statement, 2, batch.audioPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 3, batch.source.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 4, batch.startTimeMilliseconds)
        sqlite3_bind_int64(statement, 5, batch.endTimeMilliseconds)
        sqlite3_bind_int64(statement, 6, batch.audioSize)
        bind(statement)
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        return result == SQLITE_ROW
    }

    // MARK: - Insert Transcription

    /// Insert a transcribed sentence. Word timing is used upstream for segmentation
    /// but is not duplicated into hidden FTS rows.
    public func insertTranscription(
        sessionID: String?,
        text: String,
        startTime: Date,
        endTime: Date,
        source: AudioSource,
        confidence: Double?,
        words: [TranscriptionWord],
        audioPath: String? = nil,
        transcriptionPass: Int = 1,
        batchAudioPath: String? = nil,
        transcriptStatus: String = "transcribed",
        detectedLanguage: String? = nil,
        audioVariant: String = "raw",
        qualityFlags: String? = nil,
        pipelineVersion: Int = CURRENT_PIPELINE_VERSION
    ) throws -> Int64 {
        guard !Self.hasProtectedWordingFlag(qualityFlags) else {
            throw DatabaseError.queryExecutionFailed("Wording revision requires guarded publication")
        }
        return try insertTranscriptionRecord((sessionID, text, startTime, endTime, source, confidence, words,
            audioPath, transcriptionPass, batchAudioPath, transcriptStatus, detectedLanguage, audioVariant, qualityFlags),
            pipelineVersion: pipelineVersion)
    }

    private func insertTranscriptionRecord(_ row: TranscriptionBatchRecord,
                                           pipelineVersion: Int = CURRENT_PIPELINE_VERSION,
                                           timestamps: (start: Int64, end: Int64)? = nil) throws -> Int64 {
        // Insert the full transcription segment
        let sql = """
            INSERT INTO audio_captures (
                session_id, text, start_time, end_time, source, confidence, audio_path,
                transcription_pass, batch_audio_path, transcript_status, detected_language,
                audio_variant, quality_flags, pipeline_version
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        // Bind parameters
        if let sessionID = row.sessionID {
            sqlite3_bind_text(stmt, 1, sessionID, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        sqlite3_bind_text(stmt, 2, row.text, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, timestamps?.start ?? Schema.dateToTimestamp(row.startTime))
        sqlite3_bind_int64(stmt, 4, timestamps?.end ?? Schema.dateToTimestamp(row.endTime))
        sqlite3_bind_text(stmt, 5, row.source.rawValue, -1, SQLITE_TRANSIENT)
        if let confidence = row.confidence {
            sqlite3_bind_double(stmt, 6, confidence)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        if let audioPath = row.audioPath {
            sqlite3_bind_text(stmt, 7, audioPath, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 7)
        }
        sqlite3_bind_int(stmt, 8, Int32(row.transcriptionPass))
        if let batchAudioPath = row.batchAudioPath {
            sqlite3_bind_text(stmt, 9, batchAudioPath, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 9)
        }
        sqlite3_bind_text(stmt, 10, row.transcriptStatus, -1, SQLITE_TRANSIENT)
        if let detectedLanguage = row.detectedLanguage {
            sqlite3_bind_text(stmt, 11, detectedLanguage, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 11)
        }
        sqlite3_bind_text(stmt, 12, row.audioVariant, -1, SQLITE_TRANSIENT)
        if let qualityFlags = row.qualityFlags {
            sqlite3_bind_text(stmt, 13, qualityFlags, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 13)
        }
        sqlite3_bind_int(stmt, 14, Int32(pipelineVersion))

        // Changes and the last inserted row ID are connection-wide.
        let mutex = sqlite3_db_mutex(db)
        sqlite3_mutex_enter(mutex)
        defer { sqlite3_mutex_leave(mutex) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_changes(db) == 1 else {
            throw DatabaseError.queryExecutionFailed("Transcription row was not inserted")
        }
        let transcriptionID = sqlite3_last_insert_rowid(db)

        // Raw audio plus sentence boundaries are canonical and can regenerate word
        // timing. Production transcript/search queries exclude row.source='word', so
        // persisting those rows only multiplies database and FTS storage.
        _ = row.words

        return transcriptionID
    }

    /// Batch insert multiple transcriptions in a single transaction
    public func insertTranscriptionsBatch(
        _ transcriptions: [TranscriptionBatchRecord]
    ) throws -> [Int64] {
        guard !transcriptions.isEmpty else { return [] }

        // Begin transaction
        var beginStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "BEGIN TRANSACTION;", -1, &beginStmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(beginStmt) }
        guard sqlite3_step(beginStmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }

        var insertedIDs: [Int64] = []

        do {
            // Insert each transcription
            for transcription in transcriptions {
                let id = try insertTranscription(
                    sessionID: transcription.sessionID,
                    text: transcription.text,
                    startTime: transcription.startTime,
                    endTime: transcription.endTime,
                    source: transcription.source,
                    confidence: transcription.confidence,
                    words: transcription.words,
                    audioPath: transcription.audioPath,
                    transcriptionPass: transcription.transcriptionPass,
                    batchAudioPath: transcription.batchAudioPath,
                    transcriptStatus: transcription.transcriptStatus,
                    detectedLanguage: transcription.detectedLanguage,
                    audioVariant: transcription.audioVariant,
                    qualityFlags: transcription.qualityFlags
                )
                insertedIDs.append(id)
            }

            // Commit transaction
            var commitStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "COMMIT;", -1, &commitStmt, nil) == SQLITE_OK else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(commitStmt) }
            guard sqlite3_step(commitStmt) == SQLITE_DONE else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }

            return insertedIDs

        } catch {
            // Rollback on error
            var rollbackStmt: OpaquePointer?
            sqlite3_prepare_v2(db, "ROLLBACK;", -1, &rollbackStmt, nil)
            sqlite3_step(rollbackStmt)
            sqlite3_finalize(rollbackStmt)
            throw error
        }
    }

    /// Seek the V17 (status, audio path, start) index for every actual status value,
    /// including older or unrecognised values. Both MINs use the leading status key.
    /// This uncorrelated categorical list never walks recordings or reads their text.
    private static let recordingStatusesSQL = """
        WITH RECURSIVE statuses(value) AS (
            SELECT MIN(transcript_status) FROM main.audio_captures
            UNION ALL
            SELECT (SELECT MIN(n.transcript_status) FROM main.audio_captures n WHERE n.transcript_status > statuses.value)
            FROM statuses WHERE value IS NOT NULL
        )
        SELECT value FROM statuses WHERE value IS NOT NULL
        """

    private static func rawOriginalPredicate(path: String) -> String {
        // The unary + keeps SQLite from selecting all NULL batch paths in the
        // V14 batch/pass index in preference to an exact status/audio-path seek.
        "raw.transcript_status IN (\(recordingStatusesSQL)) AND raw.audio_path=\(path)" +
        " AND +raw.batch_audio_path IS NULL AND +raw.transcription_pass=1 AND raw.source!='word'"
    }

    // Build 2612.29.1 removed the repair flag when it kept the original.
    // Match the exact finished English raw attempt and only the receipts our
    // local reviewer can subsequently append. This grants no companion access.
    private static let completedShortReplyFlags: [String] = {
        let original = "short_text,variant:raw,language_hint:en,attempts:1"
        let reviewed = original + "," + AudioPreparationMetadata.wordReview
        let pending = reviewed + "," + AudioPreparationMetadata.contextRequested
        return [original, reviewed, pending, pending + "," + AudioPreparationMetadata.contextReview]
    }()

    private static let completedShortReplySQLFlags = completedShortReplyFlags.map { "'\($0)'" }.joined(separator: ",")
    private static let soundCuesSQL = TranscriptDisplayText.standaloneSoundCues.sorted()
        .map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",")

    private static func completedShortReplySQL(_ alias: String) -> String {
        let words = alias + ".text"
        // The recogniser's hint describes the decoder setting, not the
        // alphabet used by the speaker. Allow Unicode but exclude controls
        // and alternate separators instead of counting them as one word.
        let separators = "\u{1}-\u{1f}\u{7f}-\u{a0}\u{1680}\u{2000}-\u{200b}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}"
        // Only used by local checks. Do not grant visibility, supersession
        // or export privileges based on these older, less precise flags.
        return """
        COALESCE((\(alias).quality_flags IN (\(completedShortReplySQLFlags))
            AND \(alias).pipeline_version=9 AND \(alias).detected_language='en'
            AND \(alias).audio_path GLOB ('audio/[0-9][0-9][0-9][0-9]/[0-9][0-9]/[0-9][0-9]/batch_' ||
                \(alias).start_time || '_' || \(alias).source || '_?*.m4a')
            AND instr(substr(\(alias).audio_path,18),'/')=0
            AND typeof(\(words))='text' AND length(CAST(\(words) AS BLOB)) BETWEEN 1 AND 512
            AND \(words)=trim(\(words)) AND (\(words) GLOB '*[A-Za-z0-9]*' OR \(words) GLOB '*[^ -~]*')
            AND \(words) NOT GLOB '* * *' AND \(words) NOT GLOB '*[\(separators)]*' AND instr(\(words),char(0))=0
            AND lower(\(words)) NOT IN ('[hallucination]','[decode_error]','[_beg_]')
            AND lower(\(words)) NOT GLOB '[[]_tt_*'
            AND CASE WHEN substr(\(words),1,1)||substr(\(words),-1) IN ('()','[]','**')
                     THEN lower(trim(substr(\(words),2,length(\(words))-2))) NOT IN (\(soundCuesSQL))
                     ELSE 1 END),0)
        """
    }

    private static let olderRawCaptionFlags = "junk_pattern,variant:raw,language_hint:en,attempts:1"
    private static let olderBatchedCaptionFlags = "junk_pattern,variant:raw,language_hint:en,attempts:2"
    private static let olderCaptionPromotionToken = "older_caption_promoted_v1:"
    private static let olderCaptionPromotionPrefix = olderRawCaptionFlags + "," + olderCaptionPromotionToken

    private static func isOlderBatchedCaption(_ row: AudioTranscription) -> Bool {
        row.transcriptionPass == 1 && row.transcriptStatus == "probable_junk" &&
            (row.qualityFlags == olderBatchedCaptionFlags ||
             row.qualityFlags == olderBatchedCaptionFlags + "," + reviewedWordingFlag)
    }

    private static func olderRawCaptionSQL(_ alias: String) -> String {
        """
        (\(alias).batch_audio_path IS NULL
          AND \(alias).transcript_status='needs_review' AND \(alias).quality_flags='\(olderRawCaptionFlags)'
          AND typeof(\(alias).audio_size)='integer' AND \(alias).audio_size>0)
        """
    }

    private static func olderCaptionRecordingSQL(_ alias: String) -> String {
        let path = "\(alias).audio_path"
        return """
        (\(alias).transcription_pass=1 AND \(alias).source IN ('microphone','system')
          AND \(alias).audio_variant='raw' AND \(alias).detected_language='en'
          AND \(alias).confidence IS NULL AND \(alias).session_id IS NULL
          AND typeof(\(alias).start_time)='integer' AND typeof(\(alias).end_time)='integer'
          AND typeof(\(alias).created_at)='integer'
          AND \(alias).end_time-\(alias).start_time BETWEEN 1 AND 16000
          AND typeof(\(alias).text)='text' AND length(CAST(\(alias).text AS BLOB)) BETWEEN 1 AND 2048
          AND instr(\(alias).text,char(0))=0 AND instr(\(path),char(0))=0
          AND \(canonicalRecordingStartSQL(path: path, exactTrack: "\(alias).source"))=\(alias).start_time)
        """
    }

    /// Both selection and publication must prove that this is the complete
    /// saved input for this exact file. A hidden or legacy sibling vetoes it.
    private static func olderMixedCaptionSQL(_ alias: String) -> String {
        let path = "\(alias).audio_path"
        return """
        ((\(olderRawCaptionSQL(alias))
               OR (\(alias).batch_audio_path=\(path) AND \(alias).audio_size IS NULL
                   AND \(alias).transcript_status='probable_junk' AND \(alias).quality_flags='\(olderBatchedCaptionFlags)'))
          AND \(olderCaptionRecordingSQL(alias))
          AND NOT EXISTS (SELECT 1 FROM main.audio_captures AS linked
                          WHERE linked.batch_audio_path=\(path) AND linked.id<>\(alias).id)
          AND NOT EXISTS (SELECT 1 FROM main.audio_captures AS sibling
                          WHERE sibling.transcript_status IN (\(recordingStatusesSQL))
                            AND sibling.audio_path=\(path) AND sibling.id<>\(alias).id)
          AND NOT EXISTS (
              SELECT count(*) FROM (
                  SELECT word.end_time, word.source, word.batch_audio_path
                  FROM main.audio_captures AS word INDEXED BY idx_audio_captures_time
                  WHERE word.start_time BETWEEN \(alias).start_time AND \(alias).end_time
                  LIMIT 513
              ) AS prefix
              HAVING count(*)>512 OR MAX(CASE WHEN prefix.end_time<=\(alias).end_time AND prefix.source='word'
                  AND (prefix.batch_audio_path IS NULL OR prefix.batch_audio_path='') THEN 1 ELSE 0 END)=1))
        """
    }

    // Its fields have fixed SQLite types and the source, flags and path were
    // checked above. The path and bounded raw UTF-8 text are hashed separately.
    private static func olderCaptionMetadataSQL(_ alias: String) -> String {
        """
        (\(alias).id || ',' || \(alias).start_time || ',' || \(alias).end_time || ',' || \(alias).created_at ||
            ',' || \(alias).source || ',' || COALESCE(\(alias).audio_size,'-') || ',' || \(alias).quality_flags)
        """
    }

    private func olderCaptionDigest(_ statement: OpaquePointer, textColumn: Int32, metadataColumn: Int32,
                                    path: String, classifier: @Sendable (String) -> Bool) throws -> Data? {
        let count = Int(sqlite3_column_bytes(statement, textColumn))
        guard (1...2048).contains(count), let bytes = sqlite3_column_text(statement, textColumn),
              let text = String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8),
              !text.contains("\0"), let metadata = sqlite3_column_text(statement, metadataColumn),
              let authority = Self.automaticReviewAdmission else { return nil }
        try BackgroundProcessingContext.checkCancellation()
        guard try authority.withJoinedAdmission({ classifier(text) }) else { return nil }
        var hash = HMAC<SHA256>(key: Self.olderCaptionSelectionKey)
        hash.update(data: Data(path.utf8))
        hash.update(data: Data([0]))
        hash.update(data: Data(String(cString: metadata).utf8))
        hash.update(data: Data([0]))
        hash.update(data: Data(text.utf8))
        return Data(hash.finalize())
    }

    /// Only recogniser drafts kept after the pending/repair owner finished are
    /// eligible here. A raw row alone, or a sound classification, is no proof.
    private static func retainedDraftSQL(_ alias: String, seekByAudioPath: Bool = false,
                                         successorClocks: Bool = false, localReview: Bool = false) -> String {
        let shortReply = localReview ? " OR " + completedShortReplySQL(alias) : ""
        let batchColumn = (seekByAudioPath ? "+" : "") + alias + ".batch_audio_path"
        let flags = "(',' || COALESCE(\(alias).quality_flags, '') || ',')"
        // Publication leaves the successor's encoded size NULL. Only its
        // exact registered raw row may supply a completed local repair draft.
        let media = successorClocks ? """
            (\(alias).audio_size>0 OR (
                \(alias).audio_size IS NULL
                AND instr(\(flags), ',\(AudioPreparationMetadata.retainedLocalDraft),')>0
                AND EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources m
                    WHERE m.raw_id=\(alias).id AND m.path=\(alias).audio_path
                      AND m.source=\(alias).source AND m.start_time=\(alias).start_time AND m.is_successor IN (1,2))))
            """ : "\(alias).audio_size>0"
        return """
        (\(batchColumn) IS NULL AND \(alias).transcription_pass=1
          AND \(alias).source IN ('microphone','system') AND \(alias).transcript_status='needs_review'
          AND \(alias).audio_path!='' AND \(media) AND \(alias).end_time>\(alias).start_time
          AND \(alias).session_id IS NULL AND \(alias).confidence IS NULL
          AND \(alias).audio_variant='raw' AND length(trim(\(alias).text))>0
          AND instr(\(flags), ',\(AudioPreparationMetadata.firstPassRepairPending),')=0
          AND ((\(alias).detected_language IS NULL
                AND instr(\(flags), ',\(AudioPreparationMetadata.retainedLocalDraft),')=0
                AND (instr(\(flags), ',\(AudioPreparationMetadata.nativeFirstPassPending),')>0
                     OR instr(\(flags), ',\(AudioPreparationMetadata.reviewedWindowedExcerpt),')>0))
               OR (instr(\(flags), ',\(AudioPreparationMetadata.retainedLocalDraft),')>0
                   AND instr(\(flags), ',\(AudioPreparationMetadata.nativeFirstPassPending),')=0
                   AND instr(\(flags), ',\(AudioPreparationMetadata.reviewedWindowedExcerpt),')=0
                   AND instr(\(flags), ',\(AudioPreparationMetadata.windowedExcerpt),')=0)\(shortReply)))
        """
    }

    /// A canonical batch name encodes the recording start, independently of the
    /// first spoken word. A legacy name needs an agreeing retained raw start.
    private static func canonicalRecordingStartSQL(path: String, exactTrack: String? = nil) -> String {
        let exactFile = exactTrack.map {
            "AND stamp=CAST(CAST(stamp AS INTEGER) AS TEXT) AND value GLOB ('batch_' || stamp || '_' || \($0) || '_?*.m4a')"
        } ?? ""
        return """
        (WITH RECURSIVE components(value) AS (
            SELECT \(path) UNION ALL SELECT substr(value,instr(value,'/')+1) FROM components WHERE instr(value,'/')>0
        )
        SELECT CAST(stamp AS INTEGER) FROM (
            SELECT substr(value,7,instr(substr(value,7),'_')-1) AS stamp,value FROM components
            WHERE instr(value,'/')=0 AND substr(value,1,6)='batch_' AND instr(substr(value,7),'_')>1
        ) WHERE length(stamp) BETWEEN 1 AND 18 AND stamp NOT GLOB '*[^0-9]*' \(exactFile))
        """
    }

    /// Higher passes may carry a historical attribution error and never establish origin.
    private static func originalRecordingSourceSQL(path: String, requiringContext: Bool = false,
                                                   successorClocks: Bool = false) -> String {
        let successorStart = successorClocks ? RecoveryReviewSources.successorStartSQL(path: path, source: "first_track") : "NULL"
        let start = "COALESCE(\(successorStart), first_raw, \(canonicalRecordingStartSQL(path: path)))"
        let clockAgreement = successorClocks ? "AND (first_raw IS NULL OR \(successorStart) IS NULL OR first_raw=\(successorStart))" : ""
        let context = requiringContext ? "AND EXISTS (SELECT 1 " + nearbyRefinementSQL(
            start: start, source: "first_track", excluding: path, successorClocks: successorClocks,
            range: canCheckSavedFollowingContext ? .both : .earlier
        ) + ")" : ""
        return """
        (SELECT first_track FROM (
            SELECT MIN(track) AS first_track, MAX(track) AS last_track,
                   MIN(raw_start) AS first_raw, MAX(raw_start) AS last_raw FROM (
                SELECT original.source AS track,NULL AS raw_start FROM audio_captures AS original
                WHERE original.batch_audio_path=\(path) AND original.transcription_pass=1 AND original.source!='word'
                UNION ALL
                SELECT raw.source,raw.start_time FROM audio_captures AS raw WHERE \(rawOriginalPredicate(path: path))
            )
        ) WHERE first_track=last_track AND first_track IN ('microphone','system')
          AND (first_raw=last_raw OR (first_raw IS NULL AND \(start) IS NOT NULL))
          \(clockAgreement) \(context))
        """
    }

    public struct RefinementRecording: Equatable, Sendable {
        public let source: AudioSource
        public var startTime: Date { Schema.timestampToDate(startMilliseconds) }
        fileprivate let startMilliseconds: Int64
        public let inputPass: Int
        fileprivate let rows: [AudioTranscription]
        fileprivate var olderCaptionSnapshot: Data? = nil
        package fileprivate(set) var olderCaptionAudioSize: Int64? = nil
        package fileprivate(set) var olderCaptionDurationMilliseconds: Int64? = nil
        package var isOlderMixedCaption: Bool { olderCaptionSnapshot != nil }

        package func matchesOlderCaptionMedia(_ manifest: AudioMediaManifest, fileSize: Int64) -> Bool {
            guard isOlderMixedCaption, !manifest.hasRecoveryPCMOrigin, manifest.source == source,
                  rows.first?.audioPath?.utf8.elementsEqual(manifest.relativePath.utf8) == true,
                  manifest.sourceRanges.count == 1, let range = manifest.sourceRanges.first,
                  range.batchStartSample == 0, range.source.isValid, range.source.sampleCount == manifest.frameCount,
                  manifest.sampleRate == 16_000, (1...256_000).contains(manifest.frameCount),
                  let milliseconds = olderCaptionDurationMilliseconds, (1...16_000).contains(milliseconds),
                  // Dates round separately to milliseconds at capture.
                  abs(milliseconds * 16 - manifest.frameCount) <= 16, fileSize > 0 else { return false }
            return olderCaptionAudioSize.map { $0 == fileSize } ?? true
        }

        // Set only by recordingForRefinement after checking the saved row,
        // its media identity, and absence of a competing batch or raw input.
        fileprivate var retainedDraftID: Int64? {
            guard inputPass == 1, rows.count == 1, rows[0].batchAudioPath == nil else { return nil }
            return rows[0].id
        }

        /// Only a recorded window explicitly marked as incomplete can be
        /// expanded on both sides. A short sentence is not proof of a gap.
        public var isRetainedWindowedExcerpt: Bool {
            retainedDraftID != nil && AudioPreparationMetadata.isReviewedWindowedExcerpt(rows.first?.qualityFlags)
        }

        public var retainedWindowedExcerptID: Int64? {
            isRetainedWindowedExcerpt ? retainedDraftID : nil
        }

        /// Both forms require position checks. Only the retained, incomplete
        /// excerpt is eligible for two-sided recovery and corroboration.
        public var hasLiveWordOrigin: Bool {
            // Keep the original requirement even when the current input is
            // a successful second reading and the first is no longer visible.
            rows.contains { row in
                guard row.transcriptionPass == 1 else { return false }
                return AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags) ||
                    row.qualityFlags?.split(separator: ",").contains(
                        Substring(AudioPreparationMetadata.untimedLiveOrigin)) == true
            }
        }

        /// A complete native draft retained after the raw repair finished
        /// has no word times. Do not infer this from empty word rows alone.
        package var isUntimedNativeContextDraft: Bool {
            guard retainedDraftID != nil, !isOlderMixedCaption, let row = rows.first,
                  row.sessionID == nil, row.confidence == nil, row.audioVariant == "raw",
                  row.detectedLanguage == nil, let flags = row.qualityFlags else { return false }
            let parts = flags.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            return parts.count == 3 && Set(parts) == [AudioPreparationMetadata.nativeFirstPassPending,
                AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        }

        /// These replies have no explicit handoff or word locations. They
        /// can receive local check receipts, never a rewritten reading.
        package var isUnmarkedShortReply: Bool {
            retainedDraftID != nil &&
                AudioTranscriptionQueries.completedShortReplyFlags.contains(rows.first?.qualityFlags ?? "")
        }

        package var requiresRegisteredMedia: Bool {
            isOlderMixedCaption || hasLiveWordOrigin || isUnmarkedShortReply ||
                rows.contains { $0.transcriptionPass == 1 && AudioPreparationMetadata.hasMixedCaption($0.qualityFlags) }
        }

        private var inputRows: [AudioTranscription] {
            if retainedDraftID != nil { return rows }
            return rows.filter { $0.batchAudioPath != nil && $0.transcriptionPass == inputPass }
        }

        fileprivate var awaitingContext: Bool {
            guard inputPass == 1 else { return false }
            let sentences = inputRows
            return !sentences.isEmpty && sentences.allSatisfy {
                let flags = Set(($0.qualityFlags ?? "").split(separator: ",").map(String.init))
                return flags.contains(AudioTranscriptionQueries.reviewedWordingFlag)
                    && !flags.contains(AudioTranscriptionQueries.contextReviewedFlag)
                    && flags.contains(AudioTranscriptionQueries.disagreementFlag)
            }
        }

        fileprivate var orderedInput: [AudioTranscription] {
            inputRows.sorted { ($0.startTime, $0.id) < ($1.startTime, $1.id) }
        }

        public var inputText: String { orderedInput.map(\.text).joined(separator: " ") }

        /// Bind a proposed correction to this precise database snapshot. The
        /// caller keeps only a keyed digest between two independent turns.
        package func followingRevision(for cue: SavedFollowing) throws -> Data {
            var fields: [[String?]] = [[cue.store.uuidString, cue.path,
                String(cue.start.timeIntervalSince1970.bitPattern), String(startMilliseconds),
                String(inputPass), source.rawValue]]
            for row in rows + [cue.row] {
                let times = [row.startTime, row.endTime, row.createdAt].map {
                    String($0.timeIntervalSince1970.bitPattern)
                }
                let identity: [String?] = [String(row.id), row.sessionID, row.audioPath, row.batchAudioPath,
                    row.source.rawValue, String(row.transcriptionPass), times[0], times[1], times[2]]
                fields.append(identity)
                fields.append([row.text, row.qualityFlags, row.audioVariant, row.transcriptStatus,
                    row.detectedLanguage, row.confidence.map { String($0.bitPattern) }])
            }
            return try JSONEncoder().encode(fields)
        }
    }

    /// Keep the exact visible first-pass and input rows until the replacement commits.
    public func recordingForRefinement(batchAudioPath: String, inputPass: Int) throws -> RefinementRecording? {
        guard (1...2).contains(inputPass) else { return nil }
        if let earlier = Self.earlierReview {
            guard Self.automaticRecoveryOnly,
                  earlier.candidate.path.utf8.elementsEqual(batchAudioPath.utf8),
                  earlier.candidate.inputPass == inputPass else { return nil }
        } else if Self.automaticRecoveryOnly && !Self.isAutomaticRecoveryPath(batchAudioPath) { return nil }

        if inputPass == 1, let classifier = Self.olderCaptionClassifier,
           let recording = try readOlderCaptionRecording(path: batchAudioPath, classifier: classifier) {
            return recording
        }
        return try readRefinementRows(batchAudioPath: batchAudioPath, inputPass: inputPass, pinned: Self.earlierReview)
    }

    private func readOlderCaptionRecording(path: String, classifier: @Sendable (String) -> Bool) throws -> RefinementRecording? {
        guard !path.contains("\0") else { return nil }
        let sql = "SELECT " + Self.contextColumnList + """
            , c.audio_size, \(Self.olderCaptionMetadataSQL("c")) FROM audio_captures AS c
            WHERE c.transcript_status IN ('needs_review','probable_junk')
               AND c.audio_path=?1 AND \(Self.olderMixedCaptionSQL("c")) LIMIT 1
            """
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, path, -1, SQLITE_TRANSIENT)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else { throw DatabaseError.queryExecutionFailed("Unable to read older caption recording") }
        guard let snapshot = try olderCaptionDigest(statement, textColumn: 2, metadataColumn: 16,
            path: path, classifier: classifier) else { return nil }
        let row = Self.contextEntry(statement)
        let start = sqlite3_column_int64(statement, 3)
        let audioSize: Int64? = sqlite3_column_type(statement, 15) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 15)
        return .init(source: row.source, startMilliseconds: start, inputPass: 1, rows: [row],
                     olderCaptionSnapshot: snapshot, olderCaptionAudioSize: audioSize,
                     olderCaptionDurationMilliseconds: sqlite3_column_int64(statement, 4) - start)
    }

    /// Text rows only. The normal entry point enforces the current media route.
    /// A checked neighbour may supply words without becoming a model input.
    private func readRefinementRows(batchAudioPath: String, inputPass: Int,
                                    pinned: EarlierReview?, continuing parent: OpaquePointer? = nil) throws -> RefinementRecording? {
        var sawPinnedRow = false
        let sql = Self.contextColumns + " AS original WHERE original.batch_audio_path=?1 AND original.source!='word'" +
            " UNION ALL " + Self.contextColumns + " AS raw WHERE " + Self.rawOriginalPredicate(path: "?1") +
            " ORDER BY id LIMIT 1025"
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql, continuing: parent)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, batchAudioPath, -1, SQLITE_TRANSIENT)
        var rows: [AudioTranscription] = []
        var rawStarts = Set<Int64>()
        var source: AudioSource?
        var foundInput = false
        var textBytes = 0
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw DatabaseError.queryExecutionFailed("Unable to read original recording") }
            textBytes += Int(sqlite3_column_bytes(statement, 2))
            guard rows.count < 1024, textBytes <= 262_144 else { return nil }
            let row = Self.contextEntry(statement)
            if let pinned, row.id == pinned.candidate.rowID {
                // Keep this read cursor open while checking current flags and
                // context. A same-path sibling cannot stand in for a retired row.
                guard row.transcriptionPass == inputPass,
                      sqlite3_column_int64(statement, 3) == pinned.candidate.start,
                      sqlite3_column_int64(statement, 4) == pinned.candidate.end,
                      try currentEarlierCandidate(pinned, requireNearbyContext: pinned.pass == 2,
                        includeReviewedFirstPass: pinned.pass == 2,
                        until: ContinuousClock.now.advanced(by: .milliseconds(250)), continuing: statement) else { return nil }
                sawPinnedRow = true
            }
            if row.batchAudioPath == nil { rawStarts.insert(sqlite3_column_int64(statement, 3)) }
            guard row.transcriptionPass <= inputPass else { return nil }
            if row.transcriptionPass == 1 {
                guard row.source.isNativeCaptureTrack, source == nil || source == row.source else { return nil }
                source = row.source
            }
            if row.transcriptionPass == inputPass && row.batchAudioPath == batchAudioPath { foundInput = true }
            rows.append(row)
        }
        guard pinned == nil || sawPinnedRow else { return nil }
        if inputPass == 1, rows.contains(where: Self.isOlderBatchedCaption) { return nil }
        if !foundInput {
            guard inputPass == 1, rows.count == 1, let row = rows.first, row.batchAudioPath == nil,
                  row.audioPath == batchAudioPath else { return nil }
            if Self.completedShortReplyFlags.contains(row.qualityFlags ?? "") {
                guard let words = TranscriptDisplayText.spokenWords(row.text),
                      (1...2).contains(words.split(whereSeparator: \.isWhitespace).count) else { return nil }
            }
            let successorClocks = try RecoveryReviewSources.isSuccessorPath(batchAudioPath) && RecoveryReviewSources.installed(db)
            let check = try NativeAudioPrivacyRead.prepare(db, sql:
                "SELECT 1 FROM audio_captures AS r WHERE r.id=? AND " +
                    Self.retainedDraftSQL("r", successorClocks: successorClocks, localReview: true), continuing: parent)
            defer { sqlite3_finalize(check) }
            sqlite3_bind_int64(check, 1, row.id)
            let step = sqlite3_step(check)
            if step == SQLITE_DONE { return nil }
            guard step == SQLITE_ROW else { throw DatabaseError.queryExecutionFailed("Unable to validate retained draft") }
        }
        guard let source else { return nil }
        guard rawStarts.count <= 1 else { return nil }
        if RecoveryReviewSources.isSuccessorPath(batchAudioPath) {
            if try RecoveryReviewSources.installed(db),
               let exactStart = try PipelineSQL.integers(db, """
                 SELECT start_time FROM main.retrace_recovery_review_sources WHERE path=? AND source=? AND is_successor IN (1,2)
                 """, [.text(batchAudioPath), .text(source.rawValue)]).first {
                guard rawStarts.first.map({ $0 == exactStart }) ?? true else { return nil }
                return .init(source: source, startMilliseconds: exactStart, inputPass: inputPass, rows: rows)
            }
            guard !Self.automaticRecoveryOnly else { return nil }
        }
        if let start = rawStarts.first { return .init(source: source, startMilliseconds: start, inputPass: inputPass, rows: rows) }

        // Use the same canonical-name parser that admits this path to the queue.
        var timestamp: OpaquePointer?
        let parse = "SELECT " + Self.canonicalRecordingStartSQL(path: "?1")
        guard sqlite3_prepare_v2(db, parse, -1, &timestamp, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(timestamp) }
        sqlite3_bind_text(timestamp, 1, batchAudioPath, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(timestamp) == SQLITE_ROW else {
            throw DatabaseError.queryExecutionFailed("Unable to read original recording start")
        }
        guard sqlite3_column_type(timestamp, 0) == SQLITE_INTEGER else { return nil }
        return .init(source: source, startMilliseconds: sqlite3_column_int64(timestamp, 0), inputPass: inputPass, rows: rows)
    }

    /// Initial automatic read only. Publication revalidates without installing
    /// a progress handler on the writer transaction.
    public func automaticRecordingForRefinement(batchAudioPath: String, inputPass: Int) throws -> RefinementRecording? {
        try withContextReadDeadline(automaticRefinement: true) { _ in
            try recordingForRefinement(batchAudioPath: batchAudioPath, inputPass: inputPass)
        }
    }

    /// Evidence for exactly one older AAC file. Generic replacement calls do
    /// not carry this proof and cannot publish a recovered reading.
    public struct OlderCaptionEvidence: Sendable {
        fileprivate let snapshot: Data
        fileprivate let reading: DetailedTranscriptionResult

        package init?(recording: RefinementRecording, manifest: AudioMediaManifest, fileSize: Int64,
                      reading: DetailedTranscriptionResult) {
            guard let snapshot = recording.olderCaptionSnapshot,
                  recording.matchesOlderCaptionMedia(manifest, fileSize: fileSize),
                  let speech = RecordedCaption.savedSpeech(recording.inputText),
                  RecordedCaption.confirms(reading, speech: speech, duration: Double(manifest.frameCount) / 16_000)
            else { return nil }
            self.snapshot = snapshot
            self.reading = reading
        }

        fileprivate func verifies(_ records: [TranscriptionBatchRecord], against recording: RefinementRecording,
                                  path: String) -> Bool {
            guard recording.olderCaptionSnapshot == snapshot, !records.isEmpty,
                  records.count <= reading.words.count else { return false }
            var cursor = 0
            for row in records {
                guard row.sessionID == nil, row.transcriptionPass == 2, row.source == recording.source,
                      row.audioPath?.utf8.elementsEqual(path.utf8) == true,
                      row.batchAudioPath?.utf8.elementsEqual(path.utf8) == true, row.transcriptStatus == "transcribed",
                      row.detectedLanguage == "en", row.audioVariant == "raw",
                      let first = row.words.first, let last = row.words.last,
                      row.startTime == recording.startTime.addingTimeInterval(first.start),
                      row.endTime == recording.startTime.addingTimeInterval(last.end),
                      row.words.count <= reading.words.count - cursor else { return false }
                for word in row.words {
                    let recognised = reading.words[cursor]
                    guard word.start == recognised.start, word.end == recognised.end,
                          word.confidence == recognised.confidence,
                          word.word.utf8.elementsEqual(recognised.word.utf8) else { return false }
                    cursor += 1
                }
                let spoken = row.words.map { $0.word.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
                guard row.text.utf8.elementsEqual(spoken.utf8) else { return false }
            }
            return cursor == reading.words.count &&
                records.map(\.text).joined(separator: " ").utf8.elementsEqual(reading.text.utf8)
        }
    }

    /// Insert pass-2 rows for a batch while preserving pass-1 rows for audit/debugging.
    /// Product reads select the latest pass, so old passes are retained but not normally surfaced.
    @discardableResult
    public func replacePass1RecordsForBatch(
        batchAudioPath: String,
        with transcriptions: [TranscriptionBatchRecord], expectedRecording: RefinementRecording? = nil,
        olderCaption: OlderCaptionEvidence? = nil,
        privacyFence: NativeMutationFence? = nil,
        mediaIsCurrent: (@Sendable () -> Bool)? = nil
    ) throws -> [Int64] {
        try insertVersionedRecordsForBatch(
            batchAudioPath: batchAudioPath,
            with: transcriptions, expectedRecording: expectedRecording, olderCaption: olderCaption,
            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent
        )
    }

    /// Insert pass-3 rows for a batch while preserving pass-2 rows for audit/debugging.
    /// Product reads select the latest pass, so old passes are retained but not normally surfaced.
    @discardableResult
    public func replacePass2RecordsForBatch(
        batchAudioPath: String,
        with transcriptions: [TranscriptionBatchRecord], expectedRecording: RefinementRecording? = nil,
        expectedContext: String? = nil,
        contextProof: RefinementContext? = nil,
        privacyFence: NativeMutationFence? = nil,
        mediaIsCurrent: (@Sendable () -> Bool)? = nil
    ) throws -> [Int64] {
        try insertVersionedRecordsForBatch(
            batchAudioPath: batchAudioPath,
            with: transcriptions, expectedRecording: expectedRecording, expectedContext: expectedContext,
            contextProof: contextProof,
            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent
        )
    }

    private func insertVersionedRecordsForBatch(
        batchAudioPath: String,
        with transcriptions: [TranscriptionBatchRecord], expectedRecording: RefinementRecording?,
        expectedContext: String? = nil,
        contextProof: RefinementContext? = nil,
        olderCaption: OlderCaptionEvidence? = nil,
        privacyFence: NativeMutationFence?,
        mediaIsCurrent: (@Sendable () -> Bool)?
    ) throws -> [Int64] {
        guard !transcriptions.isEmpty else { return [] }
        guard transcriptions.allSatisfy({ $0.batchAudioPath == batchAudioPath }) else {
            throw DatabaseError.queryExecutionFailed("Replacement records must use the target batch audio path")
        }

        guard !transcriptions.contains(where: { Self.hasProtectedWordingFlag($0.qualityFlags) }) else { return [] }
        if let contextProof, contextProof.usesFollowingWords {
            guard transcriptions.count <= 256,
                  transcriptions.allSatisfy({ $0.text.utf8.count <= 4096 }),
                  contextProof.supportsWording(transcriptions.map(\.text).joined(separator: " ")) else { return [] }
        }

        if let expectedRecording {
            guard !expectedRecording.isUnmarkedShortReply else { return [] }
            if expectedRecording.isOlderMixedCaption {
                guard privacyFence != nil, mediaIsCurrent != nil, expectedContext == nil, contextProof == nil,
                      olderCaption?.verifies(transcriptions, against: expectedRecording, path: batchAudioPath) == true
                else { return [] }
            }
            if expectedRecording.retainedDraftID != nil {
                guard mediaIsCurrent != nil, transcriptions.allSatisfy({ $0.audioPath == batchAudioPath }) else { return [] }
            }
            let retained = expectedRecording.inputPass == 1 && expectedContext != nil
            if retained && (!expectedRecording.awaitingContext || mediaIsCurrent == nil) { return [] }
            let next = retained ? 3 : expectedRecording.inputPass + 1
            guard transcriptions.allSatisfy({
                $0.source == expectedRecording.source && $0.transcriptionPass == next
            }) else { return [] }
        }
        let inserted: [Int64] = try withCurrentRefinement(batchAudioPath: batchAudioPath, recording: expectedRecording,
            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent, stale: [], context: expectedContext,
            contextProof: contextProof) {
            var insertedIDs: [Int64] = []
            for transcription in transcriptions {
                let id = try insertTranscription(
                    sessionID: transcription.sessionID,
                    text: transcription.text,
                    startTime: transcription.startTime,
                    endTime: transcription.endTime,
                    source: transcription.source,
                    confidence: transcription.confidence,
                    words: transcription.words,
                    audioPath: transcription.audioPath,
                    transcriptionPass: transcription.transcriptionPass,
                    batchAudioPath: transcription.batchAudioPath,
                    transcriptStatus: transcription.transcriptStatus,
                    detectedLanguage: transcription.detectedLanguage,
                    audioVariant: transcription.audioVariant,
                    qualityFlags: transcription.qualityFlags
                )
                insertedIDs.append(id)
            }
            if let expectedRecording, expectedRecording.isOlderMixedCaption,
               let originalID = expectedRecording.retainedDraftID, let promotedID = insertedIDs.first {
                // Join the immutable source to this particular publication.
                // The file/current-policy checks commit both writes or roll back both.
                try PipelineSQL.execute(db, """
                    UPDATE audio_captures SET quality_flags=? WHERE id=? AND quality_flags=?
                    """, [.text(Self.olderCaptionPromotionPrefix + String(promotedID)),
                          .integer(originalID), .text(Self.olderRawCaptionFlags)])
                guard sqlite3_changes(db) == 1 else {
                    throw DatabaseError.queryExecutionFailed("Older caption promotion lost its original row")
                }
            }

            return insertedIDs
        }
        let retained = contextProof != nil && expectedRecording?.isRetainedWindowedExcerpt == true
        conversationLineage?.savedSentences(inserted, transcriptions, replacing: nil,
            retaining: retained ? expectedRecording?.inputText : nil)
        return inserted
    }

    /// Issued by the independent reading check. Keep the two immutable byte
    /// sequences together with the exact media, privacy and expiry checks.
    /// A generic revision writer cannot opt into this path using a marker.
    package struct SpellingReview: Sendable {
        package let text: String
        fileprivate let original: Data
        fileprivate let media: UntranscribedBatch.VerifiedMedia
        fileprivate let internalReplacement: Bool
        fileprivate let isCurrent: @Sendable () -> Bool
        package init(saved: String, corrected: String, media: UntranscribedBatch.VerifiedMedia,
                     internalReplacement: Bool = false, isCurrent: @escaping @Sendable () -> Bool) {
            self.internalReplacement = internalReplacement
            self.text = corrected
            self.original = Data(saved.utf8)
            self.media = media
            self.isCurrent = isCurrent
        }
    }

    package func saveSpellingReview(_ review: SpellingReview, expected: RefinementRecording,
                                    context: String, contextProof: RefinementContext? = nil, privacyFence: NativeMutationFence,
                                    mediaIsCurrent: @escaping @Sendable () -> Bool) throws -> [Int64] {
        let manifest = review.media.manifest
        let batchAudioPath = manifest.relativePath
        guard !context.isEmpty, contextProof?.usesFollowingWords != true, let lineage = conversationLineage,
              expected.isRetainedWindowedExcerpt, expected.awaitingContext,
              let original = expected.rows.first, original.isConversationOverlapRecording,
              review.media.privacyFence === privacyFence, review.media.rowID == original.id,
              original.text.utf8.elementsEqual(review.original), original.source == manifest.source,
              let originalPath = original.audioPath, originalPath.utf8.elementsEqual(batchAudioPath.utf8),
              original.endTime > original.startTime, review.isCurrent() else { return [] }
        let row: TranscriptionBatchRecord = (nil, review.text, original.startTime, original.endTime, original.source,
            nil, [], batchAudioPath, 3, batchAudioPath, "needs_review", nil, "raw", AudioPreparationMetadata.spellingRevision)
        var proof: ConversationAudioLineage.SpellingRevision?
        return try withCurrentRefinement(batchAudioPath: batchAudioPath, recording: expected, privacyFence: privacyFence,
            mediaIsCurrent: { mediaIsCurrent() && review.media.isCurrent() && review.isCurrent() },
            stale: [], context: context, contextProof: contextProof, committing: { (ids: [Int64], commit) in
                // A stale operation changed nothing and can commit its empty transaction.
                guard let id = ids.first else { return try commit() }
                guard let proof else { return false }
                return try lineage.commitSpellingRevision(proof, id: id, commit: commit)
            }) {
                guard let rebound = lineage.prepareSpellingRevision(original: original, revised: row.text,
                          storeID: try RecallSQL.nativeStore(db), internalReplacement: review.internalReplacement),
                      rebound.manifest == manifest else { return [] }
                // Copy the integer endpoints. A Date round trip can truncate a
                // fractional millisecond and detach the replacement from its original.
                let originalRow = try NativeAudioPrivacyRead.prepare(db, sql:
                    Self.contextColumns + " WHERE id = ? AND transcription_pass = 1")
                defer { sqlite3_finalize(originalRow) }
                sqlite3_bind_int64(originalRow, 1, original.id)
                guard sqlite3_step(originalRow) == SQLITE_ROW,
                      sqlite3_column_bytes(originalRow, 2) == original.text.utf8.count,
                      Self.contextEntry(originalRow).text.utf8.elementsEqual(original.text.utf8) else { return [] }
                proof = rebound
                let id = try insertTranscriptionRecord(row, timestamps: (
                    start: sqlite3_column_int64(originalRow, 3), end: sqlite3_column_int64(originalRow, 4)))
                guard id > 0, id != original.id, sqlite3_changes(db) == 1,
                      let saved = try readContextEntry(id: id), saved.isSpellingRevision, saved.source == original.source,
                      saved.audioPath?.utf8.elementsEqual(originalPath.utf8) == true,
                      saved.startTime == original.startTime, saved.endTime == original.endTime,
                      saved.text.utf8.elementsEqual(row.text.utf8) else {
                    throw DatabaseError.queryExecutionFailed("Spelling revision was not inserted")
                }
                return [id]
            }
    }

    /// Append the explicitly chosen interpretation while retaining the exact raw draft.
    package func confirmLocalWording(_ original: AudioTranscription, proposed: String,
                                     manifest: AudioMediaManifest, privacyFence: NativeMutationFence,
                                     editorFence: NativeMutationFence? = nil,
                                     mediaIsCurrent: @escaping @Sendable () -> Bool) throws -> AudioTranscription? {
        guard Self.isLocalWordingText(proposed), !proposed.utf8.elementsEqual(original.text.utf8) else { return nil }
        let path = manifest.relativePath
        return try withCurrentRefinement(batchAudioPath: path, recording: nil, privacyFence: privacyFence,
            editorFence: editorFence, mediaIsCurrent: mediaIsCurrent, stale: nil as AudioTranscription?) {
            guard try localWordingManifestMatches(manifest),
                  let raw = try localWordingRow(id: original.id, { raw, _ in raw }),
                  raw.matches(original), raw.isCheckedDraft(for: manifest),
                  try localWordingOwnsPath(path, rawID: original.id) else { return nil }
            let flags = raw.confirmationFlag(proposed: proposed, manifest: manifest)
            let row: TranscriptionBatchRecord = (nil, proposed, original.startTime, original.endTime, original.source,
                nil, [], path, 3, path, "transcribed", nil, "raw", flags)
            let id = try insertTranscriptionRecord(row, timestamps: (raw.start, raw.end))
            guard let saved = try localWordingRow(id: id, { saved, _ in saved }),
                  saved.isCanonicalApproval(for: manifest), saved.start == raw.start, saved.end == raw.end,
                  saved.row.text.utf8.elementsEqual(proposed.utf8), saved.row.qualityFlags == flags,
                  try localWordingOwnsPath(path, rawID: original.id, confirmedID: id) else {
                throw DatabaseError.queryExecutionFailed("Unable to verify saved wording approval")
            }
            return saved.row
        }
    }

    /// A spelling correction, another local pass, or a changed raw draft does not authorize Undo.
    package func undoLocalWording(_ confirmed: AudioTranscription, manifest: AudioMediaManifest,
                                  privacyFence: NativeMutationFence, editorFence: NativeMutationFence? = nil,
                                  mediaIsCurrent: @escaping @Sendable () -> Bool) throws -> Bool {
        try withCurrentRefinement(batchAudioPath: manifest.relativePath, recording: nil, privacyFence: privacyFence,
            editorFence: editorFence, mediaIsCurrent: mediaIsCurrent, stale: false) {
            guard try readOriginalForLocalWording(confirmed, manifest: manifest) != nil else { return false }
            try PipelineSQL.execute(db, "DELETE FROM main.audio_captures WHERE id=?", [.integer(confirmed.id)])
            guard sqlite3_changes(db) == 1 else {
                throw DatabaseError.queryExecutionFailed("Unable to undo wording approval")
            }
            return true
        }
    }

    /// A current comparison can be reopened after restart. Both source reads share a single SQLite snapshot.
    package func originalForLocalWording(_ confirmed: AudioTranscription,
                                         manifest: AudioMediaManifest) throws -> AudioTranscription? {
        try withContextReadBudget { try readOriginalForLocalWording(confirmed, manifest: manifest) }
    }

    /// Only a validated current draft or approval can recover this untimed whole-file anchor.
    package func localWordingAnchor(_ row: AudioTranscription,
                                    manifest: AudioMediaManifest) throws -> ConversationAudioAnchor? {
        try withContextReadBudget {
            if AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags) {
                guard try readOriginalForLocalWording(row, manifest: manifest) != nil else { return nil }
            } else {
                guard try localWordingManifestMatches(manifest),
                      try localWordingRow(id: row.id, { raw, _ in
                          guard raw.matches(row), raw.isCheckedDraft(for: manifest) else { return false }
                          return try self.localWordingOwnsPath(manifest.relativePath, rawID: row.id)
                      }) == true else { return nil }
            }
            guard let samples = manifest.sourceRanges.first?.source else { return nil }
            return ConversationAudioAnchor(storeID: manifest.nativeStoreID, source: manifest.source, identity: samples,
                samples: samples.startSample..<(samples.startSample + samples.sampleCount), recognisedRanges: [])
        }
    }

    private func readOriginalForLocalWording(_ confirmed: AudioTranscription,
                                             manifest: AudioMediaManifest) throws -> AudioTranscription? {
        guard AudioPreparationMetadata.isLocalConfirmedWording(confirmed.qualityFlags),
              try localWordingManifestMatches(manifest) else { return nil }
        return try localWordingRow(id: confirmed.id) { current, statement in
            guard current.matches(confirmed), current.isCanonicalApproval(for: manifest),
                  let flag = current.row.qualityFlags,
                  let rawID = AudioPreparationMetadata.localConfirmedWordingOriginalID(flag),
                  rawID != confirmed.id, try localWordingOwnsPath(manifest.relativePath,
                      rawID: rawID, confirmedID: confirmed.id) else { return nil }
            return try localWordingRow(id: rawID, continuing: statement) { raw, _ in
                guard raw.isCheckedDraft(for: manifest), raw.start == current.start, raw.end == current.end,
                      raw.confirmationFlag(proposed: current.row.text, manifest: manifest) == flag else { return nil }
                return raw.row
            }
        }
    }

    private struct LocalWordingRow {
        let row: AudioTranscription
        let start: Int64
        let end: Int64
        let created: Int64
        let audioSize: Int64?

        func matches(_ expected: AudioTranscription) -> Bool {
            row == expected && row.text.utf8.elementsEqual(expected.text.utf8) &&
                (row.audioPath?.utf8.elementsEqual(expected.audioPath?.utf8 ?? "".utf8) == true) &&
                (row.batchAudioPath?.utf8.elementsEqual(expected.batchAudioPath?.utf8 ?? "".utf8) ?? (expected.batchAudioPath == nil))
        }

        func isCheckedDraft(for manifest: AudioMediaManifest) -> Bool {
            let checked = [AudioPreparationMetadata.reviewedWindowedExcerpt, AudioPreparationMetadata.wordReview,
                           AudioPreparationMetadata.contextRequested].joined(separator: ",")
            return hasCanonicalSource(manifest) && row.batchAudioPath == nil && row.transcriptionPass == 1 &&
                row.transcriptStatus == "needs_review" && (audioSize ?? 0) > 0 &&
                (row.qualityFlags == checked || row.qualityFlags == checked + "," + AudioPreparationMetadata.contextReview)
        }

        func isCanonicalApproval(for manifest: AudioMediaManifest) -> Bool {
            hasCanonicalSource(manifest) && audioSize == nil && row.transcriptionPass == 3 &&
                row.transcriptStatus == "transcribed" &&
                row.batchAudioPath?.utf8.elementsEqual(manifest.relativePath.utf8) == true &&
                AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags)
        }

        private func hasCanonicalSource(_ manifest: AudioMediaManifest) -> Bool {
            row.id > 0 && row.source == manifest.source && row.sessionID == nil && row.detectedLanguage == nil &&
                row.confidence == nil && row.audioVariant == "raw" && start < end &&
                row.audioPath?.utf8.elementsEqual(manifest.relativePath.utf8) == true &&
                AudioTranscriptionQueries.isLocalWordingText(row.text)
        }

        func confirmationFlag(proposed: String, manifest: AudioMediaManifest) -> String {
            var fields = [AudioPreparationMetadata.localConfirmedWording, String(row.id), String(start), String(end),
                          String(created), String(audioSize ?? 0), row.source.rawValue, row.qualityFlags ?? "", row.text,
                          proposed, manifest.id.uuidString, manifest.nativeStoreID.uuidString, manifest.relativePath,
                          manifest.sha256, String(manifest.frameCount), String(manifest.sampleRate)]
            if let samples = manifest.sourceRanges.first?.source {
                fields += [samples.recordingGeneration.uuidString, samples.continuityID.uuidString,
                           String(samples.startSample), String(samples.sampleCount),
                           String(samples.approximateOrigin.timeIntervalSinceReferenceDate.bitPattern)]
            }
            // Fixed-width lengths delimit otherwise arbitrary UTF-8 text across versions.
            var hasher = SHA256()
            for field in fields {
                var length = UInt64(field.utf8.count).bigEndian
                withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
                hasher.update(data: Data(field.utf8))
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return [AudioPreparationMetadata.localConfirmedWording, String(row.id), digest].joined(separator: ",")
        }
    }

    private static let unconfirmedWordingSQL = """
        instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.localConfirmedWording),') = 0
        AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(olderCaptionPromotionToken)') = 0
        AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.spellingRevisionToken),') = 0
        """

    private static func isLocalWordingText(_ text: String) -> Bool {
        text.utf8.count <= 32_768 && !text.utf8.contains(0) && TranscriptDisplayText.spokenWords(text) != nil
    }

    private func localWordingManifestMatches(_ manifest: AudioMediaManifest) throws -> Bool {
        let path = manifest.relativePath
        guard manifest.source.isNativeCaptureTrack, path.hasPrefix("audio/"), path.utf8.count <= 1_024,
              !path.utf8.contains(0), !path.contains("\\"),
              path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              path.hasSuffix(".m4a") || AudioRecoveryPath.isRecording(path), manifest.sampleRate == 16_000,
              manifest.sha256.utf8.count == 64,
              manifest.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              manifest.sourceRanges.count == 1, let slice = manifest.sourceRanges.first,
              slice.batchStartSample == 0, slice.source.isValid, slice.source.sampleRate == manifest.sampleRate,
              slice.source.sampleCount == manifest.frameCount else { return false }
        return try RecallSQL.nativeStore(db) == manifest.nativeStoreID
    }

    private func localWordingOwnsPath(_ path: String, rawID: Int64, confirmedID: Int64 = 0) throws -> Bool {
        // An unreadable sibling is still a competing owner and never authorizes a change.
        try PipelineSQL.integers(db, """
            SELECT NOT EXISTS(SELECT 1 FROM main.audio_captures WHERE batch_audio_path=?1 AND id NOT IN (?2, ?3))
               AND NOT EXISTS(SELECT 1 FROM main.audio_captures WHERE transcript_status IN (\(Self.recordingStatusesSQL))
                              AND audio_path=?1 AND id NOT IN (?2, ?3))
            """, [.text(path), .integer(rawID), .integer(confirmedID)]) == [1]
    }

    private func localWordingRow<Result>(id: Int64, continuing parent: OpaquePointer? = nil,
                                         _ body: (LocalWordingRow, OpaquePointer) throws -> Result?) throws -> Result? {
        let sql = "SELECT " + Self.contextColumnList + ", audio_size FROM audio_captures WHERE id=?"
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql, continuing: parent)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        let step = sqlite3_step(statement)
        if step == SQLITE_DONE { return nil }
        guard step == SQLITE_ROW else {
            throw DatabaseError.queryExecutionFailed("Unable to read exact wording selection")
        }
        // SQLite C strings stop at NUL and Swift treats canonically equivalent
        // Unicode as equal. Validate the bytes before matching any selection.
        func exactText(_ column: Int32, _ text: String?) -> Bool {
            guard let text else { return sqlite3_column_type(statement, column) == SQLITE_NULL }
            guard sqlite3_column_type(statement, column) == SQLITE_TEXT else { return false }
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count == text.utf8.count else { return false }
            return count == 0 || sqlite3_column_blob(statement, column).map {
                Data(bytes: $0, count: count).elementsEqual(text.utf8)
            } == true
        }
        let row = Self.contextEntry(statement)
        guard [3, 4, 7, 13].allSatisfy({ sqlite3_column_type(statement, $0) == SQLITE_INTEGER }),
              sqlite3_column_int64(statement, 13) == Int64(row.transcriptionPass),
              sqlite3_column_type(statement, 15) == SQLITE_NULL || sqlite3_column_type(statement, 15) == SQLITE_INTEGER,
              exactText(2, row.text), exactText(5, row.source.rawValue), exactText(8, row.audioPath),
              exactText(9, row.transcriptStatus), exactText(11, row.audioVariant), exactText(12, row.qualityFlags),
              exactText(14, row.batchAudioPath) else { return nil }
        let value = LocalWordingRow(row: row, start: sqlite3_column_int64(statement, 3),
            end: sqlite3_column_int64(statement, 4), created: sqlite3_column_int64(statement, 7),
            audioSize: sqlite3_column_type(statement, 15) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 15))
        return try body(value, statement)
    }

    /// Compare and commit both successful and unsuccessful outcomes against the
    /// exact same visible recording rows and file, without yielding the writer.
    private func withCurrentRefinement<Result>(batchAudioPath: String, recording: RefinementRecording?,
                                               privacyFence: NativeMutationFence?, editorFence: NativeMutationFence? = nil,
                                               mediaIsCurrent: (@Sendable () -> Bool)?, stale: Result,
                                               context: String? = nil,
                                               contextProof: RefinementContext? = nil,
                                               committing: ((Result, () throws -> Bool) throws -> Bool)? = nil,
                                               _ operation: () throws -> Result) throws -> Result {
        guard let mutex = sqlite3_db_mutex(db) else { throw DatabaseError.queryExecutionFailed("Refinement requires a serialised connection") }
        sqlite3_mutex_enter(mutex)
        defer { sqlite3_mutex_leave(mutex) }
        try executeStatement("BEGIN IMMEDIATE TRANSACTION;")
        do {
            if let recording {
                guard let current = try recordingForRefinement(batchAudioPath: batchAudioPath, inputPass: recording.inputPass),
                      current == recording else {
                    try executeStatement("ROLLBACK;")
                    return stale
                }
            }
            // Reopen both rows under the same writer transaction. A provisional
            // neighbour needs its own file and privacy proof through COMMIT.
            var pair: ConversationAudioLineage.HintPair?
            if context != nil || contextProof != nil {
                guard let context, let recording,
                      let current = try nearbyContext(path: batchAudioPath, recording: recording),
                      let selected = current.proof.selecting(contextProof?.savedFollowing),
                      selected.text.utf8.elementsEqual(context.utf8),
                      contextProof.map({ $0 == selected }) ?? (current.pair == nil && selected.savedFollowing == nil),
                      current.proof.savedFollowing == nil ||
                          (privacyFence != nil && mediaIsCurrent != nil && contextProof?.admitsMedia() == true),
                      current.pair == nil || (current.pair?.target.fence === privacyFence && mediaIsCurrent != nil)
                else {
                    try executeStatement("ROLLBACK;")
                    return stale
                }
                pair = current.pair
            }
            let result = try operation()
            let commit = {
                guard let authority = Self.automaticReviewAdmission else {
                    return try self.commitAudioTransaction(privacyFence: privacyFence, editorFence: editorFence)
                }
                return try authority.withJoinedAdmission {
                    try BackgroundProcessingContext.checkCancellation()
                    return try self.commitAudioTransaction(privacyFence: privacyFence, editorFence: editorFence)
                }
            }
            guard !Task.isCancelled, BackgroundProcessingContext.permit?.cancellation.isCancelled != true,
                  mediaIsCurrent?() != false,
                  pair.map({ conversationLineage?.stillCurrent($0) == true }) != false,
                  contextProof?.admitsMedia() != false,
                  try (committing?(result, commit) ?? commit()) else {
                try executeStatement("ROLLBACK;")
                return stale
            }
            return result
        } catch {
            try? executeStatement("ROLLBACK;")
            throw error
        }
    }

    private func commitAudioTransaction(privacyFence: NativeMutationFence?,
                                        editorFence: NativeMutationFence? = nil) throws -> Bool {
        func commit() throws {
            // The Mac may have slept while acquiring the last reservation.
            // Recheck inside both fences, before starting the irreversible step.
            if Self.automaticReviewAdmission != nil {
                try BackgroundProcessingContext.checkCancellation()
            }
            try executeStatement("COMMIT;")
        }
        func commitWithEditor() throws {
            if let editorFence, privacyFence !== editorFence {
                try editorFence.withJoinedAdmission(commit)
            } else {
                try commit()
            }
        }
        // Admission joins only COMMIT. Media checks may acquire their own fences.
        do {
            if let privacyFence {
                try privacyFence.withJoinedAdmission(commitWithEditor)
            } else {
                try commitWithEditor()
            }
            return true
        } catch is CancellationError {
            return false
        }
    }

    private func executeStatement(_ sql: String) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // Search's private reader aliases the capture table as "a". The same
    // exclusion applies both to new FTS hits and to an already selected hit.
    package static var searchDraftVisibility: String { visibleRawDraftSQL("a") }

    package static func searchDraftVisibility(in db: OpaquePointer) throws -> String {
        try visibleRawDraftSQL("a", successorClocks: RecoveryReviewSources.installed(db))
    }

    private static func visibleRawDraftSQL(_ alias: String, successorClocks: Bool = false) -> String {
        let prefix = olderCaptionPromotionPrefix
        let flags = "\(alias).quality_flags"
        return """
        (NOT \(retainedDraftSQL(alias, successorClocks: successorClocks)) OR NOT EXISTS (
            SELECT 1 FROM audio_captures AS promoted
            WHERE promoted.batch_audio_path=\(alias).audio_path
              AND promoted.source=\(alias).source AND promoted.transcription_pass>1
              AND length(trim(promoted.text))>0
              AND promoted.transcript_status IN ('transcribed','needs_repair','needs_review','language_uncertain')
        ))
        AND CASE WHEN substr(\(flags),1,\(prefix.count))='\(prefix)' THEN NOT EXISTS (
            SELECT 1 FROM audio_captures AS linked
            WHERE linked.id=CAST(substr(\(flags),\(prefix.count + 1)) AS INTEGER)
              AND \(flags)='\(prefix)' || linked.id AND linked.id>\(alias).id
              AND linked.batch_audio_path=\(alias).audio_path AND linked.audio_path=\(alias).audio_path
              AND linked.source=\(alias).source AND linked.transcription_pass=2
              AND linked.transcript_status='transcribed' AND length(trim(linked.text))>0
        ) ELSE 1 END
        """
    }

    private static func latestBatchPassPredicate(alias: String, successorClocks: Bool = false) -> String {
        """
            AND (
                (\(alias).batch_audio_path IS NULL AND \(visibleRawDraftSQL(alias, successorClocks: successorClocks)))
                OR \(alias).batch_audio_path = ''
                OR \(alias).transcription_pass = (
                    SELECT MAX(latest.transcription_pass)
                    FROM audio_captures AS latest
                    WHERE latest.batch_audio_path = \(alias).batch_audio_path
                    AND latest.source != 'word'
                )
            )
        """
    }

    /// Publish new digital-zero media with a playable timeline row. The unique
    /// journal ID makes a crash between native commit and staging retirement replayable.
    public func commitProspectiveBlank(_ recording: ProspectiveBlankRecording) throws -> Int64 {
        let proof = recording.proof
        guard proof.version == 1, proof.track.isNativeCaptureTrack, proof.samples.isValid, proof.originalFormat.isValid,
              recording.start < recording.end, recording.bytes > 0, let mutex = sqlite3_db_mutex(db),
              recording.sha256.utf8.count == 64 else { throw DatabaseError.queryExecutionFailed("Invalid blank recording") }
        sqlite3_mutex_enter(mutex); defer { sqlite3_mutex_leave(mutex) }
        return try AudioPrivacySQL.transaction(db) {
            let start = Schema.dateToTimestamp(recording.start), end = Schema.dateToTimestamp(recording.end)
            if try AudioPrivacySQL.installed(db) {
                if let map = recording.privacySampleMap { try AudioPrivacySQL.requireAccessibleSamples(db, map: map, frames: proof.samples.sampleCount) }
                let deny = try PipelineSQL.integers(db, """
                    SELECT EXISTS(SELECT 1 FROM retrace_audio_privacy_interval WHERE state='held'
                       OR (state='deleted_interval' AND (media_ready=0 OR (start_ms<? AND end_ms>?))))
                    """, [.integer(end), .integer(start)]).first
                guard deny == 0 else { throw AudioPrivacyIntervalError.conflict }
            }
            if let map = recording.privacySampleMap {
                // The first privacy click can now find this raw row even if the process dies before linking the AAC.
                try AudioPrivacySQL.registerClock(db, map: map, frames: proof.samples.sampleCount, path: recording.relativePath, digest: recording.sha256)
            }
            try PipelineSQL.execute(db, """
                CREATE TABLE IF NOT EXISTS retrace_verified_blank(
                    id TEXT PRIMARY KEY,row_id INTEGER NOT NULL UNIQUE REFERENCES audio_captures(id) ON DELETE CASCADE,
                    path TEXT NOT NULL UNIQUE,digest TEXT NOT NULL,extent_shared INTEGER,staging_allocated INTEGER,free_change INTEGER)
                """)
            let bound: [PipelineSQL.Value] = [.text(recording.id.uuidString), .text(recording.relativePath), .text(recording.sha256),
                                             .integer(start), .integer(end), .text(proof.track.rawValue)]
            if let row = try PipelineSQL.integers(db, """
                SELECT b.row_id FROM retrace_verified_blank b JOIN audio_captures a ON a.id=b.row_id
                WHERE b.id=? AND b.path=? AND b.digest=? AND a.start_time=? AND a.end_time=? AND a.source=?
                  AND a.audio_path=b.path AND a.quality_flags='verified_original_blank_v1'
                """, bound).first { return row }
            try PipelineSQL.execute(db, """
                INSERT INTO audio_captures(session_id,text,start_time,end_time,source,confidence,audio_path,audio_size,
                    transcription_pass,pipeline_version,transcript_status,audio_variant,quality_flags)
                VALUES(NULL,'',?,?,?,NULL,?,?,1,?,'transcribed','raw',?)
                """, [.integer(start), .integer(end), .text(proof.track.rawValue), .text(recording.relativePath), .integer(recording.bytes),
                      .integer(Int64(CURRENT_PIPELINE_VERSION)), .text(AudioPreparationMetadata.verifiedBlank)])
            let id = sqlite3_last_insert_rowid(db)
            try PipelineSQL.execute(db, "INSERT INTO retrace_verified_blank(id,row_id,path,digest) VALUES(?,?,?,?)",
                                    [.text(recording.id.uuidString), .integer(id), .text(recording.relativePath), .text(recording.sha256)])
            return id
        }
    }

    /// Store block accounting after retirement. A crash before this update leaves
    /// the allocation unknown, never an assumed amount of reclaimed disk space.
    public func noteBlankRetirement(_ recording: ProspectiveBlankRecording, receipt: VerifiedBlankStorageReceipt) throws {
        guard let mutex = sqlite3_db_mutex(db) else { throw DatabaseError.queryExecutionFailed("Database unavailable") }
        sqlite3_mutex_enter(mutex); defer { sqlite3_mutex_leave(mutex) }
        let measured = receipt.observedVolumeFreeChange.map { _ in "?" } ?? "NULL"
        var arguments: [PipelineSQL.Value] = [.integer(receipt.sharedExtents ? 1 : 0), .integer(receipt.stagingAllocatedBytes)]
        if let change = receipt.observedVolumeFreeChange { arguments.append(.integer(change)) }
        arguments += [.text(recording.id.uuidString), .text(recording.sha256)]
        try PipelineSQL.execute(db, """
            UPDATE retrace_verified_blank SET extent_shared=?,staging_allocated=?,free_change=\(measured) WHERE id=? AND digest=?
            """, arguments)
    }

    /// A source-qualified observation. An interrupted measurement is left unknown.
    public func blankStorageReceipt(rowID: Int64, relativePath: String, digest: String) throws -> VerifiedBlankStorageReceipt? {
        guard let mutex = sqlite3_db_mutex(db) else { throw DatabaseError.queryExecutionFailed("Database unavailable") }
        sqlite3_mutex_enter(mutex); defer { sqlite3_mutex_leave(mutex) }
        guard try PipelineSQL.integers(db, "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='retrace_verified_blank')").first == 1 else { return nil }
        let sql = """
          SELECT extent_shared,staging_allocated,free_change FROM retrace_verified_blank
          WHERE row_id=? AND path=? AND digest=? AND extent_shared IS NOT NULL AND staging_allocated IS NOT NULL
          """
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&pointer,nil) == SQLITE_OK, let pointer else { throw DatabaseError.queryPreparationFailed("Cannot read blank storage receipt") }
        defer { sqlite3_finalize(pointer) }
        guard sqlite3_bind_int64(pointer,1,rowID) == SQLITE_OK, sqlite3_bind_text(pointer,2,relativePath,-1,SQLITE_TRANSIENT) == SQLITE_OK,
              sqlite3_bind_text(pointer,3,digest,-1,SQLITE_TRANSIENT) == SQLITE_OK else { throw DatabaseError.queryExecutionFailed("Invalid blank receipt binding") }
        switch sqlite3_step(pointer) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            return .init(sharedExtents: sqlite3_column_int(pointer,0) == 1, stagingAllocatedBytes: sqlite3_column_int64(pointer,1),
                         observedVolumeFreeChange: sqlite3_column_type(pointer,2) == SQLITE_NULL ? nil : sqlite3_column_int64(pointer,2))
        default: throw DatabaseError.queryExecutionFailed("Cannot read blank storage receipt")
        }
    }

    /// Return a pending row ID only after the recording has its own committed insert.
    /// Low energy is a versioned scheduling hint, never a completed transcript outcome.
    @discardableResult
    public func insertRawBatch(
        startTime: Date,
        endTime: Date,
        source: AudioSource,
        audioPath: String,
        audioSize: Int64,
        deferForLowEnergy: Bool = false
    ) async throws -> Int64 {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        repeat {
            try Task.checkCancellation()
            if let id = try insertRawBatchIfAvailable(startTime: startTime, endTime: endTime,
                source: source, audioPath: audioPath, audioSize: audioSize, deferForLowEnergy: deferForLowEnergy) {
                return id
            }
            // Yield the actor and the connection to the owner. Never retry an
            // attempted INSERT, even when the outcome of that attempt is unclear.
            try await Task.sleep(for: .milliseconds(10), clock: .continuous)
        } while ContinuousClock.now < deadline
        throw DatabaseError.queryExecutionFailed("Raw recording registration is busy")
    }

    private func insertRawBatchIfAvailable(startTime: Date, endTime: Date, source: AudioSource,
                                           audioPath: String, audioSize: Int64, deferForLowEnergy: Bool) throws -> Int64? {
        guard let mutex = sqlite3_db_mutex(db) else {
            throw DatabaseError.queryExecutionFailed("Raw audio requires a serialized SQLite connection")
        }
        guard sqlite3_mutex_try(mutex) == SQLITE_OK else { return nil }
        defer { sqlite3_mutex_leave(mutex) }
        // Other actors share the writer. Even a serialised connection can be
        // between statements of another owner's transaction when we acquire it.
        guard sqlite3_get_autocommit(db) != 0, sqlite3_txn_state(db, nil) != SQLITE_TXN_WRITE else {
            return nil
        }
        // An unfinished implicit SELECT is allowed. A stale read snapshot may
        // refuse the upgrade. Only a refused BEGIN is safe to try again.
        let begin = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        guard begin == SQLITE_OK else {
            if begin & 0xff == SQLITE_BUSY, sqlite3_get_autocommit(db) != 0 { return nil }
            throw DatabaseError.queryExecutionFailed("Cannot begin raw recording registration")
        }
        var committed = false
        defer {
            if !committed, sqlite3_get_autocommit(db) == 0 { try? executeStatement("ROLLBACK") }
        }
        let sql = """
            INSERT INTO audio_captures (
                session_id, text, start_time, end_time, source, confidence, audio_path,
                audio_size, transcription_pass, pipeline_version, transcript_status, audio_variant, quality_flags
            ) VALUES (NULL, '', ?, ?, ?, NULL, ?, ?, 1, ?, 'pending', 'raw', ?);
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Schema.dateToTimestamp(startTime))
        sqlite3_bind_int64(stmt, 2, Schema.dateToTimestamp(endTime))
        sqlite3_bind_text(stmt, 3, source.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, audioPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 5, audioSize)
        sqlite3_bind_int(stmt, 6, Int32(CURRENT_PIPELINE_VERSION))
        if deferForLowEnergy {
            sqlite3_bind_text(stmt, 7, AudioPreparationMetadata.lowEnergyPending, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 7)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }

        guard sqlite3_changes(db) == 1 else {
            throw DatabaseError.queryExecutionFailed("Raw recording was not inserted")
        }
        let rawID = sqlite3_last_insert_rowid(db)
        try executeStatement("COMMIT")
        committed = true
        recordPreparationMetric(outcome: deferForLowEnergy ? "saved_low_energy" : "saved_unclassified", source: source)
        return rawID
    }

    /// A missing private journal is not proof of recovery. This bounded
    /// status-index lookup provides only a health bit, never words or paths.
    package func hasOutstandingRecoveryRegistration() throws -> Bool {
        try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.audio_captures WHERE transcript_status='awaiting_media')
            """) == [1]
    }

    static func installRecoveryRecordingReceipts(_ db: OpaquePointer) throws {
        try RecoveryReviewSources.install(db)
        // Deliberately retain no source metadata, and do not cascade row retirement
        // into receipt removal. The recording database allocates non-reused row IDs.
        try PipelineSQL.execute(db, """
            CREATE TABLE IF NOT EXISTS main.retrace_recovery_recording(
                id TEXT PRIMARY KEY, commitment TEXT NOT NULL, raw_id INTEGER NOT NULL UNIQUE
            ) WITHOUT ROWID
            """)
    }

    /// Register one verified fallback recording. A committed receipt survives
    /// completion and deletion. Mapped audio can wait for its media manifest.
    public func commitRecoveryRecording(_ recording: RecoveryRecording, awaitingManifest: Bool = false) async throws -> Int64? {
        try await writeRecoveryRecording(recording, operation: .register(
            awaitingManifest: awaitingManifest || recording.isRegisteredAAC))
    }

    /// Release a held row after the caller has confirmed its separate manifest.
    /// Revalidate the registered recording and privacy in the release transaction.
    public func acknowledgeRecoveryManifest(_ recording: RecoveryRecording, rawID: Int64) async throws {
        _ = try await writeRecoveryRecording(recording, operation: .acknowledge(rawID: rawID))
    }

    private enum RecoveryOperation {
        case register(awaitingManifest: Bool)
        case acknowledge(rawID: Int64)
    }

    private func writeRecoveryRecording(_ recording: RecoveryRecording, operation: RecoveryOperation) async throws -> Int64? {
        guard recording.isValid else { throw DatabaseError.queryExecutionFailed("Invalid recovery recording") }
        let commitment = recording.commitment
        guard commitment.utf8.count == 64 else { throw DatabaseError.queryExecutionFailed("Invalid recovery recording commitment") }

        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        repeat {
            try Task.checkCancellation()
            switch try writeRecoveryRecordingIfAvailable(recording, commitment: commitment, operation: operation) {
            case .committed(let rawID): return rawID
            case .busy: try await Task.sleep(for: .milliseconds(10), clock: .continuous)
            }
        } while ContinuousClock.now < deadline
        throw DatabaseError.queryExecutionFailed("Recovery recording registration is busy")
    }

    private enum RecoveryRegistration {
        case busy
        case committed(Int64?)
    }

    private func writeRecoveryRecordingIfAvailable(_ recording: RecoveryRecording, commitment: String,
                                                    operation: RecoveryOperation) throws -> RecoveryRegistration {
        guard let mutex = sqlite3_db_mutex(db) else {
            throw DatabaseError.queryExecutionFailed("Recovery audio requires a serialized SQLite connection")
        }
        guard sqlite3_mutex_try(mutex) == SQLITE_OK else { return .busy }
        defer { sqlite3_mutex_leave(mutex) }
        guard sqlite3_get_autocommit(db) != 0, sqlite3_txn_state(db, nil) != SQLITE_TXN_WRITE else { return .busy }

        // Only a refused BEGIN is retried automatically. The durable receipt
        // arbitrates any later replay after an interrupted or uncertain attempt.
        let begin = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        guard begin == SQLITE_OK else {
            if begin & 0xff == SQLITE_BUSY, sqlite3_get_autocommit(db) != 0 { return .busy }
            throw DatabaseError.queryExecutionFailed("Cannot begin recovery recording registration")
        }
        defer { if sqlite3_get_autocommit(db) == 0 { try? executeStatement("ROLLBACK") } }

        try Self.installRecoveryRecordingReceipts(db)
        let id = PipelineSQL.Value.text(recording.id.uuidString)
        let receipt = try PipelineSQL.query(db, """
            SELECT commitment,raw_id FROM main.retrace_recovery_recording WHERE id=?
            """, [id]) { row in
            (sqlite3_column_text(row, 0).map { String(cString: $0) }, sqlite3_column_int64(row, 1))
        }.first
        let start = Schema.dateToTimestamp(recording.start), end = Schema.dateToTimestamp(recording.end)
        let identity: [PipelineSQL.Value] = [.text(recording.relativePath), .text(recording.source.rawValue),
                                            .integer(start), .integer(end), .integer(recording.bytes)]
        if let (prior, rawID) = receipt {
            guard prior == commitment, rawID > 0 else {
                throw DatabaseError.queryExecutionFailed("Conflicting recovery recording receipt")
            }
            let state = try recoveryRecordingState(rawID: rawID, identity: identity)
            if state != .retired {
                try requireRecoveryPrivacyAccess(recording)
                if !recording.isRegisteredAAC {
                    try RecoveryReviewSources.record(db, path: recording.relativePath, rawID: rawID, start: start,
                        source: recording.source, digest: recording.sha256, isSuccessor: false,
                        originalFrames: recording.sourceRanges.isEmpty ? nil : recording.frameCount)
                }
            }
            if case .acknowledge(let expectedID) = operation {
                guard expectedID == rawID else { throw DatabaseError.queryExecutionFailed("Recovery recording receipt has a different row") }
                if state == .awaitingManifest {
                    try PipelineSQL.execute(db, """
                        UPDATE main.audio_captures SET transcript_status='pending' WHERE id=? AND transcript_status='awaiting_media'
                        """, [.integer(rawID)])
                    guard sqlite3_changes(db) == 1, try recoveryRecordingState(rawID: rawID, identity: identity) == .pending else {
                        throw DatabaseError.queryExecutionFailed("Recovery recording manifest could not release its raw row")
                    }
                }
            }
            try Task.checkCancellation()
            try executeStatement("COMMIT")
            return .committed(state == .retired ? nil : rawID)
        }
        guard case .register(let awaitingManifest) = operation else {
            throw DatabaseError.queryExecutionFailed("Recovery recording receipt is missing")
        }

        try requireRecoveryPrivacyAccess(recording)
        if let map = recording.privacySampleMap {
            try AudioPrivacySQL.registerClock(db, map: map, frames: recording.frameCount,
                                              path: recording.relativePath, digest: recording.sha256)
        }
        let lowEnergy = recording.deferForLowEnergy ? "?" : "NULL"
        let arguments: [PipelineSQL.Value] = [.integer(start), .integer(end), .text(recording.source.rawValue),
            .text(recording.relativePath), .integer(recording.bytes), .integer(Int64(CURRENT_PIPELINE_VERSION)),
            .text(awaitingManifest ? "awaiting_media" : "pending")]
        let quality: [PipelineSQL.Value] = recording.deferForLowEnergy ? [.text(AudioPreparationMetadata.lowEnergyPending)] : []
        try PipelineSQL.execute(db, """
            INSERT INTO main.audio_captures(session_id,text,start_time,end_time,source,confidence,audio_path,audio_size,
                transcription_pass,pipeline_version,transcript_status,audio_variant,quality_flags)
            VALUES(NULL,'',?,?,?,NULL,?,?,1,?,?,'raw',\(lowEnergy))
            """, arguments + quality)
        guard sqlite3_changes(db) == 1 else { throw DatabaseError.queryExecutionFailed("Recovery recording was not inserted") }
        let rawID = sqlite3_last_insert_rowid(db)
        if !recording.isRegisteredAAC {
            try RecoveryReviewSources.record(db, path: recording.relativePath, rawID: rawID, start: start,
                source: recording.source, digest: recording.sha256, isSuccessor: false,
                        originalFrames: recording.sourceRanges.isEmpty ? nil : recording.frameCount)
        }
        try PipelineSQL.execute(db, "INSERT INTO main.retrace_recovery_recording(id,commitment,raw_id) VALUES(?,?,?)",
                                [id, .text(commitment), .integer(rawID)])
        guard sqlite3_changes(db) == 1 else { throw DatabaseError.queryExecutionFailed("Recovery recording receipt was not inserted") }
        guard try recoveryRecordingState(rawID: rawID, identity: identity) == (awaitingManifest ? .awaitingManifest : .pending) else {
            throw DatabaseError.queryExecutionFailed("Recovery recording did not retain its raw row")
        }
        try Task.checkCancellation()
        try executeStatement("COMMIT")
        recordPreparationMetric(outcome: recording.deferForLowEnergy ? "saved_low_energy" : "saved_unclassified", source: recording.source)
        return .committed(rawID)
    }

    private enum RecoveryRawState: Int64 {
        case retired, pending, awaitingManifest
    }

    private func recoveryRecordingState(rawID: Int64, identity: [PipelineSQL.Value]) throws -> RecoveryRawState {
        let state = try PipelineSQL.integers(db, """
            SELECT CASE
                WHEN audio_path IS NOT ? OR source IS NOT ? OR start_time IS NOT ? OR end_time IS NOT ?
                    OR audio_size IS NOT ? THEN -1
                WHEN transcription_pass=1 AND batch_audio_path IS NULL
                    AND transcript_status IN ('pending','needs_repair','awaiting_media')
                    AND NOT EXISTS(SELECT 1 FROM main.audio_captures promoted
                        WHERE promoted.batch_audio_path=a.audio_path AND promoted.source=a.source
                          AND promoted.transcription_pass>1 AND length(trim(promoted.text))>0
                          AND promoted.transcript_status IN ('transcribed','needs_repair','needs_review','language_uncertain'))
                    THEN CASE WHEN transcript_status='awaiting_media' THEN 2 ELSE 1 END
                ELSE 0
            END FROM main.audio_captures a WHERE id=?
            """, identity + [.integer(rawID)]).first
        guard let resolved = RecoveryRawState(rawValue: state ?? 0) else {
            throw DatabaseError.queryExecutionFailed("Recovery recording row identity changed")
        }
        return resolved
    }

    private func requireRecoveryPrivacyAccess(_ recording: RecoveryRecording) throws {
        guard try AudioPrivacySQL.installed(db) else { return }

        // Include the authoritative batch time, rounded out to the real interval,
        // plus every independently mapped source window. The path can also have
        // been included through an already catalogued companion or linked batch.
        let start = (recording.start.timeIntervalSince1970 * 1_000).rounded(.down)
        let end = max((recording.end.timeIntervalSince1970 * 1_000).rounded(.up), start + 1)
        var windows: [PipelineSQL.Value] = [.real(start), .real(end)]
        for mapping in recording.sourceRanges {
            let source = mapping.source
            let origin = source.approximateOrigin.timeIntervalSince1970
            let lower = (origin + Double(source.startSample) / Double(source.sampleRate)) * 1_000
            let upper = (origin + Double(source.startSample + source.sampleCount) / Double(source.sampleRate)) * 1_000
            guard lower.isFinite, upper.isFinite, upper > lower else { throw AudioPrivacyIntervalError.conflict }
            windows += [.real(lower.rounded(.down)), .real(upper.rounded(.up))]
        }
        let parameters = Array(repeating: "(?,?)", count: windows.count / 2).joined(separator: ",")
        let denied = try PipelineSQL.integers(db, """
            WITH recording_windows(lo,hi) AS (VALUES \(parameters))
            SELECT EXISTS(SELECT 1 FROM main.retrace_audio_privacy_interval i
              WHERE i.state='held' OR (i.state='deleted_interval' AND (
                i.media_ready=0 OR EXISTS(SELECT 1 FROM recording_windows w WHERE i.start_ms<w.hi AND i.end_ms>w.lo)
                OR EXISTS(SELECT 1 FROM main.retrace_audio_privacy_media p WHERE p.path=? AND p.interval_id=i.id))))
            """, windows + [.text(recording.relativePath)])
        guard denied == [0] else { throw AudioPrivacyIntervalError.conflict }

        let deleted = try PipelineSQL.integers(db, """
            SELECT EXISTS(SELECT 1 FROM main.retrace_audio_privacy_interval WHERE state='deleted_interval')
            """)
        guard deleted == [1] else { return }
        guard let map = recording.privacySampleMap,
              try PipelineSQL.integers(db, "SELECT count(*) FROM main.sqlite_schema WHERE name='retrace_audio_privacy_clock'") == [1],
              try PipelineSQL.integers(db, """
                SELECT EXISTS(SELECT 1 FROM main.retrace_audio_privacy_interval i
                  LEFT JOIN main.retrace_audio_privacy_clock c ON c.id=i.id
                  WHERE i.state='deleted_interval' AND (c.id IS NULL OR length(c.boot)<>36
                    OR typeof(c.nanos)<>'integer' OR c.nanos<300000000000))
                """) == [0] else { throw AudioPrivacyIntervalError.conflict }
        // Packet uncertainty can extend the earliest or latest possible sample
        // past the first or last packet's nominal time. Bound all packets once,
        // then run exact sample selection only for physically intersecting cuts.
        let tick: UInt64 = 62_500
        var lower = UInt64(Int64.max), upper: UInt64 = 0
        for packet in map.packets {
            let extent = packet.uncertainty + UInt64(packet.count) * tick
            guard packet.nanos >= packet.uncertainty, packet.nanos <= UInt64(Int64.max) - extent else {
                throw AudioPrivacyIntervalError.conflict
            }
            lower = min(lower, packet.nanos - packet.uncertainty)
            upper = max(upper, packet.nanos + extent)
        }
        guard upper > lower else { throw AudioPrivacyIntervalError.conflict }
        let cuts = try PipelineSQL.integers(db, """
            SELECT c.nanos FROM main.retrace_audio_privacy_clock c JOIN main.retrace_audio_privacy_interval i ON i.id=c.id
            WHERE i.state='deleted_interval' AND c.boot=? AND c.nanos>? AND c.nanos-300000000000<?
            """, [.text(map.boot.uuidString), .integer(Int64(lower)), .integer(Int64(upper))])
        for cut in cuts {
            guard let samples = map.frames(in: UInt64(cut - 300_000_000_000)..<UInt64(cut),
                                           boot: map.boot, frameCount: recording.frameCount), samples.isEmpty else {
                throw AudioPrivacyIntervalError.conflict
            }
        }
    }

    // MARK: - Query Transcriptions

    /// A bounded live read, not an immutable snapshot or durable evidence grant.
    /// The interval is half-open; entries retain their original full audio ranges.
    public func getContextPage(
        from startDate: Date, to endDate: Date, source: AudioSource? = nil,
        limit: Int = 100, before cursor: AudioContextCursor? = nil, query: String? = nil
    ) throws -> AudioContextPage {
        try withContextReadBudget {
            try readContextPage(from: startDate, to: endDate, source: source, limit: limit,
                before: cursor, query: query)
        }
    }

    /// Continue the unfiltered Live head or a previous word page. Older pages
    /// seek words, so a quiet stretch cannot use up the page before a conversation.
    public func getConversationContextPage(
        from startDate: Date, to endDate: Date, limit: Int = 100, before cursor: AudioContextCursor
    ) throws -> AudioContextPage {
        try withContextReadDeadline { deadline in
            try readContextPage(from: startDate, to: endDate, source: nil, limit: limit,
                before: cursor, query: nil, conversationDeadline: deadline)
        }
    }

    /// Small status-index seeks for Live's initial readable history. These are
    /// candidates only and never move the ordinary recording page's cursor.
    public func getRecentSavedWordCandidates(from start: Date, to end: Date) throws -> [AudioTranscription] {
        try withContextReadBudget {
            let bounds = [start.timeIntervalSince1970, end.timeIntervalSince1970]
            guard bounds.allSatisfy({ $0.isFinite && (-62_135_596_800...253_402_300_799).contains($0) }), start < end else {
                throw DatabaseError.queryExecutionFailed("Invalid saved word interval")
            }
            // Do not seek the pending status. It can contain days of audio
            // with no words. The ordinary head already includes recent excerpts.
            let sql = """
                SELECT id FROM audio_captures
                WHERE transcript_status = ? AND start_time >= ? AND start_time < ?
                  AND source != 'word'
                  AND trim(text) NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
                ORDER BY start_time DESC, id DESC LIMIT 256
                """
            var candidates: [AudioTranscription] = []
            for status in ["transcribed", "needs_repair", "needs_review"] {
                // Word tokens and blank repairs do not spend the candidate budget.
                // Check newer passes by their batch index, separate from the
                // status-index seek, within the same privacy and time limits.
                let previousCount = candidates.count
                let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql, statusIndex: true)
                defer { sqlite3_finalize(statement) }
                sqlite3_bind_text(statement, 1, status, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(statement, 2, Schema.dateToTimestamp(start))
                sqlite3_bind_int64(statement, 3, Schema.dateToTimestamp(end))
                while true {
                    try Task.checkCancellation()
                    let code = sqlite3_step(statement)
                    if code == SQLITE_DONE { break }
                    guard code == SQLITE_ROW else {
                        throw DatabaseError.queryExecutionFailed("Saved word candidates unavailable")
                    }
                    if let row = try readContextEntry(id: sqlite3_column_int64(statement, 0), within: statement) {
                        candidates.append(row)
                        if candidates.count - previousCount == 8 { break }
                    }
                }
            }
            return candidates.sorted {
                if $0.startTime != $1.startTime { return $0.startTime > $1.startTime }
                if $0.endTime != $1.endTime { return $0.endTime > $1.endTime }
                return $0.id > $1.id
            }
        }
    }

    private func readContextPage(
        from startDate: Date, to endDate: Date, source: AudioSource?,
        limit: Int, before cursor: AudioContextCursor?, query: String?,
        conversationDeadline: ContinuousClock.Instant? = nil
    ) throws -> AudioContextPage {
        try Task.checkCancellation()
        // Validate before converting Double dates to integer SQLite milliseconds.
        let seconds = [startDate.timeIntervalSince1970, endDate.timeIntervalSince1970]
        guard seconds.allSatisfy({ $0.isFinite && (-62_135_596_800...253_402_300_799).contains($0) }),
              startDate < endDate, (1...500).contains(limit) else {
            throw DatabaseError.queryExecutionFailed("Invalid context interval or page size")
        }
        let from = Schema.dateToTimestamp(startDate)
        let to = Schema.dateToTimestamp(endDate)
        let query = (query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard from < to, query.utf8.count <= 512, !query.contains("\0") else {
            throw DatabaseError.queryExecutionFailed("Invalid context interval or search phrase")
        }
        if let cursor {
            guard cursor.readerID == contextReaderID, cursor.from == from, cursor.to == to,
                  cursor.source == source, cursor.query == query,
                  !cursor.conversation || conversationDeadline != nil else {
                throw AudioContextReadError.invalidContinuation
            }
            if let deadline = conversationDeadline {
                return try readOlderConversationPage(before: cursor, limit: limit, deadline: deadline)
            }
        }
        // Bound chronological candidates before applying overlap/FTS/latest-pass
        // filters. Filtering first makes a final partial page scan the complete
        // historical tail through V23's start-time index. No lower start bound
        // is valid: a much earlier recording may still overlap this interval.
        var sql = "SELECT id,start_time,end_time,source FROM audio_captures WHERE start_time < ?"
        // V23's existing (start_time,end_time) index includes the rowid. Follow
        // its full order so even a large equal-start group needs no temp sort.
        if cursor != nil { sql += " AND start_time <= ? AND (start_time, end_time, id) < (?, ?, ?)" }
        sql += " ORDER BY start_time DESC, end_time DESC, id DESC LIMIT ?"
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, to)
        var parameter: Int32 = 2
        if let cursor {
            sqlite3_bind_int64(statement, parameter, cursor.start)
            sqlite3_bind_int64(statement, parameter + 1, cursor.start)
            sqlite3_bind_int64(statement, parameter + 2, cursor.end)
            sqlite3_bind_int64(statement, parameter + 3, cursor.id)
            parameter += 4
        }
        sqlite3_bind_int(statement, parameter, Int32(Self.contextCandidateLimit))

        // Exact primary-key eligibility avoids reading captured text for the
        // rejected historical candidates. MATCH remains a bound literal phrase.
        let successorClocks = try RecoveryReviewSources.installed(db)
        var eligibilitySQL = "SELECT id FROM audio_captures WHERE id = ?"
            + Self.latestBatchPassPredicate(alias: "audio_captures", successorClocks: successorClocks)
        if !query.isEmpty {
            eligibilitySQL += " AND EXISTS (SELECT 1 FROM audio_captures_fts WHERE rowid = audio_captures.id AND audio_captures_fts MATCH ?)"
        }
        let eligibility = try NativeAudioPrivacyRead.prepare(db, sql: eligibilitySQL)
        defer { sqlite3_finalize(eligibility) }
        if !query.isEmpty {
            let literal = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            sqlite3_bind_text(eligibility, 2, literal, -1, SQLITE_TRANSIENT)
        }
        var entries: [AudioTranscription] = []
        var lastInspected: (start: Int64, end: Int64, id: Int64)?
        var continuation: (start: Int64, end: Int64, id: Int64)?
        var scannedCandidates = 0
        var scanIncomplete = false
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }
            scannedCandidates += 1
            // Reserve the final raw candidate as an unconsumed lookahead. Its
            // existence proves only unchecked candidates, not matching results.
            if scannedCandidates == Self.contextCandidateLimit {
                continuation = lastInspected
                scanIncomplete = true
                break
            }
            let candidate = (start: sqlite3_column_int64(statement, 1), end: sqlite3_column_int64(statement, 2),
                id: sqlite3_column_int64(statement, 0))
            defer { lastInspected = candidate }
            guard sqlite3_column_type(statement, 2) != SQLITE_NULL,
                  sqlite3_column_int64(statement, 2) > from,
                  let rawSource = sqlite3_column_text(statement, 3) else { continue }
            let candidateSource = String(cString: rawSource)
            guard candidateSource != "word", source == nil || source?.rawValue == candidateSource else { continue }
            sqlite3_reset(eligibility)
            sqlite3_bind_int64(eligibility, 1, candidate.id)
            let eligible = sqlite3_step(eligibility)
            if eligible == SQLITE_DONE { continue }
            guard eligible == SQLITE_ROW else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }
            if entries.count == limit {
                // The matching sentinel must remain available on the next page.
                // Copy the prior inspected key before this iteration's defer.
                continuation = lastInspected
                break
            }
            if let row = try readContextEntry(id: candidate.id, within: statement) { entries.append(row) }
        }
        let next = continuation.map {
            AudioContextCursor(readerID: contextReaderID, from: from, to: to, source: source,
                query: query, conversation: false, start: $0.start, end: $0.end, id: $0.id)
        }
        return AudioContextPage(entries: entries, nextCursor: next,
            scanIncomplete: scanIncomplete, scannedCandidates: scannedCandidates)
    }

    private func readOlderConversationPage(
        before cursor: AudioContextCursor, limit: Int, deadline: ContinuousClock.Instant
    ) throws -> AudioContextPage {
        // Stream keys in existing index order. SQLite rejects empty text before
        // handing it to Swift, and only readable candidates need an exact row
        // read. Status can be stale on older libraries, including pending audio
        // whose window already has an excerpt, so admission is based on text.
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: """
            SELECT id, start_time, end_time,
                   CASE WHEN end_time > ? AND source != 'word' AND trim(text) != '' THEN text END
            FROM audio_captures
            WHERE start_time <= ? AND (start_time, end_time, id) < (?, ?, ?)
            ORDER BY start_time DESC, end_time DESC, id DESC LIMIT ?
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, cursor.from)
        sqlite3_bind_int64(statement, 2, cursor.start)
        sqlite3_bind_int64(statement, 3, cursor.start)
        sqlite3_bind_int64(statement, 4, cursor.end)
        sqlite3_bind_int64(statement, 5, cursor.id)
        sqlite3_bind_int(statement, 6, Int32(Self.conversationCandidateLimit))

        var entries: [AudioTranscription] = []
        var lastInspected: (start: Int64, end: Int64, id: Int64)?
        func continuation() -> AudioContextCursor? {
            lastInspected.map {
                AudioContextCursor(readerID: cursor.readerID, from: cursor.from, to: cursor.to,
                    source: cursor.source, query: cursor.query, conversation: true,
                    start: $0.start, end: $0.end, id: $0.id)
            }
        }
        var scanned = 0
        do {
            while true {
                try Task.checkCancellation()
                // Leave a continuation before the VM deadline or an uninspected
                // row. A deadline during an exact read also leaves that row for
                // the next page.
                if scanned.isMultiple(of: 128), ContinuousClock.now >= deadline {
                    throw AudioContextReadError.budgetExceeded
                }
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE {
                    return .init(entries: entries, nextCursor: nil, scannedCandidates: scanned)
                }
                guard code == SQLITE_ROW else {
                    throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
                }
                scanned += 1
                if scanned == Self.conversationCandidateLimit {
                    return .init(entries: entries, nextCursor: continuation(),
                        scanIncomplete: true, scannedCandidates: scanned)
                }
                let id = sqlite3_column_int64(statement, 0)
                if let text = sqlite3_column_text(statement, 3),
                   Self.hasConversationWords(String(cString: text)),
                   let row = try readContextEntry(id: id, within: statement) {
                    if entries.count == limit {
                        return .init(entries: entries, nextCursor: continuation(), scannedCandidates: scanned)
                    }
                    entries.append(row)
                }
                lastInspected = (start: sqlite3_column_int64(statement, 1), end: sqlite3_column_int64(statement, 2), id: id)
            }
        } catch where ContinuousClock.now >= deadline && lastInspected != nil {
            try Task.checkCancellation()
            return .init(entries: entries, nextCursor: continuation(), scanIncomplete: true, scannedCandidates: scanned)
        }
    }

    private static func hasConversationWords(_ text: String) -> Bool {
        TranscriptDisplayText.readableWords(text) != nil
    }

    /// Re-read one current latest-pass row before an explicit action. Callers
    /// must compare it with the selected row and retain their source/lifetime fence.
    public func getContextEntry(id: Int64) throws -> AudioTranscription? {
        try withContextReadBudget { try readContextEntry(id: id) }
    }

    /// Exact original first-pass row for durable publication proofs. A later pass
    /// does not replace this identity. Callers compare the complete retained row.
    public func getRetainedFirstPassEntry(id: Int64) throws -> AudioTranscription? {
        try withContextReadBudget { try readContextEntry(id: id, latestOnly: false) }
    }

    /// An explicit action can target only the selected empty, native first-pass
    /// recording while it still owns this canonical path.
    package func selectedPendingRecording(_ row: AudioTranscription, storeID: UUID) throws -> UntranscribedBatch? {
        try withContextReadBudget { try readSelectedPendingRecording(row, storeID: storeID) }
    }

    /// Presentation hint only. The worker must re-read under the native store
    /// and privacy checks and compare the complete prior row at publication.
    package static func isPendingRecordingCandidate(_ row: AudioTranscription) -> Bool {
        guard row.id > 0, row.transcriptionPass == 1, row.transcriptStatus == "pending", row.text.isEmpty,
              row.batchAudioPath == nil, row.sessionID == nil, row.confidence == nil,
              row.audioVariant == "raw", row.detectedLanguage == nil,
              row.qualityFlags == nil || row.qualityFlags == AudioPreparationMetadata.lowEnergyPending,
              let path = row.audioPath,
              let start = Int64(exactly: (row.startTime.timeIntervalSince1970 * 1_000).rounded()) else { return false }
        return isSelectablePendingPath(path, source: row.source, start: start)
    }

    private static func isSelectablePendingPath(_ path: String, source: AudioSource, start: Int64) -> Bool {
        if isCanonicalPendingAACPath(path, source: source, start: start) { return true }
        if RecoveryReviewSources.isSuccessorPath(path) { return source.isNativeCaptureTrack }
        guard path.hasPrefix("audio/"), AudioRecoveryPath.isRecording(path) else { return false }
        return (path as NSString).lastPathComponent.hasPrefix("batch_\(start)_\(source.rawValue)_")
    }

    private func readSelectedPendingRecording(_ row: AudioTranscription, storeID: UUID) throws -> UntranscribedBatch? {
        guard Self.isPendingRecordingCandidate(row), let path = row.audioPath,
              try RecallSQL.nativeStore(db) == storeID else { return nil }
        return try localWordingRow(id: row.id) { current, _ in
            guard current.matches(row), Self.isSelectablePendingPath(path, source: row.source, start: current.start),
                  try localWordingOwnsPath(path, rawID: row.id) else { return nil }
            let bytes: Int64
            if RecoveryReviewSources.isSuccessorPath(path) {
                guard current.audioSize == nil,
                      try RecoveryReviewSources.aacSuccessorIsCurrent(db, id: row.id, path: path,
                        source: row.source, start: current.start, end: current.end) else { return nil }
                bytes = 0
            } else {
                guard let size = current.audioSize, size > 0 else { return nil }
                bytes = size
            }
            var batch = UntranscribedBatch(id: row.id, startTime: row.startTime, endTime: row.endTime,
                source: row.source, audioPath: path, audioSize: bytes, startTimeMilliseconds: current.start,
                endTimeMilliseconds: current.end)
            batch.selectedPendingRow = row
            return batch
        }
    }

    /// Reopen a spelling-only revision as whole audio using its retained original.
    /// The caller still verifies the registered original media and current policy.
    public func matchesRetainedSpellingRevision(_ row: AudioTranscription) throws -> Bool {
        try withContextReadBudget {
            guard row.isSpellingRevision, let path = row.audioPath,
                  let current = try readContextEntry(id: row.id), current == row,
                  current.isSpellingRevision, current.audioPath?.utf8.elementsEqual(path.utf8) == true,
                  current.text.utf8.elementsEqual(row.text.utf8) else { return false }
            let sql = Self.contextColumns + " AS raw WHERE " + Self.rawOriginalPredicate(path: "?1") + " LIMIT 2"
            let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, path, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(statement) == SQLITE_ROW else { return false }
            let original = Self.contextEntry(statement)
            guard sqlite3_column_bytes(statement, 2) == original.text.utf8.count, sqlite3_step(statement) == SQLITE_DONE,
                  original.isConversationOverlapRecording,
                  original.transcriptStatus == "needs_review",
                  AudioPreparationMetadata.isReviewedWindowedExcerpt(original.qualityFlags),
                  original.source == row.source, original.startTime == row.startTime, original.endTime == row.endTime,
                  (ConversationAudioLineage.spellingInsertion(in: original.text, revised: row.text) != nil ||
                   ConversationAudioLineage.spellingReplacementWord(in: original.text, revised: row.text) != nil)
            else { return false }
            let retained = try NativeAudioPrivacyRead.prepare(db, sql:
                "SELECT 1 FROM audio_captures AS r WHERE r.id=? AND " + Self.retainedDraftSQL("r"))
            defer { sqlite3_finalize(retained) }
            sqlite3_bind_int64(retained, 1, original.id)
            return sqlite3_step(retained) == SQLITE_ROW
        }
    }

    /// Exact retained first-pass rows for one canonical AAC path. This is an internal publication
    /// boundary, not a search endpoint; callers must retain full-row source proofs.
    public func getContextBatchEntries(batchAudioPath: String) throws -> [AudioTranscription] {
        try batchEntries(path: batchAudioPath, includeRetainedDraft: false)
    }

    /// Speaker checks use only a manifest from an enabled recording period.
    /// This does not make a retained draft available to context collection.
    public func getCompanionFirstPassEntries(batchAudioPath: String) throws -> [AudioTranscription] {
        try batchEntries(path: batchAudioPath, includeRetainedDraft: true)
    }

    private func batchEntries(path batchAudioPath: String, includeRetainedDraft: Bool) throws -> [AudioTranscription] {
        try withContextReadBudget {
            guard !batchAudioPath.isEmpty, batchAudioPath.utf8.count <= 1024, !batchAudioPath.contains("\0") else {
                throw DatabaseError.queryExecutionFailed("Invalid audio batch identity")
            }
            let nativeDraft = "transcription_pass = 1 AND (batch_audio_path IS NULL OR batch_audio_path = '') AND transcript_status = 'needs_repair' AND length(trim(text)) > 0 " +
                "AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.nativeFirstPassPending),') > 0 " +
                "AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.firstPassRepairPending),') > 0"
            // Only a single retained original may stand in for sentence rows.
            // Repeat the origin and promotion checks in the same SQLite snapshot
            // on every claim, import and subsequent resolution. Keep the positive
            // status/path seek separate from the normal first-pass lookup.
            // Any other recording claiming this file is ambiguous, including
            // legacy rows where an unlinked batch path was an empty string.
            let retained = includeRetainedDraft ? " UNION ALL " + Self.contextColumns + """
                 AS kept WHERE kept.transcript_status='needs_review' AND kept.audio_path=?1
                    AND \(Self.retainedDraftSQL("kept", seekByAudioPath: true))
                    AND NOT EXISTS (SELECT 1 FROM audio_captures AS linked
                                    WHERE linked.batch_audio_path=?1 AND linked.source!='word')
                    AND NOT EXISTS (SELECT 1 FROM audio_captures AS other
                                    WHERE other.transcript_status IN (\(Self.recordingStatusesSQL))
                                      AND other.audio_path=?1 AND other.id<>kept.id AND other.source!='word')
                """ : ""
            // Separate indexed arms avoid scanning the recording library for an OR over two paths.
            let sql = Self.contextColumns + " WHERE batch_audio_path = ? AND transcription_pass = 1 AND source != 'word'" +
                " UNION ALL " + Self.contextColumns + " WHERE audio_path = ? AND source IN ('microphone', 'system') AND " + nativeDraft +
                retained + " ORDER BY start_time,id LIMIT 1025"
            let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, batchAudioPath, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, batchAudioPath, -1, SQLITE_TRANSIENT)
            var rows: [AudioTranscription] = []
            while true {
                try Task.checkCancellation()
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw DatabaseError.queryExecutionFailed("Audio batch snapshot unavailable") }
                let row = Self.contextEntry(statement)
                // Never disclose part of a mixed recording as a complete
                // first reading, even if it also contains clean sentence rows.
                if Self.isOlderBatchedCaption(row) { throw EvidenceUnavailableReason.notPermitted }
                if includeRetainedDraft && AudioPreparationMetadata.hasMixedCaption(row.qualityFlags) {
                    // An empty response means the source is still arriving.
                    // A finished local-only recording has nothing to poll.
                    if row.transcriptStatus == "needs_repair" || row.transcriptStatus == "pending" { return [] }
                    throw EvidenceUnavailableReason.notPermitted
                }
                if row.transcriptStatus == "needs_review", row.batchAudioPath == nil {
                    guard includeRetainedDraft, row.isRetainedCompanionDraft, let flags = row.qualityFlags,
                          sqlite3_column_bytes(statement, 2) == row.text.utf8.count,
                          sqlite3_column_bytes(statement, 12) == flags.utf8.count else { continue }
                }
                rows.append(row)
                guard rows.count <= 1024 else { throw DatabaseError.queryExecutionFailed("Audio batch exceeds publication budget") }
            }
            return rows
        }
    }

    private func readContextEntry(id: Int64, latestOnly: Bool = true, within page: OpaquePointer? = nil) throws -> AudioTranscription? {
        try Task.checkCancellation()
        let successorClocks = try latestOnly && RecoveryReviewSources.installed(db)
        let sql = Self.contextColumns + " WHERE id = ? AND source != 'word'"
            + (latestOnly ? Self.latestBatchPassPredicate(alias: "audio_captures", successorClocks: successorClocks) : " AND transcription_pass = 1")
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql, continuing: page)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        let code = sqlite3_step(statement)
        if code == SQLITE_DONE { try Task.checkCancellation(); return nil }
        guard code == SQLITE_ROW else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        try Task.checkCancellation()
        return Self.contextEntry(statement)
    }

    /// This connection has no persistent progress handler. Hold its recursive
    /// mutex while installing/removing this request-local handler so another
    /// actor sharing the writer cannot use it. Noncritical UI reads fail busy
    /// rather than waiting behind a writer. VM deadlines are cooperative: native
    /// I/O is not a hard 250 ms wall-time guarantee.
    private func withContextReadBudget<T>(_ operation: () throws -> T) throws -> T {
        try withContextReadDeadline { _ in try operation() }
    }

    private func withContextReadDeadline<T>(automaticRefinement: Bool = false,
        until deadline: ContinuousClock.Instant? = nil,
        _ operation: (ContinuousClock.Instant) throws -> T) throws -> T {
        let cancellation = automaticRefinement ? BackgroundProcessingContext.permit?.cancellation : nil
        try Task.checkCancellation()
        if cancellation?.isCancelled == true { throw CancellationError() }
        // An additional candidate shares the remaining selection time across
        // its lookup, recording and neighbour reads, including a busy retry.
        let inherited = automaticRefinement ? Self.reviewSelectionDeadline : nil
        if let inherited, ContinuousClock.now >= inherited { throw AudioContextReadError.budgetExceeded }
        guard let mutex = sqlite3_db_mutex(db), sqlite3_mutex_try(mutex) == SQLITE_OK else {
            throw AudioContextReadError.connectionBusy
        }
        defer { sqlite3_mutex_leave(mutex) }
        if automaticRefinement {
            // An automatic query must never borrow another owner's transaction
            // or replace its progress handler, even on the same connection.
            guard sqlite3_get_autocommit(db) != 0, sqlite3_txn_state(db, "main") == SQLITE_TXN_NONE else {
                throw AudioPrivacyIntervalError.unavailable
            }
        }
        typealias ReadLimit = (deadline: ContinuousClock.Instant, cancellation: BackgroundProcessingCancellation?)
        let end = deadline ?? ContinuousClock.now.advanced(by: .milliseconds(250))
        var limit: ReadLimit = (min(inherited ?? end, end), cancellation)
        return try withUnsafeMutablePointer(to: &limit) { pointer in
            sqlite3_progress_handler(db, 1_000, { context in
                guard let context else { return 1 }
                let limit = context.assumingMemoryBound(to: ReadLimit.self).pointee
                return Task.isCancelled || limit.cancellation?.isCancelled == true || ContinuousClock.now >= limit.deadline ? 1 : 0
            }, pointer)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            do {
                let value = try operation(pointer.pointee.deadline)
                try Task.checkCancellation()
                if cancellation?.isCancelled == true { throw CancellationError() }
                if automaticRefinement, ContinuousClock.now >= pointer.pointee.deadline {
                    throw AudioContextReadError.budgetExceeded
                }
                return value
            } catch {
                if Task.isCancelled || cancellation?.isCancelled == true { throw CancellationError() }
                if ContinuousClock.now >= pointer.pointee.deadline {
                    throw AudioContextReadError.budgetExceeded
                }
                if automaticRefinement, error is DatabaseError {
                    let code = sqlite3_errcode(db) & 0xff
                    if code == SQLITE_BUSY || code == SQLITE_LOCKED {
                        throw AudioContextReadError.connectionBusy
                    }
                }
                throw error
            }
        }
    }

    private static let contextColumnList = """
        id, session_id, text, start_time, end_time, source, confidence, created_at,
        audio_path, transcript_status, detected_language, audio_variant, quality_flags,
        transcription_pass, batch_audio_path
        """
    private static let contextColumns = "SELECT " + contextColumnList + " FROM audio_captures"

    private static func contextEntry(_ statement: OpaquePointer?) -> AudioTranscription {
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
        return AudioTranscription(id: sqlite3_column_int64(statement, 0), sessionID: text(1), text: text(2) ?? "",
            startTime: Schema.timestampToDate(sqlite3_column_int64(statement, 3)),
            endTime: Schema.timestampToDate(sqlite3_column_int64(statement, 4)),
            source: AudioSource(rawValue: text(5) ?? "") ?? .unknown,
            confidence: sqlite3_column_type(statement, 6) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 6),
            createdAt: Schema.timestampToDate(sqlite3_column_int64(statement, 7)),
            audioPath: text(8), batchAudioPath: text(14), transcriptStatus: text(9) ?? "transcribed",
            detectedLanguage: text(10), audioVariant: text(11) ?? "raw", qualityFlags: text(12),
            transcriptionPass: Int(sqlite3_column_int(statement, 13)))
    }

    /// Get transcriptions within a time range
    public func getTranscriptions(
        from startDate: Date,
        to endDate: Date,
        source: AudioSource? = nil,
        limit: Int = 100,
        offset: Int = 0,
        includeActivityRows: Bool = false
    ) throws -> [AudioTranscription] {
        var sql = """
            SELECT id, session_id, text, start_time, end_time, source, confidence, created_at,
                   audio_path, transcript_status, detected_language, audio_variant, quality_flags,
                   transcription_pass, batch_audio_path
            FROM audio_captures
            WHERE start_time >= ? AND end_time <= ?
            AND source != 'word'
            """

        if !includeActivityRows {
            sql += """
                AND text != ''
                AND text NOT IN ('[silence]', '[hallucination]', '[decode_error]')
                """
        }

        if source != nil {
            sql += " AND source = ?"
        }

        sql += try Self.latestBatchPassPredicate(alias: "audio_captures", successorClocks: RecoveryReviewSources.installed(db))
        sql += " ORDER BY start_time DESC LIMIT ? OFFSET ?;"

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Schema.dateToTimestamp(startDate))
        sqlite3_bind_int64(stmt, 2, Schema.dateToTimestamp(endDate))

        var paramIndex = 3
        if let source = source {
            sqlite3_bind_text(stmt, Int32(paramIndex), source.rawValue, -1, SQLITE_TRANSIENT)
            paramIndex += 1
        }
        sqlite3_bind_int(stmt, Int32(paramIndex), Int32(max(limit, 0)))
        sqlite3_bind_int(stmt, Int32(paramIndex + 1), Int32(max(offset, 0)))

        var results: [AudioTranscription] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let sessionID = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let text = String(cString: sqlite3_column_text(stmt, 2))
            let startTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 3))
            let endTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 4))
            let sourceRaw = String(cString: sqlite3_column_text(stmt, 5))
            let confidence = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
            let createdAt = Schema.timestampToDate(sqlite3_column_int64(stmt, 7))
            let audioPath = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
            let transcriptStatus = sqlite3_column_text(stmt, 9).map { String(cString: $0) } ?? "transcribed"
            let detectedLanguage = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
            let audioVariant = sqlite3_column_text(stmt, 11).map { String(cString: $0) } ?? "raw"
            let qualityFlags = sqlite3_column_text(stmt, 12).map { String(cString: $0) }
            let transcriptionPass = Int(sqlite3_column_int(stmt, 13))
            let batchAudioPath = sqlite3_column_text(stmt, 14).map { String(cString: $0) }

            results.append(AudioTranscription(
                id: id,
                sessionID: sessionID,
                text: text,
                startTime: startTime,
                endTime: endTime,
                source: AudioSource(rawValue: sourceRaw) ?? .microphone,
                confidence: confidence,
                createdAt: createdAt,
                audioPath: audioPath,
                batchAudioPath: batchAudioPath,
                transcriptStatus: transcriptStatus,
                detectedLanguage: detectedLanguage,
                audioVariant: audioVariant,
                qualityFlags: qualityFlags,
                transcriptionPass: transcriptionPass
            ))
        }

        return results
    }

    /// Search transcriptions by text (full-text search via FTS5)
    public func searchTranscriptions(
        query: String,
        from startDate: Date? = nil,
        to endDate: Date? = nil,
        limit: Int = 50
    ) throws -> [AudioTranscription] {
        var sql = """
            SELECT id, session_id, text, start_time, end_time, source, confidence, created_at,
                   audio_path, transcript_status, detected_language, audio_variant, quality_flags,
                   transcription_pass, batch_audio_path
            FROM audio_captures
            WHERE rowid IN (SELECT rowid FROM audio_captures_fts WHERE audio_captures_fts MATCH ?)
            AND source != 'word'
            """

        var paramIndex: Int32 = 2
        if startDate != nil {
            sql += " AND start_time >= ?"
            paramIndex += 1
        }
        if endDate != nil {
            sql += " AND end_time <= ?"
            paramIndex += 1
        }

        sql += try Self.latestBatchPassPredicate(alias: "audio_captures", successorClocks: RecoveryReviewSources.installed(db))
        sql += " ORDER BY start_time DESC LIMIT ?;"

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, query, -1, SQLITE_TRANSIENT)

        var nextParam: Int32 = 2
        if let startDate = startDate {
            sqlite3_bind_int64(stmt, nextParam, Schema.dateToTimestamp(startDate))
            nextParam += 1
        }
        if let endDate = endDate {
            sqlite3_bind_int64(stmt, nextParam, Schema.dateToTimestamp(endDate))
            nextParam += 1
        }
        sqlite3_bind_int(stmt, nextParam, Int32(limit))

        var results: [AudioTranscription] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let sessionID = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let text = String(cString: sqlite3_column_text(stmt, 2))
            let startTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 3))
            let endTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 4))
            let sourceRaw = String(cString: sqlite3_column_text(stmt, 5))
            let confidence = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
            let createdAt = Schema.timestampToDate(sqlite3_column_int64(stmt, 7))
            let audioPath = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
            let transcriptStatus = sqlite3_column_text(stmt, 9).map { String(cString: $0) } ?? "transcribed"
            let detectedLanguage = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
            let audioVariant = sqlite3_column_text(stmt, 11).map { String(cString: $0) } ?? "raw"
            let qualityFlags = sqlite3_column_text(stmt, 12).map { String(cString: $0) }
            let transcriptionPass = Int(sqlite3_column_int(stmt, 13))
            let batchAudioPath = sqlite3_column_text(stmt, 14).map { String(cString: $0) }

            results.append(AudioTranscription(
                id: id,
                sessionID: sessionID,
                text: text,
                startTime: startTime,
                endTime: endTime,
                source: AudioSource(rawValue: sourceRaw) ?? .microphone,
                confidence: confidence,
                createdAt: createdAt,
                audioPath: audioPath,
                batchAudioPath: batchAudioPath,
                transcriptStatus: transcriptStatus,
                detectedLanguage: detectedLanguage,
                audioVariant: audioVariant,
                qualityFlags: qualityFlags,
                transcriptionPass: transcriptionPass
            ))
        }

        return results
    }

    /// Get transcriptions for a specific session
    public func getTranscriptions(forSession sessionID: String) throws -> [AudioTranscription] {
        var sql = """
            SELECT id, session_id, text, start_time, end_time, source, confidence, created_at,
                   audio_path, transcript_status, detected_language, audio_variant, quality_flags,
                   transcription_pass, batch_audio_path
            FROM audio_captures
            WHERE session_id = ?
            """
        sql += try Self.latestBatchPassPredicate(alias: "audio_captures", successorClocks: RecoveryReviewSources.installed(db))
        sql += " ORDER BY start_time ASC;"

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, sessionID, -1, SQLITE_TRANSIENT)

        var results: [AudioTranscription] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let sessionID = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let text = String(cString: sqlite3_column_text(stmt, 2))
            let startTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 3))
            let endTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 4))
            let sourceRaw = String(cString: sqlite3_column_text(stmt, 5))
            let confidence = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
            let createdAt = Schema.timestampToDate(sqlite3_column_int64(stmt, 7))
            let audioPath = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
            let transcriptStatus = sqlite3_column_text(stmt, 9).map { String(cString: $0) } ?? "transcribed"
            let detectedLanguage = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
            let audioVariant = sqlite3_column_text(stmt, 11).map { String(cString: $0) } ?? "raw"
            let qualityFlags = sqlite3_column_text(stmt, 12).map { String(cString: $0) }
            let transcriptionPass = Int(sqlite3_column_int(stmt, 13))
            let batchAudioPath = sqlite3_column_text(stmt, 14).map { String(cString: $0) }

            results.append(AudioTranscription(
                id: id,
                sessionID: sessionID,
                text: text,
                startTime: startTime,
                endTime: endTime,
                source: AudioSource(rawValue: sourceRaw) ?? .microphone,
                confidence: confidence,
                createdAt: createdAt,
                audioPath: audioPath,
                batchAudioPath: batchAudioPath,
                transcriptStatus: transcriptStatus,
                detectedLanguage: detectedLanguage,
                audioVariant: audioVariant,
                qualityFlags: qualityFlags,
                transcriptionPass: transcriptionPass
            ))
        }

        return results
    }

    // MARK: - Delete Transcriptions

    /// Delete transcriptions older than a specific date
    public func deleteTranscriptions(olderThan date: Date) throws -> Int {
        let sql = "DELETE FROM audio_captures WHERE start_time < ?;"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Schema.dateToTimestamp(date))

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }

        return Int(sqlite3_changes(db))
    }

    /// Delete a single transcription record by ID
    @discardableResult
    public func deleteTranscription(id: Int64) throws -> Bool {
        let sql = "DELETE FROM audio_captures WHERE id = ?;"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, id)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }

        return sqlite3_changes(db) > 0
    }

    /// Update the text field of a transcription record (used to mark silence batches)
    public func updateTranscriptionText(id: Int64, text: String) throws {
        let sql = """
            UPDATE audio_captures SET text = ?, pipeline_version = ?
            WHERE id = ? AND \(Self.unconfirmedWordingSQL);
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(CURRENT_PIPELINE_VERSION))
        sqlite3_bind_int64(stmt, 3, id)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Update the outcome metadata for a raw batch that did not produce sentence rows.
    public func updateBatchOutcome(
        id: Int64,
        text: String,
        transcriptStatus: String,
        detectedLanguage: String?,
        audioVariant: String,
        qualityFlags: String?
    ) throws {
        try updateBatchOutcome(id: id, text: text, transcriptStatus: transcriptStatus,
            detectedLanguage: detectedLanguage, audioVariant: audioVariant, qualityFlags: qualityFlags,
            requireChangedRow: false)
    }

    private func updateBatchOutcome(
        id: Int64,
        text: String,
        transcriptStatus: String,
        detectedLanguage: String?,
        audioVariant: String,
        qualityFlags: String?,
        requireChangedRow: Bool
    ) throws {
        guard !Self.hasProtectedWordingFlag(qualityFlags) else {
            throw DatabaseError.queryExecutionFailed("Wording revision requires guarded publication")
        }
        let sql = """
            UPDATE audio_captures
            SET text = ?,
                transcript_status = ?,
                detected_language = ?,
                audio_variant = ?,
                quality_flags = ?,
                pipeline_version = ?
            WHERE id = ? AND \(Self.unconfirmedWordingSQL);
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, transcriptStatus, -1, SQLITE_TRANSIENT)
        if let detectedLanguage {
            sqlite3_bind_text(stmt, 3, detectedLanguage, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_text(stmt, 4, audioVariant, -1, SQLITE_TRANSIENT)
        if let qualityFlags {
            sqlite3_bind_text(stmt, 5, qualityFlags, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        sqlite3_bind_int(stmt, 6, Int32(CURRENT_PIPELINE_VERSION))
        sqlite3_bind_int64(stmt, 7, id)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        // Pending mutations already hold the writer transaction's connection mutex.
        if requireChangedRow, sqlite3_changes(db) != 1 {
            throw DatabaseError.queryExecutionFailed("Pending audio outcome was not updated")
        }
    }

    /// Files old recordings that were already silent at capture as no speech, in
    /// one short bounded write. Audio is kept; the flag marks them for a later pass.
    public func markAgedLowEnergyPendingAsSilence(olderThan cutoff: Date, limit: Int = 500) throws -> Int {
        guard limit > 0 else { return 0 }
        guard let mutex = sqlite3_db_mutex(db) else {
            throw DatabaseError.queryExecutionFailed("Audio backlog triage requires a serialized SQLite connection")
        }
        sqlite3_mutex_enter(mutex)
        defer { sqlite3_mutex_leave(mutex) }
        let sql = """
            UPDATE audio_captures
            SET transcript_status = 'probable_silence',
                quality_flags = ?,
                pipeline_version = ?
            WHERE id IN (
                SELECT id FROM audio_captures INDEXED BY idx_audio_captures_transcript_status
                WHERE transcript_status = 'pending'
                AND quality_flags = ?
                AND start_time < ?
                AND audio_path IS NOT NULL
                AND audio_path LIKE '%batch_%'
                LIMIT ?
            );
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let flags = AudioPreparationMetadata.lowEnergyPending + "," + AudioPreparationMetadata.backlogQuiet
        sqlite3_bind_text(stmt, 1, flags, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(CURRENT_PIPELINE_VERSION))
        sqlite3_bind_text(stmt, 3, AudioPreparationMetadata.lowEnergyPending, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 4, Schema.dateToTimestamp(cutoff))
        sqlite3_bind_int(stmt, 5, Int32(limit))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        let changed = Int(sqlite3_changes(db))
        if changed > 0 {
            do {
                try DailyMetricsQueries.recordEvent(db: db, metricType: .audioPreparation,
                    metadata: "{\"outcome\":\"backlog_quiet_marked\",\"count\":\(changed)}")
            } catch {
                Log.warning("[AudioTranscriptionQueries] Backlog triage metric could not be recorded", category: .database)
            }
        }
        return changed
    }

    // MARK: - Backfill Queries

    private static let freshFirstPassInterval: TimeInterval = 120

    private func pendingBatchPathPredicate() throws -> String {
        let successor = try RecoveryReviewSources.installed(db) ? " OR \(RecoveryReviewSources.isPendingSuccessorSQL)" : ""
        return "(audio_path LIKE '%batch_%'\(successor))"
    }

    /// A bounded chronological lane for newly captured speech-like or unclassified
    /// audio. This narrow ordering window is not a first-pass eligibility expiry;
    /// getFirstPassPendingBatch also supplies older and quiet retained recordings.
    public func getFreshPendingBatch(now: Date = Date(), excluding ids: [Int64] = []) throws -> UntranscribedBatch? {
        let lower = now.addingTimeInterval(-Self.freshFirstPassInterval).timeIntervalSince1970 * 1_000
        let upper = now.timeIntervalSince1970 * 1_000
        guard lower.isFinite, upper.isFinite, lower >= Double(Int64.min), upper < Double(Int64.max) else {
            throw DatabaseError.queryExecutionFailed("Fresh audio selection requires a representable clock")
        }
        return try selectAutomaticBatch(status: "pending", newestFirst: false,
                                        timeRange: (Int64(lower), Int64(upper)), excludeLowEnergy: true, excluding: ids)
    }

    /// The processing owner chooses the order and charges an attempt only
    /// when it begins. Repeated reads for a revoked permit cost no turn.
    public enum BacklogSpeechOrder: Sendable {
        case oldest, oldestInPastDay, newestBeforePastDay
        /// A paced backlog turn. New live rows cannot continually displace
        /// the low-energy recordings from an interrupted session.
        case missedQuiet
        /// Ordinary turns only. Look for recent quiet audio after current speech.
        case recentQuietCheck
    }

    public enum PendingAudioSelection: Sendable {
        case fresh(excluding: [Int64])
        case firstPass(preferRecent: Bool, excluding: [Int64], preferSpeech: Bool,
                       order: BacklogSpeechOrder = .oldest)
        case reservedFirstPass(id: Int64, excluding: [Int64])
        case speech(excluding: [Int64])
        case oldestRepair(after: (startTimeMilliseconds: Int64, id: Int64)?)
        case recentRepair(before: (startTimeMilliseconds: Int64, id: Int64)?, now: Date)
        case reservedRepair(id: Int64)
    }

    /// Keep automatic selection and the oldest-speech page cursor on one reader.
    public func selectPendingAudio(_ selection: PendingAudioSelection) throws -> UntranscribedBatch? {
        try BackgroundProcessingContext.checkCancellation()
        do {
            switch selection {
            case let .fresh(excluding):
                return try getFreshPendingBatch(excluding: excluding)
            case let .firstPass(preferRecent, excluding, preferSpeech, order):
                return try getFirstPassPendingBatch(preferRecent: preferRecent, excluding: excluding,
                                                    preferSpeech: preferSpeech, order: order)
            case let .reservedFirstPass(id, excluding):
                return try selectAutomaticBatch(status: "pending", newestFirst: false, matching: id, excluding: excluding)
            case let .speech(excluding):
                return try getSpeechPendingBatch(excluding: excluding)
            case let .oldestRepair(after):
                return try getOldestRepairBatch(after: after)
            case let .recentRepair(before, now):
                return try getNewestRepairBatch(before: before, recentAt: now)
            case let .reservedRepair(id):
                return try selectAutomaticBatch(status: "needs_repair", newestFirst: true, matching: id)
            }
        } catch let error as DatabaseError {
            let code = sqlite3_errcode(db) & 0xff
            if code == SQLITE_BUSY || code == SQLITE_LOCKED { throw AudioContextReadError.connectionBusy }
            throw error
        }
    }

    /// Reads only the first limit + 1 indexed entries per status. It never counts
    /// the whole library, decodes media, or treats a failed read as an empty queue.
    public func getPendingAudioSummary(limit: Int = 1_000) throws -> AudioPreparationStatus {
        guard (1...1_000).contains(limit) else {
            throw DatabaseError.queryExecutionFailed("Audio summary limit must be between 1 and 1000")
        }
        var pendingBySource: [AudioSource: Int] = [:]
        func bounded(_ status: String) throws -> (Int, Bool, Date?) {
            try Task.checkCancellation()
            let columns = status == "pending" ? "start_time,source" : "start_time"
            let sql = "SELECT \(columns) FROM audio_captures WHERE transcript_status = ? ORDER BY start_time ASC LIMIT ?;"
            let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql, statusIndex: true)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, status, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(statement, 2, Int32(limit + 1))
            var count = 0
            var oldest: Date?
            while true {
                try Task.checkCancellation()
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else {
                    throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
                }
                if count == 0 { oldest = Schema.timestampToDate(sqlite3_column_int64(statement, 0)) }
                if status == "pending", count < limit, let label = sqlite3_column_text(statement, 1),
                   let source = AudioSource(rawValue: String(cString: label)) {
                    pendingBySource[source, default: 0] += 1
                }
                count += 1
            }
            return (min(count, limit), count > limit, oldest)
        }
        let pending = try bounded("pending")
        if !pending.1 {
            for source in [AudioSource.microphone, .system] where pendingBySource[source] == nil {
                pendingBySource[source] = 0
            }
        }
        let repair = try bounded("needs_repair")
        return .init(observedAt: Date(), pendingCountLowerBound: pending.0, hasMorePending: pending.1,
                     oldestPendingAt: pending.2, repairCountLowerBound: repair.0, hasMoreRepair: repair.1,
                     oldestRepairAt: repair.2, pendingBySource: pendingBySource)
    }

    /// First-pass eligibility never expires. Three recent speech-like turns are
    /// followed by an oldest pending turn in the owner, including quiet recordings.
    /// A hint only changes ordering; it never completes or removes a recording.
    public func getFirstPassPendingBatch(preferRecent: Bool = true, now: Date = Date(),
                                         excluding ids: [Int64] = [], preferSpeech: Bool = false,
                                         order: BacklogSpeechOrder = .oldest) throws -> UntranscribedBatch? {
        if preferRecent {
            if let fresh = try getFreshPendingBatch(now: now, excluding: ids) { return fresh }
            let range = try firstPassDay(at: now)
            let recent = try selectAutomaticBatch(status: "pending", newestFirst: true,
                timeRange: range, excludeLowEnergy: true, excluding: ids)
            if preferSpeech, case .recentQuietCheck = order {
                // The newest speech-like row over the day, if within the last
                // 15 minutes, wins even on a quiet check. Otherwise all eligible
                // rows in this smaller range were passed over as low energy.
                let start = Int64(now.addingTimeInterval(-15 * 60).timeIntervalSince1970 * 1_000)
                if let recent, recent.startTimeMilliseconds >= start { return recent }
                if let quiet = try selectAutomaticBatch(status: "pending", newestFirst: true,
                    timeRange: (start, range.upper), excluding: ids) { return quiet }
            }
            if let recent { return recent }
        }
        if preferSpeech {
            let day = try firstPassDay(at: now)
            if preferRecent {
                // A night offline can move the entire speech queue beyond the
                // recent window. Seek from that boundary, independently of
                // the oldest-first sweep reserved by the queue owner.
                if day.lower > Int64.min,
                   let missed = try newerMissedSpeech(before: day.lower, excluding: ids) { return missed }
                // All ordinary speech checks missed. Use the same paced
                // admission for a recent quiet file before reaching back
                // months. The independent oldest turn remains unrestricted.
                if let quiet = try selectAutomaticBatch(status: "pending", newestFirst: true,
                    timeRange: day, excluding: ids) { return quiet }
                // A weekend away must not send the last low-energy recording
                // straight to the back of a months-long queue. Only an owed
                // quiet check gets this lookback, after the speech checks
                // and today's queue miss. Use one indexed page so bad paths
                // cannot turn a recheck into a week-long scan.
                if case .recentQuietCheck = order, day.lower > Int64.min,
                   let lower = Int64(exactly: (now.addingTimeInterval(-Self.missedReviewWindow)
                       .timeIntervalSince1970 * 1_000).rounded(.towardZero)),
                   lower < day.lower {
                    let (candidate, next) = try speechSweepPage(from: previousQuietSweep,
                        in: (lower, day.lower - 1), excluding: ids, newestFirst: true, lowEnergyOnly: true)
                    // A full page of withheld or missing files advances once.
                    // A match keeps its place for revalidation after admission.
                    previousQuietSweep = next
                    if let candidate { return candidate }
                }
            } else {
                if let reserved = try reservedSpeech(order, now: now, dayStart: day.lower, excluding: ids) {
                    return reserved
                }
            }
        }
        return try selectAutomaticBatch(status: "pending", newestFirst: false, excluding: ids)
    }

    private typealias PendingAudioKey = (start: Int64, id: Int64)
    private typealias PendingSpeechSweep = (after: PendingAudioKey, upper: Int64, includeKey: Bool)

    // Four descending pages reach more than five hours of single-track
    // recordings. Alternate that short recheck with four pages of continued
    // progress so newly visible or newly aged work need not wait for a wrap.
    // A call still examines only one page. A hit retains its position until
    // the worker can revalidate it or the recording leaves the queue.
    private var previousQuietSweep: PendingSpeechSweep?
    private struct MissedSweep {
        var progress: PendingSpeechSweep?
        var recheck: PendingSpeechSweep?
        var pages = 0
        var selection: (id: Int64, atBoundary: Bool)?
    }
    private var missedQuiet = MissedSweep()
    private var missedSpeech = MissedSweep()

    private func newerMissedSpeech(before cutoff: Int64, excluding ids: [Int64]) throws -> UntranscribedBatch? {
        try nextMissedBatch(in: (.min, cutoff - 1), excluding: ids, lowEnergyOnly: false)
    }

    private func nextMissedBatch(in range: (lower: Int64, upper: Int64), excluding ids: [Int64],
                                 lowEnergyOnly: Bool) throws -> UntranscribedBatch? {
        // Keep these two queues independent. A failed or cancelled SQL
        // read must leave both cursors untouched.
        var sweep = lowEnergyOnly ? missedQuiet : missedSpeech
        // The owner asks twice around permit acquisition. Count a page
        // with a match too, but never skip its exact recheck on a lane
        // change. An ID is a hint, never authority to read a changed row.
        let span = 4
        var retryBoundary = false
        if let selection = sweep.selection {
            try BackgroundProcessingContext.checkCancellation()
            if ids.contains(selection.id) {
                // One replacement on this page if admission deferred the last
                // hit before a lane change. Further deferrals owe a fresh seek.
                retryBoundary = selection.atBoundary
            } else if let selected = try selectAutomaticBatch(status: "pending", newestFirst: true,
                timeRange: range, matching: selection.id, excluding: ids), selected.hasSpeechPriority == !lowEnergyOnly {
                return selected
            }
        }
        let rechecking = !retryBoundary && sweep.pages >= span
        let (row, cursor) = try speechSweepPage(from: rechecking ? sweep.recheck : sweep.progress,
            in: range, excluding: ids, newestFirst: true, lowEnergyOnly: lowEnergyOnly,
            pinMatch: !rechecking)
        if rechecking { sweep.recheck = cursor } else { sweep.progress = cursor }
        sweep.selection = row.map { ($0.id, sweep.pages == span - 1) }
        if row == nil && cursor == nil {
            sweep = MissedSweep()
        } else if !retryBoundary {
            sweep.pages = (sweep.pages + 1) % (2 * span)
            if sweep.pages == 0 { sweep.recheck = nil }
        }
        if lowEnergyOnly { missedQuiet = sweep } else { missedSpeech = sweep }
        return row
    }

    /// A miss on the reverse page must still allow the two ascending
    /// cursors to wrap and recheck newly eligible rows after clock changes.
    private func reservedSpeech(_ order: BacklogSpeechOrder, now: Date, dayStart: Int64,
                                excluding ids: [Int64]) throws -> UntranscribedBatch? {
        let freshStart = Int64(now.addingTimeInterval(-Self.freshFirstPassInterval).timeIntervalSince1970 * 1_000)
        let upper = freshStart - 1
        switch order {
        case .missedQuiet:
            // Keep the ordinary live check independent. This one starts
            // immediately behind its 15-minute range and visits at most
            // one indexed page. The regular speech turn remains the fallback.
            if let lower = Int64(exactly: (now.addingTimeInterval(-Self.missedReviewWindow)
                .timeIntervalSince1970 * 1_000).rounded(.towardZero)) {
                let recent = Int64(now.addingTimeInterval(-900).timeIntervalSince1970 * 1_000)
                if let quiet = try nextMissedBatch(in: (lower, recent - 1),
                    excluding: ids, lowEnergyOnly: true) { return quiet }
            }
            return try oldestSpeech() ?? daySpeech()
        case .oldestInPastDay:
            return try daySpeech() ?? oldestSpeech()
        case .newestBeforePastDay where dayStart > Int64.min:
            return try newerMissedSpeech(before: dayStart, excluding: ids) ?? oldestSpeech() ?? daySpeech()
        default:
            return try oldestSpeech() ?? daySpeech()
        }

        func oldestSpeech() throws -> UntranscribedBatch? {
            let (row, next) = try speechSweepPage(from: historicalSpeechSweep,
                in: (lower: Int64.min, upper: upper), excluding: ids)
            historicalSpeechSweep = next
            return row
        }

        func daySpeech() throws -> UntranscribedBatch? {
            let (row, next) = try speechSweepPage(from: recoverySpeechSweep,
                in: (lower: dayStart, upper: upper), excluding: ids)
            recoverySpeechSweep = next
            return row
        }
    }

    private var historicalSpeechSweep: PendingSpeechSweep?
    private var recoverySpeechSweep: PendingSpeechSweep?

    private func firstPassDay(at now: Date) throws -> (lower: Int64, upper: Int64) {
        let lower = now.addingTimeInterval(-86_400).timeIntervalSince1970 * 1_000
        let upper = now.timeIntervalSince1970 * 1_000
        guard lower.isFinite, upper.isFinite, lower >= Double(Int64.min), upper < Double(Int64.max) else {
            throw DatabaseError.queryExecutionFailed("First-pass audio selection requires a representable clock")
        }
        return (Int64(lower), Int64(upper))
    }

    /// Freeze the upper bound once a sweep advances over a full page. Reaching
    /// that bound drops the cursor so the next sweep checks earlier keys again.
    /// A returned match still needs admission, so keep its preceding page position.
    private func speechSweepPage(from sweep: PendingSpeechSweep?, in range: (lower: Int64, upper: Int64),
                                 excluding ids: [Int64], newestFirst: Bool = false,
                                 lowEnergyOnly: Bool = false, pinMatch: Bool = false) throws
        -> (UntranscribedBatch?, PendingSpeechSweep?) {
        // A clock reset or an aged-out cursor starts a new sweep immediately.
        // Do not reuse its former end date with a newly opened time range.
        let current = sweep.flatMap { $0.upper <= range.upper && $0.after.start >= range.lower ? $0 : nil }
        let upper = current?.upper ?? range.upper
        let after = current?.after
        let (row, next) = try speechPage(after: after, in: (lower: range.lower, upper: upper),
            excluding: ids, newestFirst: newestFirst, lowEnergyOnly: lowEnergyOnly,
            includeKey: current?.includeKey == true)
        if let row {
            // Repeat the exact inclusive key until its row leaves the
            // eligible set. Even a hit on the first page now fixes the
            // high-water mark. New arrivals cannot move that mark forward.
            if pinMatch {
                return (row, ((row.startTimeMilliseconds, row.id), upper, true))
            }
            return (row, current)
        }
        return (nil, next.map { (after: $0, upper: upper, includeKey: false) })
    }

    private static let speechPageLimit = 512

    /// Page by indexed raw keys first, then look up visible batch rows. Separate
    /// same-time and adjacent-time seeks keep even a long run of tied timestamps bounded.
    private func speechPage(after: PendingAudioKey?, in range: (lower: Int64, upper: Int64),
                            excluding ids: [Int64], newestFirst: Bool,
                            lowEnergyOnly: Bool = false, includeKey: Bool = false) throws
        -> (UntranscribedBatch?, PendingAudioKey?) {
        try BackgroundProcessingContext.checkCancellation()
        guard ids.count <= 256 else { throw DatabaseError.queryExecutionFailed("Too many deferred audio rows") }
        let rawKeys = """
            SELECT id AS page_id, start_time AS page_start
            FROM main.audio_captures INDEXED BY idx_audio_captures_transcript_status
            WHERE transcript_status = 'pending'
            """
        // The validated cursor is already in range. A second bound in
        // the seek direction can make SQLite revisit every tied key.
        let order = newestFirst ? "DESC" : "ASC"
        let keyOrder = "page_start \(order), page_id \(order)"
        let beyond = newestFirst ? "<" : ">"
        let compareID = includeKey ? beyond + "=" : beyond
        let limit = newestFirst ? ">= :lower" : "<= :upper"
        let page = after == nil
            ? "\(rawKeys) AND start_time BETWEEN :lower AND :upper"
            : """
                \(rawKeys) AND start_time = :afterStart AND id \(compareID) :afterID
                UNION ALL
                \(rawKeys) AND start_time \(beyond) :afterStart AND start_time \(limit)
                """
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let sql = """
            SELECT \(Self.automaticBatchColumns), page_start, page_id
            FROM (\(page) ORDER BY \(keyOrder) LIMIT \(Self.speechPageLimit)) AS page
            LEFT JOIN audio_captures ON id = page_id
                AND COALESCE(quality_flags, '') \(lowEnergyOnly ? "=" : "!=") :lowEnergy
                AND \(try pendingBatchPathPredicate())
                \(ids.isEmpty ? "" : "AND id NOT IN (\(placeholders))")
            WHERE id IS NOT NULL OR page_id = (
                SELECT page_id FROM (\(page) ORDER BY \(keyOrder) LIMIT 1 OFFSET \(Self.speechPageLimit - 1))
            )
            ORDER BY \(keyOrder)
            """
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(statement) }
        if let after {
            sqlite3_bind_int64(statement, sqlite3_bind_parameter_index(statement, ":afterStart"), after.start)
            sqlite3_bind_int64(statement, sqlite3_bind_parameter_index(statement, ":afterID"), after.id)
        }
        if after == nil || newestFirst {
            sqlite3_bind_int64(statement, sqlite3_bind_parameter_index(statement, ":lower"), range.lower)
        }
        if after == nil || !newestFirst {
            sqlite3_bind_int64(statement, sqlite3_bind_parameter_index(statement, ":upper"), range.upper)
        }
        sqlite3_bind_text(statement, sqlite3_bind_parameter_index(statement, ":lowEnergy"),
            AudioPreparationMetadata.lowEnergyPending, -1, SQLITE_TRANSIENT)
        let firstExcluded = sqlite3_bind_parameter_count(statement) - Int32(ids.count) + 1
        for (offset, id) in ids.enumerated() { sqlite3_bind_int64(statement, firstExcluded + Int32(offset), id) }
        // Return only the first visible match or the final raw key of a
        // full page. Never construct hundreds of empty recording payloads.
        let code = sqlite3_step(statement)
        try BackgroundProcessingContext.checkCancellation()
        if code == SQLITE_DONE { return (nil, nil) }
        guard code == SQLITE_ROW else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        if sqlite3_column_type(statement, 0) != SQLITE_NULL {
            return (try automaticBatch(from: statement), nil)
        }
        return (nil, (sqlite3_column_int64(statement, 12), sqlite3_column_int64(statement, 13)))
    }

    /// Heavy repair owns a separate quiet-time admission; first-pass recordings
    /// must not get trapped behind a repair merely because both retain media.
    /// The optional keyset lets a bounded owner skip companion-owned drafts
    /// without scanning the same oldest rows again on every turn.
    public func getOldestRepairBatch(after: (startTimeMilliseconds: Int64, id: Int64)? = nil) throws -> UntranscribedBatch? {
        try selectAutomaticBatch(status: "needs_repair", newestFirst: false, after: after)
    }

    /// Shared by repair selection, admission rechecks and both follow-up
    /// readings. Older recordings still have the independent oldest turn.
    /// The fresh first-pass window and its CPU allowance are unchanged.
    public static let missedReviewWindow: TimeInterval = 7 * 86_400

    /// Newest repair-pending row first, for admission without a companion owner.
    /// The optional descending keyset lets the caller step past rows in failure backoff.
    public func getNewestRepairBatch(before: (startTimeMilliseconds: Int64, id: Int64)? = nil,
                                     recentAt now: Date? = nil) throws -> UntranscribedBatch? {
        let range = try now.map { now -> (Int64, Int64) in
            let lower = now.addingTimeInterval(-Self.missedReviewWindow).timeIntervalSince1970 * 1_000
            let upper = now.timeIntervalSince1970 * 1_000
            guard lower.isFinite, upper.isFinite, lower >= Double(Int64.min), upper < Double(Int64.max) else {
                throw DatabaseError.queryExecutionFailed("Repair selection requires a representable clock")
            }
            return (Int64(lower), Int64(upper))
        }
        return try selectAutomaticBatch(status: "needs_repair", newestFirst: true, timeRange: range, before: before)
    }

    /// Fresh or recent (24 h) speech-like pending audio only. The old `pending_low_energy_v1`
    /// backlog is excluded, so it never blocks repair admission.
    public func getSpeechPendingBatch(now: Date = Date(), excluding ids: [Int64] = []) throws -> UntranscribedBatch? {
        if let fresh = try getFreshPendingBatch(now: now, excluding: ids) { return fresh }
        return try getRecentSpeechPendingBatch(now: now, excluding: ids, missingTextOnly: false)
    }

    /// Dashboard refresh starts with the latest raw recording that still has no text.
    /// A pending Live excerpt already has words and stays with its existing owner.
    public func getNewestSpeechPendingBatchWithoutText(
        now: Date, excluding ids: [Int64], deferring failedIDs: Set<Int64> = []
    ) throws -> UntranscribedBatch? {
        try getRecentSpeechPendingBatch(now: now, excluding: ids, missingTextOnly: true, deferring: failedIDs)
    }

    // More than a full day on both 10 s capture clocks. The set contains row
    // identifiers only. No recordings, paths or user text survive a refresh.
    package static let recentRetryCapacity = 32_768

    private func getRecentSpeechPendingBatch(now: Date, excluding ids: [Int64],
                                             missingTextOnly: Bool, deferring failedIDs: Set<Int64> = []) throws -> UntranscribedBatch? {
        let lower = now.addingTimeInterval(-24 * 60 * 60).timeIntervalSince1970 * 1_000
        let upper = now.timeIntervalSince1970 * 1_000
        guard lower.isFinite, upper.isFinite, lower >= Double(Int64.min), upper < Double(Int64.max) else {
            throw DatabaseError.queryExecutionFailed("Speech audio selection requires a representable clock")
        }
        return try selectAutomaticBatch(status: "pending", newestFirst: true,
            timeRange: (Int64(lower), Int64(upper)), excludeLowEnergy: true,
            missingTextOnly: missingTextOnly, excluding: ids, deferring: failedIDs)
    }

    /// New first-pass recordings get a recent lane without changing manual backfill order.
    /// The rolling 24-hour window includes both endpoints; future-dated recordings remain
    /// available to the oldest-work lane rather than leading the recent lane after a clock change.
    public func getRecentPendingBatch(now: Date = Date()) throws -> UntranscribedBatch? {
        try Task.checkCancellation()
        let lowerMilliseconds = now.addingTimeInterval(-24 * 60 * 60).timeIntervalSince1970 * 1_000
        let upperMilliseconds = now.timeIntervalSince1970 * 1_000
        guard lowerMilliseconds.isFinite, upperMilliseconds.isFinite,
              lowerMilliseconds >= Double(Int64.min), upperMilliseconds < Double(Int64.max) else {
            throw DatabaseError.queryExecutionFailed("Recent audio selection requires a representable clock")
        }
        return try selectAutomaticBatch(status: "pending", newestFirst: true,
            timeRange: (Int64(lowerMilliseconds), Int64(upperMilliseconds)))
    }

    /// Read one oldest candidate per status using the existing V17 status/time index.
    /// Comparing the two exact integer identities avoids sorting the complete pending queue.
    public func getOldestUntranscribedBatch() throws -> UntranscribedBatch? {
        let pending = try selectAutomaticBatch(status: "pending", newestFirst: false)
        let repair = try selectAutomaticBatch(status: "needs_repair", newestFirst: false)
        switch (pending, repair) {
        case let (pending?, repair?):
            if pending.startTimeMilliseconds != repair.startTimeMilliseconds {
                return pending.startTimeMilliseconds < repair.startTimeMilliseconds ? pending : repair
            }
            return pending.id < repair.id ? pending : repair
        case let (pending?, nil): return pending
        case let (nil, repair?): return repair
        case (nil, nil): return nil
        }
    }

    private func selectAutomaticBatch(status: String, newestFirst: Bool,
                                     timeRange: (lower: Int64, upper: Int64)? = nil,
                                     excludeLowEnergy: Bool = false,
                                     missingTextOnly: Bool = false,
                                     after: (startTimeMilliseconds: Int64, id: Int64)? = nil,
                                     before: (startTimeMilliseconds: Int64, id: Int64)? = nil,
                                     matching id: Int64? = nil,
                                     excluding ids: [Int64] = [],
                                     deferring failedIDs: Set<Int64> = []) throws -> UntranscribedBatch? {
        try Task.checkCancellation()
        guard ids.count <= 256, failedIDs.count <= Self.recentRetryCapacity else {
            throw DatabaseError.queryExecutionFailed("Too many deferred audio rows")
        }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let order = newestFirst ? "DESC" : "ASC"
        // Only recent repairs and exact reservations can take the protected
        // turn. Keep the high-volume pending page (including its cursor)
        // and oldest-first scans on the original, cheap projection.
        let checkFaintRepair = status == "needs_repair" && (timeRange != nil || id != nil)
        let repairColumn = checkFaintRepair ? ", " + Self.pendingFaintBlankRepairSQL : ""
        let sql = """
            SELECT \(Self.automaticBatchColumns)\(repairColumn) FROM audio_captures
            WHERE transcript_status = ?
            \(timeRange == nil ? "" : "AND start_time BETWEEN ? AND ?")
            \(excludeLowEnergy ? "AND COALESCE(quality_flags, '') != ?" : "")
            \(missingTextOnly ? "AND text = ''" : "")
            \(after == nil ? "" : "AND start_time >= ? AND (start_time > ? OR id > ?)")
            \(before == nil ? "" : "AND start_time <= ? AND (start_time < ? OR id < ?)")
            \(id == nil ? "" : "AND id = ?")
            \(ids.isEmpty ? "" : "AND id NOT IN (\(placeholders))")
            AND audio_path IS NOT NULL
            AND \(try pendingBatchPathPredicate())
            ORDER BY start_time \(order), id \(order)
            LIMIT \(failedIDs.count + 1);
            """
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql, statusIndex: id == nil)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, status, -1, SQLITE_TRANSIENT)
        if let timeRange {
            sqlite3_bind_int64(statement, 2, timeRange.lower)
            sqlite3_bind_int64(statement, 3, timeRange.upper)
        }
        if excludeLowEnergy {
            sqlite3_bind_text(statement, timeRange == nil ? 2 : 4, AudioPreparationMetadata.lowEnergyPending, -1, SQLITE_TRANSIENT)
        }
        if let after {
            let index: Int32 = 2 + (timeRange == nil ? 0 : 2) + (excludeLowEnergy ? 1 : 0)
            sqlite3_bind_int64(statement, index, after.startTimeMilliseconds)
            sqlite3_bind_int64(statement, index + 1, after.startTimeMilliseconds)
            sqlite3_bind_int64(statement, index + 2, after.id)
        }
        if let before {
            let index: Int32 = 2 + (timeRange == nil ? 0 : 2) + (excludeLowEnergy ? 1 : 0) + (after == nil ? 0 : 3)
            sqlite3_bind_int64(statement, index, before.startTimeMilliseconds)
            sqlite3_bind_int64(statement, index + 1, before.startTimeMilliseconds)
            sqlite3_bind_int64(statement, index + 2, before.id)
        }
        let firstExcluded = sqlite3_bind_parameter_count(statement) - Int32(ids.count) + 1
        if let id { sqlite3_bind_int64(statement, firstExcluded - 1, id) }
        for (offset, id) in ids.enumerated() { sqlite3_bind_int64(statement, firstExcluded + Int32(offset), id) }
        // Keep the indexed newest-first scan. At most N previously failed
        // IDs can precede the first eligible row. Do not decode audio or bind
        // an ever-growing list of SQL parameters to step over those IDs.
        while true {
            let result = sqlite3_step(statement)
            try Task.checkCancellation()
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }
            if !failedIDs.isEmpty, failedIDs.contains(sqlite3_column_int64(statement, 0)) { continue }
            var batch = try automaticBatch(from: statement)
            if checkFaintRepair {
                batch.hasPendingFaintBlankRepair = sqlite3_column_int(statement, 12) == 1
            }
            return batch
        }
    }

    private static let pendingFaintBlankRepairSQL = """
        transcript_status = 'needs_repair' AND transcription_pass = 1 AND audio_variant = 'raw'
        AND text = '' AND batch_audio_path IS NULL AND session_id IS NULL AND confidence IS NULL
        AND quality_flags = '\(AudioPreparationMetadata.faintBlankPending)'
        """

    private static let automaticBatchColumns = """
        id, start_time, end_time, source, audio_path, audio_size,
        transcript_status = 'needs_repair' AND
        instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.firstPassRepairPending),') > 0,
        text, detected_language, CASE WHEN quality_flags = '\(AudioPreparationMetadata.windowedExcerpt)' THEN text END,
        transcript_status = 'needs_repair',
        transcript_status = 'pending' AND COALESCE(quality_flags, '') != '\(AudioPreparationMetadata.lowEnergyPending)'
        """

    private func automaticBatch(from statement: OpaquePointer) throws -> UntranscribedBatch {
        let path = String(cString: sqlite3_column_text(statement, 4))
        let id = sqlite3_column_int64(statement, 0)
        let start = sqlite3_column_int64(statement, 1)
        let end = sqlite3_column_int64(statement, 2)
        return UntranscribedBatch(
            id: id,
            startTime: Schema.timestampToDate(start), endTime: Schema.timestampToDate(end),
            source: AudioSource(rawValue: String(cString: sqlite3_column_text(statement, 3))) ?? .microphone,
            audioPath: path,
            audioSize: sqlite3_column_int64(statement, 5),
            startTimeMilliseconds: start, endTimeMilliseconds: end,
            retainedFirstPass: Self.retainedFirstPass(from: statement),
            windowedExcerpt: Self.windowedExcerpt(from: statement),
            hasSpeechPriority: sqlite3_column_int(statement, 11) == 1,
            requiresVerifiedRecoveryPCM: try RecoveryReviewSources.needsOriginalProof(db, id: id, path: path))
    }

    private static func windowedExcerpt(from statement: OpaquePointer?) -> UntranscribedBatch.Excerpt? {
        sqlite3_column_text(statement, 9).map {
            .init(text: String(cString: $0), rawAttempted: sqlite3_column_int(statement, 10) != 0)
        }
    }

    private static func retainedFirstPass(from statement: OpaquePointer?) -> DetailedTranscriptionResult? {
        guard sqlite3_column_int(statement, 6) != 0 else { return nil }
        return DetailedTranscriptionResult(
            text: sqlite3_column_text(statement, 7).map { String(cString: $0) } ?? "",
            words: [], language: sqlite3_column_text(statement, 8).map { String(cString: $0) }, duration: nil)
    }

    /// Get raw batch records that haven't been transcribed yet
    /// These have text="" and a batch audio file path
    public func getUntranscribedBatches(limit: Int = 50, after: (milliseconds: Int64, id: Int64)? = nil) throws -> [UntranscribedBatch] {
        let sql = """
            SELECT id, start_time, end_time, source, audio_path, audio_size,
                   transcript_status = 'needs_repair' AND
                   instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.firstPassRepairPending),') > 0,
                   text, detected_language, CASE WHEN quality_flags = '\(AudioPreparationMetadata.windowedExcerpt)' THEN text END,
                   transcript_status='needs_repair'
            FROM audio_captures
            WHERE audio_path IS NOT NULL
            AND \(try pendingBatchPathPredicate())
            AND transcript_status IN ('pending', 'needs_repair')
            \(after == nil ? "" : "AND (start_time,id) > (?,?)")
            ORDER BY start_time ASC, id ASC
            LIMIT ?;
            """

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        if let after {
            sqlite3_bind_int64(stmt, 1, after.milliseconds)
            sqlite3_bind_int64(stmt, 2, after.id)
        }
        sqlite3_bind_int(stmt, after == nil ? 1 : 3, Int32(limit))

        var results: [UntranscribedBatch] = []

        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return results }
            guard step == SQLITE_ROW else {
                throw DatabaseError.queryExecutionFailed("Unable to read pending audio batches")
            }
            let id = sqlite3_column_int64(stmt, 0)
            let startTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 1))
            let endTime = Schema.timestampToDate(sqlite3_column_int64(stmt, 2))
            let sourceRaw = String(cString: sqlite3_column_text(stmt, 3))
            let audioPath = String(cString: sqlite3_column_text(stmt, 4))
            let audioSize = sqlite3_column_int64(stmt, 5)

            results.append(UntranscribedBatch(
                id: id,
                startTime: startTime,
                endTime: endTime,
                source: AudioSource(rawValue: sourceRaw) ?? .microphone,
                audioPath: audioPath,
                audioSize: audioSize,
                startTimeMilliseconds: sqlite3_column_int64(stmt, 1),
                endTimeMilliseconds: sqlite3_column_int64(stmt, 2),
                retainedFirstPass: Self.retainedFirstPass(from: stmt),
                windowedExcerpt: Self.windowedExcerpt(from: stmt),
                requiresVerifiedRecoveryPCM: try RecoveryReviewSources.needsOriginalProof(db, id: id, path: audioPath)
            ))
        }
    }

    /// Get count of untranscribed batch records
    public func getUntranscribedBatchCount() throws -> Int {
        let sql = """
            SELECT COUNT(*) FROM audio_captures
            WHERE audio_path IS NOT NULL
            AND \(try pendingBatchPathPredicate())
            AND transcript_status IN ('pending', 'needs_repair');
            """

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }

        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Mark historical placeholder batch rows as pending so backfill can retry them.
    @discardableResult
    public func markHistoricalPlaceholdersPendingForRepair(
        from startDate: Date,
        to endDate: Date,
        limit: Int
    ) throws -> Int {
        let sql = """
            UPDATE audio_captures
            SET text = '',
                transcript_status = 'pending',
                quality_flags = COALESCE(quality_flags, 'historical_repair'),
                pipeline_version = ?
            WHERE id IN (
                SELECT id FROM audio_captures
                WHERE start_time >= ?
                AND end_time <= ?
                AND audio_path IS NOT NULL
                AND audio_path LIKE '%batch_%'
                AND source != 'word'
                AND transcription_pass = 1 AND batch_audio_path IS NULL
                AND (
                    text IN ('[silence]', '[hallucination]')
                    OR (length(trim(text)) = 0
                        AND transcript_status IN ('probable_silence', 'probable_junk', 'needs_review', 'language_uncertain'))
                )
                AND NOT EXISTS (SELECT 1 FROM audio_captures AS newer
                                WHERE newer.batch_audio_path=audio_captures.audio_path AND newer.source!='word')
                ORDER BY start_time ASC
                LIMIT ?
            );
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(CURRENT_PIPELINE_VERSION))
        sqlite3_bind_int64(stmt, 2, Schema.dateToTimestamp(startDate))
        sqlite3_bind_int64(stmt, 3, Schema.dateToTimestamp(endDate))
        sqlite3_bind_int(stmt, 4, Int32(max(limit, 0)))

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }

        return Int(sqlite3_changes(db))
    }

    // MARK: - Refinement Queries

    public struct AutomaticRefinementCandidate: Sendable, Equatable {
        public let path: String
        public let inputPass: Int
        fileprivate let start: Int64
        fileprivate let end: Int64
        fileprivate let rowID: Int64
        fileprivate var recoveryKey: RecoveryCatalogKey?
        fileprivate var olderCaptionSnapshot: Data? = nil

        /// A queued context confirmation retains a key, never a path, sentence or audio.
        package var confirmationPosition: ConfirmationPosition {
            .init(row: rowID, start: start, end: end, pass: inputPass)
        }

        package func matchesOlderCaptionSelection(_ recording: RefinementRecording) -> Bool {
            guard let olderCaptionSnapshot else { return !recording.isOlderMixedCaption }
            return recording.olderCaptionSnapshot == olderCaptionSnapshot &&
                recording.inputPass == inputPass && recording.startMilliseconds == start &&
                recording.rows.first?.id == rowID &&
                recording.rows.first?.audioPath?.utf8.elementsEqual(path.utf8) == true
        }
    }

    fileprivate struct RecoveryCatalogKey: Sendable, Equatable {
        let start: Int64
        let path: String
    }

    public enum AutomaticRefinementSelection: Sendable {
        case candidate(AutomaticRefinementCandidate)
        /// An opaque chronological boundary. Its path is empty.
        case scanIncomplete(before: AutomaticRefinementCandidate)
        case exhausted
    }

    public enum AutomaticRefinementScope: Sendable {
        case newestSince(Date)
        /// Newest first, including the lower bound and excluding the upper bound.
        case missed(since: Date, before: Date)
        case oldestSince(Date)
        case oldestBefore(Date)
    }

    private static let refinementScanLimit = 128

    /// All pages of one automatic selection share a deadline across actor hops.
    /// An outer limit may shorten, never extend, SQLite's per-read allowance.
    @TaskLocal public static var reviewSelectionDeadline: ContinuousClock.Instant?

    /// This only narrows candidate names. The media owner still has to verify
    /// a registered recovery manifest and the current recording bytes.
    @TaskLocal package static var automaticRecoveryOnly = false

    /// Selection is a time-indexed shortlist. The clock and both originals
    /// must still be verified before a later recording may supply a hint.
    @TaskLocal package static var allowSavedFollowingContext = false

    private static var canCheckSavedFollowingContext: Bool {
        allowSavedFollowingContext && automaticReviewAdmission != nil && !automaticRecoveryOnly &&
            earlierReview == nil && BackgroundProcessingContext.permit != nil && !BackgroundProcessingContext.explicitRequest
    }

    package struct ConfirmationPosition: Equatable, Sendable {
        fileprivate let row: Int64
        fileprivate let start: Int64
        fileprivate let end: Int64
        fileprivate let pass: Int
    }

    /// Restrict one read to an existing position. This is only a lookup hint.
    /// The ordinary view, pass, privacy and original media checks still apply.
    @TaskLocal package static var followingConfirmation: ConfirmationPosition?

    /// An exception for a single earlier, never-enrolled recording on a paired
    /// Mac. Keep the paired restriction in force, including the ban on legacy
    /// file reads without a manifest. The owner revokes the epoch on re-pair.
    package struct EarlierReview: Sendable {
        package let candidate: AutomaticRefinementCandidate
        package let pass: Int
        let manifestID: UUID
        let storeID: UUID

        package init?(candidate: AutomaticRefinementCandidate, pass: Int, manifest: AudioMediaManifest) {
            guard (1...2).contains(pass), (1...pass).contains(candidate.inputPass),
                  !manifest.hasRecoveryPCMOrigin, !AudioRecoveryPath.isRecording(candidate.path),
                  candidate.path.utf8.elementsEqual(manifest.relativePath.utf8),
                  candidate.path.hasSuffix(".m4a") || candidate.path.hasSuffix(".aac") else { return nil }
            self.candidate = candidate
            self.pass = pass
            manifestID = manifest.id
            storeID = manifest.nativeStoreID
        }
    }

    @TaskLocal package static var earlierReview: EarlierReview?

    package static func permitsReviewMedia(_ manifest: AudioMediaManifest) -> Bool {
        guard let earlier = earlierReview else { return !automaticRecoveryOnly || manifest.hasRecoveryPCMOrigin }
        return automaticRecoveryOnly && !manifest.hasRecoveryPCMOrigin
            && manifest.id == earlier.manifestID && manifest.nativeStoreID == earlier.storeID
            && manifest.relativePath.utf8.elementsEqual(earlier.candidate.path.utf8)
    }

    private var recoveryRecentProbe = [Int: AutomaticRefinementCandidate]()
    private var recoveryHistoryProbe = [Int: AutomaticRefinementCandidate]()
    private var catalogRecentProbe = [Int: AutomaticRefinementCandidate]()
    private var catalogHistoryProbe = [Int: AutomaticRefinementCandidate]()
    private var knownRecentRecovery = [Int: AutomaticRefinementCandidate]()
    private var knownHistoricalRecovery = [Int: AutomaticRefinementCandidate]()
    private var recoveryAvailabilityObserved = false

    private func recoveryCatalogPage(scope: AutomaticRefinementScope, after key: RecoveryCatalogKey?) throws
        -> [RecoveryCatalogKey] {
        // Scope is on the eligible sentence. A native file can start up to
        // 1,920,000 samples at 16 kHz before the sentence enters that scope.
        let maximumRecordingDuration: TimeInterval = 120
        let order: String
        let bounds: [String]
        let dates: [Date]
        switch scope {
        case .newestSince(let since):
            (order, bounds, dates) = ("DESC", ["start_time>=?"], [since.addingTimeInterval(-maximumRecordingDuration)])
        case .oldestSince(let since):
            (order, bounds, dates) = ("ASC", ["start_time>=?"], [since.addingTimeInterval(-maximumRecordingDuration)])
        case .missed(let since, let before):
            guard since < before else { return [] }
            (order, bounds, dates) = ("DESC", ["start_time>=?", "start_time<?"], [since.addingTimeInterval(-maximumRecordingDuration), before])
        case .oldestBefore(let before):
            (order, bounds, dates) = ("ASC", ["start_time<?"], [before])
        }
        let comparison = order == "ASC" ? ">" : "<"
        let seek = key == nil ? "" : " AND (start_time,path) \(comparison) (?,?)"
        var values = dates.map { PipelineSQL.Value.integer(Schema.dateToTimestamp($0)) }
        if let key { values += [.integer(key.start), .text(key.path)] }
        return try PipelineSQL.query(db, """
            SELECT start_time,path FROM main.retrace_recovery_review_sources INDEXED BY retrace_recovery_review_sources_time
            WHERE \(bounds.joined(separator: " AND "))\(seek) AND is_successor IN (0,1)
            ORDER BY start_time \(order), path \(order) LIMIT 25
            """, values) {
                .init(start: sqlite3_column_int64($0, 0), path: String(cString: sqlite3_column_text($0, 1)))
            }
    }

    private func selectRegisteredRecovery(inputPass: Int, scope: AutomaticRefinementScope,
        cursor: AutomaticRefinementCandidate?, excluding paths: [String], requireNearbyContext: Bool,
        includeReviewedFirstPass: Bool, until deadline: ContinuousClock.Instant) throws -> AutomaticRefinementSelection {
        let page = try recoveryCatalogPage(scope: scope, after: cursor?.recoveryKey)
        let outcomes = Array(page.prefix(24))
        guard let last = outcomes.last else { return .exhausted }
        let priorPath = [cursor?.path].compactMap { $0 }.filter { !$0.isEmpty }
        let picked = try readRefinementSelection(inputPass: inputPass, scope: scope, cursor: cursor?.recoveryKey == nil ? cursor : nil,
            excluding: paths + priorPath, requireNearbyContext: requireNearbyContext,
            includeReviewedFirstPass: includeReviewedFirstPass, registeredPaths: outcomes.map(\.path))
        var candidate: AutomaticRefinementCandidate?
        if case .candidate(let exact) = picked { candidate = exact }
        if case .newestSince(let cutoff) = scope, inputPass == 2, includeReviewedFirstPass,
           requireNearbyContext, let conversationLineage,
           let checked = try checkedContextSelection(lineage: conversationLineage, since: cutoff,
                before: cursor?.recoveryKey == nil ? cursor : nil, through: nil, excluding: paths,
                until: deadline, registeredPaths: outcomes.map(\.path)),
           let checkedIndex = outcomes.firstIndex(where: { $0.path == checked.path }),
           candidate.flatMap({ exact in outcomes.firstIndex { $0.path == exact.path } }).map({ checkedIndex < $0 }) ?? true {
            candidate = checked
        }
        if var candidate, let key = outcomes.first(where: { $0.path == candidate.path }) {
            candidate.recoveryKey = key
            return .candidate(candidate)
        }
        guard page.count > outcomes.count else { return .exhausted }
        return .scanIncomplete(before: .init(path: "", inputPass: inputPass, start: last.start,
            end: last.start, rowID: 0, recoveryKey: last))
    }

    private static func recoveryScope(_ scope: AutomaticRefinementScope, contains start: Int64) -> Bool {
        switch scope {
        case .newestSince(let since), .oldestSince(let since): return start >= Schema.dateToTimestamp(since)
        case .missed(let since, let before):
            return start >= Schema.dateToTimestamp(since) && start < Schema.dateToTimestamp(before)
        case .oldestBefore(let before): return start < Schema.dateToTimestamp(before)
        }
    }

    private func reusableRecoveryHint(inputPass: Int, scope: AutomaticRefinementScope,
        cursor: AutomaticRefinementCandidate?, excluding paths: [String], requireNearbyContext: Bool,
        includeReviewedFirstPass: Bool, until deadline: ContinuousClock.Instant) throws -> AutomaticRefinementCandidate? {
        let hints = [knownRecentRecovery[inputPass], knownHistoricalRecovery[inputPass]].compactMap { $0 }
        for hint in hints where Self.recoveryScope(scope, contains: hint.start) && !paths.contains(hint.path) && cursor?.path != hint.path {
            let screened = try readRefinementSelection(inputPass: inputPass, scope: scope,
                cursor: cursor?.recoveryKey == nil ? cursor : nil, excluding: paths, requireNearbyContext: requireNearbyContext,
                includeReviewedFirstPass: includeReviewedFirstPass, exactCandidateID: hint.rowID)
            if case .candidate = screened { return hint }
            if case .newestSince(let cutoff) = scope, inputPass == 2, includeReviewedFirstPass,
               requireNearbyContext, let conversationLineage,
               let checked = try checkedContextSelection(lineage: conversationLineage, since: cutoff,
                    before: cursor?.recoveryKey == nil ? cursor : nil, through: nil, excluding: paths,
                    until: deadline, registeredPaths: [hint.path]) { return checked }
        }
        return nil
    }

    /// No model permit is requested for an opaque page or a completed receipt.
    /// The registered-path lookup puts newly completed WAVE recordings first.
    /// Uncatalogued WAVE history continues from its last screened key.
    package func hasRecoveryRecordingsForReview(now: Date = Date()) throws -> Bool {
        recoveryAvailabilityObserved = true
        let recentSince = now.addingTimeInterval(-15 * 60)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        return try Self.$automaticRecoveryOnly.withValue(true) {
            try withContextReadDeadline(automaticRefinement: true, until: deadline) { expiry in
                let installed = try RecoveryReviewSources.installed(db)
                var found = false
                if installed {
                    for pass in 1...2 {
                        var foundRecent = false
                        switch try selectRegisteredRecovery(inputPass: pass, scope: .newestSince(recentSince),
                            cursor: nil, excluding: [], requireNearbyContext: pass == 2, includeReviewedFirstPass: pass == 2,
                            until: expiry) {
                        case .candidate(let candidate):
                            knownRecentRecovery[pass] = candidate
                            found = true
                            foundRecent = true
                        case .scanIncomplete(let boundary):
                            if catalogRecentProbe[pass] == nil { catalogRecentProbe[pass] = boundary }
                        case .exhausted: catalogRecentProbe[pass] = nil
                        }
                        if !foundRecent, let cursor = catalogRecentProbe[pass] {
                            switch try selectRegisteredRecovery(inputPass: pass, scope: .newestSince(recentSince),
                                cursor: cursor, excluding: [], requireNearbyContext: pass == 2, includeReviewedFirstPass: pass == 2,
                                until: expiry) {
                            case .candidate(let candidate):
                                knownRecentRecovery[pass] = candidate
                                found = true
                            case .scanIncomplete(let boundary): catalogRecentProbe[pass] = boundary
                            case .exhausted: catalogRecentProbe[pass] = nil
                            }
                        }
                        // A comparison can retain the original draft and request
                        // context. It still needs its third pass after ageing out
                        // of the recent window, with either recovery catalogue.
                        switch try selectRegisteredRecovery(inputPass: pass, scope: .oldestBefore(recentSince),
                            cursor: catalogHistoryProbe[pass], excluding: [], requireNearbyContext: pass == 2,
                            includeReviewedFirstPass: pass == 2, until: expiry) {
                        case .candidate(let candidate):
                            knownHistoricalRecovery[pass] = candidate
                            found = true
                        case .scanIncomplete(let boundary): catalogHistoryProbe[pass] = boundary
                        case .exhausted: catalogHistoryProbe[pass] = nil
                        }
                    }
                }

                let hasCatalogEntries = installed ? try PipelineSQL.integers(db, """
                    SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources)
                    """) == [1] : false
                let hasReceiptTable = try PipelineSQL.integers(db, """
                    SELECT EXISTS(SELECT 1 FROM main.sqlite_schema WHERE type='table' AND name='retrace_recovery_recording')
                    """) == [1]
                let hasReceipts = hasReceiptTable ? try PipelineSQL.integers(db, """
                    SELECT EXISTS(SELECT 1 FROM main.retrace_recovery_recording WHERE raw_id > 0)
                    """) == [1] : false
                guard hasCatalogEntries || hasReceipts else { return found }

                for pass in 1...2 {
                    if found && ContinuousClock.now.advanced(by: .milliseconds(50)) >= expiry { return true }
                    let cursor = recoveryRecentProbe[pass]
                    let recent = try readRefinementSelection(inputPass: pass, scope: .newestSince(recentSince),
                        cursor: cursor, excluding: [], requireNearbyContext: pass == 2, includeReviewedFirstPass: pass == 2,
                        scanLimit: 512)
                    if pass == 2, let conversationLineage {
                        let edge: AutomaticRefinementCandidate?
                        switch recent {
                        case .exhausted: edge = nil
                        case .candidate(let candidate), .scanIncomplete(let candidate): edge = candidate
                        }
                        if let checked = try checkedContextSelection(lineage: conversationLineage, since: recentSince, before: cursor,
                            through: edge, excluding: [], until: expiry) {
                            knownRecentRecovery[pass] = checked
                            return true
                        }
                    }
                    switch recent {
                    case .candidate(let candidate):
                        knownRecentRecovery[pass] = candidate
                        return true
                    case .scanIncomplete(let boundary): recoveryRecentProbe[pass] = boundary
                    case .exhausted:
                        recoveryRecentProbe[pass] = nil
                        if knownRecentRecovery[pass]?.recoveryKey == nil { knownRecentRecovery[pass] = nil }
                    }
                }
                for pass in 1...2 {
                    if found && ContinuousClock.now.advanced(by: .milliseconds(50)) >= expiry { return true }
                    switch try readRefinementSelection(inputPass: pass, scope: .oldestBefore(recentSince),
                        cursor: recoveryHistoryProbe[pass], excluding: [], requireNearbyContext: pass == 2,
                        includeReviewedFirstPass: pass == 2, scanLimit: 512) {
                    case .candidate(let candidate):
                        knownHistoricalRecovery[pass] = candidate
                        return true
                    case .scanIncomplete(let boundary): recoveryHistoryProbe[pass] = boundary
                    case .exhausted:
                        recoveryHistoryProbe[pass] = nil
                        if knownHistoricalRecovery[pass]?.recoveryKey == nil { knownHistoricalRecovery[pass] = nil }
                    }
                }
                return found
            }
        }
    }

    private static func isAutomaticRecoveryPath(_ path: String) -> Bool {
        AudioRecoveryPath.isRecording(path) || RecoveryReviewSources.isSuccessorPath(path)
    }

    public func automaticRefinementSelection(inputPass: Int, recentSince: Date,
        before cursor: AutomaticRefinementCandidate?, excluding paths: [String],
        requireNearbyContext: Bool = false, includeReviewedFirstPass: Bool = false) throws -> AutomaticRefinementSelection {
        try automaticRefinementSelection(inputPass: inputPass, scope: .newestSince(recentSince),
            cursor: cursor, excluding: paths, requireNearbyContext: requireNearbyContext,
            includeReviewedFirstPass: includeReviewedFirstPass)
    }

    /// Recheck a single prior registration through the privacy reader. The
    /// scoped exceptions cover only synchronous row reads, never media access.
    private func currentEarlierCandidate(_ earlier: EarlierReview, requireNearbyContext: Bool,
        includeReviewedFirstPass: Bool, until deadline: ContinuousClock.Instant,
        continuing parent: OpaquePointer? = nil) throws -> Bool {
        let hint = earlier.candidate
        guard Self.automaticRecoveryOnly, (1...2).contains(earlier.pass),
              ContinuousClock.now < deadline else { return false }
        return try Self.$earlierReview.withValue(nil) {
            try Self.$automaticRecoveryOnly.withValue(false) {
                let floor = Schema.timestampToDate(hint.start)
                let result = try readRefinementSelection(inputPass: earlier.pass,
                    scope: .newestSince(floor.addingTimeInterval(-1)), cursor: nil, excluding: [],
                    requireNearbyContext: requireNearbyContext, includeReviewedFirstPass: includeReviewedFirstPass,
                    exactCandidateID: hint.rowID, continuing: parent)
                if case .candidate(let current) = result { return current == hint }
                guard earlier.pass == 2, hint.inputPass == 1, includeReviewedFirstPass, requireNearbyContext,
                      let conversationLineage else { return false }
                return try checkedContextSelection(lineage: conversationLineage, since: floor,
                    before: nil, through: nil, excluding: [], until: deadline,
                    registeredPaths: [hint.path], continuing: parent) == hint
            }
        }
    }

    public func automaticRefinementSelection(inputPass: Int, scope: AutomaticRefinementScope,
        cursor: AutomaticRefinementCandidate?, excluding paths: [String],
        requireNearbyContext: Bool = false, includeReviewedFirstPass: Bool = false) throws -> AutomaticRefinementSelection {
        guard (1...2).contains(inputPass), paths.count <= 64 else { return .exhausted }
        try BackgroundProcessingContext.checkCancellation()
        let maximum = ContinuousClock.now.advanced(by: .milliseconds(250))
        let deadline = min(Self.reviewSelectionDeadline ?? maximum, maximum)
        guard ContinuousClock.now < deadline else { throw AudioContextReadError.budgetExceeded }
        let page: AutomaticRefinementSelection = try withContextReadDeadline(automaticRefinement: true, until: deadline) { expires in
            if let position = Self.followingConfirmation {
                guard Self.canCheckSavedFollowingContext, inputPass == 2, requireNearbyContext,
                      includeReviewedFirstPass, cursor == nil, position.row > 0,
                      Self.recoveryScope(scope, contains: position.start) else { return .exhausted }
                let rechecked = try readRefinementSelection(inputPass: inputPass, scope: scope, cursor: nil,
                    excluding: paths, requireNearbyContext: true, includeReviewedFirstPass: true,
                    exactCandidateID: position.row)
                guard case .candidate(let candidate) = rechecked,
                      candidate.confirmationPosition == position else { return .exhausted }
                return .candidate(candidate)
            }
            if let earlier = Self.earlierReview {
                // A permit may arrive long after selection. Revalidate the same
                // row, date range and current flags through the normal privacy
                // view. An invalidated hint never opens up a wider search.
                let hint = earlier.candidate
                guard Self.automaticRecoveryOnly, earlier.pass == inputPass,
                      !paths.contains(hint.path), Self.recoveryScope(scope, contains: hint.start) else {
                    return .exhausted
                }
                guard try currentEarlierCandidate(earlier, requireNearbyContext: requireNearbyContext,
                    includeReviewedFirstPass: includeReviewedFirstPass, until: expires) else { return .exhausted }
                return .candidate(hint)
            }
            if Self.automaticRecoveryOnly {
                var indexed: AutomaticRefinementSelection = .exhausted
                if try RecoveryReviewSources.installed(db) {
                    indexed = try selectRegisteredRecovery(inputPass: inputPass, scope: scope, cursor: cursor,
                        excluding: paths, requireNearbyContext: requireNearbyContext, includeReviewedFirstPass: includeReviewedFirstPass,
                        until: expires)
                }
                if case .candidate = indexed { return indexed }
                if var hint = try reusableRecoveryHint(inputPass: inputPass, scope: scope, cursor: cursor, excluding: paths,
                    requireNearbyContext: requireNearbyContext, includeReviewedFirstPass: includeReviewedFirstPass, until: expires) {
                    // SQL cannot tell if a neighbour merely repeats the same
                    // wording or if the original will fail its media check.
                    // Only advance once the worker actually takes this legacy
                    // hint. A status poll must not consume the available turn.
                    if hint.recoveryKey == nil, knownHistoricalRecovery[inputPass] == hint {
                        // A cached hint can outlive a scan of a dense page.
                        // Never move that scan backwards on a retry.
                        let ahead = recoveryHistoryProbe[inputPass].map {
                            ($0.start, $0.end, $0.rowID) < (hint.start, hint.end, hint.rowID)
                        } ?? true
                        if ahead { recoveryHistoryProbe[inputPass] = hint }
                    }
                    if case .scanIncomplete(let boundary) = indexed { hint.recoveryKey = boundary.recoveryKey }
                    return .candidate(hint)
                }
                // Once the availability owner runs, it owns all legacy
                // chronological scans. A model turn uses only rechecked hits.
                if recoveryAvailabilityObserved || cursor?.recoveryKey != nil { return indexed }
                if case .scanIncomplete = indexed { return indexed }
            }
            let ordinary = try readRefinementSelection(inputPass: inputPass, scope: scope, cursor: cursor,
                excluding: paths, requireNearbyContext: requireNearbyContext,
                includeReviewedFirstPass: includeReviewedFirstPass)
            guard inputPass == 2, includeReviewedFirstPass, requireNearbyContext,
                  let conversationLineage else { return ordinary }
            let cutoff: Date
            let upper: Date?
            switch scope {
            case .newestSince(let since): (cutoff, upper) = (since, nil)
            case .missed(let since, let before): (cutoff, upper) = (since, before)
            default: return ordinary
            }
            // Check the portion of the queue this page just crossed. Waiting
            // for the last page can leave a recent draft above every cursor.
            let lower: AutomaticRefinementCandidate?
            switch ordinary {
            case .exhausted: lower = nil
            case .scanIncomplete(let edge), .candidate(let edge): lower = edge
            }
            if let checked = try checkedContextSelection(lineage: conversationLineage, since: cutoff, before: cursor,
                through: lower, excluding: paths, until: expires, upper: upper) { return .candidate(checked) }
            return ordinary
        }
        // A night of completed empty rows can otherwise spend several grants
        // before the first missed sentence. Never extend a successful search.
        if case .missed(let lower, let upper) = scope,
           case .scanIncomplete(let boundary) = page, boundary.recoveryKey == nil, ContinuousClock.now < deadline {
            let end = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(40)))
            do {
                return try withContextReadDeadline(automaticRefinement: true, until: end) { _ in
                    try skipEmptyReviewRows(after: boundary, since: lower, before: upper)
                }
            } catch AudioContextReadError.budgetExceeded, AudioContextReadError.connectionBusy,
                    AudioPrivacyIntervalError.unavailable {
                // No recording is returned on a deferral. Preserve only the
                // opaque position the ordinary page already established.
                try BackgroundProcessingContext.checkCancellation()
                return page
            }
        }
        // An optional shortcut must not discard a completed page or restart its
        // deadline. No candidate is published from an interrupted statement.
        guard !Self.automaticRecoveryOnly, case .newestSince(let recentSince) = scope, inputPass == 2,
              includeReviewedFirstPass, cursor == nil, case .scanIncomplete(let boundary) = page,
              ContinuousClock.now < deadline else { return page }
        do {
            let probe = try withContextReadDeadline(automaticRefinement: true, until: deadline) { _ in
                try readRefinementSelection(inputPass: 2, scope: scope, cursor: nil,
                    excluding: paths, requireNearbyContext: requireNearbyContext,
                    recentInsertionsOnly: recentSince.timeIntervalSince1970 <= 0)
            }
            if case .candidate(let sparse) = probe {
                return .candidate(.init(path: sparse.path, inputPass: 2, start: boundary.start,
                    end: boundary.end, rowID: boundary.rowID))
            }
        } catch AudioContextReadError.budgetExceeded {
            try BackgroundProcessingContext.checkCancellation()
        }
        return page
    }

    /// Only advance over a contiguous run of completed, visibly empty text.
    /// Keep every other key for the full eligibility, ownership and context
    /// checks, even an unusually quiet recording or one awaiting recognition.
    private func skipEmptyReviewRows(after boundary: AutomaticRefinementCandidate, since lower: Date,
                                     before upper: Date) throws -> AutomaticRefinementSelection {
        // Read only ordering keys from the physical index. The joined row is
        // privacy-filtered. A hidden row ends this shortcut like any unknown.
        let sql = """
            SELECT k.start_time, k.end_time, k.id,
                   c.transcript_status = 'transcribed' AND c.text = ''
            FROM main.audio_captures AS k INDEXED BY idx_audio_captures_time
            LEFT JOIN audio_captures AS c ON c.id = k.id
            WHERE k.start_time >= ?1 AND k.start_time < ?2 AND k.start_time <= ?3
              AND (k.start_time, k.end_time, k.id) < (?3, ?4, ?5)
            ORDER BY k.start_time DESC, k.end_time DESC, k.id DESC LIMIT 2048
            """
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Schema.dateToTimestamp(lower))
        sqlite3_bind_int64(statement, 2, Schema.dateToTimestamp(upper))
        sqlite3_bind_int64(statement, 3, boundary.start)
        sqlite3_bind_int64(statement, 4, boundary.end)
        sqlite3_bind_int64(statement, 5, boundary.rowID)
        var cursor = boundary
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw DatabaseError.queryExecutionFailed("Unable to check empty review entries")
            }
            guard sqlite3_column_int(statement, 3) == 1,
                  sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 1) == SQLITE_INTEGER else { break }
            cursor = .init(path: "", inputPass: boundary.inputPass, start: sqlite3_column_int64(statement, 0),
                           end: sqlite3_column_int64(statement, 1), rowID: sqlite3_column_int64(statement, 2))
        }
        return .scanIncomplete(before: cursor)
    }

    /// One-shot lookup for callers without a scheduling cursor. The whole lookup shares one deadline.
    public func automaticRefinementCandidate(inputPass: Int, recentSince: Date,
        before cursor: AutomaticRefinementCandidate?, excluding paths: [String]) throws -> AutomaticRefinementCandidate? {
        guard (1...2).contains(inputPass), paths.count <= 64 else { return nil }
        if Self.automaticRecoveryOnly {
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
            return try Self.$reviewSelectionDeadline.withValue(min(Self.reviewSelectionDeadline ?? deadline, deadline)) {
                var before = cursor
                while true {
                    switch try automaticRefinementSelection(inputPass: inputPass, recentSince: recentSince,
                        before: before, excluding: paths) {
                    case .candidate(let candidate): return candidate
                    case .scanIncomplete(let next): before = next
                    case .exhausted: return nil
                    }
                }
            }
        }
        return try withContextReadDeadline(automaticRefinement: true) { deadline in
            var before = cursor
            while true {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw AudioContextReadError.budgetExceeded }
                switch try readRefinementSelection(inputPass: inputPass, scope: .newestSince(recentSince), cursor: before,
                                                    excluding: paths, requireNearbyContext: false) {
                case .candidate(let candidate): return candidate
                case .scanIncomplete(let cursor): before = cursor
                case .exhausted: return nil
                }
            }
        }
    }

    private func readRefinementSelection(inputPass: Int, scope: AutomaticRefinementScope,
        cursor: AutomaticRefinementCandidate?, excluding paths: [String],
        requireNearbyContext: Bool, includeReviewedFirstPass: Bool = false,
        recentInsertionsOnly: Bool = false, scanLimit limit: Int = AudioTranscriptionQueries.refinementScanLimit,
        registeredPaths: [String] = [], exactCandidateID: Int64? = nil,
        continuing parent: OpaquePointer? = nil) throws -> AutomaticRefinementSelection {
        let oldestFirst: Bool
        let cutoff: Date
        let cutoffComparison: String
        let upperBound: Date?
        switch scope {
        case .newestSince(let date): (oldestFirst, cutoff, cutoffComparison, upperBound) = (false, date, ">=", nil)
        case .missed(let since, let before):
            guard since < before else { return .exhausted }
            (oldestFirst, cutoff, cutoffComparison, upperBound) = (false, since, ">=", before)
        case .oldestSince(let date): (oldestFirst, cutoff, cutoffComparison, upperBound) = (true, date, ">=", nil)
        case .oldestBefore(let date): (oldestFirst, cutoff, cutoffComparison, upperBound) = (true, date, "<", nil)
        }
        // Historical and recent eligibility share a cutoff with no overlap.
        // Time bounds and cursor values are bound parameters in both directions.
        let order = oldestFirst ? "ASC" : "DESC"
        let cursorComparison = oldestFirst ? ">" : "<"
        let cursorTimeComparison = oldestFirst ? ">=" : "<="
        let nearestStatusTime = oldestFirst ? "MIN" : "MAX"
        let nearestStatusComparison = oldestFirst ? ">=" : "<="
        let contextual = inputPass == 2 && includeReviewedFirstPass
        let classifier: (@Sendable (String) -> Bool)?
        if case .missed = scope, inputPass == 1, !requireNearbyContext, !includeReviewedFirstPass {
            classifier = Self.olderCaptionClassifier
        } else {
            classifier = nil
        }
        let quality = inputPass == 1
            ? "AND c.transcript_status IN ('transcribed','needs_review','language_uncertain')"
            : """
            AND (c.transcript_status IN ('needs_review','language_uncertain')
                 OR (c.transcript_status = 'transcribed' AND c.confidence >= 0 AND c.confidence < 0.70))
            """
        let seek = cursor == nil ? "" : "AND (start_time, end_time, id) \(cursorComparison) (?2, ?3, ?4)"
        let seekTime = cursor == nil ? "" : "AND start_time \(cursorTimeComparison) ?2"
        let timeBounds = "start_time \(cutoffComparison) ?1" + (upperBound == nil ? "" : " AND start_time < ?7")
        let placeholders = paths.indices.map { "?\($0 + 8)" }.joined(separator: ",")
        let recordingPath = "COALESCE(c.batch_audio_path,c.audio_path)"
        let exclusions = paths.isEmpty ? "" : "AND \(recordingPath) NOT IN (\(placeholders))"
        let recoveryOnly = Self.automaticRecoveryOnly
        let successorClocks = try RecoveryReviewSources.installed(db)
        // Narrow the ranked rows without changing which physical keys consume
        // the bounded page. Swift checks the exact name before yielding a row.
        let successorPath = successorClocks ? """
            OR EXISTS(SELECT 1 FROM main.retrace_recovery_review_sources m WHERE m.path=\(recordingPath) AND m.is_successor=1)
            """ : ""
        let recoveryPaths = recoveryOnly ? "AND (\(recordingPath) GLOB '*_recovery.wav' \(successorPath))" : ""
        // The older caption classifier receives only the exact shaped inputs
        // on this bounded page. Rejections must reach the same chronological edge.
        let screenInSwift = recoveryOnly || classifier != nil
        let pickLimit = screenInSwift ? "" : "LIMIT 1"
        let boundaryCondition = screenInSwift ? "" : "WHERE NOT EXISTS (SELECT 1 FROM picked)"
        let catalogOrder = registeredPaths.isEmpty ? "" : """
            (SELECT m.start_time FROM main.retrace_recovery_review_sources m WHERE m.path=result.path) \(order), path \(order),
            """
        let resultOrder = screenInSwift ? "ORDER BY path IS NULL, \(catalogOrder) start_time \(order), end_time \(order), id \(order)" : ""
        // The pass index can prove a sparse pass-2 queue without walking recent pass-1 rows.
        // If it overflows, seek the capture-time index and resume past each inspected page.
        // These probes only produce row keys. All candidate and context reads use the privacy fence.
        // The pass index lacks a time column. Bound the entire probe using
        // index-only IDs, then page real sentences in time order. Old and
        // legacy word rows must not displace the current window's sentences.
        // Newest-first lookups can sample recent writes as a shortcut. An
        // bounded interval or oldest-first page only uses the chronological index.
        let probeWindow = recentInsertionsOnly ? "ORDER BY id DESC LIMIT \(limit)" : "LIMIT 8193"
        let usePassProbe = !recoveryOnly && !oldestFirst && upperBound == nil && inputPass == 2 && !contextual
        let passProbe = usePassProbe ? """
            SELECT id FROM main.audio_captures INDEXED BY idx_audio_captures_pass
            WHERE transcription_pass = 2 \(probeWindow)
            """ : "SELECT 0 AS id WHERE 0"
        let passFits = usePassProbe ? "SELECT count(*) <= 8192 AS fits FROM pass_probe" : "SELECT 0 AS fits"
        var statuses = ["transcribed", "needs_review", "language_uncertain"]
        if classifier != nil { statuses.append("probable_junk") }
        let statusBounds = statuses.map { status in
            """
            SELECT \(nearestStatusTime)(start_time) AS t FROM main.audio_captures INDEXED BY idx_audio_captures_transcript_status
            WHERE transcript_status = '\(status)' AND \(timeBounds) \(seekTime)
            """
        }.joined(separator: " UNION ALL ")
        let origin: String
        if inputPass == 2 && requireNearbyContext {
            origin = Self.originalRecordingSourceSQL(path: "candidate.path", requiringContext: true, successorClocks: successorClocks)
        } else if contextual {
            origin = """
                CASE WHEN candidate.transcription_pass = 1
                     THEN \(Self.originalRecordingSourceSQL(path: "candidate.path", requiringContext: true, successorClocks: successorClocks))
                     ELSE \(Self.originalRecordingSourceSQL(path: "candidate.path", successorClocks: successorClocks)) END
                """
        } else {
            origin = Self.originalRecordingSourceSQL(path: "candidate.path", successorClocks: successorClocks)
        }
        let flags = "(',' || COALESCE(c.quality_flags, '') || ',')"
        let reviewed = "instr(\(flags), ',\(Self.reviewedWordingFlag),')"
        // A comparison that kept the first pass has no synthetic pass-2 rows.
        // Only disagreement with a real, visible same-track hint gets another turn.
        let retained = contextual ? """
            OR (c.transcription_pass = 1 AND \(reviewed) > 0
                AND c.transcript_status IN ('transcribed','needs_review','language_uncertain')
                AND instr(\(flags), ',\(Self.contextReviewedFlag),') = 0
                AND instr(\(flags), ',\(Self.disagreementFlag),') > 0)
            """ : ""
        let registeredParameters = registeredPaths.indices.map { "?\($0 + 8 + paths.count)" }.joined(separator: ",")
        let scanSource: String
        if let exactCandidateID {
            scanSource = """
                SELECT id,start_time,end_time FROM main.audio_captures
                WHERE id=\(exactCandidateID) AND \(timeBounds) \(seek)
                """
        } else if registeredPaths.isEmpty {
            scanSource = """
                SELECT * FROM (
                    SELECT id, start_time, end_time FROM main.audio_captures NOT INDEXED
                    WHERE id IN (SELECT id FROM pass_probe) AND \(timeBounds) \(seek)
                      AND source IN ('microphone','system')
                    ORDER BY start_time \(order), end_time \(order), id \(order)
                    LIMIT CASE WHEN (SELECT fits FROM pass_fits) THEN \(limit) ELSE 0 END
                )
                UNION ALL
                SELECT * FROM (
                    SELECT id, start_time, end_time FROM main.audio_captures INDEXED BY idx_audio_captures_time
                    WHERE \(timeBounds) \(seekTime) \(seek)
                      AND start_time \(nearestStatusComparison) (SELECT \(nearestStatusTime)(t) FROM (\(statusBounds)))
                    ORDER BY start_time \(order), end_time \(order), id \(order)
                    LIMIT CASE WHEN (SELECT fits FROM pass_fits) THEN 0 ELSE \(limit) END
                )
                """
        } else {
            let eligibleSentence = "c.source IN ('microphone','system') AND c.text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')"
            func forTrack(_ alias: String) -> String {
                "\(alias).start_time \(cutoffComparison) ?1" + (upperBound == nil ? "" : " AND \(alias).start_time < ?7")
                    + (cursor == nil ? "" : " AND (\(alias).start_time, \(alias).end_time, \(alias).id) \(cursorComparison) (?2, ?3, ?4)")
            }
            func sentencePage(pass: String, condition: String) -> String {
                """
                SELECT chosen.id, chosen.start_time, chosen.end_time
                FROM main.retrace_recovery_review_sources AS source CROSS JOIN main.audio_captures AS chosen
                WHERE source.path IN (\(registeredParameters)) AND chosen.id = (
                    SELECT c.id FROM audio_captures AS c
                    WHERE c.batch_audio_path = source.path AND c.transcription_pass = \(pass)
                      AND \(eligibleSentence) AND (\(condition)) AND \(forTrack("c"))
                    ORDER BY c.start_time \(order), c.end_time \(order), c.id \(order) LIMIT 1
                )
                """
            }
            // Each catalogue path seeks the batch/pass index and its exact retained raw row.
            // Permit the contextual review of a first reading that quality kept unchanged.
            let passRows = sentencePage(pass: "?5", condition: "1=1 AND \(reviewed) = 0 \(quality)")
            let retainedRows = contextual ? "UNION ALL " + sentencePage(pass: "1", condition: "0=1 \(retained)") : ""
            scanSource = """
                \(passRows)
                \(retainedRows)
                UNION ALL
                SELECT raw.id, raw.start_time, raw.end_time
                FROM main.retrace_recovery_review_sources AS source CROSS JOIN main.audio_captures AS raw
                WHERE source.path IN (\(registeredParameters)) AND raw.id = source.raw_id
                  AND raw.audio_path = source.path AND raw.batch_audio_path IS NULL AND \(forTrack("raw"))
                """
        }
        let olderInputs = classifier == nil ? "" : """
            older_captions AS MATERIALIZED (
                SELECT c.id, c.text, \(Self.olderCaptionMetadataSQL("c")) AS metadata
                FROM scan CROSS JOIN audio_captures AS c ON c.id=scan.id
                WHERE c.transcript_status IN ('needs_review','probable_junk')
                  AND \(Self.olderMixedCaptionSQL("c"))
            ),
            """
        let olderJoin = classifier == nil ? "" : "LEFT JOIN older_captions AS older ON older.id=c.id"
        let olderText = classifier == nil ? "NULL" : "older.text"
        let olderMetadata = classifier == nil ? "NULL" : "older.metadata"
        let admitOlder = classifier == nil ? "" : "OR older.id IS NOT NULL"
        let olderOrigin = classifier == nil ? "" : "OR candidate.older_text IS NOT NULL"
        // A page may contain many eligible sentences from one recording. Keep its
        // first eligible key in this scan direction before checking path-wide evidence.
        let sql = """
            SELECT * FROM (
                WITH pass_probe AS MATERIALIZED (\(passProbe)),
                pass_fits AS MATERIALIZED (\(passFits)),
                scan AS MATERIALIZED (\(scanSource)),
                \(olderInputs)
                ranked AS (
                    SELECT \(recordingPath) AS path, scan.start_time, scan.end_time, scan.id, c.transcription_pass,
                           \(olderText) AS older_text, \(olderMetadata) AS older_metadata,
                           ROW_NUMBER() OVER (
                               PARTITION BY \(recordingPath), c.transcription_pass
                               ORDER BY scan.start_time \(order), scan.end_time \(order), scan.id \(order)
                           ) AS path_rank
                    FROM scan CROSS JOIN audio_captures AS c ON c.id = scan.id
                    \(olderJoin)
                    WHERE c.source IN ('microphone','system')
                      AND \(recordingPath) != ?6 \(exclusions) \(recoveryPaths)
                      AND c.text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
                      AND (((c.batch_audio_path != '' OR (\(Self.retainedDraftSQL("c", successorClocks: successorClocks, localReview: true))
                              AND NOT EXISTS (SELECT 1 FROM audio_captures AS existing
                                              WHERE existing.batch_audio_path=c.audio_path AND existing.source!='word')))
                            AND ((c.transcription_pass = ?5 \(quality) AND \(reviewed) = 0) \(retained))) \(admitOlder))
                ),
                representatives AS MATERIALIZED (
                    SELECT path, start_time, end_time, id, transcription_pass, older_text, older_metadata
                    FROM ranked WHERE path_rank = 1
                ),
                picked AS MATERIALIZED (
                    SELECT path, start_time, end_time, id, transcription_pass, older_text, older_metadata
                    FROM representatives AS candidate
                    WHERE NOT EXISTS (
                        SELECT 1 FROM audio_captures AS newer
                        WHERE newer.batch_audio_path = candidate.path
                          AND newer.source != 'word' AND newer.transcription_pass > candidate.transcription_pass
                      )
                      AND (\(origin) IS NOT NULL \(olderOrigin))
                    ORDER BY start_time \(order), end_time \(order), id \(order) \(pickLimit)
                )
                SELECT path, start_time, end_time, id, transcription_pass, older_text, older_metadata FROM picked
                UNION ALL
                SELECT NULL, start_time, end_time, id, ?5, NULL, NULL FROM (
                    SELECT start_time, end_time, id FROM scan
                    ORDER BY start_time \(order), end_time \(order), id \(order) LIMIT 1 OFFSET \(limit - 1)
                ) \(boundaryCondition)
            ) AS result
            \(resultOrder);
            """
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql, continuing: parent)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Schema.dateToTimestamp(cutoff))
        if let cursor {
            sqlite3_bind_int64(statement, 2, cursor.start)
            sqlite3_bind_int64(statement, 3, cursor.end)
            sqlite3_bind_int64(statement, 4, cursor.rowID)
        }
        sqlite3_bind_int(statement, 5, Int32(inputPass))
        sqlite3_bind_text(statement, 6, cursor?.path ?? "", -1, SQLITE_TRANSIENT)
        if let upperBound {
            sqlite3_bind_int64(statement, 7, Schema.dateToTimestamp(upperBound))
        }
        for (offset, path) in paths.enumerated() {
            sqlite3_bind_text(statement, Int32(offset + 8), path, -1, SQLITE_TRANSIENT)
        }
        for (offset, path) in registeredPaths.enumerated() {
            sqlite3_bind_text(statement, Int32(offset + 8 + paths.count), path, -1, SQLITE_TRANSIENT)
        }
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return .exhausted }
            guard step == SQLITE_ROW else {
                throw DatabaseError.queryExecutionFailed("Unable to read automatic refinement candidate")
            }
            let path = sqlite3_column_text(statement, 0).map { String(cString: $0) }
            if recoveryOnly, let path {
                guard path.utf8.count == Int(sqlite3_column_bytes(statement, 0)),
                      Self.isAutomaticRecoveryPath(path) else { continue }
            }
            var snapshot: Data?
            if let classifier, sqlite3_column_type(statement, 5) != SQLITE_NULL {
                guard let path, path.utf8.count == Int(sqlite3_column_bytes(statement, 0)),
                      let accepted = try olderCaptionDigest(statement, textColumn: 5, metadataColumn: 6,
                          path: path, classifier: classifier) else { continue }
                snapshot = accepted
            }
            let boundary = AutomaticRefinementCandidate(path: path ?? "", inputPass: Int(sqlite3_column_int(statement, 4)),
                start: sqlite3_column_int64(statement, 1), end: sqlite3_column_int64(statement, 2),
                rowID: sqlite3_column_int64(statement, 3), olderCaptionSnapshot: snapshot)
            return path == nil ? .scanIncomplete(before: boundary) : .candidate(boundary)
        }
    }

    /// Manual checks include a finished raw draft, never one still owned by repair.
    public func getDistinctBatchPathsForRefinement(limit: Int = 10) throws -> [String] {
        let successorClocks = try RecoveryReviewSources.installed(db)
        let path = "COALESCE(audio_captures.batch_audio_path,audio_captures.audio_path)"
        // An explicit mixed-speech receipt has already checked the cue
        // boundary. The old substring veto still applies to unmarked rows.
        let mixed = """
            (transcript_status = 'needs_review' AND source IN ('microphone','system')
              AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.speechWithCaption),') > 0
              AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(AudioPreparationMetadata.firstPassRepairPending),') = 0)
            """
        let sql = """
            SELECT DISTINCT \(path) FROM audio_captures
            WHERE transcription_pass = 1
            AND ((batch_audio_path != '' AND (transcript_status = 'transcribed' OR \(mixed)))
                 OR (\(Self.retainedDraftSQL("audio_captures", successorClocks: successorClocks, localReview: true))
                     AND NOT EXISTS (SELECT 1 FROM audio_captures AS existing
                                     WHERE existing.batch_audio_path=audio_captures.audio_path AND existing.source!='word')))
            AND source NOT IN ('word')
            AND text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
            AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(Self.reviewedWordingFlag),') = 0
            AND NOT EXISTS (
                SELECT 1 FROM audio_captures AS newer
                WHERE newer.batch_audio_path = \(path)
                AND newer.source NOT IN ('word')
                AND newer.transcription_pass > 1
            )
            AND NOT (
                NOT \(mixed) AND substr(ltrim(text), 1, 1) IN ('(', '[', '*')
                AND substr(rtrim(text), -1) IN (')', ']', '*')
                AND (
                    lower(text) LIKE '%footstep%'
                    OR lower(text) LIKE '%bell%'
                    OR lower(text) LIKE '%door%'
                    OR lower(text) LIKE '%keyboard%'
                    OR lower(text) LIKE '%click%'
                    OR lower(text) LIKE '%chime%'
                    OR lower(text) LIKE '%crackl%'
                    OR lower(text) LIKE '%fire%'
                    OR lower(text) LIKE '%notification%'
                    OR lower(text) LIKE '%ring%'
                    OR lower(text) LIKE '%no audio%'
                    OR lower(text) LIKE '%no sound%'
                )
            )
            AND \(Self.originalRecordingSourceSQL(path: path, successorClocks: try RecoveryReviewSources.installed(db))) IS NOT NULL
            ORDER BY start_time DESC, end_time DESC, id DESC
            LIMIT ?;
            """

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(limit))

        var paths: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            paths.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return paths
    }

    /// Delete all pass-1 sentence and word records associated with a batch audio path
    @discardableResult
    public func deletePass1RecordsForBatch(batchAudioPath: String) throws -> Int {
        try deleteRecordsForBatch(batchAudioPath: batchAudioPath, transcriptionPass: 1)
    }

    // Versioned per input revision. A replaced pass receives fresh rows. Bump
    // the token when changing the review model or the acceptance policy.
    private static let reviewedWordingFlag = AudioPreparationMetadata.wordReview
    private static let contextReviewedFlag = AudioPreparationMetadata.contextReview
    private static let disagreementFlag = AudioPreparationMetadata.contextRequested

    /// A completed comparison is not a failed transcription. Exclude the unchanged
    /// input before LIMIT without changing its status, text, speaker or search rank.
    public func markWordingReviewed(batchAudioPath: String, expected: RefinementRecording,
                                    expectedContext: String? = nil,
                                    contextProof: RefinementContext? = nil,
                                    needsContext: Bool = true,
                                    checkedHint: CheckedHint? = nil,
                                    privacyFence: NativeMutationFence? = nil,
                                    mediaIsCurrent: @Sendable @escaping () -> Bool) throws -> Bool {
        if expected.isOlderMixedCaption {
            guard !needsContext, privacyFence != nil, expectedContext == nil, contextProof == nil, checkedHint == nil else {
                return false
            }
        }
        let retained = expected.inputPass == 1 && expectedContext != nil
        guard !retained || expected.awaitingContext else { return false }
        let flag = retained ? Self.contextReviewedFlag : Self.reviewedWordingFlag
        let contextRequest = !retained && expected.inputPass == 1 && needsContext ? "," + Self.disagreementFlag : ""
        let committed = try withCurrentRefinement(batchAudioPath: batchAudioPath, recording: expected,
            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent, stale: false, context: expectedContext,
            contextProof: contextProof) {
            // Keep the raw recording itself untimed. Update exactly the row
            // verified above rather than attaching a synthetic sentence to it.
            let target = expected.retainedDraftID == nil ? "batch_audio_path = ?2" : "id = ?2"
            let sql = """
                UPDATE audio_captures
                SET quality_flags = COALESCE(NULLIF(quality_flags, '') || ',', '') || ?1 || ?4
                WHERE \(target) AND transcription_pass = ?3 AND source != 'word'
                  AND instr(',' || COALESCE(quality_flags, '') || ',', ',' || ?1 || ',') = 0
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, flag, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 4, contextRequest, -1, SQLITE_TRANSIENT)
            if let id = expected.retainedDraftID { sqlite3_bind_int64(statement, 2, id) }
            else { sqlite3_bind_text(statement, 2, batchAudioPath, -1, SQLITE_TRANSIENT) }
            sqlite3_bind_int(statement, 3, Int32(expected.inputPass))
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }
            return sqlite3_changes(db) > 0
        }
        if committed, !retained, needsContext, let checkedHint, let privacyFence,
           let id = expected.retainedWindowedExcerptID, checkedHint.manifest.relativePath == batchAudioPath,
           checkedHint.manifest.source == expected.source {
            conversationLineage?.rememberReview(checkedHint, rowID: id, start: expected.startTime,
                saved: expected.inputText, fence: privacyFence, currentFile: mediaIsCurrent)
        }
        return committed
    }

    /// Mark a failed/skipped refinement candidate so it is not selected repeatedly.
    @discardableResult
    public func markBatchRefinementAttempted(
        batchAudioPath: String,
        transcriptionPass: Int,
        transcriptStatus: String,
        qualityFlag: String,
        expectedRecording: RefinementRecording? = nil,
        privacyFence: NativeMutationFence? = nil,
        mediaIsCurrent: (@Sendable () -> Bool)? = nil
    ) throws -> Int {
        guard !Self.hasProtectedWordingFlag(qualityFlag), expectedRecording?.isOlderMixedCaption != true else { return 0 }
        func update() throws -> Int {
            let sql = """
                UPDATE audio_captures
                SET transcript_status = ?,
                    quality_flags = CASE
                        WHEN quality_flags IS NULL OR quality_flags = '' THEN ?
                        WHEN instr(',' || quality_flags || ',', ',' || ? || ',') > 0 THEN quality_flags
                        ELSE quality_flags || ',' || ?
                    END,
                    pipeline_version = ?
                WHERE batch_audio_path = ?
                AND transcription_pass = ?
                AND \(Self.unconfirmedWordingSQL);
                """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, transcriptStatus, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, qualityFlag, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, qualityFlag, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, qualityFlag, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 5, Int32(CURRENT_PIPELINE_VERSION))
            sqlite3_bind_text(stmt, 6, batchAudioPath, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 7, Int32(transcriptionPass))

            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }

            return Int(sqlite3_changes(db))
        }
        if expectedRecording == nil, privacyFence == nil { return try update() }
        if let expectedRecording, expectedRecording.inputPass != transcriptionPass { return 0 }
        return try withCurrentRefinement(batchAudioPath: batchAudioPath, recording: expectedRecording,
            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent, stale: 0, update)
    }

    private func deleteRecordsForBatch(batchAudioPath: String, transcriptionPass: Int) throws -> Int {
        let legacyDeleted = try deleteLegacyWordRowsForBatch(
            batchAudioPath: batchAudioPath,
            transcriptionPass: transcriptionPass
        )

        let sql = """
            DELETE FROM audio_captures
            WHERE batch_audio_path = ?
            AND transcription_pass = ?;
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, batchAudioPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(transcriptionPass))

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }

        return legacyDeleted + Int(sqlite3_changes(db))
    }

    private func deleteLegacyWordRowsForBatch(batchAudioPath: String, transcriptionPass: Int) throws -> Int {
        let sql = """
            DELETE FROM audio_captures
            WHERE id IN (
                SELECT word.id
                FROM audio_captures AS word
                JOIN audio_captures AS parent
                    ON parent.batch_audio_path = ?
                    AND parent.transcription_pass = ?
                    AND parent.source != 'word'
                    AND word.start_time >= parent.start_time
                    AND word.end_time <= parent.end_time
                WHERE word.source = 'word'
                AND (word.batch_audio_path IS NULL OR word.batch_audio_path = '')
            );
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, batchAudioPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(transcriptionPass))

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }

        return Int(sqlite3_changes(db))
    }

    /// Reset any records produced by an older pipeline version so the refinement pipeline re-processes them.
    /// Resets pass-2 / pass-3 records and their word rows back to pass-1 when
    /// their pipeline_version < CURRENT_PIPELINE_VERSION. Word rows are preserved
    /// until a replacement pass succeeds so timestamp-level text remains recoverable.
    @discardableResult
    public func resetStalePipelineRecords() throws -> (resetCount: Int, resetWords: Int) {
        try executeStatement("BEGIN TRANSACTION;")

        do {
            // Keep stale word rows recoverable, but demote them with their parent batch
            // so successful pass-2 replacement can delete the full pass-1 batch atomically.
            let resetWordsSql = """
                UPDATE audio_captures
                SET transcription_pass = 1
                WHERE source = 'word'
                AND transcription_pass > 1
                AND pipeline_version < ?;
                """

            var wordStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, resetWordsSql, -1, &wordStmt, nil) == SQLITE_OK else {
                throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(wordStmt) }
            sqlite3_bind_int(wordStmt, 1, Int32(CURRENT_PIPELINE_VERSION))

            guard sqlite3_step(wordStmt) == SQLITE_DONE else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }
            let resetWords = Int(sqlite3_changes(db))

            // Reset stale pass-2 / pass-3 sentence records back to pass-1 so they get re-refined.
            let resetSql = """
                UPDATE audio_captures
                SET transcription_pass = 1
                WHERE source != 'word'
                AND transcription_pass > 1
                AND pipeline_version < ?
                AND \(Self.unconfirmedWordingSQL);
                """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, resetSql, -1, &stmt, nil) == SQLITE_OK else {
                throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(CURRENT_PIPELINE_VERSION))

            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
            }
            let resetCount = Int(sqlite3_changes(db))

            try executeStatement("COMMIT;")
            return (resetCount, resetWords)
        } catch {
            try? executeStatement("ROLLBACK;")
            throw error
        }
    }

    /// Count records that would be reset by resetStalePipelineRecords (diagnostic)
    public func countStalePipelineRecords() throws -> Int {
        let sql = """
            SELECT COUNT(*) FROM audio_captures
            WHERE source != 'word'
            AND transcription_pass > 1
            AND pipeline_version < ?;
            """

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(CURRENT_PIPELINE_VERSION))

        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Get the batch_audio_path of the batch immediately preceding the given batch (by start_time)
    /// Used to prepend 5s of overlap audio for refinement passes so words aren't cut at batch edges.
    public func getPrecedingBatchPath(forBatchPath: String) throws -> String? {
        // Get the start_time of the target batch
        let timeSql = """
            SELECT MIN(start_time) FROM audio_captures
            WHERE batch_audio_path = ? AND source NOT IN ('word');
            """

        let timeStmt = try NativeAudioPrivacyRead.prepare(db, sql: timeSql)
        defer { sqlite3_finalize(timeStmt) }

        sqlite3_bind_text(timeStmt, 1, forBatchPath, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(timeStmt) == SQLITE_ROW,
              sqlite3_column_type(timeStmt, 0) != SQLITE_NULL else {
            return nil
        }
        let targetTime = sqlite3_column_int64(timeStmt, 0)

        // Find the batch with the latest start_time that is still before the target
        let sql = """
            SELECT batch_audio_path FROM audio_captures
            WHERE batch_audio_path IS NOT NULL AND batch_audio_path != ?
            AND source NOT IN ('word')
            AND start_time < ?
            ORDER BY start_time DESC
            LIMIT 1;
            """

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql, continuing: timeStmt)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, forBatchPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, targetTime)

        guard sqlite3_step(stmt) == SQLITE_ROW,
              sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            return nil
        }
        return String(cString: sqlite3_column_text(stmt, 0))
    }

    // MARK: - Contextual Refinement Queries

    /// Get distinct batch audio paths that have pass-2 records eligible for contextual refinement (pass 3)
    public func getDistinctBatchPathsForContextualRefinement(limit: Int = 10) throws -> [String] {
        let sql = """
            SELECT DISTINCT batch_audio_path FROM audio_captures
            WHERE transcription_pass = 2
            AND batch_audio_path IS NOT NULL
            AND source NOT IN ('word')
            AND text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
            AND transcript_status = 'transcribed'
            AND instr(',' || COALESCE(quality_flags, '') || ',', ',\(Self.reviewedWordingFlag),') = 0
            AND NOT EXISTS (
                SELECT 1 FROM audio_captures AS newer
                WHERE newer.batch_audio_path = audio_captures.batch_audio_path
                AND newer.source NOT IN ('word')
                AND newer.transcription_pass > 2
            )
            AND NOT (
                substr(ltrim(text), 1, 1) IN ('(', '[', '*')
                AND substr(rtrim(text), -1) IN (')', ']', '*')
                AND (
                    lower(text) LIKE '%footstep%'
                    OR lower(text) LIKE '%bell%'
                    OR lower(text) LIKE '%door%'
                    OR lower(text) LIKE '%keyboard%'
                    OR lower(text) LIKE '%click%'
                    OR lower(text) LIKE '%chime%'
                    OR lower(text) LIKE '%crackl%'
                    OR lower(text) LIKE '%fire%'
                    OR lower(text) LIKE '%notification%'
                    OR lower(text) LIKE '%ring%'
                    OR lower(text) LIKE '%no audio%'
                    OR lower(text) LIKE '%no sound%'
                )
            )
            AND \(Self.originalRecordingSourceSQL(path: "audio_captures.batch_audio_path", successorClocks: try RecoveryReviewSources.installed(db))) IS NOT NULL
            ORDER BY start_time ASC
            LIMIT ?;
            """

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(limit))

        var paths: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            paths.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        return paths
    }

    /// Delete all pass-2 records associated with a batch audio path
    @discardableResult
    public func deletePass2RecordsForBatch(batchAudioPath: String) throws -> Int {
        try deleteRecordsForBatch(batchAudioPath: batchAudioPath, transcriptionPass: 2)
    }

    private enum NeighbourRange { case earlier, both, following }

    private static func nearbyRefinementSQL(start: String, source: String, excluding path: String,
                                            successorClocks: Bool = false, range: NeighbourRange = .earlier) -> String {
        let lower = range == .following ? "> (\(start))" : ">= (\(start)) - 30000"
        let upper = range == .earlier ? "< (\(start))" : "<= (\(start)) + 30000"
        let extra = range == .earlier ? "" : """
          AND (nearby.start_time < (\(start)) OR (nearby.start_time > (\(start))
            AND nearby.audio_path = nearby.batch_audio_path
            AND nearby.end_time > nearby.start_time AND nearby.transcription_pass BETWEEN 1 AND 3
            AND length(CAST(nearby.text AS BLOB)) BETWEEN 3 AND 240))
        """
        return """
        FROM audio_captures AS nearby
        WHERE nearby.start_time \(lower) AND nearby.start_time \(upper)
          \(extra)
          AND +nearby.source = \(source)
          AND +nearby.batch_audio_path != '' AND +nearby.batch_audio_path != \(path)
          AND nearby.text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
          AND +nearby.transcript_status = 'transcribed'
          AND COALESCE(nearby.quality_flags, '') NOT GLOB '\(AudioPreparationMetadata.localConfirmedWording),*'
          AND nearby.source = \(originalRecordingSourceSQL(path: "nearby.batch_audio_path", successorClocks: successorClocks))
        \(latestBatchPassPredicate(alias: "nearby"))
        """
    }

    /// Attached to one unprompted review. Empty runs still prove the target
    /// was checked, but can never supply words to another recording.
    public struct CheckedHint: Sendable {
        let manifest: AudioMediaManifest
        let runs: [Range<Int>]
        // Lives only until the writer commits the review. The reader retains
        // a keyed fingerprint, never a second copy of the model output.
        let unprompted: String?

        public init(manifest: AudioMediaManifest, runs: [Range<Int>]) {
            self.init(manifest: manifest, runs: runs, unprompted: nil)
        }

        package init(manifest: AudioMediaManifest, runs: [Range<Int>], unprompted: String?) {
            self.manifest = manifest
            self.runs = runs
            self.unprompted = unprompted
        }
    }

    private func checkedNeighbourTextRows(_ pair: ConversationAudioLineage.HintPair,
                                          continuing parent: OpaquePointer?) throws -> RefinementRecording? {
        if parent != nil {
            guard !Self.automaticRecoveryOnly, Self.earlierReview == nil else { return nil }
        } else if let pinned = Self.earlierReview {
            guard pinned.pass == 2, pinned.candidate.rowID == pair.target.rowID,
                  Self.permitsReviewMedia(pair.target.manifest) else { return nil }
        } else if Self.automaticRecoveryOnly && !Self.isAutomaticRecoveryPath(pair.neighbour.path) {
            return nil
        }
        return try readRefinementRows(batchAudioPath: pair.neighbour.path,
            inputPass: pair.neighbour.hasSettled ? 3 : 1, pinned: nil, continuing: parent)
    }

    private func checkedHintText(_ pair: ConversationAudioLineage.HintPair,
                                 recording: RefinementRecording,
                                 lineage: ConversationAudioLineage,
                                 continuing parent: OpaquePointer? = nil) throws -> String? {
        let neighbour = pair.neighbour, target = pair.target
        guard recording.awaitingContext, recording.retainedWindowedExcerptID == target.rowID,
              recording.source == target.manifest.source, recording.startTime == target.start,
              try RecallSQL.nativeStore(db) == target.manifest.nativeStoreID,
              let checked = try checkedNeighbourTextRows(pair, continuing: parent),
              checked.startTime == neighbour.start, checked.source == neighbour.manifest.source,
              let raw = checked.rows.first, raw.id == neighbour.rowID, raw.batchAudioPath == nil,
              raw.audioPath == neighbour.path, raw.transcriptionPass == 1,
              raw.qualityFlags?.split(separator: ",").contains(Substring(Self.reviewedWordingFlag)) == true,
              lineage.excerptWindows(rowID: target.rowID, manifest: target.manifest, saved: recording.inputText) != nil
        else { return nil }
        if neighbour.hasSettled {
            guard pair.isFollowing, checked.rows.count == checked.orderedInput.count + 1,
                  lineage.matchesPublished(neighbour, original: raw.text, rows: checked.orderedInput) else { return nil }
        } else {
            guard checked.retainedWindowedExcerptID == neighbour.rowID,
                  lineage.excerptWindows(rowID: neighbour.rowID, manifest: neighbour.manifest, saved: checked.inputText) != nil
            else { return nil }
        }
        let words = checked.inputText.split(whereSeparator: \.isWhitespace)
        // All ranges were checked against the original sound. A repeated
        // phrase can cover the nearest one without invalidating the others.
        func triples(_ text: String) -> Set<[Substring]> {
            let fields = AudioRefinementHint.comparableText(text).split(separator: " ")
            return Set(fields.indices.dropLast(2).map { Array(fields[$0..<($0 + 3)]) })
        }
        let existing = pair.isFollowing ? triples(recording.inputText) : []
        for run in pair.options {
            guard run.words.lowerBound >= 0, run.words.upperBound <= words.count else { return nil }
            let snippet = words[run.words].joined(separator: " ")
            guard !AudioRefinementHint.independentContext(snippet, saved: recording.inputText).isEmpty,
                  !pair.isFollowing || existing.isDisjoint(with: triples(snippet)) else { continue }
            return lineage.stillCurrent(pair) ? snippet : nil
        }
        return nil
    }

    private func checkedContextSelection(lineage: ConversationAudioLineage, since cutoff: Date,
        before cursor: AutomaticRefinementCandidate?, through lower: AutomaticRefinementCandidate?,
        excluding paths: [String], until deadline: ContinuousClock.Instant,
        registeredPaths: [String]? = nil, upper: Date? = nil,
        continuing parent: OpaquePointer? = nil) throws -> AutomaticRefinementCandidate? {
        let recoveryOnly = Self.automaticRecoveryOnly
        func targetRows(_ path: String) throws -> RefinementRecording? {
            guard let parent else { return try recordingForRefinement(batchAudioPath: path, inputPass: 1) }
            // The one exact recheck shares its private, stepped SELECT.
            guard !recoveryOnly, Self.earlierReview == nil, registeredPaths == [path] else { return nil }
            return try readRefinementRows(batchAudioPath: path, inputPass: 1, pinned: nil, continuing: parent)
        }
        var selected: AutomaticRefinementCandidate?
        for pair in lineage.checkedPairs() {
            let item = pair.target
            try BackgroundProcessingContext.checkCancellation()
            guard ContinuousClock.now < deadline else { throw AudioContextReadError.budgetExceeded }
            if let upper, Schema.dateToTimestamp(item.start) >= Schema.dateToTimestamp(upper) { continue }
            if let cursor, item.start > Schema.timestampToDate(cursor.start) { continue }
            if let floor = selected ?? lower, item.start < Schema.timestampToDate(floor.start) { break }
            guard item.start >= cutoff, !paths.contains(item.path), registeredPaths?.contains(item.path) ?? true,
                  !recoveryOnly || Self.isAutomaticRecoveryPath(item.path),
                  let recording = try targetRows(item.path),
                  recording.awaitingContext, let row = recording.orderedInput.first else { continue }
            let start = recording.startMilliseconds, end = Schema.dateToTimestamp(row.endTime)
            if let cursor, (start, end, item.rowID) >= (cursor.start, cursor.end, cursor.rowID) { continue }
            if let lower, (start, end, item.rowID) < (lower.start, lower.end, lower.rowID) { continue }
            if let selected {
                if let registeredPaths {
                    guard let currentRank = registeredPaths.firstIndex(of: item.path),
                          let selectedRank = registeredPaths.firstIndex(of: selected.path),
                          currentRank < selectedRank else { continue }
                } else if (start, end, item.rowID) <= (selected.start, selected.end, selected.rowID) { continue }
            }
            if item.path == lower?.path { continue }
            guard try checkedHintText(pair, recording: recording, lineage: lineage, continuing: parent) != nil else { continue }
            let candidate = AutomaticRefinementCandidate(path: item.path, inputPass: 1, start: start, end: end, rowID: item.rowID)
            if !recoveryOnly { return candidate }
            // The lineage is ordered by start time. Use the full cursor key
            // for ties so a later row from the other audio track remains reachable.
            selected = candidate
        }
        return selected
    }

    /// Even a byte-identical prompt cannot switch recordings while a model
    /// is running. Keep only the source rows and transient review identities.
    /// A possible hint from saved speech. Neither a timestamp nor a previous
    /// review flag proves that the two files belong to the same input clock.
    package struct SavedFollowing: Equatable, Sendable {
        package let store: UUID
        package let path: String
        package let start: Date
        package let row: AudioTranscription
    }

    public struct RefinementContext: Equatable, Sendable {
        public let text: String
        fileprivate let rows: [Int64]
        fileprivate let reviews: [UUID]
        fileprivate var mediaCheck: (@Sendable () -> Bool)? = nil
        fileprivate var targetReading: (@Sendable (String) -> Bool)? = nil

        // A following phrase may help recover alignment. It may never supply
        // the words being saved for an earlier recording.
        package fileprivate(set) var savedFollowing: SavedFollowing? = nil
        fileprivate var alternatives: [SavedFollowing] = []

        package var savedCandidates: [SavedFollowing] {
            guard let savedFollowing else { return [] }
            return [savedFollowing] + alternatives
        }

        /// Re-select the exact admitted row before inference and under the
        /// writer. A different candidate with the same words is not enough.
        package func selecting(_ candidate: SavedFollowing?) -> Self? {
            guard let candidate else { return savedFollowing == nil ? self : nil }
            guard let match = savedCandidates.first(where: {
                $0 == candidate && $0.path.utf8.elementsEqual(candidate.path.utf8) &&
                    $0.row.text.utf8.elementsEqual(candidate.row.text.utf8)
            }) else { return nil }
            return Self(text: match.row.text, rows: [match.row.id], reviews: [], savedFollowing: match)
        }
        package var usesFollowingWords: Bool { targetReading != nil || savedFollowing != nil }

        package func supportsWording(_ candidate: String) -> Bool {
            targetReading?(candidate) ?? (savedFollowing == nil)
        }

        /// Only the scheduled media owner can attach a file guard. A missing
        /// target-only match can acknowledge a check but cannot publish words.
        package func verifyingSavedFollowing(media: @escaping @Sendable () -> Bool,
                                              matches: (@Sendable (String) -> Bool)? = nil) -> Self? {
            guard savedFollowing != nil, AudioTranscriptionQueries.canCheckSavedFollowingContext else { return nil }
            var copy = self
            copy.mediaCheck = media
            copy.targetReading = matches
            return copy
        }

        // Synchronous. Safe immediately before native inference, which must
        // never suspend an actor while it owns the model pointer.
        public func admitsMedia() -> Bool { mediaCheck?() ?? (savedFollowing == nil) }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.rows == rhs.rows && lhs.reviews == rhs.reviews && lhs.usesFollowingWords == rhs.usesFollowingWords &&
                lhs.savedFollowing == rhs.savedFollowing && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    /// Prefer confirmed speech. Retained drafts can only offer a previously
    /// corroborated, disjoint excerpt on the same live recording clock.
    public func getNearbyRefinementText(forBatchPath path: String, recording: RefinementRecording) throws -> String? {
        try refinementContext(forBatchPath: path, recording: recording)?.text
    }

    public func refinementContext(forBatchPath path: String, recording: RefinementRecording) throws -> RefinementContext? {
        try nearbyContext(path: path, recording: recording)?.proof
    }

    private func nearbyContext(path: String, recording: RefinementRecording) throws
        -> (proof: RefinementContext, pair: ConversationAudioLineage.HintPair?)? {
        guard !recording.isOlderMixedCaption else { return nil }
        let confirmed = try transcribedContext(path: path, recording: recording)
        if let confirmed, (!recording.awaitingContext && !Self.canCheckSavedFollowingContext) ||
            !AudioRefinementHint.independentContext(confirmed.text, saved: recording.inputText).isEmpty {
            return (confirmed, nil)
        }
        if recording.awaitingContext, let lineage = conversationLineage {
            let pairs = lineage.checkedPairs(for: path)
            if !pairs.isEmpty, try recordingForRefinement(batchAudioPath: path, inputPass: 1) == recording {
                for pair in pairs {
                    guard let text = try checkedHintText(pair, recording: recording, lineage: lineage) else { continue }
                    var proof = RefinementContext(text: text, rows: [pair.neighbour.rowID, pair.target.rowID],
                        reviews: [pair.neighbour.token, pair.target.token],
                        mediaCheck: { [weak lineage] in lineage?.stillCurrent(pair) == true })
                    if pair.isFollowing {
                        proof.targetReading = { [weak lineage] candidate in
                            lineage?.matchesUnprompted(candidate, for: pair) == true
                        }
                    }
                    return (proof, pair)
                }
            }
        }
        if Self.canCheckSavedFollowingContext, let following = try savedFollowingContext(path: path, recording: recording) {
            return (following, nil)
        }
        return confirmed.map { ($0, nil) }
    }

    /// Bound this separately from the usual preceding-context lookup. Only
    /// complete, independently saved sentences can be hints after a restart.
    /// An overlapping batch may have a later sentence, so check the file's
    /// own start too, then require the exact sample clock at media admission.
    private func savedFollowingContext(path: String, recording: RefinementRecording) throws -> RefinementContext? {
        guard recording.awaitingContext || recording.inputPass == 2,
              let last = recording.orderedInput.map(\.endTime).max() else { return nil }
        let store = try RecallSQL.nativeStore(db)
        let sql = "SELECT nearby.id, nearby.batch_audio_path, nearby.transcription_pass "
            + Self.nearbyRefinementSQL(start: "?1", source: "?2", excluding: "?3",
                successorClocks: try RecoveryReviewSources.installed(db), range: .following)
            + " AND nearby.start_time >= ?4 ORDER BY nearby.start_time, nearby.id LIMIT 6;"
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, recording.startMilliseconds)
        sqlite3_bind_text(statement, 2, recording.source.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 3, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 4, Schema.dateToTimestamp(last))
        let saved = recording.inputText
        func triples(_ text: String) -> Set<[Substring]> {
            let words = AudioRefinementHint.comparableText(text).split(separator: " ")
            return Set(words.indices.dropLast(2).map { Array(words[$0...($0 + 2)]) })
        }
        guard saved.utf8.count <= 4_096 else { return nil }
        let current = triples(saved)
        var choices: [SavedFollowing] = []
        while choices.count < 3 {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw DatabaseError.queryExecutionFailed("Unable to read later context") }
            let id = sqlite3_column_int64(statement, 0)
            let file = String(cString: sqlite3_column_text(statement, 1))
            let pass = Int(sqlite3_column_int(statement, 2))
            guard file.utf8.count == sqlite3_column_bytes(statement, 1), file.utf8.count <= 256,
                  file != path, !choices.contains(where: { $0.path == file }),
                  let batch = try readRefinementRows(batchAudioPath: file, inputPass: pass,
                      pinned: nil, continuing: statement), batch.startTime >= last,
                  batch.source == recording.source, let row = batch.orderedInput.first(where: { $0.id == id }),
                  row.startTime >= batch.startTime, row.source == recording.source, row.audioPath == file,
                  row.transcriptStatus == "transcribed", row.audioVariant == "raw",
                  row.text.utf8.count <= 240, TranscriptDisplayText.spokenWords(row.text) != nil,
                  (3...24).contains(row.text.split(whereSeparator: \.isWhitespace).count),
                  current.isDisjoint(with: triples(row.text)),
                  !AudioRefinementHint.independentContext(row.text, saved: saved).isEmpty else { continue }
            choices.append(.init(store: store, path: file, start: batch.startTime, row: row))
        }
        guard let first = choices.first else { return nil }
        return .init(text: first.row.text, rows: [first.row.id], reviews: [],
                     savedFollowing: first, alternatives: Array(choices.dropFirst()))
    }

    private func transcribedContext(path: String, recording: RefinementRecording) throws -> RefinementContext? {
        let successorClocks = try RecoveryReviewSources.installed(db)
        let sql = "SELECT nearby.text, nearby.id " + Self.nearbyRefinementSQL(start: "?1", source: "?2", excluding: "?3",
            successorClocks: successorClocks)
            + " ORDER BY nearby.start_time DESC, nearby.id DESC LIMIT 6;"
        let statement = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, recording.startMilliseconds)
        sqlite3_bind_text(statement, 2, recording.source.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 3, path, -1, SQLITE_TRANSIENT)
        let saved = recording.inputText
        var nearest: RefinementContext?
        var pair: RefinementContext?
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw DatabaseError.queryExecutionFailed("Unable to read refinement context") }
            let part = String(String(cString: sqlite3_column_text(statement, 0)).suffix(240))
            let single = RefinementContext(text: part, rows: [sqlite3_column_int64(statement, 1)], reviews: [])
            guard let newest = nearest else { nearest = single; continue }
            if pair == nil {
                let combined = RefinementContext(text: part + " " + newest.text, rows: single.rows + newest.rows, reviews: [])
                if !AudioRefinementHint.independentContext(combined.text, saved: saved).isEmpty { return combined }
                if AudioRefinementHint.canUseNewerRow(older: part, newer: newest.text, saved: saved) { return newest }
                pair = combined
            } else if !AudioRefinementHint.independentContext(part, saved: saved).isEmpty {
                // Two overlap-only rows can mask real earlier speech. Use a
                // single earlier hint, never splice over the repeated words.
                return single
            }
        }
        // Preserve the overlap-only result when the bounded lookback runs out.
        return pair ?? nearest
    }

    public func automaticNearbyRefinementText(forBatchPath path: String, recording: RefinementRecording) throws -> String? {
        try automaticRefinementContext(forBatchPath: path, recording: recording)?.text
    }

    public func automaticRefinementContext(forBatchPath path: String, recording: RefinementRecording) throws -> RefinementContext? {
        try withContextReadDeadline(automaticRefinement: true) { _ in
            try refinementContext(forBatchPath: path, recording: recording)
        }
    }

    /// Get concatenated text from the batches immediately before and after the given batch.
    public func getNeighborBatchText(forBatchPath: String) throws -> (preceding: String?, following: String?) {
        // First get the start_time of the target batch
        let timeSql = """
            SELECT MIN(start_time) FROM audio_captures
            WHERE batch_audio_path = ? AND source NOT IN ('word')
            AND text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]');
            """

        let timeStmt = try NativeAudioPrivacyRead.prepare(db, sql: timeSql)
        defer { sqlite3_finalize(timeStmt) }

        sqlite3_bind_text(timeStmt, 1, forBatchPath, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(timeStmt) == SQLITE_ROW,
              sqlite3_column_type(timeStmt, 0) != SQLITE_NULL else {
            return (nil, nil)
        }
        let targetTime = sqlite3_column_int64(timeStmt, 0)

        // Get preceding batch text (batch with max start_time < targetTime)
        var precedingSql = """
            SELECT GROUP_CONCAT(text, ' ') FROM audio_captures
            WHERE batch_audio_path = (
                SELECT batch_audio_path FROM audio_captures
                WHERE batch_audio_path IS NOT NULL AND batch_audio_path != ?
                AND source NOT IN ('word')
                AND text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
                AND start_time < ?
                ORDER BY start_time DESC
                LIMIT 1
            )
            AND source NOT IN ('word')
            AND text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
            """
        precedingSql += Self.latestBatchPassPredicate(alias: "audio_captures")
        precedingSql += " ORDER BY start_time ASC;"

        let precStmt = try NativeAudioPrivacyRead.prepare(db, sql: precedingSql, continuing: timeStmt)
        defer { sqlite3_finalize(precStmt) }

        sqlite3_bind_text(precStmt, 1, forBatchPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(precStmt, 2, targetTime)

        let preceding: String?
        if sqlite3_step(precStmt) == SQLITE_ROW, sqlite3_column_type(precStmt, 0) != SQLITE_NULL {
            preceding = String(cString: sqlite3_column_text(precStmt, 0))
        } else {
            preceding = nil
        }

        // Get following batch text (batch with min start_time > targetTime + 30s)
        var followingSql = """
            SELECT GROUP_CONCAT(text, ' ') FROM audio_captures
            WHERE batch_audio_path = (
                SELECT batch_audio_path FROM audio_captures
                WHERE batch_audio_path IS NOT NULL AND batch_audio_path != ?
                AND source NOT IN ('word')
                AND text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
                AND start_time > ? + 30000
                ORDER BY start_time ASC
                LIMIT 1
            )
            AND source NOT IN ('word')
            AND text NOT IN ('', '[silence]', '[hallucination]', '[decode_error]')
            """
        followingSql += Self.latestBatchPassPredicate(alias: "audio_captures")
        followingSql += " ORDER BY start_time ASC;"

        let folStmt = try NativeAudioPrivacyRead.prepare(db, sql: followingSql, continuing: timeStmt)
        defer { sqlite3_finalize(folStmt) }

        sqlite3_bind_text(folStmt, 1, forBatchPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(folStmt, 2, targetTime)

        let following: String?
        if sqlite3_step(folStmt) == SQLITE_ROW, sqlite3_column_type(folStmt, 0) != SQLITE_NULL {
            following = String(cString: sqlite3_column_text(folStmt, 0))
        } else {
            following = nil
        }

        return (preceding, following)
    }

    /// Get count of transcriptions within a time range (lightweight availability check)
    public func getTranscriptionCount(from startDate: Date, to endDate: Date) throws -> Int {
        let sql = """
            SELECT COUNT(*) FROM audio_captures
            WHERE start_time >= ? AND end_time <= ?
            AND source != 'word';
            """

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Schema.dateToTimestamp(startDate))
        sqlite3_bind_int64(stmt, 2, Schema.dateToTimestamp(endDate))

        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }

        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Get total count of transcriptions
    public func getTranscriptionCount() throws -> Int {
        let sql = "SELECT COUNT(*) FROM audio_captures;"

        let stmt = try NativeAudioPrivacyRead.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }

        return Int(sqlite3_column_int(stmt, 0))
    }
}

// MARK: - Audio Transcription Model

/// Ephemeral last-inspected candidate key. It is tied to one reader and exact
/// query scope, including candidates that did not match the selected interval.
/// Order is descending start, end, then row ID, matching the existing V23 index.
/// It is deliberately neither Codable nor an audio evidence reference.
public struct AudioContextCursor: Sendable, Equatable {
    fileprivate let readerID: UUID
    fileprivate let from: Int64
    fileprivate let to: Int64
    fileprivate let source: AudioSource?
    fileprivate let query: String
    fileprivate let conversation: Bool
    fileprivate let start: Int64
    fileprivate let end: Int64
    fileprivate let id: Int64
}

public struct AudioContextPage: Sendable {
    public let entries: [AudioTranscription]
    public let nextCursor: AudioContextCursor?
    /// The candidate limit left unchecked history. A continuation does not
    /// prove another matching row; an empty accepted page can still continue.
    public let scanIncomplete: Bool
    /// Includes an unconsumed raw/matching lookahead, bounded at 512 per request.
    public let scannedCandidates: Int
    public var hasMoreMatches: Bool { nextCursor != nil && !scanIncomplete }

    public init(entries: [AudioTranscription], nextCursor: AudioContextCursor?,
                scanIncomplete: Bool = false, scannedCandidates: Int? = nil) {
        self.entries = entries
        self.nextCursor = nextCursor
        self.scanIncomplete = scanIncomplete
        self.scannedCandidates = scannedCandidates ?? entries.count
    }
}

public struct AudioTranscription: Sendable, Equatable {
    /// The repair owner has finished and explicitly kept the original words.
    /// A pending window, an arbitrary note or a local review receipt is not
    /// evidence of a completed handoff. The query also verifies the raw file.
    package var isRetainedCompanionDraft: Bool {
        guard transcriptionPass == 1, transcriptStatus == "needs_review",
              source.isNativeCaptureTrack, sessionID == nil, confidence == nil, endTime > startTime,
              audioVariant == "raw", batchAudioPath == nil, let audioPath, !audioPath.isEmpty,
              let flags = qualityFlags, text.utf8.count <= 128 * 1024,
              TranscriptDisplayText.spokenWords(text) != nil else { return false }
        switch flags {
        case AudioPreparationMetadata.reviewedWindowedExcerpt, AudioPreparationMetadata.nativeFirstPassPending:
            return detectedLanguage == nil
        case AudioPreparationMetadata.retainedLocalDraft:
            return true
        default:
            // preserveFirstPassDraft keeps the raw attempt's metadata before
            // its terminal receipt. Reject every other token and mixed state.
            var parts = flags.split(separator: ",", omittingEmptySubsequences: false)[...]
            guard parts.popLast() == Substring(AudioPreparationMetadata.retainedLocalDraft),
                  parts.popLast() == "attempts:1", let language = parts.popLast(),
                  language == "language_hint:en" || language == "language_hint:auto",
                  parts.popLast() == "variant:raw" else { return false }
            return parts.isEmpty || parts.elementsEqual(["short_text"]) || parts.elementsEqual(["language_uncertain"])
        }
    }

    public let id: Int64
    public let sessionID: String?
    public let text: String
    public let startTime: Date
    public let endTime: Date
    public let source: AudioSource
    public let confidence: Double?
    public let createdAt: Date
    public let audioPath: String?
    public let batchAudioPath: String?
    public let transcriptStatus: String
    public let detectedLanguage: String?
    public let audioVariant: String
    public let qualityFlags: String?
    public let transcriptionPass: Int

    public init(
        id: Int64,
        sessionID: String?,
        text: String,
        startTime: Date,
        endTime: Date,
        source: AudioSource,
        confidence: Double?,
        createdAt: Date,
        audioPath: String? = nil,
        batchAudioPath: String? = nil,
        transcriptStatus: String = "transcribed",
        detectedLanguage: String? = nil,
        audioVariant: String = "raw",
        qualityFlags: String? = nil,
        transcriptionPass: Int = 1
    ) {
        self.id = id
        self.sessionID = sessionID
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.source = source
        self.confidence = confidence
        self.createdAt = createdAt
        self.audioPath = audioPath
        self.batchAudioPath = batchAudioPath
        self.transcriptStatus = transcriptStatus
        self.detectedLanguage = detectedLanguage
        self.audioVariant = audioVariant
        self.qualityFlags = qualityFlags
        self.transcriptionPass = transcriptionPass
    }
}

// MARK: - Untranscribed Batch Model

public struct UntranscribedBatch: Sendable {
    /// A verified original may publish only while it still owns the pathname.
    /// The final file check runs inside the SQLite transaction.
    public struct VerifiedMedia: Sendable {
        public let rowID: Int64
        public let manifest: AudioMediaManifest
        public let privacyFence: NativeMutationFence?
        package let selectedRecording: AudioTranscription?
        public let isCurrent: @Sendable () -> Bool
        public init(rowID: Int64, manifest: AudioMediaManifest, privacyFence: NativeMutationFence? = nil,
                    selectedRecording: AudioTranscription? = nil, isCurrent: @escaping @Sendable () -> Bool) {
            self.rowID = rowID
            self.manifest = manifest
            self.privacyFence = privacyFence
            self.selectedRecording = selectedRecording
            self.isCurrent = isCurrent
        }
    }
    package fileprivate(set) var selectedPendingRow: AudioTranscription?
    public let id: Int64
    public let startTime: Date
    public let endTime: Date
    public let source: AudioSource
    public let audioPath: String
    public let audioSize: Int64
    package let requiresVerifiedRecoveryPCM: Bool
    package var requiresVerifiedRecoveryMedia: Bool {
        RecoveryReviewSources.isSuccessorPath(audioPath)
    }
    public let startTimeMilliseconds: Int64
    public let endTimeMilliseconds: Int64
    /// The original raw candidate survives process restart and is ranked alongside
    /// later enhancement results. Empty text is still a completed raw attempt.
    public let retainedFirstPass: DetailedTranscriptionResult?
    /// Never seeds sentence timing or quality ranking. A full raw decode must
    /// independently produce its own text before a partial excerpt can be retired.
    public struct Excerpt: Sendable {
        public let text: String
        public let rawAttempted: Bool
    }
    public let windowedExcerpt: Excerpt?
    public var needsFirstPassRepair: Bool { retainedFirstPass != nil }
    /// Exact evidence on recent or reserved repair reads. Other selectors cannot claim a protected slot.
    package fileprivate(set) var hasPendingFaintBlankRepair = false

    /// Build the expected snapshot from the actual committed Live arrival,
    /// never from current text that someone could have edited in the meantime.
    package func replacingBlank(with published: WindowedRecordingExcerpt) -> Self? {
        guard retainedFirstPass?.text.isEmpty == true, windowedExcerpt == nil,
              published.recording.rawBatchID == id, published.recording.source == source,
              published.recording.relativePath.utf8.elementsEqual(audioPath.utf8) else { return nil }
        return Self(id: id, startTime: startTime, endTime: endTime, source: source,
            audioPath: audioPath, audioSize: audioSize, startTimeMilliseconds: startTimeMilliseconds,
            endTimeMilliseconds: endTimeMilliseconds,
            windowedExcerpt: .init(text: published.text, rawAttempted: true),
            requiresVerifiedRecoveryPCM: requiresVerifiedRecoveryPCM)
    }

    /// Same test as the fresh queue. Even an oldest-first selection can be
    /// recent. Rows from manual reads receive no automatic scheduling credit.
    public let hasSpeechPriority: Bool

    public init(
        id: Int64,
        startTime: Date,
        endTime: Date,
        source: AudioSource,
        audioPath: String,
        audioSize: Int64,
        startTimeMilliseconds: Int64? = nil,
        endTimeMilliseconds: Int64? = nil,
        retainedFirstPass: DetailedTranscriptionResult? = nil,
        windowedExcerpt: Excerpt? = nil,
        hasSpeechPriority: Bool = false,
        requiresVerifiedRecoveryPCM: Bool = false
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.source = source
        self.audioPath = audioPath
        self.audioSize = audioSize
        self.startTimeMilliseconds = startTimeMilliseconds ?? Schema.dateToTimestamp(startTime)
        self.endTimeMilliseconds = endTimeMilliseconds ?? Schema.dateToTimestamp(endTime)
        self.retainedFirstPass = retainedFirstPass
        self.windowedExcerpt = windowedExcerpt
        self.hasSpeechPriority = hasSpeechPriority
        self.requiresVerifiedRecoveryPCM = requiresVerifiedRecoveryPCM
    }
}
