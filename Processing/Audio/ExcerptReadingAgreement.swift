import CryptoKit
import Database
import Foundation
import Shared

/// A full reading rejected in favour of a preview may corroborate a later,
/// independent reading. Losing this optional evidence always leaves the
/// ordinary revision rules in force. It never starts a model or stores words.
public final class ExcerptReadingAgreement: @unchecked Sendable {
    private struct Waiting {
        let id = UUID()
        let draft: HashedAuthenticationCode<SHA256>
    }

    private struct Evidence {
        let id = UUID()
        let expires: ContinuousClock.Instant
        let start: Date
        let media: UntranscribedBatch.VerifiedMedia
        let windows: [Range<Int64>]
        let fingerprint: HashedAuthenticationCode<SHA256>
        var waiting: Waiting?
        var timing: PartialTiming?
    }

    /// Recorded only when the quality writer actually retained the excerpt.
    /// No text, prompt or audio. The bounds refer to the original AAC, and
    /// have the same revocation and expiry as the unprompted comparison.
    struct PartialTiming: Sendable {
        fileprivate let id = UUID()
        fileprivate let evidenceID: UUID
        fileprivate let rowID: Int64
        fileprivate let words: [Range<Double>?]
        fileprivate let scores: [Double?]
    }

    struct Completion: Sendable {
        let reading: DetailedTranscriptionResult
        let isCurrent: @Sendable () -> Bool
    }

    private let lock = NSLock()
    private let key = SymmetricKey(size: .bits256)
    private let now: @Sendable () -> ContinuousClock.Instant
    private var recent: [Int64: Evidence] = [:]

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    public func clear() {
        lock.withLock { recent.removeAll() }
    }

    private func fingerprint(saved: String, full: String) -> HashedAuthenticationCode<SHA256>? {
        guard !saved.isEmpty, saved.utf8.count <= 4096,
              let words = TranscriptRevisionQuality.agreementWords(full) else { return nil }
        // Keep the saved draft byte-exact. Use all words of the independent
        // reading, including any words in the overlapping recording interval.
        var message = withUnsafeBytes(of: UInt32(saved.utf8.count).bigEndian) { Data($0) }
        message.append(contentsOf: saved.utf8)
        message.append(contentsOf: words.utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: key)
    }

    /// Only called after committing the exact retained row, before notifying readers.
    func remember(media: UntranscribedBatch.VerifiedMedia, start: Date, saved: String,
                  windows: [Range<Int64>], reading: DetailedTranscriptionResult, waiting: Bool = false) {
        let source = media.manifest.source
        guard source.isNativeCaptureTrack, reading.whisperArchitecture == .small, reading.language == "en",
              (6...256).contains(windows.count), media.manifest.sampleRate == 16_000,
              windows.allSatisfy({ !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= media.manifest.frameCount }),
              media.manifest.sourceRanges.count <= 1024, let fence = media.privacyFence,
              !BackgroundProcessingContext.isCancelled, media.isCurrent(),
              let fingerprint = fingerprint(saved: saved, full: reading.text) else { return }
        let handoff = waiting ? Waiting(draft: HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)) : nil
        let time = now()
        try? fence.withAdmission {
            lock.withLock {
                recent = recent.filter { $0.value.expires > time }
                // Keep row identity unique across tracks while budgeting each native track independently.
                recent[media.rowID] = nil
                let track = recent.lazy.filter { $0.value.media.manifest.source == source }
                if track.count >= 128, let oldest = track.min(by: { $0.value.expires < $1.value.expires }) {
                    recent[oldest.key] = nil
                }
                recent[media.rowID] = Evidence(expires: time.advanced(by: .seconds(900)), start: start,
                                              media: media, windows: windows, fingerprint: fingerprint, waiting: handoff)
            }
        }
    }

    /// When the independent reader was warming, only skip a redundant raw
    /// attempt for this exact repair, still inside its original privacy grant.
    /// Check disk and privacy outside the cache lock, as in confirmation().
    func waitingID(media: UntranscribedBatch.VerifiedMedia, start: Date, saved: String,
                   windows: [Range<Int64>]) -> UUID? {
        guard !BackgroundProcessingContext.isCancelled, !saved.isEmpty, saved.utf8.count <= 4096,
              let prior = lock.withLock({ recent[media.rowID] }), let waiting = prior.waiting,
              prior.expires > now(), prior.start == start, prior.windows == windows,
              let fence = media.privacyFence, prior.media.privacyFence === fence,
              prior.media.manifest == media.manifest, prior.media.isCurrent(), media.isCurrent(),
              waiting.draft == HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)
        else { return nil }
        return try? fence.withAdmission {
            lock.withLock { recent[media.rowID]?.waiting?.id == waiting.id ? waiting.id : nil }
        }
    }

    /// Only after the exact pending-row transaction succeeds. Never extend
    /// the evidence lifetime or activate a replacement for a different turn.
    func activate(rowID: Int64, waitingID: UUID) {
        lock.withLock {
            guard recent[rowID]?.waiting?.id == waitingID else { return }
            recent[rowID]?.waiting = nil
        }
    }

    private func sameReading(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                             privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult) -> Evidence? {
        guard reading.whisperArchitecture == .largeV3Turbo, reading.language == "en",
              !BackgroundProcessingContext.isCancelled,
              let prior = lock.withLock({ recent[rowID] }), prior.waiting == nil,
              prior.expires > now(), prior.start == start, prior.media.privacyFence === privacyFence,
              prior.media.manifest == manifest, prior.media.isCurrent(),
              let fingerprint = fingerprint(saved: saved, full: reading.text),
              prior.fingerprint == fingerprint else { return nil }
        return prior
    }

    /// A protected revision must carry the specific evidence it used through the writer wait.
    /// currentWindows reads the in-memory lineage; the writer checks the saved row in SQLite.
    func confirmation(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                      privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult,
                      windows: [Range<Int64>?]?,
                      currentWindows: @escaping @Sendable () -> [Range<Int64>]?) -> (@Sendable () -> Bool)? {
        guard let prior = sameReading(rowID: rowID, start: start, saved: saved, manifest: manifest,
                                      privacyFence: privacyFence, reading: reading),
              prior.windows.map(Optional.some) == windows else { return nil }
        // The fingerprint still covers the *entire* unprompted reading.
        // Only the original fragment has Live input windows to match against.
        let excerpt: Range<Int>
        if reading.words.count == prior.windows.count {
            excerpt = reading.words.indices
        } else {
            guard let span = TranscriptRevisionQuality.correctionSpan(
                saved: saved, full: reading.text, fieldCount: reading.words.count
            ), span.count == prior.windows.count else { return nil }
            excerpt = span
        }
        let rate = Double(manifest.sampleRate)
        for (word, window) in zip(reading.words[excerpt], prior.windows) {
            guard word.start >= Double(window.lowerBound) / rate, word.start < word.end,
                  word.end <= Double(window.upperBound) / rate else { return nil }
        }
        // The writer invokes this before it joins privacy admission for COMMIT.
        // Do not hold the cache lock while checking the media or lineage.
        let (id, expires, media, inputWindows) = (prior.id, prior.expires, prior.media, prior.windows)
        let isCurrent: @Sendable () -> Bool = { [self] in
            guard !BackgroundProcessingContext.isCancelled, media.isCurrent(),
                  inputWindows == currentWindows() else { return false }
            return lock.withLock {
                recent[rowID]?.id == id && expires > now() && !BackgroundProcessingContext.isCancelled
            }
        }
        guard (try? privacyFence.withAdmission { true }) == true, isCurrent() else { return nil }
        return isCurrent
    }

    /// Two unprompted recognisers agreed on every word. Turbo omitted a
    /// timestamp for exactly one unchanged word before the final phrase.
    /// A later reading may complete the timing, never supply different text.
    func partialTiming(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                       privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult,
                       windows: [Range<Int64>]?) -> PartialTiming? {
        guard reading.wordTimingCoverage == .partial,
              let prior = sameReading(rowID: rowID, start: start, saved: saved, manifest: manifest,
                                      privacyFence: privacyFence, reading: reading),
              let windows, prior.windows == windows, (6...32).contains(windows.count),
              reading.words.count == windows.count - 1, reading.words.allSatisfy({ $0.word.utf8.count <= 256 }),
              let mean = LocalAudioRefinementDecode.revisionConfidence(reading.words), mean >= 0.90,
              let missing = TranscriptRevisionQuality.missingUnchangedPosition(saved: saved, reading: reading)
        else { return nil }
        let rate = Double(manifest.sampleRate)
        var positions = [Range<Double>?](repeating: nil, count: windows.count)
        var scores = [Double?](repeating: nil, count: windows.count)
        var previous = 0.0
        for (offset, word) in reading.words.enumerated() {
            let index = offset < missing ? offset : offset + 1
            let window = windows[index]
            guard previous <= word.start, word.start < word.end,
                  Double(window.lowerBound) / rate <= word.start, word.end <= Double(window.upperBound) / rate,
                  let score = word.confidence, score >= (index >= windows.count - 3 ? 0.90 : 0.65) else { return nil }
            positions[index] = word.start..<word.end
            scores[index] = score
            previous = word.end
        }
        return PartialTiming(evidenceID: prior.id, rowID: rowID, words: positions, scores: scores)
    }

    func didRetain(_ timing: PartialTiming) {
        guard !BackgroundProcessingContext.isCancelled else { return }
        lock.withLock {
            guard recent[timing.rowID]?.id == timing.evidenceID, recent[timing.rowID]?.waiting == nil else { return }
            recent[timing.rowID]?.timing = timing
        }
    }

    /// Return a commit-time check, not permission to copy any words out of
    /// the prompt. Both timed readings must point to the same occurrence.
    func completingTiming(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                          privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult,
                          prompt: String, queries: AudioTranscriptionQueries) -> Completion? {
        guard reading.wordTimingCoverage == .complete,
              let prior = sameReading(rowID: rowID, start: start, saved: saved, manifest: manifest,
                                      privacyFence: privacyFence, reading: reading),
              let timing = prior.timing, timing.words.count == reading.words.count,
              let last = TranscriptRevisionQuality.agreementWords(reading.text)?.split(separator: " ").last,
              prompt.utf8.count <= 4096,
              !prompt.lowercased().split(whereSeparator: { !$0.isLetter }).contains(where: { $0 == last.lowercased() })
        else { return nil }
        // Keep every independent reading position. Only the single missing
        // position may come from the prompted pass, inside the existing gap.
        let rate = Double(manifest.sampleRate)
        var completed = [TranscriptionWord]()
        var previous = 0.0, previousIndependent = 0.0
        for (index, word) in reading.words.enumerated() {
            let window = prior.windows[index]
            let tail = index >= timing.words.count - 3
            guard previous <= word.start, word.start < word.end, Double(window.lowerBound) / rate <= word.start,
                  word.end <= Double(window.upperBound) / rate,
                  let score = word.confidence, score >= (tail ? 0.90 : 0.65), score <= 1 else { return nil }
            let chosen = timing.words[index] ?? (word.start..<word.end)
            guard previousIndependent <= chosen.lowerBound,
                  chosen.overlaps(word.start..<word.end) else { return nil }
            if index == timing.words.count - 1 {
                // A word that just clips the previous reading and runs into
                // the next occurrence must not count. Allow a small common
                // shift only when both preceding independent anchors agree.
                let shift = previous - previousIndependent
                guard let earlier = timing.words[index - 2],
                      abs(shift) <= 0.25,
                      abs(reading.words[index - 2].end - earlier.upperBound - shift) <= 0.05 else { return nil }
                let shared = min(word.end - shift, chosen.upperBound) - max(word.start - shift, chosen.lowerBound)
                let longer = max(word.end - word.start, chosen.upperBound - chosen.lowerBound)
                guard shared >= longer / 2 else { return nil }
            }
            completed.append(.init(word: word.word, start: chosen.lowerBound, end: chosen.upperBound,
                                   confidence: min(score, timing.scores[index] ?? score)))
            previous = word.end
            previousIndependent = chosen.upperBound
        }
        let current: @Sendable () -> Bool = { [self] in
            guard !BackgroundProcessingContext.isCancelled, prior.expires > now(), prior.media.isCurrent(),
                  prior.windows == queries.excerptWindows(rowID: rowID, manifest: manifest, saved: saved)
            else { return false }
            return lock.withLock { recent[rowID]?.timing?.id == timing.id }
        }
        guard current() else { return nil }
        return Completion(reading: .init(text: reading.text, words: completed, language: reading.language,
            duration: reading.duration, wordTimingCoverage: .complete, whisperArchitecture: reading.whisperArchitecture),
            isCurrent: current)
    }
}
