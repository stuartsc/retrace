import CryptoKit
import Foundation
import Shared

/// Recent capture-to-text joins for the Live reader. No PCM, recognised words or
/// SQLite work are retained here. Old recordings still read through normal history.
public final class ConversationAudioLineage: @unchecked Sendable {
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
        var sentencePass = 0
        var sentences = [Int64: (Int, Range<Int64>, Bool)]()
    }
    private let lock = NSLock()
    private let key = SymmetricKey(size: .bits256)
    private var byPath = [String: Recording]()
    private var order = [String]()

    public init() {}

    /// These rows have the bounds of an original recording. Only its media clock
    /// can be restored. Saved excerpts do not restore recogniser ranges or grants.
    public struct RecordingRequest: Sendable {
        let id: Int64
        let path: String
        let source: AudioSource
        let duration: TimeInterval

        init?(_ row: AudioTranscription) {
            guard row.id > 0, row.source.isNativeCaptureTrack, row.transcriptionPass == 1,
                  row.audioVariant == "raw", let path = row.audioPath,
                  path.utf8.count <= 1024, path.hasPrefix("audio/"), path.hasSuffix(".m4a"),
                  let name = path.split(separator: "/").last else { return nil }
            if row.batchAudioPath == nil {
                guard AudioPreparationMetadata.isWindowedExcerpt(row.qualityFlags),
                      ["pending", "needs_repair", "needs_review"].contains(row.transcriptStatus),
                      row.sessionID == nil, row.confidence == nil, row.detectedLanguage == nil,
                      !row.text.isEmpty else { return nil }
            } else {
                guard row.batchAudioPath == path,
                      ["transcribed", "needs_review"].contains(row.transcriptStatus) else { return nil }
            }
            let fields = name.split(separator: "_", maxSplits: 3)
            guard fields.count == 4, fields[0] == "batch", fields[2] == row.source.rawValue,
                  let startMS = Int64(fields[1]), startMS > 0,
                  abs(row.startTime.timeIntervalSince1970 * 1000 - Double(startMS)) < 0.5 else { return nil }
            let duration = row.endTime.timeIntervalSince(row.startTime)
            guard duration.isFinite, duration > 0 else { return nil }
            self.id = row.id; self.path = path; self.source = row.source; self.duration = duration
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
        guard rawID > 0, manifest.source.isNativeCaptureTrack, manifest.sourceRanges.count == 1,
              let slice = manifest.sourceRanges.first, slice.batchStartSample == 0, slice.source.isValid,
              slice.source.sampleCount == manifest.frameCount, slice.source.sampleRate == manifest.sampleRate else { return }
        lock.withLock {
            if let prior = byPath[manifest.relativePath] {
                if prior.rawID != rawID || prior.manifest != manifest { byPath[manifest.relativePath]?.conflicted = true }
                return
            }
            if order.count == 128 { byPath.removeValue(forKey: order.removeFirst()) }
            order.append(manifest.relativePath)
            byPath[manifest.relativePath] = Recording(rawID: rawID, manifest: manifest, identity: slice.source)
        }
    }

    func savedNativeRanges(_ ranges: [Range<Int64>], for batch: UntranscribedBatch) {
        lock.withLock {
            guard ranges.count <= 128, let recording = byPath[batch.audioPath], recording.rawID == batch.id,
                  recording.manifest.source == batch.source else { return }
            byPath[batch.audioPath]?.nativeRanges = ranges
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

    func savedSentences(_ ids: [Int64], _ records: [AudioTranscriptionQueries.TranscriptionBatchRecord]) {
        guard ids.count == records.count, records.count <= 128, let first = records.first,
              let path = first.batchAudioPath, first.transcriptionPass > 0,
              let recording = lock.withLock({ byPath[path] }), !recording.conflicted else { return }
        let pass = first.transcriptionPass
        // Advance whole passes together. The history reader also selects the latest
        // pass atomically; a stale UI page cannot borrow its replacement's ranges.
        var current: [Int64: (Int, Range<Int64>, Bool)] = [:]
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
            current[id] = (row.transcriptionPass, samples, !row.words.isEmpty)
        }
        lock.withLock {
            guard let latest = byPath[path], latest.manifest == recording.manifest,
                  !latest.conflicted, pass >= latest.sentencePass else { return }
            byPath[path]?.sentences = current
            byPath[path]?.sentencePass = pass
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
            var requiresExact = false
            if row.batchAudioPath == nil, row.id == recording.rawID, row.transcriptionPass == 1 {
                if AudioPreparationMetadata.isWindowedExcerpt(row.qualityFlags),
                   let first = recording.sourceWindows.first, let last = recording.sourceWindows.last {
                    samples = first.lowerBound..<last.upperBound
                    recognised = recording.sourceWindows
                    requiresExact = true
                } else if let flags = row.qualityFlags, flags.split(separator: ",").contains(Substring(AudioPreparationMetadata.nativeFirstPassPending)) {
                    samples = identity.startSample..<(identity.startSample + identity.sampleCount)
                    recognised = recording.nativeRanges
                } else { continue }
            } else if row.batchAudioPath == path, let (pass, range, timed) = recording.sentences[row.id],
                      pass == row.transcriptionPass {
                samples = range
                if !timed { recognised = [] }
            }
            else { continue }
            result[row.id] = ConversationAudioAnchor(storeID: storeID, source: row.source, identity: identity,
                                                    samples: samples, recognisedRanges: recognised, requiresExactPreviewRange: requiresExact,
                                                    excerptGrant: requiresExact ? recording.excerptGrant : nil,
                                                    recognisedUTF8Lengths: requiresExact ? recording.sourceUTF8Lengths : [])
        }
        return result
    }
}
