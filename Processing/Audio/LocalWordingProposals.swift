import CryptoKit
import Foundation
import Shared

/// Listener-only alternatives. Nothing in this cache is a transcript, a prompt, a search
/// result or a reason to run another model. A miss always leaves the saved draft intact.
package final class LocalWordingProposals: @unchecked Sendable {
    package struct Offer: Sendable {
        package let id = UUID()
        package let rowID: Int64
        package let manifest: AudioMediaManifest
        package let version: SavedAACVersion
        package let proposed: String
        fileprivate let start: Date
        fileprivate let privacy: NativeMutationFence
        fileprivate let original: HashedAuthenticationCode<SHA256>
        fileprivate let expiry: ContinuousClock.Instant
    }

    private let key = SymmetricKey(size: .bits256)
    private let lock = NSLock()
    private let now: @Sendable () -> ContinuousClock.Instant
    private var offers = [Int64: Offer]()
    private var cleanup: Task<Void, Never>?

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
    }

    deinit { cleanup?.cancel() }

    func prepare(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest, version: SavedAACVersion,
                 privacy: NativeMutationFence, reading: DetailedTranscriptionResult, windows: [Range<Int64>],
                 agreement: ExcerptReadingAgreement? = nil) -> Offer? {
        guard rowID > 0, manifest.source.isNativeCaptureTrack, manifest.sampleRate == 16_000,
              manifest.sourceRanges.count == 1, manifest.relativePath.utf8.count <= 1024 else { return nil }
        let proposed: String
        if TranscriptRevisionQuality.canOfferLocalWording(saved: saved, reading: reading, windows: windows,
                                                          frameCount: manifest.frameCount) {
            proposed = reading.text
        } else if let agreement, agreement.proposals === self,
                  let choice = agreement.anchoredChoice(rowID: rowID, start: start, saved: saved, manifest: manifest,
                                                       privacy: privacy, reading: reading, windows: windows) {
            proposed = choice
        } else {
            return nil
        }
        return Offer(rowID: rowID, manifest: manifest, version: version, proposed: proposed, start: start,
                     privacy: privacy, original: HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key),
                     expiry: now().advanced(by: .seconds(900)))
    }

    /// Called only after the quality writer committed a receipt retaining these words.
    func didRetain(_ offer: Offer) {
        try? offer.privacy.withAdmission {
            lock.withLock {
                let time = now()
                guard offer.expiry > time else { return }
                offers = offers.filter { $0.value.expiry > time && $0.key != offer.rowID }
                let track = offers.lazy.filter { $0.value.manifest.source == offer.manifest.source }
                if track.count >= 128, let oldest = track.min(by: { $0.value.expiry < $1.value.expiry }) {
                    offers[oldest.key] = nil
                }
                offers[offer.rowID] = offer
                if cleanup == nil { scheduleExpiry() }
            }
        }
    }

    // One short-lived timer regardless of backlog. Do not retain the owner during sleep.
    private func scheduleExpiry() {
        guard let first = offers.values.map(\.expiry).min() else { cleanup = nil; return }
        cleanup = Task.detached(priority: .background) { [weak self] in
            do { try await Task.sleep(until: first, clock: .continuous) } catch { return }
            self?.expire()
        }
    }

    private func expire() {
        lock.withLock {
            guard !Task.isCancelled else { return }
            let time = now()
            offers = offers.filter { $0.value.expiry > time }
            scheduleExpiry()
        }
    }

    package func lookup(rowID: Int64, start: Date, saved: String, manifest: AudioMediaManifest,
                        privacy: NativeMutationFence) -> Offer? {
        guard saved.utf8.count <= 4096 else { return nil }
        return try? privacy.withAdmission {
            guard let offer = lock.withLock({ offers[rowID] }), offer.privacy === privacy,
                  offer.expiry > now(), offer.start == start, offer.manifest == manifest,
                  HMAC<SHA256>.isValidAuthenticationCode(offer.original, authenticating: Data(saved.utf8), using: key)
            else { return nil }
            return offer
        }
    }

    /// This check is safe even inside the writer's privacy admission.
    package func contains(_ offer: Offer) -> Bool {
        lock.withLock { offers[offer.rowID]?.id == offer.id && offer.expiry > now() }
    }

    package func remove(_ offer: Offer) {
        lock.withLock {
            if offers[offer.rowID]?.id == offer.id { offers[offer.rowID] = nil }
        }
    }

    func clear() {
        lock.withLock {
            cleanup?.cancel()
            cleanup = nil
            offers.removeAll()
        }
    }
}
