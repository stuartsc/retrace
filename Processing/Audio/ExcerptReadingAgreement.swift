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

    // One in-memory receipt for the exact occurrence. The two raw readings
    // must independently locate it. A contextual reading alone never suffices.
    fileprivate struct InteriorPosition: Sendable {
        let signature: HashedAuthenticationCode<SHA256>
        let span: Range<Double>

        func agrees(with other: Self) -> Bool {
            guard signature == other.signature else { return false }
            let a = span, b = other.span
            let shared = min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound)
            let longest = max(a.upperBound - a.lowerBound, b.upperBound - b.lowerBound)
            let midpointDelta = abs((a.lowerBound + a.upperBound) - (b.lowerBound + b.upperBound)) / 2
            return midpointDelta <= 0.18 && shared >= 0.5 * longest
        }
    }

    private func position(_ word: TranscriptRevisionQuality.InteriorWord, saved: String) -> InteriorPosition {
        let identity = "internal-word-v1 " + String(word.index) + " " + word.replacement
        return InteriorPosition(signature: signature(saved: saved, words: identity), span: word.span)
    }

    private struct InteriorReceipt {
        let position: InteriorPosition
        let reviewAuthority: NativeMutationFence
    }

    private struct Evidence {
        let id = UUID()
        let expires: ContinuousClock.Instant
        let start: Date
        let media: UntranscribedBatch.VerifiedMedia
        let windows: [Range<Int64>]
        let fingerprint: HashedAuthenticationCode<SHA256>?
        let spelling: HashedAuthenticationCode<SHA256>?
        let finalSentence: HashedAuthenticationCode<SHA256>?
        var interior: InteriorReceipt? = nil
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
        fileprivate let spellingOnly: Bool
        fileprivate var qualityPosition: InteriorPosition? = nil
        fileprivate var finalSentenceOnly = false
        fileprivate var completeReading: HashedAuthenticationCode<SHA256>? = nil
    }

    struct Completion: Sendable {
        let reading: DetailedTranscriptionResult
        let isCurrent: @Sendable () -> Bool
    }

    typealias Spelling = AudioTranscriptionQueries.SpellingReview

    /// Separate, expiring listener choices. Never feed these back into corroboration.
    package let proposals: LocalWordingProposals
    package let endings: RecordingEndingAgreement
    private let lock = NSLock()
    private let key = SymmetricKey(size: .bits256)
    private let now: @Sendable () -> ContinuousClock.Instant
    private var recent: [Int64: Evidence] = [:]

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        proposals = LocalWordingProposals(now: now)
        endings = RecordingEndingAgreement(now: now)
    }

    public func clear() {
        lock.withLock { recent.removeAll() }
        proposals.clear()
        endings.clear()
    }

    private func fingerprint(saved: String, full: String, spelling: Bool = false) -> HashedAuthenticationCode<SHA256>? {
        guard !saved.isEmpty, saved.utf8.count <= 4096,
              let words = spelling ? TranscriptRevisionQuality.spellingAgreementWords(full)?.joined(separator: " ")
                                   : TranscriptRevisionQuality.agreementWords(full) else { return nil }
        return signature(saved: saved, words: words)
    }

    private func signature(saved: String, words: String) -> HashedAuthenticationCode<SHA256> {
        // Bind each kind of evidence to the byte-exact saved draft.
        var message = withUnsafeBytes(of: UInt32(saved.utf8.count).bigEndian) { Data($0) }
        message.append(contentsOf: saved.utf8)
        message.append(contentsOf: words.utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: key)
    }

    /// Only called after committing the exact retained row, before notifying readers.
    func remember(media: UntranscribedBatch.VerifiedMedia, start: Date, saved: String,
                  windows: [Range<Int64>], reading: DetailedTranscriptionResult, waiting: Bool = false,
                  interiorReading: DetailedTranscriptionResult? = nil, reviewAuthority: NativeMutationFence? = nil) {
        let source = media.manifest.source
        guard source.isNativeCaptureTrack, reading.whisperArchitecture == .small, reading.language == "en",
              (6...256).contains(windows.count), media.manifest.sampleRate == 16_000,
              windows.allSatisfy({ !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= media.manifest.frameCount }),
              media.manifest.sourceRanges.count <= 1024, let fence = media.privacyFence,
              !BackgroundProcessingContext.isCancelled, media.isCurrent() else { return }
        let ordinary = fingerprint(saved: saved, full: reading.text)
        // A punctuated reading can support one spelling check. It cannot
        // skip an ordinary review or authorise a full replacement.
        let spelling = windows.count <= 32 && saved.utf8.count <= 1024
            ? fingerprint(saved: saved, full: reading.text, spelling: true) : nil
        // Separate scope. This never authorises a whole-reading revision.
        let finalSentence = TranscriptRevisionQuality.finalSentence(saved: saved, windows: windows, full: reading.text)
            .map { signature(saved: saved, words: $0.agreement.joined(separator: " ")) }
        let handoff = waiting ? Waiting(draft: HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)) : nil
        let time = now()
        func publish(_ interior: InteriorReceipt?) throws {
            guard ordinary != nil || (!waiting && (spelling != nil || finalSentence != nil || interior != nil)) else { return }
            try fence.withAdmission {
                lock.withLock {
                    recent = recent.filter { $0.value.expires > time }
                    // Keep row identity unique while budgeting each track independently.
                    recent[media.rowID] = nil
                    let track = recent.lazy.filter { $0.value.media.manifest.source == source }
                    if track.count >= 128, let oldest = track.min(by: { $0.value.expires < $1.value.expires }) {
                        recent[oldest.key] = nil
                    }
                    recent[media.rowID] = Evidence(expires: time.advanced(by: .seconds(900)), start: start,
                        media: media, windows: windows, fingerprint: ordinary, spelling: spelling,
                        finalSentence: finalSentence, interior: interior, waiting: handoff)
                }
            }
        }
        if let reviewAuthority, reviewAuthority !== fence, let interiorReading,
           interiorReading.whisperArchitecture == .small, interiorReading.text.utf8.elementsEqual(reading.text.utf8),
           let first = TranscriptRevisionQuality.interiorWord(saved: saved, windows: windows, reading: interiorReading) {
            let receipt = InteriorReceipt(position: position(first, saved: saved), reviewAuthority: reviewAuthority)
            if (try? reviewAuthority.withJoinedAdmission { try publish(receipt) }) != nil { return }
        }
        try? publish(nil)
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

    private func currentEvidence(rowID: Int64, start: Date, manifest: AudioMediaManifest,
                                 privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult) -> Evidence? {
        guard reading.whisperArchitecture == .largeV3Turbo, reading.language == "en",
              !BackgroundProcessingContext.isCancelled,
              let prior = lock.withLock({ recent[rowID] }), prior.waiting == nil,
              prior.expires > now(), prior.start == start, prior.media.privacyFence === privacyFence,
              prior.media.manifest == manifest, prior.media.isCurrent(),
              AudioRefinementMediaReader.accessIsCurrent(privacyFence) else { return nil }
        return prior
    }

    private func interiorReviewAuthority(_ prior: Evidence) -> NativeMutationFence? {
        guard let authority = prior.interior?.reviewAuthority,
              AudioTranscriptionQueries.automaticReviewAdmission === authority,
              !AudioTranscriptionQueries.automaticRecoveryOnly, !BackgroundProcessingContext.explicitRequest,
              AudioRefinementMediaReader.accessIsCurrent(authority) else { return nil }
        return authority
    }

    private func sameReading(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                             privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult) -> Evidence? {
        guard let prior = currentEvidence(rowID: rowID, start: start, manifest: manifest,
                                          privacyFence: privacyFence, reading: reading),
              let expected = prior.fingerprint, expected == fingerprint(saved: saved, full: reading.text)
        else { return nil }
        return prior
    }

    /// Require the independent full-file reading, original grant and per-word
    /// excerpt windows before offering a choice spanning different segmentations.
    func anchoredChoice(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                        privacy: NativeMutationFence, reading: DetailedTranscriptionResult,
                        windows: [Range<Int64>]) -> String? {
        guard let prior = sameReading(rowID: rowID, start: start, saved: saved, manifest: manifest,
                                      privacyFence: privacy, reading: reading),
              prior.windows == windows else { return nil }
        return TranscriptRevisionQuality.anchoredListenerChoice(saved: saved, reading: reading,
                                                               windows: windows, frameCount: manifest.frameCount)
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
        return PartialTiming(evidenceID: prior.id, rowID: rowID, words: positions, scores: scores, spellingOnly: false)
    }

    // Validate the timing labels against this exact reading. Either pass may
    // lack one uniquely mapped label. Spelling requires both readings to
    // have every label near the edit, and does not infer any missing time.
    private func spellingPositions(_ reading: DetailedTranscriptionResult, prior: Evidence,
                                   rowID: Int64) -> PartialTiming? {
        let count = prior.windows.count
        guard (6...32).contains(count), reading.text.utf8.count <= 1024,
              (count - 1...count).contains(reading.words.count),
              reading.words.allSatisfy({ $0.word.utf8.count <= 128 }),
              let mean = LocalAudioRefinementDecode.revisionConfidence(reading.words), mean >= 0.90 else { return nil }
        let fields = reading.text.split(whereSeparator: \.isWhitespace)
        guard fields.count == count else { return nil }
        let timed = reading.words.map { $0.word.trimmingCharacters(in: .whitespacesAndNewlines) }
        var skipped = count
        if reading.wordTimingCoverage == .partial, timed.count == count - 1 {
            let matches = fields.indices.filter { skipped in
                fields.indices.lazy.filter { $0 != skipped }.map { String(fields[$0]) }.elementsEqual(timed)
            }
            guard matches.count == 1 else { return nil }
            skipped = matches[0]
        } else {
            guard reading.wordTimingCoverage == .complete, fields.map(String.init) == timed else { return nil }
        }
        let duration = Double(prior.media.manifest.frameCount) / Double(prior.media.manifest.sampleRate)
        var positions = [Range<Double>?](repeating: nil, count: count)
        var scores = [Double?](repeating: nil, count: count)
        var previous = 0.0
        for (offset, word) in reading.words.enumerated() {
            let index = offset < skipped ? offset : offset + 1
            guard previous <= word.start, word.start < word.end, word.end <= duration,
                  let score = word.confidence, (0.65...1).contains(score) else { return nil }
            positions[index] = word.start..<word.end
            scores[index] = score
            previous = word.end
        }
        return PartialTiming(evidenceID: prior.id, rowID: rowID, words: positions, scores: scores, spellingOnly: true)
    }

    /// Each word of the selected sentence must be explicitly timed. Missing
    /// labels elsewhere cannot move an anchor into the selected input.
    private func sentencePositions(_ reading: DetailedTranscriptionResult, prior: Evidence, rowID: Int64,
                                   sentence: TranscriptRevisionQuality.FinalSentence) -> PartialTiming? {
        let fields = reading.text.split(whereSeparator: \.isWhitespace)
        let span = sentence.candidateRange
        let count = prior.windows.count
        let missing = fields.count - reading.words.count
        guard let window = prior.windows.last, span.count <= count,
              (reading.wordTimingCoverage == .complete && missing == 0) ||
              (reading.wordTimingCoverage == .partial && (1...4).contains(missing)) else { return nil }
        var positions = [Range<Double>?](repeating: nil, count: count)
        var scores = [Double?](repeating: nil, count: count)
        let rate = Double(prior.media.manifest.sampleRate)
        let duration = Double(prior.media.manifest.frameCount) / rate
        var i = 0
        var end = 0.0
        var sum = 0.0
        for word in reading.words {
            guard word.word.utf8.count <= 128, word.start >= end, word.start < word.end,
                  word.end <= duration else { return nil }
            end = word.end
            let label = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
            while i < fields.count && fields[i] != label {
                guard !span.contains(i) else { return nil }
                i += 1
            }
            guard i < fields.count else { return nil }
            if span.contains(i) {
                guard let score = word.confidence, (0.65...1).contains(score),
                      word.end > Double(window.lowerBound) / rate, word.start < Double(window.upperBound) / rate
                else { return nil }
                let index = count - span.upperBound + i
                positions[index] = word.start..<word.end
                scores[index] = score
                sum += score
            }
            i += 1
        }
        guard i >= span.upperBound, sum / Double(span.count) >= 0.90 else { return nil }
        return PartialTiming(evidenceID: prior.id, rowID: rowID, words: positions, scores: scores,
                             spellingOnly: true, finalSentenceOnly: true,
                             completeReading: missing == 0 ? HMAC<SHA256>.authenticationCode(
                                 for: Data(reading.text.utf8), using: key) : nil)
    }

    /// Timestamps for adjacent short words sometimes move inside a single
    /// phrase. They are not playback anchors. Permit only a spelling repair
    /// of the last word, when both complete readings are byte-identical and
    /// the independent first model already picked this unique sentence.
    private static func agreesOnEnding(_ first: PartialTiming, _ second: PartialTiming,
                                       window: Range<Int64>, rate: Double) -> Bool {
        let last = first.words.count - 1
        guard first.finalSentenceOnly, second.finalSentenceOnly, last >= 3,
              let identity = first.completeReading, identity == second.completeReading,
              first.words.count == second.words.count, let a = first.words[last], let b = second.words[last],
              let openingA = first.words[last - 3], let openingB = second.words[last - 3] else { return false }
        for reading in [first, second] {
            var end: Double?
            for index in (last - 3)...last {
                guard let word = reading.words[index], (reading.scores[index] ?? 0) >= 0.95,
                      word.lowerBound >= Double(window.lowerBound) / rate,
                      word.upperBound <= Double(window.upperBound) / rate else { return false }
                if let end, word.lowerBound - end > 0.20 { return false }
                end = word.upperBound
            }
        }
        // Both analyses must still locate the centre of the word within
        // 40 ms. Rule out a different occurrence or a clipped sliver.
        let centreA = (a.lowerBound + a.upperBound) / 2
        let centreB = (b.lowerBound + b.upperBound) / 2
        let end = min(a.upperBound, b.upperBound)
        let sharedWord = end - max(a.lowerBound, b.lowerBound)
        let sharedPhrase = end - max(openingA.lowerBound, openingB.lowerBound)
        return abs(centreA - centreB) <= 0.04 &&
            sharedWord >= 0.5 * max(a.upperBound - a.lowerBound, b.upperBound - b.lowerBound) &&
            sharedPhrase >= 0.8 * max(a.upperBound - openingA.lowerBound, b.upperBound - openingB.lowerBound)
    }

    private func matchedSentence(saved: String, reading: DetailedTranscriptionResult,
                                 prior: Evidence) -> TranscriptRevisionQuality.FinalSentence? {
        guard let expected = prior.finalSentence,
              let sentence = TranscriptRevisionQuality.finalSentence(saved: saved, windows: prior.windows,
                                                                     full: reading.text),
              signature(saved: saved, words: sentence.agreement.joined(separator: " ")) == expected else { return nil }
        return sentence
    }

    func spellingTiming(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                        privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult,
                        windows: [Range<Int64>]?) -> PartialTiming? {
        guard let prior = currentEvidence(rowID: rowID, start: start, manifest: manifest,
                                          privacyFence: privacyFence, reading: reading),
              windows == prior.windows else { return nil }
        if prior.timing == nil, let first = prior.interior?.position, interiorReviewAuthority(prior) != nil,
           let edit = TranscriptRevisionQuality.interiorWord(saved: saved, windows: prior.windows,
                reading: reading, unpromptedQuality: true) {
            let quality = position(edit, saved: saved)
            if first.agrees(with: quality) {
                return PartialTiming(evidenceID: prior.id, rowID: rowID, words: [], scores: [],
                                     spellingOnly: true, qualityPosition: quality)
            }
        }
        if let expected = prior.spelling, expected == fingerprint(saved: saved, full: reading.text, spelling: true),
           let timing = spellingPositions(reading, prior: prior, rowID: rowID) { return timing }
        guard prior.timing == nil, let sentence = matchedSentence(saved: saved, reading: reading, prior: prior) else { return nil }
        return sentencePositions(reading, prior: prior, rowID: rowID, sentence: sentence)
    }

    /// Only the edit and its immediate, unchanged neighbours supply position
    /// evidence. Other words keep the draft spelling and remain untimed.
    func spelling(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                  privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult,
                  prompt: String, queries: AudioTranscriptionQueries) -> Spelling? {
        guard prompt.utf8.count <= 4096,
              let prior = currentEvidence(rowID: rowID, start: start, manifest: manifest,
                                          privacyFence: privacyFence, reading: reading),
              let timing = prior.timing, timing.spellingOnly else { return nil }
        if let quality = timing.qualityPosition {
            guard let first = prior.interior?.position, interiorReviewAuthority(prior) != nil,
                  let edit = TranscriptRevisionQuality.interiorWord(saved: saved, windows: prior.windows, reading: reading),
                  !prompt.lowercased().split(whereSeparator: { !$0.isLetter }).contains(where: { $0 == edit.replacement })
            else { return nil }
            let last = position(edit, saved: saved)
            guard first.agrees(with: last), quality.agrees(with: last) else { return nil }
            let current = revalidation(prior, timing, saved, queries)
            guard current() else { return nil }
            return Spelling(saved: saved, corrected: edit.corrected, media: prior.media,
                            internalReplacement: true, isCurrent: current)
        }
        let next: PartialTiming
        let change: (index: Int, corrected: String)
        let replacement: String
        if timing.finalSentenceOnly {
            guard let sentence = matchedSentence(saved: saved, reading: reading, prior: prior),
                  let positions = sentencePositions(reading, prior: prior, rowID: rowID, sentence: sentence),
                  let edit = sentence.correction(), let word = sentence.agreement.last else { return nil }
            next = positions
            change = (prior.windows.count - 1, edit)
            replacement = word
        } else {
            guard let expected = prior.spelling, expected == fingerprint(saved: saved, full: reading.text, spelling: true),
                  let positions = spellingPositions(reading, prior: prior, rowID: rowID),
                  let edit = TranscriptRevisionQuality.localSpelling(saved: saved, full: reading.text),
                  let fields = TranscriptRevisionQuality.spellingAgreementWords(reading.text) else { return nil }
            next = positions
            change = edit
            replacement = fields[edit.index]
        }
        guard !prompt.lowercased().split(whereSeparator: { !$0.isLetter }).contains(where: { $0 == replacement })
        else { return nil }
        let rate = Double(manifest.sampleRate)
        let phrase = timing.finalSentenceOnly && change.index == prior.windows.count - 1 &&
            Self.agreesOnEnding(timing, next, window: prior.windows[change.index], rate: rate)
        for index in (change.index - 2)...min(change.index + 1, prior.windows.count - 1) where !phrase {
            let window = prior.windows[index]
            guard let a = timing.words[index], let b = next.words[index],
                  (timing.scores[index] ?? 0) >= 0.90, (next.scores[index] ?? 0) >= 0.90,
                  min(a.lowerBound, b.lowerBound) >= Double(window.lowerBound) / rate,
                  max(a.upperBound, b.upperBound) <= Double(window.upperBound) / rate,
                  abs(a.lowerBound - b.lowerBound) <= 0.04, abs(a.upperBound - b.upperBound) <= 0.04
            else { return nil }
            let shared = min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound)
            guard shared >= 0.8 * max(a.upperBound - a.lowerBound, b.upperBound - b.lowerBound) else { return nil }
        }
        let current = revalidation(prior, timing, saved, queries)
        return current() ? Spelling(saved: saved, corrected: change.corrected, media: prior.media, isCurrent: current) : nil
    }

    func didRetain(_ timing: PartialTiming) {
        guard !BackgroundProcessingContext.isCancelled else { return }
        let time = now()
        func publish() {
            lock.withLock {
                guard let prior = recent[timing.rowID], prior.id == timing.evidenceID,
                      prior.waiting == nil, prior.expires > time else { return }
                if timing.finalSentenceOnly {
                    // A committed, independently timed comparison starts one bounded
                    // context check. Neither a retry nor stale work can renew it.
                    guard prior.timing == nil, let sentence = prior.finalSentence else { return }
                    recent[timing.rowID] = Evidence(expires: time.advanced(by: .seconds(900)), start: prior.start,
                        media: prior.media, windows: prior.windows, fingerprint: nil, spelling: nil,
                        finalSentence: sentence, timing: timing)
                } else {
                    recent[timing.rowID]?.timing = timing
                }
            }
        }
        guard timing.qualityPosition != nil else { publish(); return }
        guard let prior = lock.withLock({ recent[timing.rowID] }), prior.id == timing.evidenceID,
              let privacy = prior.media.privacyFence, let authority = interiorReviewAuthority(prior),
              prior.media.isCurrent() else { return }
        try? authority.withJoinedAdmission { try privacy.withAdmission { publish() } }
    }

    /// Return a commit-time check, not permission to copy any words out of
    /// the prompt. Both timed readings must point to the same occurrence.
    func completingTiming(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                          privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult,
                          prompt: String, queries: AudioTranscriptionQueries) -> Completion? {
        guard reading.wordTimingCoverage == .complete,
              let prior = sameReading(rowID: rowID, start: start, saved: saved, manifest: manifest,
                                      privacyFence: privacyFence, reading: reading),
              let timing = prior.timing, !timing.spellingOnly, timing.words.count == reading.words.count,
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
        let current = revalidation(prior, timing, saved, queries)
        guard current() else { return nil }
        return Completion(reading: .init(text: reading.text, words: completed, language: reading.language,
            duration: reading.duration, wordTimingCoverage: .complete, whisperArchitecture: reading.whisperArchitecture),
            isCurrent: current)
    }

    private func revalidation(_ prior: Evidence, _ timing: PartialTiming, _ saved: String,
                              _ queries: AudioTranscriptionQueries) -> @Sendable () -> Bool {
        { [self] in
            guard !BackgroundProcessingContext.isCancelled, prior.expires > now(), prior.media.isCurrent(),
                  AudioRefinementMediaReader.accessIsCurrent(prior.media.privacyFence),
                  timing.qualityPosition == nil || interiorReviewAuthority(prior) != nil,
                  prior.windows == queries.excerptWindows(rowID: timing.rowID, manifest: prior.media.manifest, saved: saved)
            else { return false }
            return lock.withLock { recent[timing.rowID]?.timing?.id == timing.id }
        }
    }
}
