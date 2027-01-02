import CryptoKit
import Foundation
import Shared

extension AudioTranscription {
    public var isSpellingRevision: Bool {
        guard id > 0, source.isNativeCaptureTrack, transcriptionPass == 3, sessionID == nil,
              confidence == nil, detectedLanguage == nil, audioVariant == "raw", transcriptStatus == "needs_review",
              qualityFlags == AudioPreparationMetadata.spellingRevision, let path = audioPath, let batchAudioPath,
              path.utf8.elementsEqual(batchAudioPath.utf8), Self.isConversationPath(path), startTime.timeIntervalSince1970.isFinite,
              endTime.timeIntervalSince1970.isFinite, startTime < endTime,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.utf8.contains(0) else { return false }
        return true
    }

    private static func isConversationPath(_ path: String) -> Bool {
        path.utf8.count <= 1_024 && path.hasPrefix("audio/") &&
            (path.hasSuffix(".m4a") || AudioRecoveryPath.isRecording(path)) &&
            !path.utf8.contains(0) && !path.contains("\\") &&
            path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Overlap checks require text tied to the original track. Each saved
    /// revision has its own row ID and needs evidence for its own wording.
    public var isConversationOverlapRecording: Bool {
        guard id > 0, source.isNativeCaptureTrack, sessionID == nil, audioVariant == "raw",
              !AudioPreparationMetadata.isLocalConfirmedWording(qualityFlags),
              !text.isEmpty, endTime >= startTime, let path = audioPath, Self.isConversationPath(path) else { return false }
        if isSpellingRevision { return true }
        if let batchAudioPath {
            return (1...3).contains(transcriptionPass) && batchAudioPath == path &&
                !AudioPreparationMetadata.isWindowedExcerpt(qualityFlags) &&
                (transcriptStatus == "transcribed" || transcriptStatus == "needs_review")
        }
        return transcriptionPass == 1 && AudioPreparationMetadata.isWindowedExcerpt(qualityFlags) &&
            confidence == nil && detectedLanguage == nil &&
            ["pending", "needs_repair", "needs_review"].contains(transcriptStatus)
    }
}

/// Recent capture-to-text joins for the Live reader. No PCM, recognised words or
/// SQLite work are retained here. Old recordings still read through normal history.
public final class ConversationAudioLineage: @unchecked Sendable {
    private struct Sentence {
        let samples: Range<Int64>
        let timed: Bool
        var position: ConversationAudioAnchor.SentencePosition = .unknown
    }

    /// Bounds for judging a proposed correction, never for seeking or joining
    /// sentences. Bind them to the exact committed rows and wording of one pass.
    private struct Reading {
        let ids: [Int64]
        let signature: HashedAuthenticationCode<SHA256>
        // A word added by an untimed full reading has no local position.
        let windows: [Range<Int64>?]
    }

    fileprivate struct Excerpt: Equatable {
        let windows: [Range<Int64>]
        let utf8Lengths: [Int]
        let signature: HashedAuthenticationCode<SHA256>
        let grant: ConversationExcerptGrant
        let link: ConversationExcerptLink?
        let opening: HashedAuthenticationCode<SHA256>?
        let ending: HashedAuthenticationCode<SHA256>?

        init(windows: [Range<Int64>], utf8Lengths: [Int], text: String, key: SymmetricKey,
             grant: ConversationExcerptGrant, link: ConversationExcerptLink?) {
            self.windows = windows
            self.utf8Lengths = utf8Lengths
            self.grant = grant
            self.link = link
            let bytes = Data(text.utf8)
            signature = HMAC<SHA256>.authenticationCode(for: bytes, using: key)
            // Two process-local comparisons. Never keep the original words here.
            guard windows.count == utf8Lengths.count,
                  let first = utf8Lengths.first, let last = utf8Lengths.last,
                  first > 0, last > 0, first <= bytes.count, last <= bytes.count else {
                opening = nil
                ending = nil
                return
            }
            opening = HMAC<SHA256>.authenticationCode(for: bytes.prefix(first), using: key)
            ending = HMAC<SHA256>.authenticationCode(for: bytes.suffix(last), using: key)
        }
    }

    struct SpellingRevision {
        let manifest: AudioMediaManifest
        fileprivate let originalID: Int64
        fileprivate let original: Excerpt
        fileprivate let corrected: Excerpt
        fileprivate let internalReplacement: Bool
        fileprivate let startTime: Date
        fileprivate let endTime: Date
    }

    package enum SpellingDisposition: Error { case linkedOpening, linkedTail }

    private struct ReboundExcerpt {
        let id: Int64
        let proof: SpellingRevision
        let openingLink: ConversationExcerptLink?
        let endingInputID: UUID?
    }

    private struct Recording {
        let rawID: Int64
        let manifest: AudioMediaManifest
        let identity: LiveAudioSampleIdentity
        var excerpt: Excerpt?
        var checked: ReviewedExcerpt?
        var reboundExcerpt: ReboundExcerpt?
        var conflicted = false
        var nativeRanges: [Range<Int64>] = []
        var nativeUpdateRanges: [Range<Int64>] = []
        var nativeUpdateSignature: HashedAuthenticationCode<SHA256>?
        var sentencePass = 0
        var sentences = [Int64: Sentence]()
        var reading: Reading?
    }
    private let lock = NSLock()
    private let key = SymmetricKey(size: .bits256)
    private var byPath = [String: Recording]()
    private var pathsByTrack = [AudioSource: [String]]()

    public init() {}

    // In-memory only. A checked recording stays provisional. Keep indices,
    // sample limits and media ownership here, never a second copy of the text.
    // The existing 128-recording limit per source also bounds these entries.
    struct CheckedRun: Equatable, Sendable {
        let words: Range<Int>
        let samples: Range<Int64>
    }

    fileprivate struct PublishedCheck: Sendable {
        struct Row: Sendable {
            let id: Int64
            let start: Int64
            let end: Int64
            let signature: HashedAuthenticationCode<SHA256>
        }
        let original: HashedAuthenticationCode<SHA256>
        let rows: [Row]
    }

    struct ReviewedExcerpt: Sendable {
        let token: UUID
        let rowID: Int64
        let start: Date
        let manifest: AudioMediaManifest
        let samples: LiveAudioSampleIdentity
        let previewGrant: ConversationExcerptGrant
        let runs: [CheckedRun]
        fileprivate let published: PublishedCheck?
        var hasSettled: Bool { published != nil }
        fileprivate let unprompted: HashedAuthenticationCode<SHA256>?
        let fence: NativeMutationFence
        let currentFile: @Sendable () -> Bool
        let expires: ContinuousClock.Instant

        var path: String { manifest.relativePath }
    }

    struct HintPair: Sendable {
        let neighbour: ReviewedExcerpt
        let target: ReviewedExcerpt
        let options: [CheckedRun]
        let isFollowing: Bool
    }

    private struct SampleClock: Hashable {
        let store: UUID
        let source: AudioSource
        let generation: UUID
        let continuity: UUID
        let rate: Int
        let origin: Date

        init(_ recording: Recording) {
            store = recording.manifest.nativeStoreID
            source = recording.manifest.source
            generation = recording.identity.recordingGeneration
            continuity = recording.identity.continuityID
            rate = recording.identity.sampleRate
            origin = recording.identity.approximateOrigin
        }
    }

    private func immediateFollowingPaths(in registrations: [String: Recording]) -> [String: String] {
        let clocks = Dictionary(grouping: registrations.values, by: SampleClock.init)
        var paths: [String: String] = [:]
        for track in clocks.values {
            let positions = Dictionary(grouping: track) { $0.identity.startSample }
            let ordered = positions.keys.sorted()
            for (lower, upper) in zip(ordered, ordered.dropFirst()) {
                // An unchecked recording between these starts, or a second
                // registration at either start, defeats adjacency.
                guard let earlier = positions[lower], earlier.count == 1,
                      let latest = positions[upper], latest.count == 1 else { continue }
                paths[earlier[0].manifest.relativePath] = latest[0].manifest.relativePath
            }
        }
        return paths
    }

    func rememberReview(_ checked: AudioTranscriptionQueries.CheckedHint, rowID: Int64, start: Date,
                        saved: String, fence: NativeMutationFence, currentFile: @escaping @Sendable () -> Bool) {
        let manifest = checked.manifest
        let path = manifest.relativePath
        guard let samples = manifest.sourceRanges.first?.source,
              checked.runs.count <= 8,
              let excerpt = lock.withLock({ byPath[path]?.excerpt }),
              let windows = excerptWindows(rowID: rowID, manifest: manifest, saved: saved),
              !windows.isEmpty, currentFile(), (try? fence.withAdmission { true }) == true else { return }
        var runs: [CheckedRun] = []
        for range in checked.runs {
            guard range.lowerBound >= 0, range.upperBound <= windows.count, (3...12).contains(range.count),
                  let first = windows[range].first, windows[range].allSatisfy({ $0 == first }) else { return }
            let absolute = (samples.startSample + first.lowerBound)..<(samples.startSample + first.upperBound)
            runs.append(CheckedRun(words: range, samples: absolute))
        }
        let unprompted = checked.unprompted.flatMap { unpromptedSignature($0) }
        lock.withLock {
            guard let item = byPath[path], !item.conflicted, item.rawID == rowID,
                  item.manifest == manifest, item.sentencePass == 0,
                  item.excerpt == excerpt else { return }
            byPath[path]?.checked = ReviewedExcerpt(token: UUID(), rowID: rowID, start: start, manifest: manifest,
                samples: samples, previewGrant: excerpt.grant, runs: runs, published: nil, unprompted: unprompted, fence: fence,
                currentFile: currentFile, expires: .now.advanced(by: .seconds(900)))
        }
    }

    private func unpromptedSignature(_ text: String) -> HashedAuthenticationCode<SHA256>? {
        guard !text.isEmpty, text.utf8.prefix(4097).count <= 4096 else { return nil }
        return HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)
    }

    func matchesUnprompted(_ candidate: String, for pair: HintPair) -> Bool {
        guard let expected = pair.target.unprompted else { return false }
        return unpromptedSignature(candidate) == expected
    }

    /// Prefer the checked predecessor. A checked successor may contribute only
    /// from a whole preview window after the target's original audio ends.
    func checkedPairs(for path: String? = nil) -> [HintPair] {
        let registrations = lock.withLock { byPath }
        let entries = registrations.values.compactMap { item -> ReviewedExcerpt? in
            guard !item.conflicted, let checked = item.checked,
                  item.sentencePass == (checked.hasSettled ? 3 : 0) else { return nil }
            return checked
        }
        let now = ContinuousClock.now
        let tracks = Dictionary(grouping: entries) { $0.manifest.source }
        var pairs: [HintPair] = []
        var followingPaths: [String: String]?
        for track in tracks.values {
            let ordered = track.sorted { $0.start < $1.start }
            let counts = Dictionary(grouping: ordered, by: \.start)
            for (earlier, later) in zip(ordered, ordered.dropFirst()) {
                let a = earlier.samples, b = later.samples
                let earlierEnd = a.startSample + a.sampleCount
                let interval = later.start.timeIntervalSince(earlier.start)
                guard path == nil || earlier.path == path || later.path == path,
                      counts[earlier.start]?.count == 1, counts[later.start]?.count == 1,
                      earlier.expires > now, later.expires > now,
                      earlier.previewGrant == later.previewGrant,
                      earlier.fence === later.fence, earlier.rowID != later.rowID,
                      earlier.manifest.nativeStoreID == later.manifest.nativeStoreID,
                      a.recordingGeneration == b.recordingGeneration, a.continuityID == b.continuityID,
                      a.sampleRate == b.sampleRate, a.approximateOrigin == b.approximateOrigin,
                      a.startSample < b.startSample, earlierEnd >= b.startSample,
                      interval > 0, interval <= 30,
                      abs(interval - Double(b.startSample - a.startSample) / Double(b.sampleRate)) < 0.003 else { continue }
                if !earlier.hasSettled, !later.hasSettled, path == nil || later.path == path {
                    let options = earlier.runs.filter { $0.samples.upperBound <= b.startSample }.sorted {
                        ($0.samples.upperBound, $0.words.upperBound) > ($1.samples.upperBound, $1.words.upperBound)
                    }
                    if !options.isEmpty {
                        pairs.append(.init(neighbour: earlier, target: later, options: options, isFollowing: false))
                    }
                }
                if (path == nil || earlier.path == path), earlier.unprompted != nil {
                    let options = later.runs.filter { $0.samples.lowerBound >= earlierEnd }.sorted {
                        ($0.samples.lowerBound, $0.words.lowerBound) < ($1.samples.lowerBound, $1.words.lowerBound)
                    }
                    guard !options.isEmpty else { continue }
                    if followingPaths == nil { followingPaths = immediateFollowingPaths(in: registrations) }
                    guard followingPaths?[earlier.path] == later.path else { continue }
                    pairs.append(.init(neighbour: later, target: earlier, options: options, isFollowing: true))
                }
            }
        }
        return pairs.sorted {
            if $0.target.start != $1.target.start { return $0.target.start > $1.target.start }
            if $0.target.rowID != $1.target.rowID { return $0.target.rowID > $1.target.rowID }
            return !$0.isFollowing && $1.isFollowing
        }
    }

    func stillCurrent(_ pair: HintPair) -> Bool {
        guard pair.neighbour.currentFile(), pair.target.currentFile(),
              (try? pair.target.fence.withAdmission { true }) == true else { return false }
        return checkedPairs(for: pair.target.path).contains { now in
            now.neighbour.token == pair.neighbour.token && now.target.token == pair.target.token &&
                now.target.fence === pair.target.fence && now.isFollowing == pair.isFollowing &&
                now.options == pair.options
        }
    }

    /// Reopen an original by its own file clock. Saved sentences have UTC
    /// millisecond bounds, not the recogniser's precise input ranges or grants.
    public struct RecordingRequest: Sendable {
        let id: Int64
        let path: String
        let source: AudioSource
        private let offsetsMS: Range<Int64>
        private let isSentence: Bool

        init?(_ row: AudioTranscription) {
            guard row.isConversationOverlapRecording, let path = row.audioPath,
                  let name = path.split(separator: "/").last else { return nil }
            let fields = name.split(separator: "_", maxSplits: 3)
            guard fields.count == 4, fields[0] == "batch", fields[2] == row.source.rawValue,
                  let startMS = Int64(fields[1]), startMS > 0,
                  let lower = Int64(exactly: (row.startTime.timeIntervalSince1970 * 1_000).rounded()),
                  let upper = Int64(exactly: (row.endTime.timeIntervalSince1970 * 1_000).rounded()),
                  lower >= startMS, upper > lower, upper - startMS <= 60_001 else { return nil }
            id = row.id
            self.path = path
            source = row.source
            offsetsMS = (lower - startMS)..<(upper - startMS)
            isSentence = row.batchAudioPath == path && !row.isSpellingRevision
        }

        func restoredAnchor(storeID: UUID, identity: LiveAudioSampleIdentity) -> ConversationAudioAnchor? {
            guard identity.isValid else { return nil }
            let rate = Int64(identity.sampleRate / 1_000)
            let begin = offsetsMS.lowerBound * rate
            let end = offsetsMS.upperBound * rate
            guard begin < identity.sampleCount, end <= identity.sampleCount + rate else { return nil }
            let start = identity.startSample
            let whole = start..<(start + identity.sampleCount)
            let envelope: Range<Int64>?
            if begin == 0, abs(end - identity.sampleCount) <= rate {
                envelope = nil
            } else {
                // Saved previews have no sentence timing. Both ends of a saved
                // sentence and the filename clock were truncated to milliseconds.
                // Widen by one millisecond in each direction inside the file.
                guard isSentence else { return nil }
                let lower = start + max(0, begin - rate)
                let upper = start + min(identity.sampleCount, end + rate)
                envelope = lower..<upper
            }
            return ConversationAudioAnchor(storeID: storeID, source: source, identity: identity,
                samples: whole, recognisedRanges: [], savedSentenceEnvelope: envelope,
                sentencePosition: isSentence && envelope == nil ? .only : .unknown)
        }
    }

    public func missingRecordingRequests(for rows: [AudioTranscription]) -> [RecordingRequest] {
        let registered = lock.withLock { Set(byPath.keys) }
        return rows.prefix(512).compactMap { row in
            guard let path = row.audioPath, !registered.contains(path) else { return nil }
            return RecordingRequest(row)
        }
    }

    public func register(_ manifest: AudioMediaManifest, rawID: Int64) {
        let source = manifest.source
        guard rawID > 0, source.isNativeCaptureTrack, manifest.sourceRanges.count == 1,
              let slice = manifest.sourceRanges.first, slice.batchStartSample == 0, slice.source.isValid,
              slice.source.sampleCount == manifest.frameCount, slice.source.sampleRate == manifest.sampleRate else { return }
        lock.withLock {
            if let prior = byPath[manifest.relativePath] {
                if prior.rawID != rawID || prior.manifest != manifest { byPath[manifest.relativePath]?.conflicted = true }
                return
            }
            if pathsByTrack[source, default: []].count == 128 {
                let oldest = pathsByTrack[source, default: []].removeFirst()
                byPath.removeValue(forKey: oldest)
            }
            pathsByTrack[source, default: []].append(manifest.relativePath)
            byPath[manifest.relativePath] = Recording(rawID: rawID, manifest: manifest, identity: slice.source)
        }
    }

    func savedNativeRanges(_ ranges: [Range<Int64>], updateRanges: [Range<Int64>],
                           text: String, for batch: UntranscribedBatch) {
        let updateSignature = !updateRanges.isEmpty && updateRanges.count <= 128 && text.utf8.count <= 32_768
            ? HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key) : nil
        lock.withLock {
            guard ranges.count <= 128, let recording = byPath[batch.audioPath], recording.rawID == batch.id,
                  recording.manifest.source == batch.source, !recording.conflicted, recording.sentencePass == 0 else { return }
            byPath[batch.audioPath]?.nativeRanges = ranges
            let lower = recording.identity.startSample
            let upper = lower + recording.identity.sampleCount
            if let updateSignature, updateRanges.allSatisfy({
                !$0.isEmpty && $0.lowerBound >= lower && $0.upperBound <= upper
            }) {
                byPath[batch.audioPath]?.nativeUpdateRanges = updateRanges
                byPath[batch.audioPath]?.nativeUpdateSignature = updateSignature
            } else {
                byPath[batch.audioPath]?.nativeUpdateRanges = []
                byPath[batch.audioPath]?.nativeUpdateSignature = nil
            }
        }
    }

    func savedExcerpt(_ excerpt: WindowedRecordingExcerpt, manifest: AudioMediaManifest) {
        let replacement = Excerpt(windows: excerpt.sourceWindows, utf8Lengths: excerpt.sourceUTF8Lengths,
            text: excerpt.text, key: key, grant: excerpt.conversationGrant, link: excerpt.excerptLink)
        lock.withLock {
            let path = manifest.relativePath
            guard let existing = byPath[path], existing.manifest == manifest, !existing.conflicted,
                  existing.rawID == excerpt.recording.rawBatchID, existing.sentencePass == 0 else { return }
            if existing.excerpt != replacement { byPath[path]?.checked = nil }
            byPath[path]?.excerpt = replacement
        }
    }

    /// Only a live publication has the association between each fragment of
    /// the *exact* saved text and the source samples passed to the recogniser.
    /// Return enclosing windows relative to the recording, never word times.
    func excerptWindows(rowID: Int64, manifest: AudioMediaManifest, saved: String) -> [Range<Int64>]? {
        guard saved.utf8.count <= 4096,
              let item = lock.withLock({ byPath[manifest.relativePath] }),
              !item.conflicted, item.rawID == rowID, item.manifest == manifest,
              item.sentencePass == 0, let excerpt = item.excerpt, !excerpt.windows.isEmpty,
              excerpt.windows.count == excerpt.utf8Lengths.count,
              excerpt.signature == HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)
        else { return nil }
        let bytes = Array(saved.utf8)
        var offset = 0
        var ranges: [Range<Int64>] = []
        for (window, length) in zip(excerpt.windows, excerpt.utf8Lengths) {
            if offset > 0 {
                guard offset < bytes.count, bytes[offset] == 32 else { return nil }
                offset += 1
            }
            let end = offset + length
            let start = item.identity.startSample
            guard end <= bytes.count, let phrase = String(bytes: bytes[offset..<end], encoding: .utf8),
                  window.lowerBound >= start, window.upperBound <= start + item.identity.sampleCount else { return nil }
            let count = phrase.split(whereSeparator: \.isWhitespace).count
            guard count > 0, ranges.count + count <= 256 else { return nil }
            let relative = (window.lowerBound - start)..<(window.upperBound - start)
            ranges.append(contentsOf: repeatElement(relative, count: count))
            offset = end
        }
        return offset == bytes.count ? ranges : nil
    }

    /// The file can start mid-way through the preceding utterance even
    /// when the two excerpts share no decoder input ID. Find the actual
    /// samples on either side of the saved words, not a fixed five seconds.
    func neighbouringSpeech(id: Int64?, path: String, source: AudioSource, saved: String,
                            ids: [Int64] = [], pass: Int = 0, confirmedEnding: Bool = false) -> NeighbouringSpeech? {
        guard !saved.isEmpty, saved.utf8.count <= 4096 else { return nil }
        let signature = HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)
        return lock.withLock {
            guard let item = byPath[path], !item.conflicted,
                  item.manifest.source == source, item.manifest.relativePath.utf8.elementsEqual(path.utf8),
                  let excerpt = item.excerpt, let first = excerpt.windows.first,
                  let last = excerpt.windows.last, let paths = pathsByTrack[source] else { return nil }
            if let id {
                guard item.rawID == id, item.sentencePass == 0, excerpt.signature == signature else { return nil }
            } else {
                // The old preview no longer owns these rows. Require the exact
                // transaction that replaced it before reusing its sample bounds.
                guard pass > 0, pass == item.sentencePass, !ids.isEmpty,
                      let reading = item.reading, reading.ids == ids, reading.signature == signature else { return nil }
            }
            let clock = SampleClock(item)
            let start = item.identity.startSample
            let end = start + item.identity.sampleCount
            guard start <= first.lowerBound, last.upperBound <= end else { return nil }
            let before = start..<first.lowerBound
            let after = last.upperBound..<end
            var opening = [Range<Int64>]()
            var ending = [Range<Int64>]()
            for otherPath in paths where otherPath != path {
                guard let other = byPath[otherPath], other.rawID != item.rawID, !other.conflicted,
                      SampleClock(other) == clock, let neighbour = other.excerpt,
                      neighbour.grant == excerpt.grant else { continue }
                let earlier = other.identity.startSample < start
                guard earlier || other.identity.startSample > start else { continue }
                // Only use fragments for which this grant published text.
                // A finished neighbour can still own the same audio.
                let side = earlier ? before : after
                guard !side.isEmpty else { continue }
                for (index, window) in neighbour.windows.enumerated() where window.overlaps(side) {
                    // A following preview may re-read the very same last
                    // phrase with more trailing audio. That is not evidence
                    // for *additional* words. Only a timed ending independently
                    // heard without the following prompt can use this exception.
                    if confirmedEnding, !earlier, index == 0, item.sentencePass == 0,
                       other.sentencePass == 0, window.lowerBound == last.lowerBound,
                       let ending = excerpt.ending, neighbour.opening == ending { continue }
                    let slice = window.clamped(to: side)
                    let local = (slice.lowerBound - start)..<(slice.upperBound - start)
                    if earlier { opening.append(local) } else { ending.append(local) }
                }
            }
            guard !opening.isEmpty || !ending.isEmpty else { return nil }
            return NeighbouringSpeech(sampleRate: clock.rate, sampleCount: item.identity.sampleCount,
                                     opening: opening, ending: ending)
        }
    }

    /// A continuation starts with the exact decoder input of a previous
    /// recording. An untimed full-file result cannot say which side of the
    /// join owns its new opening. This is a veto, never a disclosure grant.
    func hasLinkedOpening(_ batch: UntranscribedBatch) -> Bool {
        guard let saved = batch.windowedExcerpt?.text, saved.utf8.count <= 4096,
              !saved.isEmpty else { return false }
        let signature = HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)
        return lock.withLock {
            guard let item = byPath[batch.audioPath],
                  item.rawID == batch.id, item.sentencePass == 0, !item.conflicted,
                  item.manifest.source == batch.source,
                  item.manifest.relativePath.utf8.elementsEqual(batch.audioPath.utf8),
                  let excerpt = item.excerpt, excerpt.signature == signature,
                  let input = excerpt.link?.extendsInputID else { return false }
            // At most 128 registrations on this track, never a history scan.
            return pathsByTrack[batch.source]?.contains { path in
                guard let prior = byPath[path], !prior.conflicted, prior.rawID != batch.id else { return false }
                if prior.sentencePass == 3 {
                    return Self.hasLinkedGrowth(from: prior, to: item, allowReboundEnding: true)
                }
                guard prior.sentencePass == 0, let predecessor = prior.excerpt else { return false }
                return predecessor.link?.lastInputID == input && predecessor.grant == excerpt.grant
            } == true
        }
    }

    func readingWindows(ids: [Int64], pass: Int, manifest: AudioMediaManifest, saved: String) -> [Range<Int64>?]? {
        guard saved.utf8.count <= 4096, let item = lock.withLock({ byPath[manifest.relativePath] }),
              !item.conflicted, item.manifest == manifest, item.sentencePass == pass,
              let reading = item.reading, reading.ids == ids,
              reading.signature == HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)
        else { return nil }
        return reading.windows
    }

    private func reading(_ ids: [Int64], _ records: [AudioTranscriptionQueries.TranscriptionBatchRecord],
                         recording: Recording, replacing batch: UntranscribedBatch?) -> Reading? {
        guard let excerpt = recording.excerpt, !excerpt.windows.isEmpty, let first = records.first,
              first.transcriptionPass <= 3, records.reduce(0, { $0 + $1.text.utf8.count + 1 }) <= 4097
        else { return nil }
        let saved = records.map(\.text).joined(separator: " ")
        let fields = saved.split(whereSeparator: \.isWhitespace)
        guard (1...256).contains(fields.count) else { return nil }
        var windows: [Range<Int64>?] = []
        if first.words.isEmpty {
            // The full recogniser often changes sentence punctuation. Only
            // transfer bounds if each old word has one unambiguous counterpart.
            func spelling(_ field: Substring) -> String {
                let word = field.last.map { ".,".contains($0) } == true ? field.dropLast() : field
                return word.dropFirst().contains(where: \.isUppercase) ? String(word) : word.lowercased()
            }
            guard first.transcriptionPass == 1, records.count == 1, let batch,
                  let excerpt = batch.windowedExcerpt, batch.audioPath == recording.manifest.relativePath,
                  let original = excerptWindows(rowID: batch.id, manifest: recording.manifest, saved: excerpt.text),
                  !original.isEmpty, original.count <= fields.count
            else { return nil }
            let phrase = excerpt.text.split(whereSeparator: \.isWhitespace).map(spelling)
            let full = fields.map(spelling)
            guard phrase.count == original.count, !phrase.contains("") else { return nil }
            var location: Int?
            for offset in 0...(full.count - phrase.count)
            where full[offset...].starts(with: phrase) {
                guard location == nil else { return nil }
                location = offset
            }
            guard let location else { return nil }
            windows = Array(repeating: nil, count: fields.count)
            for index in original.indices { windows[location + index] = original[index] }
        } else {
            // savedSentences has checked the complete ordered commit, word
            // coverage and recording bounds. A later pass gets the accepted
            // word positions, never the raw preview's broader input windows.
            let rate = Double(recording.identity.sampleRate)
            var previousEnd = 0.0
            for record in records {
                for word in record.words {
                    guard word.start >= previousEnd else { return nil }
                    previousEnd = word.end
                    let samples = Int64(floor(word.start * rate))..<Int64(ceil(word.end * rate))
                    for _ in word.word.split(whereSeparator: \.isWhitespace) {
                        guard windows.count < fields.count else { return nil }
                        windows.append(samples)
                    }
                }
            }
            guard windows.count == fields.count else { return nil }
        }
        return Reading(ids: ids, signature: HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key),
                       windows: windows)
    }

    // A newer recording is deliberately served first. If it settles, a
    // pending opener can still use the *same* independently checked clue.
    // No words introduced by the prompted pass can become a new hint.
    private func survivingCheck(_ reading: Reading, records: [AudioTranscriptionQueries.TranscriptionBatchRecord],
                                recording: Recording, original: String) -> ReviewedExcerpt? {
        guard recording.sentencePass == 0, let checked = recording.checked, !checked.hasSettled,
              checked.expires > .now, let signature = recording.excerpt?.signature,
              signature == unpromptedSignature(original), records.allSatisfy({
                  !$0.words.isEmpty && $0.transcriptStatus == "transcribed" &&
                  $0.detectedLanguage == "en" && $0.audioVariant == "raw"
              }) else { return nil }
        let before = original.split(whereSeparator: \.isWhitespace)
        let after = records.flatMap { $0.text.split(whereSeparator: \.isWhitespace) }
        guard after.count == reading.windows.count else { return nil }
        func key(_ field: Substring) -> String { AudioRefinementHint.comparableText(String(field)) }
        let keys = after.map(key)
        var retained: [CheckedRun] = []
        for run in checked.runs {
            guard run.words.lowerBound >= 0, run.words.upperBound <= before.count,
                  run.words.count <= after.count else { continue }
            let words = before[run.words]
            let phrase = words.map(key)
            // Case/punctuation variants elsewhere still make it ambiguous.
            let matches = (0...(after.count - words.count)).filter { keys[$0...].starts(with: phrase) }
            guard matches.count == 1, let start = matches.first else { continue }
            let range = start..<(start + words.count)
            guard after[range].elementsEqual(words, by: { $0.utf8.elementsEqual($1.utf8) }),
                  reading.windows[range].allSatisfy({ relative in
                      guard let relative else { return false }
                      let origin = checked.samples.startSample
                      return origin + relative.lowerBound >= run.samples.lowerBound &&
                          origin + relative.upperBound <= run.samples.upperBound
                  }) else { continue }
            retained.append(.init(words: range, samples: run.samples))
        }
        guard !retained.isEmpty else { return nil }
        var rows: [PublishedCheck.Row] = []
        for (id, row) in zip(reading.ids, records) {
            guard let hash = unpromptedSignature(row.text) else { return nil }
            rows.append(.init(id: id, start: Schema.dateToTimestamp(row.startTime),
                end: Schema.dateToTimestamp(row.endTime), signature: hash))
        }
        return ReviewedExcerpt(token: UUID(), rowID: checked.rowID, start: checked.start,
            manifest: checked.manifest, samples: checked.samples, previewGrant: checked.previewGrant,
            runs: retained, published: .init(original: signature, rows: rows), unprompted: nil,
            fence: checked.fence, currentFile: checked.currentFile, expires: checked.expires)
    }

    func matchesPublished(_ neighbour: ReviewedExcerpt, original: String, rows: [AudioTranscription]) -> Bool {
        guard let receipt = neighbour.published, receipt.rows.count == rows.count,
              receipt.original == unpromptedSignature(original) else { return false }
        return zip(receipt.rows, rows).allSatisfy { check, row in
            row.id == check.id && row.source == neighbour.manifest.source &&
                row.batchAudioPath == neighbour.path && row.audioPath == neighbour.path &&
                row.transcriptionPass == 3 && row.audioVariant == "raw" &&
                row.transcriptStatus == "transcribed" && row.detectedLanguage == "en" &&
                row.startTime == Schema.timestampToDate(check.start) && row.endTime == Schema.timestampToDate(check.end) &&
                unpromptedSignature(row.text) == check.signature
        }
    }

    func savedSentences(_ ids: [Int64], _ records: [AudioTranscriptionQueries.TranscriptionBatchRecord],
                        replacing batch: UntranscribedBatch? = nil) {
        savedSentences(ids, records, replacing: batch, retaining: nil)
    }

    func excerptGrant(for rowID: Int64, manifest: AudioMediaManifest, saved: String) -> ConversationExcerptGrant? {
        guard saved.utf8.count <= 2048 else { return nil }
        let signature = HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)
        return lock.withLock {
            guard let item = byPath[manifest.relativePath], !item.conflicted,
                  item.manifest == manifest, item.rawID == rowID, item.sentencePass == 0,
                  let excerpt = item.excerpt, excerpt.signature == signature else { return nil }
            return excerpt.grant
        }
    }

    /// Only the original transaction may bind an unpositioned closing read.
    /// A restored recording clock alone cannot identify the row it created.
    func firstUntimedSentence(replacing rawID: Int64, manifest: AudioMediaManifest) -> Int64? {
        lock.withLock {
            guard let item = byPath[manifest.relativePath], !item.conflicted,
                  item.manifest == manifest, item.rawID == rawID, item.excerpt == nil,
                  item.sentencePass == 1, item.sentences.count == 1, let only = item.sentences.first,
                  !only.value.timed, only.value.position == .only else { return nil }
            return only.key
        }
    }

    func savedSentences(_ ids: [Int64], _ records: [AudioTranscriptionQueries.TranscriptionBatchRecord],
                        replacing batch: UntranscribedBatch?, retaining original: String?) {
        guard ids.count == records.count, records.count <= 128, let first = records.first,
              let path = first.batchAudioPath, first.transcriptionPass > 0,
              let recording = lock.withLock({ byPath[path] }), !recording.conflicted else { return }
        let pass = first.transcriptionPass
        // Advance whole passes together. The history reader also selects the latest
        // pass atomically; a stale UI page cannot borrow its replacement's ranges.
        var current: [Int64: Sentence] = [:]
        for (id, row) in zip(ids, records) {
            guard row.batchAudioPath == path, row.audioPath == path,
                  row.source == recording.manifest.source, row.transcriptionPass == pass else { return }
            let source = recording.identity
            let samples: Range<Int64>
            if let first = row.words.first, let last = row.words.last {
                // Offsets originate from the recognised PCM, before the recording's
                // approximate civil time is added for display.
                let duration = Double(source.sampleCount) / Double(source.sampleRate)
                var previousEnd = 0.0
                guard row.words.allSatisfy({ word in
                    defer { previousEnd = word.end }
                    return word.start.isFinite && word.end.isFinite && word.start >= previousEnd &&
                        word.end > word.start && word.end <= duration
                }), TranscriptionWordTimingCoverage.comparing(row.text, with: row.words) == .complete else { continue }
                let lower = Int64(floor(first.start * Double(source.sampleRate)))
                let upper = min(source.sampleCount, Int64(ceil(last.end * Double(source.sampleRate))))
                guard lower < upper else { continue }
                samples = (source.startSample + lower)..<(source.startSample + upper)
            } else if records.count == 1 {
                // Untimed full-pass fallback opens the recording, never a guessed word.
                samples = source.startSample..<(source.startSample + source.sampleCount)
            } else { continue }
            current[id] = Sentence(samples: samples, timed: !row.words.isEmpty)
        }
        // A filtered read cannot establish these positions. Only classify the
        // complete commit, and leave ambiguous or incompletely timed passes unknown.
        var acceptedReading: Reading?
        var surviving: ReviewedExcerpt?
        if current.count == records.count {
            // Compare the original times inside reading(). A shared boundary
            // can round outwards to a one-sample overlap in the UI envelopes.
            if pass < 3 {
                acceptedReading = reading(ids, records, recording: recording, replacing: batch)
            } else if pass == 3, let original,
                      let revised = reading(ids, records, recording: recording, replacing: nil) {
                surviving = survivingCheck(revised, records: records, recording: recording, original: original)
            }
            let ordered = current.sorted { $0.value.samples.lowerBound < $1.value.samples.lowerBound }
            if zip(ordered, ordered.dropFirst()).allSatisfy({ $0.value.samples.upperBound <= $1.value.samples.lowerBound }) {
                for (index, entry) in ordered.enumerated() {
                    let position: ConversationAudioAnchor.SentencePosition
                    switch index {
                    case 0:
                        position = ordered.count == 1 ? .only : .first(followingStart: ordered[1].value.samples.lowerBound)
                    case ordered.count - 1:
                        position = .last(precedingEnd: ordered[index - 1].value.samples.upperBound)
                    default: position = .interior
                    }
                    current[entry.key]?.position = position
                }
            }
        }
        lock.withLock {
            guard let latest = byPath[path], latest.manifest == recording.manifest, latest.rawID == recording.rawID,
                  !latest.conflicted, pass >= latest.sentencePass else { return }
            byPath[path]?.sentences = current
            byPath[path]?.sentencePass = pass
            byPath[path]?.reading = acceptedReading
            byPath[path]?.checked = latest.checked?.token == recording.checked?.token ? surviving : nil
            byPath[path]?.reboundExcerpt = nil
        }
    }

    /// Validate the byte-level edit independently of the recogniser's decision.
    static func spellingInsertion(in original: String, revised: String) -> Int? {
        guard original.utf8.count < 4_096, revised.utf8.count == original.utf8.count + 1,
              !original.utf8.contains(0) else { return nil }
        let before = Array(original.utf8), after = Array(revised.utf8)
        let offset = zip(before, after).prefix { $0.0 == $0.1 }.count
        func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
        guard offset > 0, offset + 1 < before.count, isLetter(after[offset]),
              isLetter(before[offset - 1]), isLetter(before[offset]), isLetter(before[offset + 1]),
              before[offset...].elementsEqual(after[(offset + 1)...]) else { return nil }
        return offset
    }

    /// Return the whole word so the caller can prove that one decoder fragment owns it.
    static func spellingReplacementWord(in original: String, revised: String) -> Range<Int>? {
        let count = original.utf8.count
        guard count <= 4_096, revised.utf8.count == count, !original.utf8.contains(0) else { return nil }
        let before = Array(original.utf8), after = Array(revised.utf8)
        let first = zip(before, after).prefix { $0.0 == $0.1 }.count
        guard first < count else { return nil }
        let end = count - zip(before.reversed(), after.reversed()).prefix { $0.0 == $0.1 }.count
        let changed = first..<end
        func isLowercase(_ byte: UInt8) -> Bool { (97...122).contains(byte) }
        func isWordByte(_ byte: UInt8) -> Bool {
            // Treat compounds and contiguous non-ASCII bytes conservatively.
            isLowercase(byte) || (65...90).contains(byte) || (48...57).contains(byte) ||
                byte == 39 || byte == 45 || byte == 95 || byte >= 128
        }
        guard changed.count <= 2,
              changed.allSatisfy({ before[$0] != after[$0] && isLowercase(before[$0]) && isLowercase(after[$0]) })
        else { return nil }
        var wordStart = first
        while wordStart > 0, isWordByte(before[wordStart - 1]) { wordStart -= 1 }
        var wordEnd = end
        while wordEnd < count, isWordByte(before[wordEnd]) { wordEnd += 1 }
        let word = wordStart..<wordEnd
        guard word.count >= 6, first - wordStart >= 2, wordEnd - end >= 2,
              before[word].allSatisfy(isLowercase), after[word].allSatisfy(isLowercase) else { return nil }
        return word
    }

    func prepareSpellingRevision(original: AudioTranscription, revised: String, storeID: UUID,
                                 internalReplacement: Bool = false) -> SpellingRevision? {
        let requiredBytes: Range<Int>
        if internalReplacement {
            guard let word = Self.spellingReplacementWord(in: original.text, revised: revised) else { return nil }
            requiredBytes = word
        } else {
            guard let offset = Self.spellingInsertion(in: original.text, revised: revised) else { return nil }
            // The inserted letter and its neighbours must belong to one decoder fragment.
            requiredBytes = (offset - 1)..<(offset + 2)
        }
        guard let path = original.audioPath,
              let recording = lock.withLock({ byPath[path] }), !recording.conflicted, recording.sentencePass == 0,
              recording.rawID == original.id, recording.manifest.nativeStoreID == storeID,
              recording.manifest.source == original.source, path.utf8.elementsEqual(recording.manifest.relativePath.utf8),
              let excerpt = recording.excerpt, !excerpt.windows.isEmpty, excerpt.windows.count == excerpt.utf8Lengths.count,
              excerpt.signature == HMAC<SHA256>.authenticationCode(for: Data(original.text.utf8), using: key) else { return nil }
        let before = Array(original.text.utf8)
        var lengths = excerpt.utf8Lengths
        var position = 0
        var containedEdit = false
        for index in lengths.indices {
            if index > 0 {
                guard position < before.count, before[position] == 32 else { return nil }
                position += 1
            }
            let end = position + lengths[index]
            guard end <= before.count, String(bytes: before[position..<end], encoding: .utf8) != nil else { return nil }
            if position <= requiredBytes.lowerBound, requiredBytes.upperBound <= end {
                if !internalReplacement { lengths[index] += 1 }
                containedEdit = true
            }
            position = end
        }
        guard containedEdit, position == before.count else { return nil }
        let rebound = Excerpt(windows: excerpt.windows, utf8Lengths: lengths,
            text: revised, key: key, grant: excerpt.grant, link: nil)
        return SpellingRevision(manifest: recording.manifest, originalID: original.id, original: excerpt,
            corrected: rebound, internalReplacement: internalReplacement, startTime: original.startTime, endTime: original.endTime)
    }

    /// Join lineage verification to the fenced SQLite commit. Readers can see
    /// the new proof only after the new row commits, without altering the raw proof.
    func commitSpellingRevision(_ proof: SpellingRevision, id: Int64, commit: () throws -> Bool) throws -> Bool {
        let path = proof.manifest.relativePath
        return try lock.withLock {
            guard let recording = byPath[path], !recording.conflicted, recording.sentencePass == 0,
                  recording.rawID == proof.originalID, recording.manifest == proof.manifest,
                  recording.excerpt == proof.original else { return false }
            let track = (pathsByTrack[proof.manifest.source] ?? []).lazy.compactMap { self.byPath[$0] }
            let openingUnchanged = proof.original.opening == proof.corrected.opening
            let endingUnchanged = proof.original.ending == proof.corrected.ending
            if proof.internalReplacement, let link = proof.original.link {
                // Both input reservations can outlive the currently visible neighbours.
                if !openingUnchanged, link.extendsInputID != nil { throw SpellingDisposition.linkedOpening }
                if !endingUnchanged { throw SpellingDisposition.linkedTail }
            }
            // Preserve the insertion path's existing protection for a materialised outgoing join.
            if !proof.internalReplacement, proof.original.windows.count > 1, !endingUnchanged,
               track.contains(where: { Self.hasLinkedGrowth(from: recording, to: $0, allowReboundOpening: true) }) {
                throw SpellingDisposition.linkedTail
            }
            // An unchanged replacement opening retains its reservation even if its
            // predecessor arrives after commit. Consumers still require the actual input pair.
            let openingLink = openingUnchanged && (proof.internalReplacement ||
                track.filter({ Self.hasLinkedGrowth(from: $0, to: recording) }).count == 1) ? proof.original.link : nil
            let endingInputID = proof.internalReplacement && endingUnchanged ? proof.original.link?.lastInputID : nil
            guard try commit() else { return false }
            byPath[path]?.reboundExcerpt = ReboundExcerpt(id: id, proof: proof, openingLink: openingLink,
                                                        endingInputID: endingInputID)
            byPath[path]?.sentencePass = 3
            return true
        }
    }

    private static func hasLinkedGrowth(from earlier: Recording, to later: Recording, allowReboundOpening: Bool = false,
                                        allowReboundEnding: Bool = false) -> Bool {
        let a = earlier.identity, b = later.identity
        guard !earlier.conflicted, !later.conflicted,
              earlier.rawID != later.rawID, earlier.manifest.nativeStoreID == later.manifest.nativeStoreID,
              earlier.manifest.source == later.manifest.source, a.recordingGeneration == b.recordingGeneration,
              a.continuityID == b.continuityID, a.sampleRate == b.sampleRate,
              a.approximateOrigin.timeIntervalSince1970 == b.approximateOrigin.timeIntervalSince1970,
              a.startSample < b.startSample else { return false }
        let tail: (excerpt: Excerpt, inputID: UUID)
        if earlier.sentencePass == 0, let draft = earlier.excerpt, let input = draft.link?.lastInputID {
            tail = (draft, input)
        } else if allowReboundEnding, earlier.sentencePass == 3, let revision = earlier.reboundExcerpt,
                  let input = revision.endingInputID {
            tail = (revision.proof.corrected, input)
        } else { return false }
        let opening: (excerpt: Excerpt, link: ConversationExcerptLink)
        if later.sentencePass == 0, let draft = later.excerpt, let draftLink = draft.link {
            opening = (draft, draftLink)
        } else if allowReboundOpening, later.sentencePass == 3, let revision = later.reboundExcerpt,
                  let openingLink = revision.openingLink {
            opening = (revision.proof.corrected, openingLink)
        } else { return false }
        guard tail.excerpt.grant == opening.excerpt.grant, opening.link.extendsInputID == tail.inputID,
              opening.link.lastInputID != tail.inputID, let short = tail.excerpt.windows.last,
              let long = opening.excerpt.windows.first else { return false }
        return short.lowerBound == long.lowerBound && short.upperBound < long.upperBound
    }

    public func anchors(for rows: [AudioTranscription], storeID: UUID) -> [Int64: ConversationAudioAnchor] {
        let registrations = lock.withLock { byPath }
        var result = [Int64: ConversationAudioAnchor]()
        for row in rows.prefix(512) {
            guard let path = row.audioPath, let recording = registrations[path], !recording.conflicted,
                  recording.manifest.nativeStoreID == storeID, recording.manifest.source == row.source else { continue }
            let identity = recording.identity
            let samples: Range<Int64>
            var recognised: [Range<Int64>]?
            var nativeUpdates: [Range<Int64>] = []
            var excerpt: Excerpt?
            var excerptLink: ConversationExcerptLink?
            var permitsSpellingRevisionEndingLink = false
            var sentencePosition: ConversationAudioAnchor.SentencePosition = .unknown
            if row.isSpellingRevision {
                guard let rebound = recording.reboundExcerpt, rebound.id == row.id, recording.sentencePass == 3,
                      path.utf8.elementsEqual(rebound.proof.manifest.relativePath.utf8),
                      rebound.proof.startTime == row.startTime, rebound.proof.endTime == row.endTime,
                      row.text.utf8.count <= 4_096,
                      rebound.proof.corrected.signature == HMAC<SHA256>.authenticationCode(for: Data(row.text.utf8), using: key),
                      let first = rebound.proof.corrected.windows.first,
                      let last = rebound.proof.corrected.windows.last else { continue }
                samples = first.lowerBound..<last.upperBound
                recognised = rebound.proof.corrected.windows
                excerpt = rebound.proof.corrected
                excerptLink = rebound.openingLink
                if let endingInputID = rebound.endingInputID {
                    permitsSpellingRevisionEndingLink = true
                    excerptLink = excerptLink ?? ConversationExcerptLink(lastInputID: endingInputID, extendsInputID: nil)
                }
            } else if row.batchAudioPath == nil, row.id == recording.rawID, row.transcriptionPass == 1 {
                if AudioPreparationMetadata.isWindowedExcerpt(row.qualityFlags),
                   let original = recording.excerpt,
                   let first = original.windows.first, let last = original.windows.last {
                    guard recording.reboundExcerpt == nil, row.text.utf8.count <= 16_384,
                          original.signature == HMAC<SHA256>.authenticationCode(for: Data(row.text.utf8), using: key)
                    else { continue }
                    samples = first.lowerBound..<last.upperBound
                    recognised = original.windows
                    excerpt = original
                    if recording.sentencePass == 0 { excerptLink = original.link }
                } else if recording.sentencePass == 0, let flags = row.qualityFlags,
                          flags.split(separator: ",").contains(Substring(AudioPreparationMetadata.nativeFirstPassPending)) {
                    samples = identity.startSample..<(identity.startSample + identity.sampleCount)
                    recognised = recording.nativeRanges
                    // Exact update bounds identify the whole saved recognition result.
                    // Only the narrower speech ranges can support part of that result.
                    if let signature = recording.nativeUpdateSignature, row.text.utf8.count <= 32_768,
                       signature == HMAC<SHA256>.authenticationCode(for: Data(row.text.utf8), using: key) {
                        nativeUpdates = recording.nativeUpdateRanges
                    }
                } else { continue }
            } else if row.batchAudioPath == path, recording.sentencePass == row.transcriptionPass,
                      let sentence = recording.sentences[row.id] {
                samples = sentence.samples
                if !sentence.timed { recognised = [] }
                sentencePosition = sentence.position
            } else { continue }
            result[row.id] = ConversationAudioAnchor(storeID: storeID, source: row.source, identity: identity,
                                                    samples: samples, recognisedRanges: recognised,
                                                    nativeUpdateRanges: nativeUpdates, requiresExactPreviewRange: excerpt != nil,
                                                    excerptGrant: excerpt?.grant,
                                                    recognisedUTF8Lengths: excerpt?.utf8Lengths ?? [],
                                                    sentencePosition: sentencePosition, excerptLink: excerptLink,
                                                    permitsSpellingRevisionEndingLink: permitsSpellingRevisionEndingLink)
        }
        return result
    }
}
