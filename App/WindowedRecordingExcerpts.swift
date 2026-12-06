import CryptoKit
import Foundation
import Shared

/// One store, two independent tracks. Only already returned local Whisper windows
/// participate in the post-save lookup. Missing windows have no coverage meaning.
public final class WindowedRecordingExcerpts: @unchecked Sendable {
    private struct Window {
        let samples: Range<Int64>
        let text: String
        let digest: SHA256.Digest
        let expires: Date
        let lane: NativeMutationFence
        let output: NativeMutationFence?
    }

    private struct Track {
        let identity: LiveAudioSampleIdentity
        var windows: [Window] = []
        var reservedThrough: Int64 = 0
    }

    public static let preferenceKey = "saveWindowedRecordingExcerptsTrialEnabled"
    private let storeID: UUID
    private let lock = NSLock()
    private var tracks: [AudioSource: Track] = [:]

    private var feature: NativeMutationFence?

    public convenience init(storeID: UUID) { self.init(storeID: storeID, enabled: true) }
    public init(storeID: UUID, enabled: Bool) {
        self.storeID = storeID
        feature = enabled ? NativeMutationFence() : nil
    }
    public var isEnabled: Bool { lock.withLock { feature != nil } }

    func setEnabled(_ enabled: Bool) {
        let previous: NativeMutationFence? = lock.withLock {
            guard enabled != (feature != nil) else { return nil }
            let previous = feature
            feature = enabled ? NativeMutationFence() : nil
            for source in Array(tracks.keys) { tracks[source]?.windows.removeAll() }
            return previous
        }
        previous?.invalidate()
    }

    func discardWindows(source: AudioSource) {
        lock.withLock { tracks[source]?.windows.removeAll() }
    }

    static func sameStream(_ a: LiveAudioSampleIdentity, _ b: LiveAudioSampleIdentity) -> Bool {
        a.recordingGeneration == b.recordingGeneration && a.continuityID == b.continuityID &&
            a.sampleRate == b.sampleRate && a.approximateOrigin == b.approximateOrigin
    }

    /// Called only by the local window decoder. The digest is over its exact
    /// submitted PCM, including lookback. Echo-masked microphone bytes therefore
    /// cannot be attributed to a different original signal with the same clock.
    func receive(_ value: VoiceRecognitionUpdate, pcm: Data, source: AudioSource,
                 lane: NativeMutationFence, output: NativeMutationFence?, now: Date = Date()) {
        let identity = value.source
        guard isEnabled, source.isNativeCaptureTrack, (source == .system) == (output != nil),
              output !== lane, identity.isValid, !value.isFinal, value.tokens.isEmpty,
              value.startSample >= identity.startSample, value.startSample < value.endSample,
              value.endSample - value.startSample <= 38_400,
              pcm.count == Int(value.endSample - value.startSample) * 2,
              value.text.utf8.count <= 8_192, !value.text.contains("\0") else { return }
        let samples = value.startSample..<value.endSample
        let end = identity.approximateOrigin.addingTimeInterval(Double(value.endSample) / Double(identity.sampleRate))
        let expires = min(now, end).addingTimeInterval(60)
        guard expires > now, (try? lane.withAdmission { true }) == true,
              output.map({ (try? $0.withAdmission { true }) == true }) ?? true else { return }
        let text = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: pcm)
        lock.withLock {
            guard feature != nil, (try? lane.withAdmission { true }) == true else { return }
            var track = tracks[source] ?? Track(identity: identity)
            if !Self.sameStream(track.identity, identity) { track = Track(identity: identity) }
            guard samples.lowerBound >= track.reservedThrough else { return }
            // The latest delivered revision replaces every intersecting earlier
            // hypothesis, including when the decoder retracts text.
            track.windows.removeAll { $0.expires <= now || $0.samples.overlaps(samples) || $0.lane !== lane }
            if !text.isEmpty {
                track.windows.append(.init(samples: samples, text: text, digest: digest, expires: expires,
                                           lane: lane, output: output))
                track.windows.sort { $0.samples.lowerBound < $1.samples.lowerBound }
                if track.windows.count > 64 { track.windows.removeFirst() }
            }
            tracks[source] = track
        }
    }

    /// One lookup just after the canonical AAC and raw SQLite row commit. A
    /// successful reservation is single use across overlapping batch recordings,
    /// even if deletion or revocation later defeats the write. Published or late
    /// revisions never reopen an older row.
    public func take(for recording: NativeFirstPassBatch, originalPCM: Data,
                     now: Date = Date()) -> WindowedRecordingExcerpt? {
        let source = recording.range.source
        guard originalPCM.count == Int(recording.frameCount) * 2 else { return nil }
        return lock.withLock {
            guard let feature, var track = tracks[recording.source], Self.sameStream(track.identity, source) else { return nil }
            let end = source.startSample + source.sampleCount
            var selected: [Window] = []
            var selectedFrames: Int64 = 0
            var run: [Window] = []
            var size = 0
            for window in track.windows {
                guard window.expires > now, window.samples.lowerBound >= max(source.startSample, track.reservedThrough),
                      window.samples.upperBound <= end, (try? window.lane.withAdmission { true }) == true,
                      window.output.map({ (try? $0.withAdmission { true }) == true }) ?? true else { continue }
                let lower = originalPCM.startIndex + Int(window.samples.lowerBound - source.startSample) * 2
                let upper = originalPCM.startIndex + Int(window.samples.upperBound - source.startSample) * 2
                guard SHA256.hash(data: originalPCM[lower..<upper]) == window.digest else { continue }
                // Never manufacture an FTS phrase across missing audio. Use the
                // longest contiguous proven run, choosing the earlier on a tie.
                if let previous = run.last, previous.samples.upperBound != window.samples.lowerBound ||
                    previous.lane !== window.lane || previous.output !== window.output ||
                    size + 1 + window.text.utf8.count > 16_384 {
                    run.removeAll(keepingCapacity: true)
                    size = 0
                }
                size += window.text.utf8.count + (run.isEmpty ? 0 : 1)
                run.append(window)
                if let first = run.first {
                    let frames = window.samples.upperBound - first.samples.lowerBound
                    if frames > selectedFrames {
                        selected = run
                        selectedFrames = frames
                    }
                }
            }
            guard let first = selected.first, let last = selected.last, let expires = selected.map(\.expires).min(),
                  let excerpt = WindowedRecordingExcerpt(storeID: storeID, recording: recording,
                    text: selected.map(\.text).joined(separator: " "), expiresAt: expires,
                    lane: first.lane, output: first.output, feature: feature) else { return nil }
            track.reservedThrough = last.samples.upperBound
            track.windows.removeAll { $0.samples.lowerBound < last.samples.upperBound || $0.expires <= now }
            tracks[recording.source] = track
            return excerpt
        }
    }
}
