import CryptoKit
import Foundation
import Processing
import Shared

/// A store-bound record of exact local model inputs. Each track retains at most
/// 64 range fingerprints and eight recording reservations. No PCM is retained.
public final class WindowedRecordingExcerpts: @unchecked Sendable {
    struct Completion: Sendable {
        let grant: ConversationExcerptGrant
        var withdrawIfUnclaimed: (@Sendable () -> Bool)? = nil
        let finish: @Sendable (VoiceRecognitionUpdate?) -> Void
        func callAsFunction(_ update: VoiceRecognitionUpdate?) { finish(update) }
    }
    private struct Window {
        let id = UUID()
        let samples: Range<Int64>
        let digest: SHA256.Digest
        let expires: Date
        let lane: NativeMutationFence
        let output: NativeMutationFence?
        let savedComparison: NativeMutationFence
        var text: String?
        var owner: UUID?

        var admitted: Bool {
            (try? lane.withAdmission { true }) == true &&
                (output.map { (try? $0.withAdmission { true }) == true } ?? true)
        }
    }
    private struct PublishedInput {
        let id: UUID
        let linkID: UUID
        let samples: Range<Int64>
        let digest: SHA256.Digest
        let grant: ConversationExcerptGrant
        let expires: Date
    }
    private struct PrefixMatch {
        let predecessorID: UUID
        let fingerprintID: UUID
        let expires: Date
        let eligibleIDs: Set<UUID>

        func admits(_ openingID: UUID, now: Date) -> Bool {
            expires > now && eligibleIDs.contains(openingID)
        }
    }
    private struct Reservation {
        let recording: NativeFirstPassBatch
        let continuation: AsyncStream<WindowedRecordingExcerpt>.Continuation
        let prefixMatch: PrefixMatch?
        var last: WindowedRecordingExcerpt?
        var ending: (window: UUID, timeout: Task<Void, Never>)?
        var protectedPrefix: UUID?

        func finish() {
            ending?.timeout.cancel()
            continuation.finish()
        }
    }
    private struct Track {
        let identity: LiveAudioSampleIdentity
        var windows: [Window] = []
        var lastPublished: Range<Int64>?
        var publishedInput: PublishedInput?
        var reservations: [UUID: Reservation] = [:]

        func canPublish(_ range: Range<Int64>) -> Bool {
            guard let lastPublished else { return true }
            return range.lowerBound >= lastPublished.upperBound ||
                (range.lowerBound == lastPublished.lowerBound && range.upperBound > lastPublished.upperBound)
        }

        mutating func finishReservation(_ id: UUID) {
            reservations.removeValue(forKey: id)?.finish()
            windows.removeAll { $0.owner == id }
        }

        mutating func finishAll() {
            for reservation in reservations.values { reservation.finish() }
            reservations.removeAll()
            windows.removeAll()
            publishedInput = nil
        }
    }

    public static let preferenceKey = "saveWindowedRecordingExcerptsTrialEnabled"
    let storeID: UUID
    private let lifetime: TimeInterval
    private let lock = NSLock()
    private var tracks: [AudioSource: Track] = [:]
    private var feature: NativeMutationFence?
    private var comparison: [AudioSource: NativeMutationFence] = [:]
    private var comparisonRestrictedSources: Set<AudioSource> = []

    public convenience init(storeID: UUID) { self.init(storeID: storeID, enabled: true) }
    public convenience init(storeID: UUID, enabled: Bool) { self.init(storeID: storeID, enabled: enabled, lifetime: 60) }
    init(storeID: UUID, enabled: Bool, lifetime: TimeInterval) {
        self.storeID = storeID
        self.lifetime = min(60, max(0, lifetime))
        feature = enabled ? NativeMutationFence() : nil
    }
    public var isEnabled: Bool { lock.withLock { feature != nil } }

    func setEnabled(_ enabled: Bool) {
        let previous: NativeMutationFence? = lock.withLock {
            guard enabled != (feature != nil) else { return nil }
            let previous = feature
            feature = enabled ? NativeMutationFence() : nil
            for source in Array(tracks.keys) { discardLocked(source) }
            return previous
        }
        previous?.invalidate()
    }

    // Read-only comparisons have a different lifetime to capture. Close
    // admission before the controller joins an in-flight recording write.
    // An older window completing during the join inherits the closed fence.
    func revokeSavedComparisons(for sources: [AudioSource]) {
        lock.withLock {
            for source in sources { closeSavedComparisonLocked(for: source) }
        }
    }

    private func closeSavedComparisonLocked(for source: AudioSource) {
        let checks = comparison[source] ?? NativeMutationFence()
        checks.closeAdmission()
        comparison[source] = checks
    }

    private static func restrictedSources(_ settings: AudioSessionSettings?) -> Set<AudioSource> {
        var sources: Set<AudioSource> = []
        if settings?.microphoneEnabled != true { sources.insert(.microphone) }
        if settings?.systemAudioEnabled != true { sources.insert(.system) }
        return sources
    }

    func applySourceRestrictions(_ update: AudioSessionOwner.SavedComparisonSettings) {
        lock.withLock {
            switch update {
            case .restrict(let settings):
                comparisonRestrictedSources.formUnion(Self.restrictedSources(settings))
            case .committed(let settings):
                comparisonRestrictedSources = Self.restrictedSources(settings)
            }
            for source in comparisonRestrictedSources { closeSavedComparisonLocked(for: source) }
        }
    }

    func beginSavedComparisons(for source: AudioSource) {
        lock.withLock {
            // A cancelled probe also rejects admission. Never lose an open
            // generation that a later source disable must still be able to close.
            guard !comparisonRestrictedSources.contains(source), let checks = comparison[source],
                  (try? checks.withAdmission { true }) != true, !Task.isCancelled else { return }
            checks.closeAdmission()
            comparison[source] = NativeMutationFence()
        }
    }

    func discardWindows(source: AudioSource) { lock.withLock { discardLocked(source) } }

    private func discardLocked(_ source: AudioSource) {
        tracks[source]?.finishAll()
    }

    static func sameStream(_ a: LiveAudioSampleIdentity, _ b: LiveAudioSampleIdentity) -> Bool {
        a.recordingGeneration == b.recordingGeneration && a.continuityID == b.continuityID &&
            a.sampleRate == b.sampleRate && a.approximateOrigin == b.approximateOrigin
    }

    /// Called once for the actual, bounded local decoder input, after its quiet gate
    /// and lookback. The receipt captures the original grants and just its PCM hash.
    func submit(identity: LiveAudioSampleIdentity, samples: Range<Int64>, pcm: Data, source: AudioSource,
                lane: NativeMutationFence, output: NativeMutationFence?, now: Date = Date()) -> Completion? {
        guard let grant = lock.withLock({ feature }), source.isNativeCaptureTrack, (source == .system) == (output != nil), output !== lane,
              identity.isValid, samples.lowerBound >= identity.startSample, !samples.isEmpty,
              samples.count <= LocalWindowedPreviewRecognizer.maximumPassageSamples, pcm.count == samples.count * 2 else { return nil }
        let end = identity.approximateOrigin.addingTimeInterval(Double(samples.upperBound) / Double(identity.sampleRate))
        let expires = min(now, end).addingTimeInterval(lifetime)
        guard expires > now else { return nil }
        let digest = SHA256.hash(data: pcm)
        return lock.withLock {
            guard feature === grant else { return nil }
            let checks = comparison[source] ?? NativeMutationFence()
            let window = Window(samples: samples, digest: digest, expires: expires, lane: lane, output: output,
                                savedComparison: checks)
            guard window.admitted else { return nil }
            var track = tracks[source] ?? Track(identity: identity)
            if !Self.sameStream(track.identity, identity) { track.finishAll(); track = Track(identity: identity) }
            guard track.canPublish(samples) else { return nil }
            let publicationGrant = ConversationExcerptGrant(lane: lane, output: output, feature: grant)
            if let prior = track.publishedInput, prior.expires <= now || prior.grant != publicationGrant {
                track.publishedInput = nil
            }
            // A pending expansion can fail or extend past the end of a saved
            // recording. Keep its shorter returned hypothesis until a file proves
            // the larger input. Only that verified file can publish its words.
            track.windows.removeAll { $0.expires <= now || $0.lane !== lane || $0.output !== output }
            if track.windows.count >= 64 {
                guard let oldest = track.windows.firstIndex(where: { $0.owner == nil }) else { return nil }
                track.windows.remove(at: oldest)
            }
            track.windows.append(window)
            comparison[source] = checks
            finishIfEmpty(&track)
            tracks[source] = track
            let id = window.id
            return Completion(grant: publicationGrant, withdrawIfUnclaimed: { [weak self] in
                self?.withdrawIfUnclaimed(id, source: source) ?? true
            }) { [weak self] value in
                self?.complete(id, source: source, value: value, now: Date())
            }
        }
    }

    /// Race commit under the same lock as awaitWindow. Once a recording owns
    /// this exact input a longer future input cannot stand in for its words.
    private func withdrawIfUnclaimed(_ id: UUID, source: AudioSource) -> Bool {
        lock.withLock {
            guard var track = tracks[source],
                  let i = track.windows.firstIndex(where: { $0.id == id }) else { return true }
            guard track.windows[i].owner == nil, track.windows[i].text == nil else { return false }
            track.windows.remove(at: i)
            tracks[source] = track
            return true
        }
    }

    private func finishIfEmpty(_ track: inout Track) {
        for id in Array(track.reservations.keys) where !track.windows.contains(where: { $0.owner == id }) {
            track.finishReservation(id)
        }
    }

    private func complete(_ id: UUID, source: AudioSource, value: VoiceRecognitionUpdate?, now: Date) {
        lock.withLock {
            guard let feature, var track = tracks[source], let i = track.windows.firstIndex(where: { $0.id == id }),
                  track.windows[i].text == nil else { return }
            let window = track.windows[i]
            defer {
                if let id = window.owner { publishReservation(id, in: &track, feature: feature, now: now) }
                finishIfEmpty(&track)
                tracks[source] = track
            }
            guard let value, window.expires > now, window.admitted,
                  Self.sameStream(track.identity, value.source), value.startSample == window.samples.lowerBound,
                  value.endSample == window.samples.upperBound, !value.isFinal, value.tokens.isEmpty,
                  value.text.utf8.count <= 8_192, !value.text.contains("\0") else { track.windows.remove(at: i); return }
            let words = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { track.windows.remove(at: i); return }
            track.windows[i].text = words
        }
    }

    private func reserve(_ input: PublishedInput, replacing previousID: UUID? = nil, track: inout Track) {
        let last = input.samples
        guard last.upperBound > (track.lastPublished?.upperBound ?? -1) else {
            // The same row can revise its tail at equal bounds. A late,
            // out-of-order publication leaves no unique predecessor to offer.
            if last == track.lastPublished, let previousID, track.publishedInput?.linkID == previousID {
                track.publishedInput = input
            } else {
                track.publishedInput = nil
            }
            return
        }
        track.lastPublished = last
        track.publishedInput = input
        // Preserve owned inputs and the next longer revision of this same passage.
        track.windows.removeAll { window in
            window.owner == nil && window.samples.lowerBound < last.upperBound &&
                !(window.samples.lowerBound == last.lowerBound && window.samples.upperBound > last.upperBound)
        }
    }

    /// Match complete, in-bounds windows against the exact converted signal in this
    /// raw recording. Different echo-masked PCM sharing the clock cannot pass.
    private func eligible(_ track: Track, recording: NativeFirstPassBatch, pcm: Data, now: Date, onlyReturned: Bool = false) -> [Window] {
        let source = recording.range.source
        guard Self.sameStream(track.identity, source), pcm.count == Int(recording.frameCount) * 2 else { return [] }
        return track.windows.filter { window in
            guard window.owner == nil, !onlyReturned || window.text != nil, window.expires > now,
                  track.canPublish(window.samples), window.samples.lowerBound >= source.startSample,
                  window.samples.upperBound <= source.startSample + source.sampleCount, window.admitted else { return false }
            let lower = pcm.startIndex + Int(window.samples.lowerBound - source.startSample) * 2
            let upper = pcm.startIndex + Int(window.samples.upperBound - source.startSample) * 2
            return SHA256.hash(data: pcm[lower..<upper]) == window.digest
        }
    }

    /// The full new windows were already verified against this raw recording.
    /// Hash only the shared opening bytes and discard them with the raw input.
    private func matchPrefix(_ prior: PublishedInput?, in windows: [Window], recording: NativeFirstPassBatch,
                             pcm: Data, feature: NativeMutationFence, now: Date) -> PrefixMatch? {
        guard let prior, prior.expires > now else { return nil }
        let candidates = windows.filter { window in
            window.samples.lowerBound == prior.samples.lowerBound && window.samples.upperBound > prior.samples.upperBound &&
                ConversationExcerptGrant(lane: window.lane, output: window.output, feature: feature) == prior.grant
        }
        guard !candidates.isEmpty else { return nil }
        let start = recording.range.source.startSample
        let lower = pcm.startIndex + Int(prior.samples.lowerBound - start) * 2
        let upper = pcm.startIndex + Int(prior.samples.upperBound - start) * 2
        guard SHA256.hash(data: pcm[lower..<upper]) == prior.digest else { return nil }
        return PrefixMatch(predecessorID: prior.linkID, fingerprintID: prior.id, expires: prior.expires,
                           eligibleIDs: Set(candidates.map(\.id)))
    }

    private func ready(_ windows: [Window], recording: NativeFirstPassBatch, extendingTail: PublishedInput? = nil,
                       feature: NativeMutationFence, predecessor: (UUID) -> UUID?)
        -> (excerpt: WindowedRecordingExcerpt, last: PublishedInput)? {
        // For each passage use its longest returned, verified revision. Later
        // submissions win ties. Never count the unrecognised audio between runs.
        var byStart: [Int64: Window] = [:]
        for window in windows where window.text != nil {
            let start = window.samples.lowerBound
            if let prior = byStart[start], prior.samples.upperBound > window.samples.upperBound { continue }
            byStart[start] = window
        }
        var selected: [Window] = []
        var bytes = 0
        for window in byStart.values.sorted(by: { $0.samples.lowerBound < $1.samples.lowerBound }) {
            guard let text = window.text, window.admitted else { continue }
            if let previous = selected.last {
                guard previous.samples.upperBound <= window.samples.lowerBound, previous.lane === window.lane,
                      previous.output === window.output else { continue }
            }
            bytes += text.utf8.count + (selected.isEmpty ? 0 : 1)
            guard bytes <= 16_384 else { break }
            selected.append(window)
        }
        guard let first = selected.first, let last = selected.last, let expires = selected.map(\.expires).min() else { return nil }
        let grant = ConversationExcerptGrant(lane: first.lane, output: first.output, feature: feature)
        let linkID: UUID
        // A consumer can decline the newer wording. Reuse the earlier tail's
        // identity only when both inputs were checked against this reservation's
        // original PCM and the new tail contains the earlier input from its start.
        if let extendingTail, extendingTail.grant == grant,
           extendingTail.samples.lowerBound == last.samples.lowerBound, extendingTail.samples.upperBound <= last.samples.upperBound {
            linkID = extendingTail.linkID
        } else {
            linkID = last.id
        }
        let tail = PublishedInput(id: last.id, linkID: linkID, samples: last.samples, digest: last.digest,
                                  grant: grant, expires: last.expires)
        let parts = selected.compactMap(\.text)
        guard var excerpt = WindowedRecordingExcerpt(storeID: storeID, recording: recording,
            text: parts.joined(separator: " "), expiresAt: expires,
            lane: first.lane, output: first.output, feature: feature, sourceWindows: selected.map(\.samples),
            sourceUTF8Lengths: parts.map { $0.utf8.count },
            excerptLink: .init(lastInputID: linkID, extendsInputID: predecessor(first.id))) else { return nil }
        // A fence is only replaced once closed. A result containing an older
        // input keeps that closed fence, even if the Live lane has since restarted.
        excerpt.savedComparison = selected.first { $0.savedComparison !== comparison[recording.source] }?.savedComparison
            ?? first.savedComparison
        return (excerpt, tail)
    }

    /// Publish all returned, independently verified passages that fit the recording.
    public func take(for recording: NativeFirstPassBatch, originalPCM: Data, now: Date = Date()) -> WindowedRecordingExcerpt? {
        lock.withLock {
            guard let feature, var track = tracks[recording.source] else { return nil }
            defer { tracks[recording.source] = track }
            let matches = eligible(track, recording: recording, pcm: originalPCM, now: now, onlyReturned: true)
            let prefix = matchPrefix(track.publishedInput, in: matches, recording: recording, pcm: originalPCM, feature: feature, now: now)
            guard let publication = ready(matches, recording: recording, feature: feature, predecessor: {
                guard let prefix, prefix.admits($0, now: now) else { return nil }
                return prefix.predecessorID
            }) else { return nil }
            reserve(publication.last, track: &track)
            return publication.excerpt
        }
    }

    private func publishReservation(_ id: UUID, in track: inout Track, feature: NativeMutationFence, now: Date) {
        guard var reservation = track.reservations[id] else { return }
        let owned = track.windows.filter { $0.owner == id && $0.expires > now && $0.admitted }
        var settled = owned
        if let ending = reservation.ending {
            if let pending = owned.first(where: { $0.id == ending.window && $0.text == nil }) {
                settled.removeAll { $0.samples.lowerBound == pending.samples.lowerBound }
            } else {
                ending.timeout.cancel()
                reservation.ending = nil
                track.reservations[id] = reservation
            }
        }
        if let id = reservation.protectedPrefix, let prior = owned.first(where: { $0.id == id }),
           let draft = prior.text {
            settled.removeAll { input in
                guard input.samples.lowerBound == prior.samples.lowerBound,
                      input.samples.upperBound > prior.samples.upperBound, let longer = input.text else { return false }
                return !TranscriptRevisionQuality.admitsSettlingEnd(draft: draft, longer: longer)
            }
        }
        let current = track.publishedInput
        let previous = reservation.last?.excerptLink
        let stillCurrent = previous.map { current?.linkID == $0.lastInputID } ?? false
        let publication = ready(settled, recording: reservation.recording,
                                extendingTail: stillCurrent ? current : nil, feature: feature) { openingID in
            guard let prefix = reservation.prefixMatch, prefix.admits(openingID, now: now) else { return nil }
            // A newer take can supersede this reservation. While its own tail
            // is still current, retain the original proof for any opening
            // input independently bound to that predecessor at reservation.
            guard current?.id == prefix.fingerprintID || (stillCurrent && previous?.extendsInputID == prefix.predecessorID)
            else { return nil }
            return prefix.predecessorID
        }
        if let publication, reservation.last.map({ publication.excerpt.extends($0) }) ?? true {
            reserve(publication.last, replacing: previous?.lastInputID, track: &track)
            reservation.continuation.yield(publication.excerpt)
            reservation.last = publication.excerpt
            track.reservations[id] = reservation
        }
        if !owned.contains(where: { $0.text == nil }) { track.finishReservation(id) }
    }

    private func releaseEnding(_ id: UUID, source: AudioSource) {
        lock.withLock {
            guard let feature, var track = tracks[source], track.reservations[id]?.ending != nil else { return }
            track.reservations[id]?.ending = nil
            publishReservation(id, in: &track, feature: feature, now: Date())
            tracks[source] = track
        }
    }

    /// At commit only, pre-authorise already submitted model inputs using the same
    /// exact PCM check. The result holds no PCM. An unknown future window is ineligible.
    public func awaitWindow(for recording: NativeFirstPassBatch, originalPCM: Data, now: Date = Date()) -> WindowedExcerptArrival? {
        lock.withLock {
            guard let feature, var track = tracks[recording.source] else { return nil }
            defer { tracks[recording.source] = track }
            track.windows.removeAll { $0.expires <= now }; finishIfEmpty(&track)
            guard track.reservations.count < 8, !track.reservations.values.contains(where: { $0.recording == recording }) else { return nil }
            let matches = eligible(track, recording: recording, pcm: originalPCM, now: now)
            guard matches.contains(where: { $0.text == nil }), let expires = matches.map(\.expires).max() else { return nil }
            let reservationID = UUID()
            let delivery = AsyncStream<WindowedRecordingExcerpt>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let approved = Set(matches.map(\.id))
            for i in track.windows.indices where approved.contains(track.windows[i].id) { track.windows[i].owner = reservationID }
            let prefix = matchPrefix(track.publishedInput, in: matches, recording: recording, pcm: originalPCM, feature: feature, now: now)
            track.reservations[reservationID] = .init(recording: recording, continuation: delivery.continuation, prefixMatch: prefix)
            // A preview that has reached its last second can already be in
            // flight when the recorder commits. Publish independent passages
            // immediately. Give just that growing, fully verified input at
            // most 200 ms to finish before saving its shorter draft. Neither
            // capture nor an already published revision waits on this timer.
            if let tail = matches.max(by: { $0.samples.upperBound < $1.samples.upperBound }),
               tail.text == nil,
               tail.samples.count >= LocalWindowedPreviewRecognizer.maximumPassageSamples - recording.range.source.sampleRate,
               let prior = matches.filter({ $0.text != nil && $0.samples.lowerBound == tail.samples.lowerBound &&
                   $0.samples.upperBound < tail.samples.upperBound }).max(by: { $0.samples.upperBound < $1.samples.upperBound }) {
                let source = recording.source
                let until = ContinuousClock.now.advanced(by: .milliseconds(200))
                let timeout = Task { [weak self] in
                    do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                    self?.releaseEnding(reservationID, source: source)
                }
                track.reservations[reservationID]?.ending = (tail.id, timeout)
                track.reservations[reservationID]?.protectedPrefix = prior.id
            }
            publishReservation(reservationID, in: &track, feature: feature, now: now)
            return WindowedExcerptArrival(stream: delivery.stream, expiresAt: expires) { [weak self] in
                self?.lock.withLock {
                    self?.tracks[recording.source]?.finishReservation(reservationID)
                }
            }
        }
    }
}
