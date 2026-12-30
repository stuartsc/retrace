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
        let expires: ContinuousClock.Instant
        let start: Date
        let media: UntranscribedBatch.VerifiedMedia
        let windows: [Range<Int64>]
        let fingerprint: HashedAuthenticationCode<SHA256>
        var waiting: Waiting?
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
        guard reading.whisperArchitecture == .small, reading.language == "en",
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
                if recent.count >= 128, let oldest = recent.min(by: { $0.value.expires < $1.value.expires }) {
                    recent[oldest.key] = nil
                }
                recent[media.rowID] = Evidence(expires: time.advanced(by: .seconds(900)), start: start,
                                              media: media, windows: windows, fingerprint: fingerprint, waiting: handoff)
            }
        }
    }

    /// When the independent reader was warming, only skip a redundant raw
    /// attempt for this exact repair, still inside its original privacy grant.
    /// Check disk and privacy outside the cache lock, as in confirms().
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

    func confirms(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                  privacyFence: NativeMutationFence, reading: DetailedTranscriptionResult) -> Bool {
        guard reading.whisperArchitecture == .largeV3Turbo, reading.language == "en",
              !BackgroundProcessingContext.isCancelled,
              let prior = lock.withLock({ recent[rowID] }), prior.waiting == nil,
              prior.expires > now(), prior.start == start, prior.media.privacyFence === privacyFence,
              prior.media.manifest == manifest, prior.media.isCurrent(),
              let fingerprint = fingerprint(saved: saved, full: reading.text),
              prior.fingerprint == fingerprint else { return false }
        // The fingerprint still covers the *entire* unprompted reading.
        // Only the original fragment has Live input windows to match against.
        let excerpt: Range<Int>
        if reading.words.count == prior.windows.count {
            excerpt = reading.words.indices
        } else {
            guard let span = TranscriptRevisionQuality.correctionSpan(
                saved: saved, full: reading.text, fieldCount: reading.words.count
            ), span.count == prior.windows.count else { return false }
            excerpt = span
        }
        let rate = Double(manifest.sampleRate)
        for (word, window) in zip(reading.words[excerpt], prior.windows) {
            guard word.start >= Double(window.lowerBound) / rate, word.start < word.end,
                  word.end <= Double(window.upperBound) / rate else { return false }
        }
        return (try? privacyFence.withAdmission { true }) == true
    }
}
