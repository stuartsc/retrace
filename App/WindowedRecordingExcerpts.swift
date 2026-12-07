import CryptoKit
import Foundation
import Shared

/// A store-bound record of exact local model inputs. Each track retains at most
/// 64 range fingerprints and eight recording reservations. No PCM is retained.
public final class WindowedRecordingExcerpts: @unchecked Sendable {
    typealias Completion = @Sendable (VoiceRecognitionUpdate?) -> Void
    private struct Window {
        let id = UUID()
        let samples: Range<Int64>
        let digest: SHA256.Digest
        let expires: Date
        let lane: NativeMutationFence
        let output: NativeMutationFence?
        var text: String?
        var owner: UUID?

        var admitted: Bool {
            (try? lane.withAdmission { true }) == true &&
                (output.map { (try? $0.withAdmission { true }) == true } ?? true)
        }
    }
    private struct Reservation {
        let recording: NativeFirstPassBatch
        let continuation: AsyncStream<WindowedRecordingExcerpt>.Continuation
    }
    private struct Track {
        let identity: LiveAudioSampleIdentity
        var windows: [Window] = []
        var reservedThrough: Int64 = 0
        var reservations: [UUID: Reservation] = [:]

        mutating func finishReservation(_ id: UUID) {
            reservations.removeValue(forKey: id)?.continuation.finish()
            windows.removeAll { $0.owner == id }
        }

        mutating func finishAll() {
            for reservation in reservations.values { reservation.continuation.finish() }
            reservations.removeAll()
            windows.removeAll()
        }
    }

    public static let preferenceKey = "saveWindowedRecordingExcerptsTrialEnabled"
    let storeID: UUID
    private let lifetime: TimeInterval
    private let lock = NSLock()
    private var tracks: [AudioSource: Track] = [:]
    private var feature: NativeMutationFence?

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
              samples.count <= 38_400, pcm.count == samples.count * 2 else { return nil }
        let end = identity.approximateOrigin.addingTimeInterval(Double(samples.upperBound) / Double(identity.sampleRate))
        let window = Window(samples: samples, digest: SHA256.hash(data: pcm),
            expires: min(now, end).addingTimeInterval(lifetime), lane: lane, output: output)
        guard window.expires > now, window.admitted else { return nil }
        return lock.withLock {
            guard feature === grant, window.admitted else { return nil }
            var track = tracks[source] ?? Track(identity: identity)
            if !Self.sameStream(track.identity, identity) { track.finishAll(); track = Track(identity: identity) }
            guard samples.lowerBound >= track.reservedThrough else { return nil }
            // A new submission supersedes any overlapping previous revision.
            track.windows.removeAll { $0.expires <= now || $0.samples.overlaps(samples) || $0.lane !== lane }
            track.windows.append(window)
            track.windows.sort { $0.samples.lowerBound < $1.samples.lowerBound }
            if track.windows.count > 64, let unowned = track.windows.firstIndex(where: { $0.owner == nil }) {
                track.windows.remove(at: unowned)
            }
            finishIfEmpty(&track)
            tracks[source] = track
            return { [weak self] value in self?.complete(window.id, source: source, value: value, now: Date()) }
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
            defer { finishIfEmpty(&track); tracks[source] = track }
            let window = track.windows[i]
            guard let value, window.expires > now, window.admitted,
                  Self.sameStream(track.identity, value.source), value.startSample == window.samples.lowerBound,
                  value.endSample == window.samples.upperBound, !value.isFinal, value.tokens.isEmpty,
                  value.text.utf8.count <= 8_192, !value.text.contains("\0") else { track.windows.remove(at: i); return }
            let words = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { track.windows.remove(at: i); return }
            track.windows[i].text = words
            // Lane inference emits in submission order. A late attachment contains
            // one whole, pre-approved window. Later words never append to the row.
            if let owner = window.owner, let reservation = track.reservations[owner],
               let excerpt = WindowedRecordingExcerpt(storeID: storeID, recording: reservation.recording,
                    text: words, expiresAt: window.expires, lane: window.lane, output: window.output, feature: feature,
                    sourceWindows: [window.samples]) {
                reserve(through: window.samples.upperBound, track: &track)
                reservation.continuation.yield(excerpt)
                track.finishReservation(owner)
            }
        }
    }

    private func reserve(through end: Int64, track: inout Track) {
        track.reservedThrough = max(track.reservedThrough, end)
        // An earlier file retains its already-proven in-flight window even when
        // a later overlapping file has published its own newer ready text.
        track.windows.removeAll { $0.owner == nil && $0.samples.lowerBound < track.reservedThrough }
    }

    /// Match complete, in-bounds windows against the exact converted signal in this
    /// raw recording. Different echo-masked PCM sharing the clock cannot pass.
    private func eligible(_ track: Track, recording: NativeFirstPassBatch, pcm: Data, now: Date, onlyReturned: Bool = false) -> [Window] {
        let source = recording.range.source
        guard Self.sameStream(track.identity, source), pcm.count == Int(recording.frameCount) * 2 else { return [] }
        return track.windows.filter { window in
            guard window.owner == nil, !onlyReturned || window.text != nil, window.expires > now, window.samples.lowerBound >= max(source.startSample, track.reservedThrough),
                  window.samples.upperBound <= source.startSample + source.sampleCount, window.admitted else { return false }
            let lower = pcm.startIndex + Int(window.samples.lowerBound - source.startSample) * 2
            let upper = pcm.startIndex + Int(window.samples.upperBound - source.startSample) * 2
            return SHA256.hash(data: pcm[lower..<upper]) == window.digest
        }
    }

    private func ready(_ windows: [Window], track: inout Track, recording: NativeFirstPassBatch,
                       feature: NativeMutationFence) -> WindowedRecordingExcerpt? {
        var selected: [Window] = [], run: [Window] = []
        var selectedFrames: Int64 = 0, size = 0
        for window in windows {
            guard let text = window.text else { continue }
            if let previous = run.last, previous.samples.upperBound != window.samples.lowerBound ||
                previous.lane !== window.lane || previous.output !== window.output || size + 1 + text.utf8.count > 16_384 {
                run.removeAll(keepingCapacity: true); size = 0
            }
            size += text.utf8.count + (run.isEmpty ? 0 : 1)
            run.append(window)
            if let first = run.first, window.samples.upperBound - first.samples.lowerBound > selectedFrames {
                selected = run; selectedFrames = window.samples.upperBound - first.samples.lowerBound
            }
        }
        guard let first = selected.first, let last = selected.last, let expires = selected.map(\.expires).min(),
              let excerpt = WindowedRecordingExcerpt(storeID: storeID, recording: recording,
                text: selected.compactMap(\.text).joined(separator: " "), expiresAt: expires,
                lane: first.lane, output: first.output, feature: feature,
                sourceWindows: selected.map(\.samples)) else { return nil }
        reserve(through: last.samples.upperBound, track: &track)
        return excerpt
    }

    /// One recording can take the longest contiguous returned run, earliest on a tie.
    public func take(for recording: NativeFirstPassBatch, originalPCM: Data, now: Date = Date()) -> WindowedRecordingExcerpt? {
        lock.withLock {
            guard let feature, var track = tracks[recording.source] else { return nil }
            defer { tracks[recording.source] = track }
            return ready(eligible(track, recording: recording, pcm: originalPCM, now: now, onlyReturned: true), track: &track,
                         recording: recording, feature: feature)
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
            guard let expires = matches.map(\.expires).max() else { return nil }
            let reservationID = UUID()
            let delivery = AsyncStream<WindowedRecordingExcerpt>.makeStream(bufferingPolicy: .bufferingNewest(1))
            // Cover a result returned between the immediate lookup and registration.
            if let arrived = ready(matches, track: &track, recording: recording, feature: feature) {
                delivery.continuation.yield(arrived); delivery.continuation.finish()
            } else {
                let approved = Set(matches.map(\.id))
                for i in track.windows.indices where approved.contains(track.windows[i].id) { track.windows[i].owner = reservationID }
                track.reservations[reservationID] = .init(recording: recording, continuation: delivery.continuation)
            }
            return WindowedExcerptArrival(stream: delivery.stream, expiresAt: expires) { [weak self] in
                self?.lock.withLock {
                    self?.tracks[recording.source]?.finishReservation(reservationID)
                }
            }
        }
    }
}
