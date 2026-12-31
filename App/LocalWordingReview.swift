import Database
import Foundation
import Processing
import Shared

/// One listener's exact comparison. The public values describe the screen. They cannot
/// authorise a write without the private recording proof issued for that comparison.
public struct LocalWordingReview: Sendable, Identifiable {
    public let id: UUID
    public let recording: AudioTranscription
    public let original: String
    public let proposed: String
    public let isConfirmed: Bool
    public var isCurrent: Bool { current() }
    private let current: @Sendable () -> Bool
    fileprivate let proof: Proof?

    fileprivate struct Proof: Sendable {
        let privacy: NativeMutationFence
        let manifest: AudioMediaManifest
        let version: SavedAACVersion
        let offer: LocalWordingProposals.Offer?
        let session: LocalWordingSessions.Comparison
    }

    package init(id: UUID, recording: AudioTranscription, original: String, proposed: String, isConfirmed: Bool,
                 current: @escaping @Sendable () -> Bool) {
        self.id = id
        self.recording = recording
        self.original = original
        self.proposed = proposed
        self.isConfirmed = isConfirmed
        self.current = current
        self.proof = nil
    }

    fileprivate init(row: AudioTranscription, original: String, proof: Proof, output: AudioPrivacyOutput) {
        id = UUID()
        recording = row
        self.original = original
        proposed = proof.offer?.proposed ?? row.text
        isConfirmed = proof.offer == nil
        self.proof = proof
        current = { [weak output] in
            guard let output, (try? output.permit()) === proof.privacy,
                  proof.session.isCurrent else { return false }
            if let offer = proof.offer { return output.readingAgreement.proposals.contains(offer) }
            return true
        }
    }
}

/// Both native writer connections revoke displayed comparisons synchronously. Never read
/// SQLite, dispatch inference or wait on actors from these pre-update notifications.
final class LocalWordingSessions: @unchecked Sendable {
    typealias Listener = @Sendable (NativeSourceMutation) -> Void
    /// Give each open comparison its own lifetime. A stale read of a superseded draft
    /// must never revoke the listener's Undo for the newly committed revision.
    final class Comparison: @unchecked Sendable {
        private let lock = NSLock()
        private var valid = true
        private let sessions: LocalWordingSessions
        private var observer: UUID?

        fileprivate init(_ sessions: LocalWordingSessions, dependencies: NativeSourceDependencies) {
            self.sessions = sessions
            observer = sessions.observe { [weak self] change in
                if change.affects(dependencies) { self?.revoke() }
            }
        }

        var isCurrent: Bool { lock.withLock { valid } }
        func revoke() { lock.withLock { valid = false } }
        deinit { if let observer { sessions.remove(observer) } }
    }

    private let lock = NSLock()
    private var listeners = [UUID: Listener]()
    private weak var companion: CompanionController?

    func attach(_ owner: CompanionController) {
        lock.withLock { companion = owner }
    }

    func bind(_ originalID: Int64, currentID: Int64, path: String) -> Comparison {
        Comparison(self, dependencies: NativeSourceDependencies(targets: [
            .audioRow(originalID), .audioRow(currentID), .audioBatch(path)
        ]))
    }

    func observe(_ change: @escaping Listener) -> UUID {
        lock.withLock {
            let id = UUID()
            listeners[id] = change
            return id
        }
    }

    func remove(_ id: UUID) {
        lock.withLock { listeners[id] = nil }
    }

    func sourceChanged(_ change: NativeSourceMutation) {
        let (owner, callbacks) = lock.withLock { (companion, listeners.values) }
        owner?.sourceChanged(change)
        for callback in callbacks { callback(change) }
    }
}

struct LocalWordingReviewService: Sendable {
    let storeID: UUID
    let root: URL
    let queries: AudioTranscriptionQueries
    let markers: TimelineMarkerService
    let media: MarkerAudioMediaService
    let output: AudioPrivacyOutput

    static func eligible(_ row: AudioTranscription) -> Bool {
        if AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags) { return true }
        let checked = [AudioPreparationMetadata.reviewedWindowedExcerpt, AudioPreparationMetadata.wordReview,
                       AudioPreparationMetadata.contextRequested].joined(separator: ",")
        return row.transcriptionPass == 1 && row.transcriptStatus == "needs_review" &&
            (row.qualityFlags == checked || row.qualityFlags == checked + "," + AudioPreparationMetadata.contextReview)
    }

    func read(_ row: AudioTranscription) async throws -> LocalWordingReview? {
        guard Self.eligible(row), let selection = WindowedExcerptAudioSelection(row) else { return nil }
        let privacy = try output.permit()
        let originalID = AudioPreparationMetadata.localConfirmedWordingOriginalID(row.qualityFlags) ?? row.id
        let session = output.wordingSessions.bind(originalID, currentID: row.id, path: selection.path)
        let confirmed = originalID != row.id
        // The marker store binds a pathname to its source clock, PCM length and digest.
        // Discard stale selections even if the same text was published at another time.
        let review: LocalWordingReview? = try await WindowedExcerptAudio.withRegisteredMedia(selection,
            storeID: storeID, queries: queries, markers: markers) { manifest in
            let original: String
            let offer: LocalWordingProposals.Offer?
            if confirmed {
                guard let raw = try await queries.originalForLocalWording(row, manifest: manifest) else {
                    throw MarkerAudioMediaError.unavailable
                }
                original = raw.text
                offer = nil
            } else {
                guard let current = output.readingAgreement.proposals.lookup(rowID: row.id, start: row.startTime,
                    saved: row.text, manifest: manifest, privacy: privacy) else { return nil }
                guard try await queries.localWordingAnchor(row, manifest: manifest) != nil else { return nil }
                original = row.text
                offer = current
            }
            let file = root.appendingPathComponent(manifest.relativePath)
            guard let version = SavedAACVersion(file), offer.map({ $0.version == version }) ?? true else {
                throw MarkerAudioMediaError.unavailable
            }
            _ = try await media.verifiedBytes(for: manifest, recordMetrics: false)
            guard SavedAACVersion(file) == version else { throw MarkerAudioMediaError.unavailable }
            let proof = LocalWordingReview.Proof(privacy: privacy, manifest: manifest, version: version,
                offer: offer, session: session)
            return LocalWordingReview(row: row, original: original, proof: proof, output: output)
        }
        try privacy.withJoinedAdmission {}
        if let review, !review.isCurrent { throw CancellationError() }
        return review
    }

    func change(_ review: LocalWordingReview, editorFence: NativeMutationFence) async throws -> LocalWordingReview? {
        guard let proof = review.proof, proof.privacy !== editorFence, review.isCurrent,
              proof.privacy === (try output.permit()), proof.manifest.nativeStoreID == storeID,
              let selection = WindowedExcerptAudioSelection(review.recording) else { throw CancellationError() }
        try editorFence.withJoinedAdmission {}
        let file = root.appendingPathComponent(proof.manifest.relativePath)
        let stillCurrent: @Sendable () -> Bool = {
            // The transaction's own pre-update hook closes the display before COMMIT.
            // Compare the exact SQL snapshot in the writer and the media/offer here.
            guard SavedAACVersion(file) == proof.version else { return false }
            if let offer = proof.offer { return output.readingAgreement.proposals.contains(offer) }
            return true
        }
        try await WindowedExcerptAudio.withRegisteredMedia(selection,
            storeID: storeID, queries: queries, markers: markers) { manifest in
            guard proof.manifest == manifest, stillCurrent() else { throw MarkerAudioMediaError.unavailable }
            _ = try await media.verifiedBytes(for: manifest, recordMetrics: false)
        }
        guard review.isCurrent else { throw CancellationError() }
        let approved: AudioTranscription?
        if let offer = proof.offer {
            guard let saved = try await queries.confirmLocalWording(review.recording, proposed: offer.proposed,
                manifest: proof.manifest, privacyFence: proof.privacy, editorFence: editorFence,
                mediaIsCurrent: stillCurrent) else { throw MarkerAudioMediaError.unavailable }
            output.readingAgreement.proposals.remove(offer)
            approved = saved
        } else {
            guard try await queries.undoLocalWording(review.recording, manifest: proof.manifest,
                privacyFence: proof.privacy, editorFence: editorFence, mediaIsCurrent: stillCurrent) else {
                throw MarkerAudioMediaError.unavailable
            }
            approved = nil
        }
        proof.session.revoke()
        await MainActor.run { NotificationCenter.default.post(name: .retraceAudioTextCommitted, object: nil) }
        guard let approved else { return nil }
        // The commit is final even if a subsequent read is busy or the editor closed.
        // A nil result acknowledges the change without displaying an unverified Undo.
        guard (try? editorFence.withJoinedAdmission({ true })) == true,
              let next = try? await read(approved), next.isConfirmed else { return nil }
        return next
    }
}
