import CryptoKit
import Foundation
import Shared

extension AudioTranscription {
    /// Only text tied to the original track can participate in an overlap
    /// check. A later saved sentence has its own row ID. It never inherits
    /// an earlier proof or the input ranges of a rolling preview.
    public var isConversationOverlapRecording: Bool {
        guard id > 0, source.isNativeCaptureTrack, sessionID == nil, audioVariant == "raw",
              !text.isEmpty, endTime >= startTime, let path = audioPath,
              path.utf8.count <= 1_024, path.hasPrefix("audio/"), path.hasSuffix(".m4a"),
              !path.utf8.contains(0), !path.contains("\\"),
              path.split(separator: "/", omittingEmptySubsequences: false)
                  .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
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

    private struct Recording {
        let rawID: Int64
        let manifest: AudioMediaManifest
        let identity: LiveAudioSampleIdentity
        var sourceWindows: [Range<Int64>] = []
        var sourceUTF8Lengths: [Int] = []
        var excerptSignature: HashedAuthenticationCode<SHA256>?
        var excerptGrant: ConversationExcerptGrant?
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
            isSentence = row.batchAudioPath == path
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
        let signature = HMAC<SHA256>.authenticationCode(for: Data(excerpt.text.utf8), using: key)
        lock.withLock {
            let path = manifest.relativePath
            guard let existing = byPath[path], existing.manifest == manifest,
                  existing.rawID == excerpt.recording.rawBatchID else { return }
            byPath[path]?.sourceWindows = excerpt.sourceWindows
            byPath[path]?.sourceUTF8Lengths = excerpt.sourceUTF8Lengths
            byPath[path]?.excerptSignature = signature
            byPath[path]?.excerptGrant = excerpt.conversationGrant
        }
    }

    /// Only a live publication has the association between each fragment of
    /// the *exact* saved text and the source samples passed to the recogniser.
    /// Return enclosing windows relative to the recording, never word times.
    func excerptWindows(rowID: Int64, manifest: AudioMediaManifest, saved: String) -> [Range<Int64>]? {
        guard saved.utf8.count <= 4096,
              let item = lock.withLock({ byPath[manifest.relativePath] }),
              !item.conflicted, item.rawID == rowID, item.manifest == manifest,
              item.sentencePass == 0, !item.sourceWindows.isEmpty,
              item.sourceWindows.count == item.sourceUTF8Lengths.count,
              item.excerptSignature == HMAC<SHA256>.authenticationCode(for: Data(saved.utf8), using: key)
        else { return nil }
        let bytes = Array(saved.utf8)
        var offset = 0
        var ranges: [Range<Int64>] = []
        for (window, length) in zip(item.sourceWindows, item.sourceUTF8Lengths) {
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
        guard !recording.sourceWindows.isEmpty, let first = records.first,
              first.transcriptionPass < 3, records.reduce(0, { $0 + $1.text.utf8.count + 1 }) <= 4097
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

    func savedSentences(_ ids: [Int64], _ records: [AudioTranscriptionQueries.TranscriptionBatchRecord],
                        replacing batch: UntranscribedBatch? = nil) {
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
        if current.count == records.count {
            // Compare the original times inside reading(). A shared boundary
            // can round outwards to a one-sample overlap in the UI envelopes.
            acceptedReading = reading(ids, records, recording: recording, replacing: batch)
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
        }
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
            var requiresExact = false
            var sentencePosition: ConversationAudioAnchor.SentencePosition = .unknown
            if row.batchAudioPath == nil, row.id == recording.rawID, row.transcriptionPass == 1 {
                if AudioPreparationMetadata.isWindowedExcerpt(row.qualityFlags),
                   let first = recording.sourceWindows.first, let last = recording.sourceWindows.last {
                    samples = first.lowerBound..<last.upperBound
                    recognised = recording.sourceWindows
                    requiresExact = true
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
                                                    nativeUpdateRanges: nativeUpdates, requiresExactPreviewRange: requiresExact,
                                                    excerptGrant: requiresExact ? recording.excerptGrant : nil,
                                                    recognisedUTF8Lengths: requiresExact ? recording.sourceUTF8Lengths : [],
                                                    sentencePosition: sentencePosition)
        }
        return result
    }
}
