import Darwin
import Foundation
import Shared
import Database
import Storage

public struct AudioRefinementMediaReader: Sendable {
    let agreement: ExcerptReadingAgreement?
    let privacyPermit: @Sendable () throws -> NativeMutationFence?
    fileprivate let read: @Sendable (String, AudioSource) async throws -> (AudioMediaManifest, Data)
    private let authorizeLegacy: @Sendable (DateInterval) async throws -> Void

    public init(agreement: ExcerptReadingAgreement? = nil,
                privacyPermit: @escaping @Sendable () throws -> NativeMutationFence? = { nil },
                authorizeLegacy: @escaping @Sendable (DateInterval) async throws -> Void = { _ in throw AudioRefinementMediaError.changed },
                read: @escaping @Sendable (String, AudioSource) async throws -> (AudioMediaManifest, Data)) {
        self.agreement = agreement
        self.privacyPermit = privacyPermit
        self.authorizeLegacy = authorizeLegacy
        self.read = read
    }

    func decode(path: String, source: AudioSource, file: URL, version: SavedAACVersion,
                legacy: (root: URL, start: Date)?) async throws -> (AudioFileDecoder.DecodedAudio, NativeMutationFence?, AudioMediaManifest?) {
        try BackgroundProcessingContext.checkCancellation()
        let manifest: AudioMediaManifest
        let bytes: Data
        do {
            (manifest, bytes) = try await read(path, source)
        } catch AudioRefinementMediaError.missingManifest(let fence) {
            guard SavedAACVersion(file) == version else { throw AudioRefinementMediaError.changed }
            guard !AudioTranscriptionQueries.automaticRecoveryOnly, let legacy else {
                throw AudioRefinementMediaError.missingManifest(fence)
            }
            let audio = try await decodeLegacy(path: path, source: source, version: version, legacy: legacy, fence: fence)
            return (audio, fence, nil)
        }
        guard manifest.relativePath == path, manifest.source == source, manifest.sampleRate == 16_000,
              AudioTranscriptionQueries.permitsReviewMedia(manifest),
              SavedAACVersion(file) == version else {
            throw AudioRefinementMediaError.changed
        }
        let audio: AudioFileDecoder.DecodedAudio
        if AudioRecoveryPath.isRecording(path) {
            audio = try AudioFileDecoder.decodeRecoveryPCM(bytes, expectedFrames: manifest.frameCount)
        } else if manifest.hasRecoveryPCMOrigin {
            audio = try AudioFileDecoder.decodeVerifiedALAC(bytes, expectedFrames: manifest.frameCount)
        } else {
            audio = try AudioFileDecoder.decodeVerified(bytes, expectedFrames: manifest.frameCount)
        }
        try BackgroundProcessingContext.checkCancellation()
        return (audio, nil, manifest)
    }

    struct FollowingFiles: Sendable {
        let target: AudioMediaManifest
        let neighbour: AudioMediaManifest
        let targetVersion: SavedAACVersion
        let neighbourVersion: SavedAACVersion
        let current: @Sendable () -> Bool
    }

    /// This is a second proof, never a second input to recognition. Reopen
    /// both registrations after inference. File versions and the privacy
    /// epoch remain testable synchronously through native submit and COMMIT.
    func followingFiles(for cue: AudioTranscriptionQueries.SavedFollowing,
                        recording: AudioTranscriptionQueries.RefinementRecording,
                        original: AudioMediaManifest, root: URL, version: SavedAACVersion,
                        privacy: NativeMutationFence) async throws -> FollowingFiles? {
        func clock(_ manifest: AudioMediaManifest) -> LiveAudioSampleIdentity? {
            guard manifest.source == recording.source, manifest.nativeStoreID == cue.store,
                  manifest.sourceRanges.count == 1, let slice = manifest.sourceRanges.first,
                  slice.batchStartSample == 0, slice.source.isValid,
                  slice.source.sampleRate == manifest.sampleRate, slice.source.sampleCount == manifest.frameCount,
                  manifest.privacySampleMap?.boot == original.privacySampleMap?.boot else { return nil }
            if let map = manifest.privacySampleMap {
                guard map.frames(in: 0..<UInt64.max, boot: map.boot, frameCount: manifest.frameCount) == 0..<manifest.frameCount
                else { return nil }
            }
            return slice.source
        }
        guard !AudioTranscriptionQueries.automaticRecoveryOnly, AudioTranscriptionQueries.earlierReview == nil,
              let a = clock(original), cue.path != original.relativePath, cue.path.hasPrefix("audio/"),
              !cue.path.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                  $0.isEmpty || $0 == "." || $0 == ".."
              }) else { return nil }
        try BackgroundProcessingContext.checkCancellation()
        try privacy.withAdmission {}
        let laterURL = root.appendingPathComponent(cue.path)
        let firstURL = root.appendingPathComponent(original.relativePath)
        guard let laterVersion = SavedAACVersion(laterURL),
              version.device != laterVersion.device || version.inode != laterVersion.inode else { return nil }
        let later = try await read(cue.path, recording.source).0
        guard let b = clock(later), later.relativePath.utf8.elementsEqual(cue.path.utf8),
              original.id != later.id, a.continuityID == b.continuityID,
              a.recordingGeneration == b.recordingGeneration, a.approximateOrigin == b.approximateOrigin,
              a.startSample + a.sampleCount <= b.startSample, b.startSample - a.startSample <= 30 * 16_000,
              abs(cue.start.timeIntervalSince(recording.startTime) -
                  Double(b.startSample - a.startSample) / 16_000) <= 0.002,
              cue.row.startTime >= cue.start, cue.row.endTime > cue.row.startTime,
              cue.row.endTime.timeIntervalSince(cue.start) <= Double(b.sampleCount) / 16_000 + 0.001 else { return nil }
        let current: @Sendable () -> Bool = {
            AudioRefinementMediaReader.accessIsCurrent(privacy) &&
                SavedAACVersion(firstURL) == version && SavedAACVersion(laterURL) == laterVersion
        }
        guard current() else { return nil }
        return .init(target: original, neighbour: later, targetVersion: version,
                     neighbourVersion: laterVersion, current: current)
    }

    func confirmFollowingFiles(_ files: FollowingFiles) async throws -> Bool {
        guard files.current() else { return false }
        for manifest in [files.target, files.neighbour] {
            try BackgroundProcessingContext.checkCancellation()
            guard try await read(manifest.relativePath, manifest.source).0 == manifest else { return false }
        }
        return files.current()
    }

    static func accessIsCurrent(_ fence: NativeMutationFence?) -> Bool {
        do {
            try fence?.withAdmission {}
            return true
        } catch {
            return false
        }
    }

    private func decodeLegacy(path: String, source: AudioSource, version: SavedAACVersion,
                              legacy: (root: URL, start: Date), fence: NativeMutationFence) async throws -> AudioFileDecoder.DecodedAudio {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let isRecoveryPCM = AudioRecoveryPath.isRecording(path)
        guard parts.count == 5, parts[0] == "audio", !path.contains("\0"), path.utf8.count <= 1_024,
              parts[1].utf8.count == 4, parts[2].utf8.count == 2, parts[3].utf8.count == 2,
              parts[1...3].allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              isRecoveryPCM || ((parts[4].hasPrefix("sentence_") || parts[4].hasPrefix("batch_")) && parts[4].hasSuffix(".m4a")),
              version.size > 0, version.size <= 16 * 1_024 * 1_024 else { throw AudioRefinementMediaError.changed }
        let root = legacy.root.resolvingSymlinksInPath().standardizedFileURL
        let file = root.appendingPathComponent(path)
        func requireCurrentFile() throws {
            try BackgroundProcessingContext.checkCancellation()
            try fence.withAdmission {
                guard SavedAACVersion(file) == version else { throw AudioRefinementMediaError.changed }
            }
        }
        try requireCurrentFile()
        let bytes = try Self.readLegacyBytes(root: root, parts: parts, version: version)
        try requireCurrentFile()
        let audio = try isRecoveryPCM ? AudioFileDecoder.decodeRecoveryPCM(bytes) : AudioFileDecoder.decodeLegacyAAC(bytes)
        // A recording can run past its last visible sentence. Check the entire decoded interval.
        try await authorizeLegacy(.init(start: legacy.start, duration: audio.duration))
        do {
            _ = try await read(path, source)
            throw AudioRefinementMediaError.changed
        } catch AudioRefinementMediaError.missingManifest(let current) {
            try current.withAdmission {}
        }
        try requireCurrentFile()
        return audio
    }

    /// Pin the same regular file for the complete read without following a symlink
    /// in any recording path component. The decoder never reopens the pathname.
    private static func readLegacyBytes(root: URL, parts: [Substring], version: SavedAACVersion) throws -> Data {
        var directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AudioRefinementMediaError.changed }
        defer { close(directory) }
        for part in parts.dropLast() {
            let child = openat(directory, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw AudioRefinementMediaError.changed }
            close(directory)
            directory = child
        }
        let descriptor = openat(directory, String(parts[4]), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AudioRefinementMediaError.changed }
        defer { close(descriptor) }
        func originalFileIsOpen() -> Bool {
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                && info.st_dev == version.device && info.st_ino == version.inode && info.st_size == version.size
                && info.st_ctimespec.tv_sec == version.changedSeconds && info.st_ctimespec.tv_nsec == version.changedNanos
        }
        guard originalFileIsOpen() else { throw AudioRefinementMediaError.changed }
        let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var bytes = Data()
        bytes.reserveCapacity(Int(version.size))
        while bytes.count < Int(version.size) {
            try BackgroundProcessingContext.checkCancellation()
            let remaining = Int(version.size) - bytes.count
            guard let chunk = try reader.read(upToCount: min(remaining, 65_536)), !chunk.isEmpty else {
                throw AudioRefinementMediaError.changed
            }
            bytes.append(chunk)
        }
        guard originalFileIsOpen() else { throw AudioRefinementMediaError.changed }
        return bytes
    }
}

public enum AudioRefinementMediaError: Error {
    case missingManifest(NativeMutationFence)
    case changed
}

enum LocalAudioRefinementDecode {
    /// A request can be cancelled while it waits for the governor, the
    /// model actor or a cold model load. Attribute work at the native call,
    /// once per request even if an accelerator falls back to the CPU.
    private final class Submission: @unchecked Sendable {
        let admitted: @Sendable () -> Bool
        private let lock = NSLock()
        private var started = false

        let automaticAdmission: NativeMutationFence?

        init(automatic: Bool, admitted: @escaping @Sendable () -> Bool) {
            self.automaticAdmission = automatic ? AudioTranscriptionQueries.automaticReviewAdmission : nil
            self.admitted = admitted
        }

        func submit() throws {
            try BackgroundProcessingContext.checkCancellation()
            guard admitted() else { throw CancellationError() }
            // Admission can read power or route state. Recheck both grants
            // after it returns, outside that callback and before any native
            // work. Close and submit must agree on who spent this turn.
            func markStarted() throws {
                try BackgroundProcessingContext.checkCancellation()
                lock.withLock { started = true }
            }
            if let automaticAdmission {
                try automaticAdmission.withAdmission(markStarted)
            } else {
                try markStarted()
            }
        }
        var wasSubmitted: Bool { lock.withLock { started } }
    }

    @TaskLocal private static var submission: Submission?

    /// The CPU shortcut is reserved for an admitted background review. A
    /// direct call, a manual request or dictation keeps the ordinary decoder.
    static func willSubmitNativeReview() throws -> Bool {
        guard let submission else { return false }
        try submission.submit()
        return scheduledReviewOwnsPermit
    }

    /// Only a scheduling hint for loading. The submission check above must
    /// still validate and spend the grant immediately before native decoding.
    static var scheduledReviewOwnsPermit: Bool {
        submission?.automaticAdmission != nil && BackgroundProcessingContext.permit != nil &&
            !BackgroundProcessingContext.explicitRequest
    }

    @TaskLocal static var promptSource: AudioTranscriptionQueries.RefinementContext?

    static func checkPromptSource() throws {
        if promptSource?.admitsMedia() == false { throw CancellationError() }
    }

    static func comparableText(_ value: String) -> String {
        AudioRefinementHint.comparableText(value)
    }

    /// Copy the live fragment or accepted reading bounds before inference.
    /// A long read can outlive the cache. These are recording-relative checks,
    /// never playback destinations.
    static func excerptWindows(for recording: AudioTranscriptionQueries.RefinementRecording,
                               manifest: AudioMediaManifest?,
                               queries: AudioTranscriptionQueries) -> [Range<Double>?]? {
        guard let manifest, manifest.sampleRate > 0,
              let windows = queries.liveReadingWindows(for: recording, manifest: manifest) else { return nil }
        return windowTimes(windows, sampleRate: manifest.sampleRate)
    }

    static func windowTimes(_ windows: [Range<Int64>?], sampleRate: Int) -> [Range<Double>?] {
        let rate = Double(sampleRate)
        return windows.map { window in
            window.map { Double($0.lowerBound) / rate ..< Double($0.upperBound) / rate }
        }
    }

    static func playbackSentences(_ sentences: [SentenceSegmenter.Sentence], candidate: String,
                                  for recording: AudioTranscriptionQueries.RefinementRecording,
                                  windows: [Range<Double>?]?, duration: TimeInterval) -> [SentenceSegmenter.Sentence] {
        // After restart, additions that preserve the existing words can still
        // help. Without their original positions, open the whole recording.
        guard recording.hasLiveWordOrigin, windows?.contains(nil) != false else { return sentences }
        return SentenceSegmenter.segment(words: [], fullText: candidate, fallbackDuration: duration)
    }

    static func run(_ audio: AudioFileDecoder.DecodedAudio, service: any TranscriptionProtocol,
                    prompt: String?, dispatch: inout AutomaticReviewDispatch,
                    automatic: Bool = false,
                    admitted: @escaping @Sendable () -> Bool = { true }) async throws -> AudioTranscriptionDecision {
        let request = Submission(automatic: automatic, admitted: admitted)
        let result: DetailedTranscriptionResult
        do {
            try BackgroundProcessingContext.checkCancellation()
            result = try await $submission.withValue(request) {
                try await service.transcribeWithTimestamps(audio.data, wordLevel: true,
                                                           initialPrompt: prompt, languageHint: nil)
            }
            // A returned reading is proof for non-Whisper implementations too.
            dispatch = .submitted
        } catch {
            if request.wasSubmitted {
                dispatch = .submitted
            } else if error is CancellationError || BackgroundProcessingContext.isCancelled {
                dispatch = .interrupted
            } else {
                dispatch = .unavailable
            }
            throw error
        }
        try BackgroundProcessingContext.checkCancellation()
        let activity = AudioSpeechActivityPolicy.evaluate(audio.data, sampleRate: audio.sampleRate, channels: 1)
        let assessment = AudioTranscriptQualityPolicy.assess(text: result.text, language: result.language, activity: activity)
        return .init(transcription: result, status: assessment.status, audioVariant: .raw,
                     languageHint: .auto, qualityFlags: assessment.flags, attempts: 1)
    }

    /// Length alone labels even a clear short answer as needing review.
    /// End the comparison only on exact agreement backed by each spoken word.
    static func agreesWithShortReply(_ saved: String, result: DetailedTranscriptionResult,
                                      duration: TimeInterval) -> Bool {
        let fields = saved.split(whereSeparator: \.isWhitespace)
        guard result.wordTimingCoverage == .complete, result.language == "en", result.text == saved,
              (1...2).contains(fields.count), result.words.count == fields.count,
              saved.first != "(", saved.first != "[", saved.first != "*" else { return false }
        var edge = 0.0
        for (field, word) in zip(fields, result.words) {
            guard field == word.word.trimmingCharacters(in: .whitespacesAndNewlines),
                  edge <= word.start, word.start < word.end, word.end <= duration,
                  let confidence = word.confidence, (0.90...1).contains(confidence) else { return false }
            edge = word.end
        }
        return true
    }

    static func revisionConfidence(_ words: [TranscriptionWord]) -> Double? {
        // A detached comma can have its own time range but no lexical
        // probability. It should neither veto nor strengthen a correction.
        // Keep signs, currency and unidentified fields subject to the gate.
        var total = 0.0
        var count = 0
        for index in words.indices {
            if TranscriptRevisionQuality.isProsePunctuation(at: index, in: words) { continue }
            guard let score = words[index].confidence, (0...1).contains(score) else { return nil }
            total += score
            count += 1
        }
        return count > 0 ? total / Double(count) : nil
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

/// Each pass tracks its scans independently and shares one retry cooldown.
struct AutomaticRefinementProgression {
    typealias Candidate = AudioTranscriptionQueries.AutomaticRefinementCandidate
    private var cursor: Candidate?
    private var recentCursor: Candidate?
    private var resumeRecentAfterTimeout = false
    private var oldestRecentCursor: Candidate?
    private var checkOldestHead = false
    private var oldestHeadCursor: Candidate?
    private var missedCursor: Candidate?
    private var checkMissedHead = false
    private var missedHeadCursor: Candidate?
    private var historicalCursor: Candidate?
    private var newestRecentPicks = 0
    private var scanTurns = 0
    private var cooldown: [String: ContinuousClock.Instant] = [:]
    private var selectionIncomplete = false
    private var recoveryOnly = false

    var before: Candidate? { scanTurns >= 3 ? nil : cursor }

    /// Two bounds select one rolling interval. A single bound retains the
    /// existing fresh or oldest-backlog selection and its own cursor.
    static func scope(since: Date?, before: Date?) -> AudioTranscriptionQueries.AutomaticRefinementScope? {
        switch (since, before) {
        case let (lower?, upper?): return .missed(since: lower, before: upper)
        case let (lower?, nil): return .newestSince(lower)
        case let (nil, upper?): return .oldestBefore(upper)
        case (nil, nil): return nil
        }
    }

    mutating func exclusions(at now: ContinuousClock.Instant) -> [String] {
        cooldown = cooldown.filter { $0.value > now }
        return Array(cooldown.keys)
    }

    mutating func selectForReview(inputPass: Int, scope: AudioTranscriptionQueries.AutomaticRefinementScope,
                                  freshOnly: Bool, requireNearbyContext: Bool,
                                  component: String, reader: AutomaticAudioReviewReader) async throws -> Candidate? {
        if AudioTranscriptionQueries.earlierReview != nil {
            // The earlier-recording probe owns its own cursors. Never displace
            // an interrupted WAVE scan with an unrelated AAC row.
            let paths = exclusions(at: .now)
            let result = try await reader().selectAutomaticRefinement(inputPass: inputPass, scope: scope,
                cursor: nil, excluding: paths, requireNearbyContext: requireNearbyContext)
            guard case .candidate(let current) = result,
                  current == AudioTranscriptionQueries.earlierReview?.candidate else { return nil }
            return current
        }
        // A cursor on the narrower queue can cross unexamined ordinary audio.
        // Discard it when the companion configuration changes or a manual
        // request temporarily opens the full set.
        if recoveryOnly != AudioTranscriptionQueries.automaticRecoveryOnly {
            self = Self()
            recoveryOnly = AudioTranscriptionQueries.automaticRecoveryOnly
        }
        // An explicit review may follow a few screened pages in one turn.
        // Leave the cursor for the next request when its bounded scan ends.
        let explicit = BackgroundProcessingContext.explicitRequest
        let searchTurns = explicit ? 3 : 1
        var wrapScan: Bool
        switch scope {
        case .oldestBefore: wrapScan = explicit && historicalCursor != nil
        case .missed: wrapScan = explicit && missedCursor != nil
        default: wrapScan = false
        }
        for _ in 0..<searchTurns {
            let candidate = try await select(inputPass: inputPass, scope: scope, freshOnly: freshOnly,
                requireNearbyContext: requireNearbyContext, component: component, reader: reader)
            if let candidate { return candidate }
            if !selectionIncomplete {
                guard wrapScan else { return nil }
                wrapScan = false
            }
        }
        if explicit { throw AudioContextReadError.budgetExceeded }
        return nil
    }

    private mutating func select(inputPass: Int, scope: AudioTranscriptionQueries.AutomaticRefinementScope,
                                 freshOnly: Bool, requireNearbyContext: Bool,
                                 component: String, reader: AutomaticAudioReviewReader) async throws -> Candidate? {
        selectionIncomplete = false
        let excluded = exclusions(at: .now)
        // Scanning an already reviewed page should not cost an entire model
        // turn. Up to three pages share the original 250 ms selection budget.
        let automatic = !BackgroundProcessingContext.explicitRequest
        let limit = ContinuousClock.now.advanced(by: .milliseconds(250))
        let inherited = AudioTranscriptionQueries.reviewSelectionDeadline
        let deadline = automatic ? min(inherited ?? limit, limit) : inherited
        func read(_ scope: AudioTranscriptionQueries.AutomaticRefinementScope,
                  before: Candidate?) async throws -> AudioTranscriptionQueries.AutomaticRefinementSelection {
            let selection = try await Self.retryBusyRead(until: deadline) {
                try await reader().selectAutomaticRefinement(inputPass: inputPass, scope: scope,
                    cursor: before, excluding: excluded, requireNearbyContext: requireNearbyContext)
            }
            try BackgroundProcessingContext.checkCancellation()
            return selection
        }

        // Keep the chronological catch-up cursor separate from the reverse
        // scan for yesterday's missed speech. Checkpoint every completed
        // page, including when the following read times out.
        switch scope {
        case .oldestBefore, .missed:
            let missed: Bool
            if case .missed = scope { missed = true } else { missed = false }
            // Completed first passes can arrive above the saved descending
            // position. Alternate a head check with an uninterrupted older
            // turn, still using at most three pages and the same deadline.
            let refresh = automatic && missed && checkMissedHead && missedCursor != nil
            if automatic && missed { checkMissedHead = !refresh }
            for page in 0..<(automatic && missed ? 3 : 1) {
                let checkingHead = refresh && page == 0
                let position = missed ? missedCursor : historicalCursor
                switch try await read(scope, before: checkingHead ? missedHeadCursor : position) {
                case .candidate(let candidate):
                    if checkingHead {
                        missedHeadCursor = nil
                        return candidate
                    }
                    if missed { missedCursor = candidate } else { historicalCursor = candidate }
                    return candidate
                case .scanIncomplete(let boundary):
                    if checkingHead {
                        missedHeadCursor = boundary
                        continue
                    }
                    if missed { missedCursor = boundary } else { historicalCursor = boundary }
                    selectionIncomplete = true
                    let page = missed ? "missed_page_scanned" : "historical_page_scanned"
                    Log.debug("[\(component)] phase=selection outcome=\(page)", category: .processing)
                case .exhausted:
                    if missed {
                        missedCursor = nil
                        missedHeadCursor = nil
                        checkMissedHead = false
                    } else { historicalCursor = nil }
                    selectionIncomplete = false
                    return nil
                }
            }
            return nil
        default: break
        }

        guard freshOnly, case .newestSince(let recentSince) = scope else {
            let selection = try await read(scope, before: before)
            return take(selection, component: component)
        }

        // After two newest-first picks, reserve a bounded page for recordings
        // near the recent cutoff that could age into the backlog.
        let reservedOldest = newestRecentPicks == 2
        var oldestReads = 0
        if reservedOldest {
            newestRecentPicks = 0
            // After a committed turn, look behind the ascending cursor for a
            // late first pass. A dense prefix gets a separate continuation.
            // Do not spend the whole reservation reading it again.
            if automatic && checkOldestHead {
                checkOldestHead = false
                oldestReads += 1
                switch try await read(.oldestSince(recentSince), before: oldestHeadCursor) {
                case .candidate(let candidate):
                    oldestHeadCursor = nil
                    return candidate
                case .scanIncomplete(let boundary):
                    oldestHeadCursor = boundary
                case .exhausted:
                    oldestHeadCursor = nil
                }
            }
            oldestReads += 1
            switch try await read(.oldestSince(recentSince), before: oldestRecentCursor) {
            case .candidate(let candidate):
                oldestRecentCursor = candidate
                return candidate
            case .scanIncomplete(let boundary):
                oldestRecentCursor = boundary
                selectionIncomplete = true
                Log.debug("[\(component)] phase=selection outcome=oldest_recent_page_scanned", category: .processing)
            case .exhausted:
                oldestRecentCursor = nil
                oldestHeadCursor = nil
                checkOldestHead = false
            }
        }

        // A slow head can spend the whole budget, even if it returned
        // a page. Give that continuation one fresh budget before checking
        // the head again. A slow continuation must not starve new speech.
        let resumeFirst = automatic && resumeRecentAfterTimeout && recentCursor != nil && !reservedOldest
        let pendingOldestPage = selectionIncomplete
        if automatic { resumeRecentAfterTimeout = false }
        var continuing = resumeFirst
        let pages = (automatic ? 3 : 2) - oldestReads
        for _ in 0..<pages {
            let selection: AudioTranscriptionQueries.AutomaticRefinementSelection
            do {
                selection = try await read(scope, before: continuing ? recentCursor : nil)
            } catch AudioContextReadError.budgetExceeded {
                try BackgroundProcessingContext.checkCancellation()
                if automatic && !resumeFirst && recentCursor != nil { resumeRecentAfterTimeout = true }
                throw AudioContextReadError.budgetExceeded
            }
            switch selection {
            case .candidate(let candidate):
                if continuing { recentCursor = candidate }
                newestRecentPicks += 1
                return candidate
            case .scanIncomplete(let boundary):
                if continuing || recentCursor == nil { recentCursor = boundary }
                continuing = true
                selectionIncomplete = true
            case .exhausted:
                recentCursor = nil
                selectionIncomplete = pendingOldestPage
                // On a catch-up turn with no more pages, still give any
                // new speech a chance within the same deadline.
                if resumeFirst && continuing { continuing = false; continue }
                return nil
            }
            Log.debug("[\(component)] phase=selection outcome=recent_page_scanned", category: .processing)
        }
        return nil
    }

    mutating func advance(_ candidate: Candidate, needsCooldown: Bool, at now: ContinuousClock.Instant = .now,
                          moveCursor: Bool = true) {
        // A committed row no longer competes for this pass. The next oldest
        // turn should see speech which became eligible behind it. Keep the
        // continuation for full screened pages and unsuccessful attempts.
        if !needsCooldown, oldestRecentCursor == candidate { checkOldestHead = true }
        if moveCursor && AudioTranscriptionQueries.earlierReview == nil {
            if before != nil || cursor == nil { cursor = candidate; scanTurns += 1 }
            else { scanTurns = 0 }
        }
        if needsCooldown {
            if cooldown[candidate.path] == nil, cooldown.count >= 64, let oldest = cooldown.min(by: { $0.value < $1.value }) {
                cooldown.removeValue(forKey: oldest.key)
            }
            cooldown[candidate.path] = now.advanced(by: .seconds(120))
        }
    }

    /// A head refresh must not replace an older, unfinished scan. It also
    /// must not put any recording on cooldown just for being inspected.
    mutating func take(_ selection: AudioTranscriptionQueries.AutomaticRefinementSelection,
                       component: String) -> Candidate? {
        switch selection {
        case .candidate(let candidate):
            return candidate
        case .scanIncomplete(let boundary):
            advance(boundary, needsCooldown: false)
            selectionIncomplete = true
            Log.debug("[\(component)] phase=selection reason=scan_continues", category: .processing)
        case .exhausted:
            reachedEnd()
            Log.debug("[\(component)] phase=selection reason=no_eligible_candidate", category: .processing)
        }
        return nil
    }

    static func deferralReason(_ error: Error) -> String? {
        switch error {
        case AudioContextReadError.connectionBusy: return "connection_busy"
        case AudioContextReadError.budgetExceeded: return "read_budget_exceeded"
        case AudioPrivacyIntervalError.unavailable: return "privacy_read_unavailable"
        default: return nil
        }
    }

    static func retryBusyRead<T: Sendable>(
        until deadline: ContinuousClock.Instant? = AudioTranscriptionQueries.reviewSelectionDeadline,
        _ read: @Sendable () async throws -> T
    ) async throws -> T {
        func attempt() async throws -> T {
            try BackgroundProcessingContext.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline { throw AudioContextReadError.budgetExceeded }
            return try await AudioTranscriptionQueries.$reviewSelectionDeadline.withValue(deadline) {
                try await read()
            }
        }
        do {
            return try await attempt()
        } catch AudioContextReadError.connectionBusy {
            try BackgroundProcessingContext.checkCancellation()
            if let deadline, ContinuousClock.now.advanced(by: .milliseconds(20)) >= deadline {
                throw AudioContextReadError.budgetExceeded
            }
            try await Task.sleep(for: .milliseconds(20))
            return try await attempt()
        }
    }

    mutating func reachedEnd() {
        if before != nil { cursor = nil }
        scanTurns = 0
    }
}

extension BackgroundProcessingContext {
    static var isCancelled: Bool { (try? checkCancellation()) == nil }
}

enum AudioRefinementPhase: String {
    case recording
    case context
    case media
    case inference
    case commit
}

/// A selected row incurs database work, but only a model request spends
/// a turn in the six-lane recording rotation.
public enum AutomaticReviewDispatch: Sendable, Equatable {
    case noRequest
    case interrupted
    case unavailable
    case submitted

    public var shouldRetryPreparedRecording: Bool { self == .interrupted || self == .unavailable }
}

/// One scheduled lane may look past two unusable candidates, never past a
/// model call. The extra data reads share the original selection deadline.
struct RefinementScreening {
    private let inherited = AudioTranscriptionQueries.reviewSelectionDeadline
    private let deadline: ContinuousClock.Instant
    private(set) var selected = 0
    private var screened = 0

    init(now: ContinuousClock.Instant = .now) {
        let limit = now.advanced(by: .milliseconds(250))
        deadline = min(inherited ?? limit, limit)
    }

    var attempts: Int { selected - screened }
    var isExtraAutomaticLookup: Bool { screened > 0 && !BackgroundProcessingContext.explicitRequest }
    var selectionDeadline: ContinuousClock.Instant? {
        BackgroundProcessingContext.explicitRequest && screened == 0 ? inherited : deadline
    }
    var lookupDeadline: ContinuousClock.Instant? { screened == 0 ? inherited : deadline }

    func canSelect(at now: ContinuousClock.Instant = .now) -> Bool {
        screened == 0 || (selected < 3 && now < deadline)
    }

    mutating func select() { selected += 1 }
    mutating func skipBeforeInference() { screened += 1 }
}

enum AudioRefinementBatchResult {
    enum AbsentInput: String { case file = "missing_file", manifest = "missing_manifest" }
    case absentInput(AbsentInput)
    case unavailableSource(phase: AudioRefinementPhase)
    case deferred(phase: AudioRefinementPhase, reason: String = "cancelled")
    case refined(sentenceCount: Int)
    case skipped(reason: String)
    case keptExisting(reason: String, contextSnapshot: AudioTranscriptionQueries.RefinementContext? = nil,
                      legacyFence: NativeMutationFence? = nil,
                      timing: ExcerptReadingAgreement.PartialTiming? = nil,
                      checkedHint: AudioTranscriptionQueries.CheckedHint? = nil,
                      proposal: LocalWordingProposals.Offer? = nil)
    case failed(phase: AudioRefinementPhase, reason: String)

    /// fileExists alone cannot distinguish a missing file from denied access.
    /// A file disappearing between checks is a changed source, not a stable gap.
    static func missingFile(_ url: URL, version: SavedAACVersion?, automatic: Bool,
                            privacy: NativeMutationFence?) -> Self {
        var info = stat()
        guard automatic, !BackgroundProcessingContext.explicitRequest, version == nil,
              lstat(url.path, &info) != 0, errno == ENOENT else {
            return .failed(phase: .media, reason: "missing_file")
        }
        guard !BackgroundProcessingContext.isCancelled, AudioRefinementMediaReader.accessIsCurrent(privacy)
        else { return .deferred(phase: .media) }
        return .absentInput(.file)
    }

    static func mediaFailure(_ error: Error, automatic: Bool, requiresManifest: Bool,
                             privacy: NativeMutationFence?) -> Self {
        if error is CancellationError || BackgroundProcessingContext.isCancelled { return .deferred(phase: .media) }
        if automatic, !BackgroundProcessingContext.explicitRequest,
           case AudioRefinementMediaError.missingManifest(let fence) = error {
            guard AudioRefinementMediaReader.accessIsCurrent(privacy), AudioRefinementMediaReader.accessIsCurrent(fence)
            else { return .deferred(phase: .media) }
            return .absentInput(.manifest)
        }
        return .failed(phase: .media, reason: requiresManifest ? "unverified_refinement_media" : "decode_failed")
    }

    var diagnostic: String {
        switch self {
        case .absentInput(let reason):
            return "phase=media reason=\(reason.rawValue) outcome=screened"
        case .unavailableSource(let phase):
            return "phase=\(phase.rawValue) reason=source_unavailable"
        case .deferred(let phase, let reason):
            return "phase=\(phase.rawValue) reason=\(reason) outcome=deferred"
        case .refined(let count):
            return "phase=commit outcome=committed sentences=\(count)"
        case .skipped(let reason):
            return "phase=quality reason=\(reason) outcome=skipped"
        case .keptExisting(let reason, _, _, _, _, _):
            return "phase=quality reason=\(reason) outcome=kept_existing"
        case .failed(let phase, let reason):
            return "phase=\(phase.rawValue) reason=\(reason) outcome=failed"
        }
    }
}

/// Look first for current speech, then for missed speech from the past week.
/// Together they may use three attempts before the oldest backlog gets a turn.
public struct AudioReviewPriority: Sendable {
    public static let recentWindow: TimeInterval = 15 * 60
    public enum Lane: Hashable, Sendable {
        case recentQuality, recentContext, missedQuality, missedContext, historicalQuality, historicalContext

        public func bounds(recentSince cutoff: Date) -> (since: Date?, before: Date?) {
            switch self {
            case .recentQuality, .recentContext: return (cutoff, nil)
            case .missedQuality, .missedContext:
                let admission = cutoff.addingTimeInterval(AudioReviewPriority.recentWindow)
                return (admission.addingTimeInterval(-AudioTranscriptionQueries.missedReviewWindow), cutoff)
            case .historicalQuality, .historicalContext: return (nil, cutoff)
            }
        }
    }

    private var recentAttempts = 0
    private var offeredRecentContext = false
    private var freshSinceMissedCheck = 0
    private var missedQualityAttempts = 0
    private var historicalContextFirst = false

    public init() {}

    public var owesHistoricalTurn: Bool { recentAttempts == 3 }

    /// A failed model load cannot be repaired by immediately running the
    /// same worker for the five other queues. End this permit without
    /// consuming its place. An ineligible context still yields to quality.
    public mutating func runAutomaticTurn(recentOnly: Bool = false, recoveringMissed: Lane? = nil,
        attempt: @Sendable (Lane) async -> AutomaticReviewDispatch) async {
        struct Unavailable: Error {}
        do {
            try await runTurn(recentOnly: recentOnly, recoveringMissed: recoveringMissed) { lane in
                let outcome = await attempt(lane)
                if outcome == .unavailable { throw Unavailable() }
                return outcome == .submitted
            }
        } catch {
            Log.warning("[AudioRevision] phase=inference reason=recogniser_unavailable", category: .processing)
        }
    }

    public mutating func runTurn(recentOnly: Bool = false, recoveringMissed: Lane? = nil,
                                 attempt: @Sendable (Lane) async throws -> Bool) async rethrows {
        // Looking for work can be interrupted at any await. Keep the
        // reservation until a worker actually starts, even if the grant
        // is revoked during the search. A started attempt counts once.
        var next = self
        if try await next.serveTurn(recentOnly: recentOnly, recoveringMissed: recoveringMissed, attempt: attempt) {
            self = next
        }
    }

    private mutating func serveTurn(recentOnly: Bool, recoveringMissed: Lane?,
                                    attempt: @Sendable (Lane) async throws -> Bool) async rethrows -> Bool {
        let historyDue = owesHistoricalTurn
        if !historyDue, try await tryRecent(attempt, recoveringMissed: recentOnly ? nil : recoveringMissed) {
            recentAttempts += 1
            return true
        }
        guard !recentOnly, !BackgroundProcessingContext.isCancelled else { return false }

        recentAttempts = 0
        offeredRecentContext = false
        let historical: [Lane] = historicalContextFirst
            ? [.historicalContext, .historicalQuality] : [.historicalQuality, .historicalContext]
        for lane in historical {
            guard !BackgroundProcessingContext.isCancelled else { return false }
            if try await attempt(lane) {
                historicalContextFirst = lane == .historicalQuality
                return true
            }
        }

        guard historyDue, try await tryRecent(attempt) else { return false }
        recentAttempts = 1
        return true
    }

    private mutating func tryRecent(_ attempt: @Sendable (Lane) async throws -> Bool,
                                    recoveringMissed: Lane? = nil) async rethrows -> Bool {
        // While all six queues stay busy, reserve the second slot of every
        // third group for missed reviews. The first and third remain fresh,
        // and the oldest work still has the fourth. An empty scan costs no turn.
        let missedDue = recentAttempts == 1 && freshSinceMissedCheck >= 7
        // A slow decoder can hit the same short deadline on every missed
        // turn. Use the second slot of an existing longer grant to revisit
        // the lane once. Its first submission has already paid for its place
        // in the quality/context rotation. No row or earlier permit is reused.
        var offered: Lane?
        // A normal missed turn, especially a due context read, comes first.
        if !missedDue, recentAttempts == 1, freshSinceMissedCheck >= 3, let retry = recoveringMissed,
           retry == .missedQuality || retry == .missedContext {
            guard !BackgroundProcessingContext.isCancelled else { return false }
            if try await attempt(retry) {
                freshSinceMissedCheck = 0
                return true
            }
            offered = retry
        }
        if missedDue, try await tryMissed(attempt, excluding: offered) { return true }
        let contextDue = recentAttempts == 2 && !offeredRecentContext
        let recent: [Lane] = contextDue ? [.recentContext, .recentQuality] : [.recentQuality, .recentContext]
        for lane in recent {
            guard !BackgroundProcessingContext.isCancelled else { return false }
            if lane == .recentContext { offeredRecentContext = true }
            if try await attempt(lane) {
                freshSinceMissedCheck = min(7, freshSinceMissedCheck + 1)
                return true
            }
        }
        guard !missedDue else { return false }
        return try await tryMissed(attempt, excluding: offered)
    }

    private mutating func tryMissed(_ attempt: @Sendable (Lane) async throws -> Bool,
                                    excluding: Lane?) async rethrows -> Bool {
        freshSinceMissedCheck = 0
        // While missed second readings are plentiful, reserve every third
        // attempt here for contextual review of those recordings.
        let missed: [Lane] = missedQualityAttempts >= 2
            ? [.missedContext, .missedQuality] : [.missedQuality, .missedContext]
        for lane in missed where lane != excluding {
            guard !BackgroundProcessingContext.isCancelled else { return false }
            if try await attempt(lane) {
                missedQualityAttempts = lane == .missedQuality ? min(2, missedQualityAttempts + 1) : 0
                return true
            }
        }
        return false
    }
}

/// All automatic preflight reads use committed state. Only the writer may
/// publish, after checking the recording, privacy and context again.
public protocol AutomaticAudioReviewReading: Sendable {
    func selectAutomaticRefinement(inputPass: Int, scope: AudioTranscriptionQueries.AutomaticRefinementScope,
        cursor: AudioTranscriptionQueries.AutomaticRefinementCandidate?, excluding: [String],
        requireNearbyContext: Bool) async throws -> AudioTranscriptionQueries.AutomaticRefinementSelection
    func automaticRecordingForRefinement(batchAudioPath: String, inputPass: Int) async throws
        -> AudioTranscriptionQueries.RefinementRecording?
    func automaticRefinementContext(forBatchPath: String, recording: AudioTranscriptionQueries.RefinementRecording)
        async throws -> AudioTranscriptionQueries.RefinementContext?
}

extension AutomaticAudioReviewReading {
    public func selectAutomaticRefinement(inputPass: Int, recentSince: Date,
        before: AudioTranscriptionQueries.AutomaticRefinementCandidate?, excluding: [String],
        requireNearbyContext: Bool) async throws -> AudioTranscriptionQueries.AutomaticRefinementSelection {
        try await selectAutomaticRefinement(inputPass: inputPass, scope: .newestSince(recentSince),
            cursor: before, excluding: excluding, requireNearbyContext: requireNearbyContext)
    }
}

extension AudioTranscriptionQueries: AutomaticAudioReviewReading {
    public func selectAutomaticRefinement(inputPass: Int, scope: AutomaticRefinementScope,
        cursor: AutomaticRefinementCandidate?, excluding: [String],
        requireNearbyContext: Bool) throws -> AutomaticRefinementSelection {
        try automaticRefinementSelection(inputPass: inputPass, scope: scope,
            cursor: cursor, excluding: excluding, requireNearbyContext: requireNearbyContext,
            includeReviewedFirstPass: inputPass == 2)
    }
}

public typealias AutomaticAudioReviewReader = @Sendable () async throws -> any AutomaticAudioReviewReading

public actor AudioRefinementManager {

    private let transcriptionService: any TranscriptionProtocol
    private let transcriptionQueries: AudioTranscriptionQueries
    private let audioWriter: AudioSegmentWriter
    private let storageRoot: URL
    private let mediaReader: AudioRefinementMediaReader?
    private let automaticReader: AutomaticAudioReviewReader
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
        public let deferredCount: Int
        public let keptCount: Int
        public let skippedCount: Int
        public let failedCount: Int
        public let totalSentences: Int
        public internal(set) var automaticDispatch: AutomaticReviewDispatch = .noRequest
        /// A successful automatic lookup found no eligible recording. Failed
        /// or deferred preparation is deliberately not an empty selection.
        public internal(set) var emptySelection = false
    }

    public init(
        transcriptionService: any TranscriptionProtocol,
        transcriptionQueries: AudioTranscriptionQueries,
        audioWriter: AudioSegmentWriter,
        storageRoot: URL,
        mediaReader: AudioRefinementMediaReader? = nil,
        automaticReader: AutomaticAudioReviewReader? = nil
    ) {
        self.transcriptionService = transcriptionService
        self.transcriptionQueries = transcriptionQueries
        self.audioWriter = audioWriter
        self.storageRoot = storageRoot
        self.mediaReader = mediaReader
        self.automaticReader = automaticReader ?? { transcriptionQueries }
    }

    /// Process all pass-1 transcriptions that can be refined
    public func processAllPendingRefinements(maxBatches: Int? = nil, recentSince: Date? = nil,
                                              freshOnly: Bool = false, historicalBefore: Date? = nil,
                                              olderCaptionPower: (@Sendable () -> Bool)? = nil) async -> RefinementResult {
        guard !isRunning else {
            Log.warning("[AudioRefinement] Already running, skipping", category: .processing)
            return RefinementResult(attemptedCount: 0, refinedCount: 0,
                deferredCount: BackgroundProcessingContext.explicitRequest ? 1 : 0,
                keptCount: 0, skippedCount: 0, failedCount: 0, totalSentences: 0)
        }

        let scope = AutomaticRefinementProgression.scope(since: recentSince, before: historicalBefore)
        let batchLimit = scope == nil ? maxBatches.map { max($0, 0) } : min(max(maxBatches ?? 1, 0), 1)
        if batchLimit == 0 {
            return RefinementResult(attemptedCount: 0, refinedCount: 0, deferredCount: 0, keptCount: 0, skippedCount: 0, failedCount: 0, totalSentences: 0)
        }

        isRunning = true
        defer { isRunning = false }

        var totalRefined = 0
        var totalDeferred = 0
        var totalKept = 0
        var totalSkipped = 0
        var totalFailed = 0
        var totalSentences = 0
        var batchesInCycle = 0
        var attemptedBatchPaths = Set<String>()
        var screening = RefinementScreening()
        var dispatch = AutomaticReviewDispatch.noRequest
        var emptySelection = false
        var attemptedBatches: Int { screening.attempts }

        processingLoop: while !Task.isCancelled {
            if let batchLimit, attemptedBatches >= batchLimit { break }
            guard screening.canSelect() else { break }
            if scope == nil, await yieldToPass1IfNeeded() {
                continue
            }
            if Task.isCancelled { break }

            if scope != nil, BackgroundProcessingContext.isCancelled {
                Log.debug("[AudioRefinement] phase=selection reason=cancelled", category: .processing)
                break
            }

            // Only a supplementary read shares the remainder of the selection
            // budget. A timeout there must not cool down an untouched recording.
            let retryPoint = scope != nil ? automaticProgress : nil
            let batchPaths: [String]
            var automaticCandidate: AutomaticRefinementProgression.Candidate? = nil
            do {
                if let scope {
                    var progress = automaticProgress
                    defer { automaticProgress = progress }
                    let selected = try await AudioTranscriptionQueries.$reviewSelectionDeadline.withValue(screening.selectionDeadline) {
                        try await progress.selectForReview(inputPass: 1, scope: scope,
                            freshOnly: freshOnly, requireNearbyContext: false, component: "AudioRefinement",
                            reader: automaticReader)
                    }
                    guard let candidate = selected else {
                        emptySelection = screening.selected == 0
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
                if error is CancellationError || BackgroundProcessingContext.isCancelled {
                    totalDeferred += 1
                    Log.info("[AudioRefinement] phase=selection reason=cancelled", category: .processing)
                } else if let reason = AutomaticRefinementProgression.deferralReason(error) {
                    totalDeferred += 1
                    Log.info("[AudioRefinement] phase=selection reason=\(reason) outcome=deferred", category: .processing)
                } else {
                    totalFailed += 1
                    Log.error("[AudioRefinement] phase=selection reason=candidate_query_failed", category: .processing)
                }
                break
            }

            guard !batchPaths.isEmpty else { break }

            for batchPath in batchPaths {
                if let batchLimit, attemptedBatches >= batchLimit { break }

                if automaticCandidate == nil {
                    if Task.isCancelled { break }
                    if await yieldToPass1IfNeeded() || Task.isCancelled { break }
                }

                attemptedBatchPaths.insert(batchPath)
                screening.select()
                var committed = false
                var retryUnattempted = false
                // Release the turn even when a read or inference is interrupted.
                defer {
                    if let retryPoint, dispatch != .submitted,
                       BackgroundProcessingContext.isCancelled || dispatch.shouldRetryPreparedRecording {
                        // No speech ran. Retry the prepared row without
                        // classifying it as a media failure.
                        automaticProgress = retryPoint
                        if dispatch != .unavailable { dispatch = .interrupted }
                    } else if retryUnattempted, screening.isExtraAutomaticLookup, let retryPoint {
                        automaticProgress = retryPoint
                        screening.skipBeforeInference()
                    } else if let automaticCandidate {
                        automaticProgress.advance(automaticCandidate, needsCooldown: !committed,
                                                  moveCursor: !freshOnly && historicalBefore == nil)
                    }
                }

                let recording: AudioTranscriptionQueries.RefinementRecording
                let privacyFence: NativeMutationFence?
                do {
                    privacyFence = try mediaReader?.privacyPermit()
                    let original: AudioTranscriptionQueries.RefinementRecording?
                    if automaticCandidate != nil {
                        original = try await AutomaticRefinementProgression.retryBusyRead(until: screening.lookupDeadline) { [automaticReader] in
                            try await automaticReader().automaticRecordingForRefinement(batchAudioPath: batchPath, inputPass: 1)
                        }
                        try BackgroundProcessingContext.checkCancellation()
                    } else {
                        original = try await transcriptionQueries.recordingForRefinement(batchAudioPath: batchPath, inputPass: 1)
                    }
                    guard let original, automaticCandidate?.matchesOlderCaptionSelection(original) != false else {
                        if BackgroundProcessingContext.explicitRequest { totalDeferred += 1 }
                        else { totalFailed += 1 }
                        Log.info("[AudioRefinement] phase=recording reason=recording_unavailable", category: .processing)
                        continue
                    }
                    recording = original
                } catch {
                    if error is CancellationError || BackgroundProcessingContext.isCancelled {
                        totalDeferred += 1
                        Log.info("[AudioRefinement] phase=recording reason=cancelled", category: .processing)
                    } else if automaticCandidate != nil, let reason = AutomaticRefinementProgression.deferralReason(error) {
                        if case AudioContextReadError.budgetExceeded = error { retryUnattempted = true }
                        totalDeferred += 1
                        Log.info("[AudioRefinement] phase=recording reason=\(reason) outcome=deferred", category: .processing)
                    } else {
                        totalFailed += 1
                        Log.error("[AudioRefinement] phase=recording reason=recording_query_failed", category: .processing)
                    }
                    break processingLoop
                }
                let fileURL = storageRoot.appendingPathComponent(batchPath)
                let version = SavedAACVersion(fileURL)
                let admitted: @Sendable () -> Bool = { [older = recording.isOlderMixedCaption] in
                    !older || olderCaptionPower?() == true
                }
                let mediaIsCurrent: @Sendable () -> Bool = { admitted() && SavedAACVersion(fileURL) == version }
                let result = await processSingleBatch(batchPath, recording: recording, dispatch: &dispatch, fileURL: fileURL,
                    fileVersion: version, privacyFence: privacyFence, scoped: scope != nil, admitted: admitted)
                if case .failed = result {
                    Log.error("[AudioRefinement] \(result.diagnostic)", category: .processing)
                } else {
                    Log.info("[AudioRefinement] \(result.diagnostic)", category: .processing)
                }
                switch result {
                case .absentInput:
                    totalFailed += 1
                    screening.skipBeforeInference()
                    continue
                case .unavailableSource(let phase):
                    if phase == .commit, BackgroundProcessingContext.explicitRequest { totalDeferred += 1 }
                    else { totalFailed += 1 }
                case .deferred:
                    totalDeferred += 1
                    break processingLoop
                case .refined(let sentenceCount):
                    committed = true
                    totalRefined += 1
                    totalSentences += sentenceCount
                case .keptExisting(let reason, _, let legacyFence, let timing, let checkedHint, let proposal):
                    do {
                        try BackgroundProcessingContext.checkCancellation()
                        committed = try await transcriptionQueries.markWordingReviewed(batchAudioPath: batchPath,
                            expected: recording, needsContext: !recording.isOlderMixedCaption && reason != "no_local_improvement",
                            checkedHint: checkedHint,
                            privacyFence: privacyFence ?? legacyFence, mediaIsCurrent: {
                                mediaIsCurrent() && AudioRefinementMediaReader.accessIsCurrent(legacyFence)
                            })
                        if committed, let timing { mediaReader?.agreement?.didRetain(timing) }
                        if committed, let proposal { mediaReader?.agreement?.proposals.didRetain(proposal) }
                    } catch {
                        if !BackgroundProcessingContext.isCancelled, !(error is CancellationError),
                           AutomaticRefinementProgression.deferralReason(error) == nil {
                            totalFailed += 1
                            Log.error("[AudioRevision] outcome=review_receipt_failed", category: .processing)
                            continue
                        }
                    }
                    if committed { totalKept += 1 }
                    else {
                        totalDeferred += 1
                        Log.info("[AudioRevision] outcome=review_receipt_deferred", category: .processing)
                    }
                case .skipped(let reason):
                    totalSkipped += 1
                    if automaticCandidate == nil {
                        await retireBatchCandidate(batchPath, status: .refinementSkipped, reason: reason, recording: recording,
                            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent)
                    }
                case .failed(_, let reason):
                    totalFailed += 1
                    if automaticCandidate == nil {
                        await retireBatchCandidate(batchPath, status: .refinementFailed, reason: reason, recording: recording,
                            privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent)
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

        if screening.selected > 0 {
            Log.info("[AudioRefinement] Complete: attempted=\(attemptedBatches) deferred=\(totalDeferred) kept=\(totalKept) skipped=\(totalSkipped) \(totalRefined) refined, \(totalFailed) failed, \(totalSentences) sentences", category: .processing)
        }
        return RefinementResult(
            attemptedCount: attemptedBatches,
            refinedCount: totalRefined,
            deferredCount: totalDeferred,
            keptCount: totalKept,
            skippedCount: totalSkipped,
            failedCount: totalFailed,
            totalSentences: totalSentences,
            automaticDispatch: dispatch,
            emptySelection: emptySelection
        )
    }

    public var isCurrentlyRunning: Bool {
        return isRunning
    }

    // MARK: - Private

    private func processSingleBatch(_ batchPath: String, recording: AudioTranscriptionQueries.RefinementRecording,
                                    dispatch: inout AutomaticReviewDispatch, fileURL: URL, fileVersion: SavedAACVersion?,
                                    privacyFence: NativeMutationFence?, scoped: Bool,
                                    admitted: @escaping @Sendable () -> Bool) async -> AudioRefinementBatchResult {
        guard !BackgroundProcessingContext.isCancelled else { return .deferred(phase: .recording) }
        // 1. Resolve batch audio path
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .missingFile(fileURL, version: fileVersion, automatic: scoped && mediaReader != nil, privacy: privacyFence)
        }

        // 2. Decode the original recording
        guard let fileVersion else { return .unavailableSource(phase: .media) }
        let requiresManifest = scoped || recording.requiresRegisteredMedia
        let manual = BackgroundProcessingContext.explicitRequest
        let decoded: AudioFileDecoder.DecodedAudio
        let legacyFence: NativeMutationFence?
        let originalManifest: AudioMediaManifest?
        do {
            try privacyFence?.withAdmission {}
            if requiresManifest {
                guard let mediaReader else { return .deferred(phase: .media, reason: "reader_unavailable") }
                let legacy = manual && !recording.requiresRegisteredMedia ? (storageRoot, recording.startTime) : nil
                (decoded, legacyFence, originalManifest) = try await mediaReader.decode(path: batchPath, source: recording.source, file: fileURL,
                    version: fileVersion, legacy: legacy)
            } else {
                decoded = try AudioFileDecoder.decodeToPCM(fileURL: fileURL)
                legacyFence = nil
                originalManifest = nil
            }
            guard SavedAACVersion(fileURL) == fileVersion else { return .unavailableSource(phase: .media) }
        } catch {
            return .mediaFailure(error, automatic: scoped, requiresManifest: requiresManifest, privacy: privacyFence)
        }

        if recording.isOlderMixedCaption {
            guard scoped, !manual, privacyFence != nil, let manifest = originalManifest,
                  recording.matchesOlderCaptionMedia(manifest, fileSize: fileVersion.size) else {
                return .unavailableSource(phase: .media)
            }
        }
        let sampleWindows = originalManifest.flatMap {
            transcriptionQueries.liveReadingWindows(for: recording, manifest: $0)
        }
        let windows = originalManifest.flatMap { manifest in
            sampleWindows.map { LocalAudioRefinementDecode.windowTimes($0, sampleRate: manifest.sampleRate) }
        }
        guard admitted() else {
            dispatch = .interrupted
            return .deferred(phase: .inference, reason: "power_changed")
        }
        // This is the independent reading of the target audio. Neighbour
        // prompts belong to pass three, which verifies them again at commit.
        let decision: AudioTranscriptionDecision
        do {
            try privacyFence?.withAdmission {}
            try legacyFence?.withAdmission {}
            if scoped {
                decision = try await LocalAudioRefinementDecode.run(decoded, service: transcriptionService,
                    prompt: nil, dispatch: &dispatch, automatic: !manual && mediaReader != nil, admitted: admitted)
            } else {
                decision = try await AudioTranscriptionRetryPipeline.transcribeBest(
                    audioData: decoded.data, sampleRate: decoded.sampleRate, channels: 1,
                    transcriptionService: transcriptionService, wordLevel: true, initialPrompt: nil)
            }
            try BackgroundProcessingContext.checkCancellation()
            try privacyFence?.withAdmission {}
            try legacyFence?.withAdmission {}
        } catch {
            if error is CancellationError || BackgroundProcessingContext.isCancelled { return .deferred(phase: .inference) }
            return .failed(phase: .inference, reason: "transcription_failed")
        }
        guard admitted() else { return .deferred(phase: .inference, reason: "power_changed") }
        let transcription = decision.transcription


        // Split only when the original recording supports every word location.
        let sentences = SentenceSegmenter.segment(
            words: transcription.words,
            fullText: transcription.text,
            fallbackDuration: decoded.duration,
            wordTimingCoverage: transcription.wordTimingCoverage
        )


        let saved = recording.inputText
        let candidate = decision.shouldStoreText ? sentences.map(\.text).joined(separator: " ") : ""
        let neighbours = transcriptionQueries.neighbouringSpeech(for: recording)
        func assessQuality(corroborated: Bool = false) -> TranscriptRevisionQuality {
            TranscriptRevisionQuality.evaluateRecording(stage: .quality, saved: saved, candidate: candidate,
                result: transcription, candidateIsClean: decision.status == .transcribed,
                verifiedExcerptDuration: recording.isRetainedWindowedExcerpt ? decoded.duration : nil,
                corroboratedFullReading: corroborated, excerptWindows: windows,
                liveReadingDuration: recording.hasLiveWordOrigin && !recording.isRetainedWindowedExcerpt ? decoded.duration : nil)
                .checkingSharedAudio(neighbours,
                    stage: .quality, saved: saved, candidate: candidate, reading: transcription, timed: true)
        }
        // A legacy caption is not a trusted draft. The sole permissible
        // change is an exact independent timed reading of the spoken words.
        // A failed match ends this check without feeding any later prompt.
        let caption: AudioTranscriptionQueries.OlderCaptionEvidence?
        if recording.isOlderMixedCaption {
            // The registered original may have been replaced or withdrawn
            // during inference. Check it for both promotion and a kept receipt.
            do {
                guard let mediaReader, let originalManifest,
                      try await mediaReader.read(batchPath, recording.source).0 == originalManifest,
                      SavedAACVersion(fileURL) == fileVersion, admitted() else {
                    return .deferred(phase: .commit, reason: "older_caption_source_changed")
                }
                try privacyFence?.withAdmission {}
            } catch { return .deferred(phase: .commit, reason: "older_caption_source_changed") }
            let matched = OlderCaptionReview.accepts(saved: saved, candidate: candidate,
                decision: decision, duration: decoded.duration)
            Log.info("[AudioRevision] stage=quality older_caption_match=\(matched)", category: .processing)
            guard matched else { return .keptExisting(reason: "older_caption_unconfirmed", legacyFence: legacyFence) }
            guard let originalManifest, let proof = AudioTranscriptionQueries.OlderCaptionEvidence(recording: recording,
                    manifest: originalManifest, fileSize: fileVersion.size, reading: transcription) else {
                return .deferred(phase: .commit, reason: "older_caption_source_changed")
            }
            caption = proof
        } else {
            caption = nil
        }
        let ordinaryQuality = assessQuality()
        let agreementIsCurrent: (@Sendable () -> Bool)?
        var partialTiming: ExcerptReadingAgreement.PartialTiming?
        if !ordinaryQuality.accept, scoped, !manual, decision.status == .transcribed, decision.qualityFlags.isEmpty,
           decision.audioVariant == .raw, decision.attempts == 1, let privacyFence, let originalManifest,
           let rowID = recording.retainedWindowedExcerptID, let agreement = mediaReader?.agreement {
            let currentWindows: @Sendable () -> [Range<Int64>]? = { [transcriptionQueries] in
                transcriptionQueries.excerptWindows(rowID: rowID, manifest: originalManifest, saved: saved)
            }
            agreementIsCurrent = agreement.confirmation(rowID: rowID, start: recording.startTime, saved: saved,
                manifest: originalManifest, privacyFence: privacyFence, reading: transcription,
                windows: sampleWindows, currentWindows: currentWindows)
            if transcription.wordTimingCoverage == .partial, candidate == transcription.text {
                partialTiming = agreement.partialTiming(rowID: rowID, start: recording.startTime, saved: saved,
                    manifest: originalManifest, privacyFence: privacyFence, reading: transcription, windows: currentWindows())
            }
            // Keep the ordinary timing ticket when available. The fallback
            // only supports a spelling edit and cannot complete word timing.
            if partialTiming == nil {
                partialTiming = agreement.spellingTiming(rowID: rowID, start: recording.startTime, saved: saved,
                    manifest: originalManifest, privacyFence: privacyFence, reading: transcription, windows: currentWindows())
            }
        } else {
            agreementIsCurrent = nil
        }
        let quality = agreementIsCurrent == nil ? ordinaryQuality : assessQuality(corroborated: true)
        if !recording.isOlderMixedCaption {
            Log.info("[AudioRevision] " + quality.diagnostic, category: .processing)
        }
        if scoped, recording.hasLiveWordOrigin, !recording.isRetainedWindowedExcerpt,
           decision.status == .transcribed, decision.qualityFlags.isEmpty, !saved.isEmpty, saved == candidate {
            // Agreement needs no new timestamp. Keep the current link and
            // finish this review without queuing a fictional disagreement.
            return .keptExisting(reason: "no_local_improvement", legacyFence: legacyFence)
        }
        if recording.isUnmarkedShortReply {
            let agreed = originalManifest != nil && decision.status == .needsReview &&
                decision.qualityFlags == ["short_text"] && decision.audioVariant == .raw && decision.attempts == 1 &&
                LocalAudioRefinementDecode.agreesWithShortReply(saved, result: transcription, duration: decoded.duration)
            return .keptExisting(reason: agreed ? "no_local_improvement" : "revision_quality", legacyFence: legacyFence)
        }
        guard quality.accept || caption != nil else {
            var hint: AudioTranscriptionQueries.CheckedHint?
            var proposal: LocalWordingProposals.Offer?
            if scoped, !manual, decision.status == .transcribed, decision.qualityFlags.isEmpty,
               decision.audioVariant == .raw, decision.attempts == 1, let privacyFence, let originalManifest,
               let id = recording.retainedWindowedExcerptID,
               let bounds = transcriptionQueries.excerptWindows(rowID: id, manifest: originalManifest, saved: saved) {
                proposal = mediaReader?.agreement?.proposals.prepare(rowID: id, start: recording.startTime,
                    saved: saved, manifest: originalManifest, version: fileVersion, privacy: privacyFence,
                    reading: transcription, windows: bounds, agreement: mediaReader?.agreement)
                let unprompted = transcription.whisperArchitecture == .largeV3Turbo &&
                    transcription.language == "en" && transcription.text.utf8.elementsEqual(candidate.utf8)
                hint = .init(manifest: originalManifest, runs: CheckedContextWords.runs(saved: saved,
                    windows: bounds, reading: transcription, frameCount: originalManifest.frameCount),
                    unprompted: unprompted ? candidate : nil)
            }
            return .keptExisting(reason: "revision_quality", legacyFence: legacyFence, timing: partialTiming,
                                 checkedHint: hint, proposal: proposal)
        }
        if scoped, !recording.isOlderMixedCaption,
           LocalAudioRefinementDecode.comparableText(candidate) == LocalAudioRefinementDecode.comparableText(saved) {
            return .keptExisting(reason: "no_local_improvement", legacyFence: legacyFence)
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

        for sentence in LocalAudioRefinementDecode.playbackSentences(sentences, candidate: candidate,
            for: recording, windows: windows, duration: decoded.duration) {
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
            return .skipped(reason: "empty_replacement_batch")
        }

        // 11. Atomically insert pass-2 records and remove pass-1 replacements.
        do {
            try BackgroundProcessingContext.checkCancellation()
            let inserted = try await transcriptionQueries.replacePass1RecordsForBatch(
                batchAudioPath: batchPath,
                with: transcriptionsBatch, expectedRecording: recording, olderCaption: caption,
                privacyFence: privacyFence ?? legacyFence, mediaIsCurrent: { [transcriptionQueries] in
                    admitted() && SavedAACVersion(fileURL) == fileVersion && AudioRefinementMediaReader.accessIsCurrent(legacyFence)
                        && agreementIsCurrent?() != false
                        && transcriptionQueries.neighbouringSpeech(for: recording) == neighbours
                }
            )
            guard !inserted.isEmpty else {
                // The writer also returns an empty receipt when it rolls back a revoked permit.
                if BackgroundProcessingContext.isCancelled { return .deferred(phase: .commit) }
                if agreementIsCurrent != nil { return .deferred(phase: .commit, reason: "corroborated_revision_stale") }
                return .unavailableSource(phase: .commit)
            }
            NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil)
            return .refined(sentenceCount: inserted.count)
        } catch {
            if error is CancellationError || BackgroundProcessingContext.isCancelled { return .deferred(phase: .commit) }
            return .failed(phase: .commit, reason: "replace_failed")
        }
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
        privacyFence: NativeMutationFence?, mediaIsCurrent: @escaping @Sendable () -> Bool
    ) async {
        do {
            try BackgroundProcessingContext.checkCancellation()
            _ = try await transcriptionQueries.markBatchRefinementAttempted(
                batchAudioPath: batchPath,
                transcriptionPass: 1,
                transcriptStatus: status.rawValue,
                qualityFlag: reason, expectedRecording: recording,
                privacyFence: privacyFence, mediaIsCurrent: mediaIsCurrent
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
