import CryptoKit
import Database
import Foundation
import Shared

/// Reuse two actual, independently decoded recordings when the closing file
/// contains nothing beyond an exact copy of the shared samples. A receipt is
/// only a reason to check the current originals. It cannot publish or hide text.
package final class RecordingEndingAgreement: @unchecked Sendable {
    private typealias Signature = HashedAuthenticationCode<SHA256>
    // AAC can decode the same input differently at the end and beginning
    // of two files. Bind the *original* overlap to the registered bytes while
    // the writer still owns that buffer. Never estimate identity from volume.
    private struct Original: Sendable {
        let expires: ContinuousClock.Instant
        let manifest: AudioMediaManifest
        let fence: NativeMutationFence
        let overlap: Signature
    }

    private struct Entry: Sendable {
        let nonce = UUID()
        let expires: ContinuousClock.Instant
        let manifest: AudioMediaManifest
        let current: @Sendable () -> Bool
        let fence: NativeMutationFence
        let authority: NativeMutationFence?
        let excerptGrant: ConversationExcerptGrant?
        let sharedAudio: Signature
        let decodedAudio: Signature
        let wording: Signature
        let timings: [Int: Signature]
    }

    private struct Boundary: Hashable {
        let storeID: UUID
        let source: AudioSource
        let generation: UUID
        let continuity: UUID
        let sampleRate: Int
        let origin: TimeInterval
        let sample: Int64

        init(_ anchor: ConversationAudioAnchor, sample: Int64) {
            let identity = anchor.identity
            storeID = anchor.storeID
            source = anchor.source
            generation = identity.recordingGeneration
            continuity = identity.continuityID
            sampleRate = identity.sampleRate
            origin = identity.approximateOrigin.timeIntervalSince1970
            self.sample = sample
        }
    }

    package struct Pair: Sendable {
        package let identity: CheckedRecordingEnding.Identity
        package let candidate: ConversationOverlapCandidate
        package let earlierMedia: AudioMediaManifest
        package let laterMedia: AudioMediaManifest
        package let isCurrent: @Sendable () -> Bool
        package let permitsPresentation: @Sendable () -> Bool
        package let matchesDecodes: @Sendable (Data, Data) -> Bool
    }

    private let lock = NSLock()
    private let key = SymmetricKey(size: .bits256)
    private let now: @Sendable () -> ContinuousClock.Instant
    private var entries: [Int64: Entry] = [:]
    private var originals: [Int64: Original] = [:]

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) { self.now = now }

    func clear() {
        lock.withLock {
            entries.removeAll()
            originals.removeAll()
        }
    }

    private func signature(_ pcm: Data) -> Signature {
        HMAC<SHA256>.authenticationCode(for: pcm, using: key)
    }

    /// Called only after the fresh encoder input and its final manifest have
    /// both been acknowledged. Restarted AAC reads cannot mint this proof.
    package func rememberOriginal(_ recording: NativeFirstPassBatch, manifest: AudioMediaManifest,
                                  pcm: Data, fence: NativeMutationFence) {
        guard !Task.isCancelled, manifest.relativePath.hasSuffix(".m4a"),
              !manifest.hasRecoveryPCMOrigin, AudioPrivacySuccessorPath.generation(manifest.relativePath) == nil,
              recording.relativePath.utf8.elementsEqual(manifest.relativePath.utf8),
              recording.encodedSHA256 == manifest.sha256, recording.source == manifest.source,
              manifest.sourceRanges == [recording.range], recording.range.source.sampleRate == 16_000,
              manifest.sampleRate == 16_000, recording.frameCount == manifest.frameCount,
              (80_001...256_000).contains(manifest.frameCount),
              pcm.count == Int(manifest.frameCount) * MemoryLayout<Int16>.size else { return }
        let sharedBytes = 80_000 * MemoryLayout<Int16>.size
        let full = manifest.frameCount >= 224_000
        guard full || pcm.dropFirst(sharedBytes).allSatisfy({ $0 == 0 }) else { return }
        let shared = full ? pcm.suffix(sharedBytes) : pcm.prefix(sharedBytes)
        guard Self.hasVoiceEnergy(shared) else { return }
        let instant = now()
        let original = Original(expires: instant.advanced(by: .seconds(900)), manifest: manifest,
                                fence: fence, overlap: signature(shared))
        try? fence.withAdmission {
            lock.withLock {
                originals = originals.filter { $0.value.expires > instant }
                if originals.count >= 128, let oldest = originals.min(by: { $0.value.expires < $1.value.expires }) {
                    originals[oldest.key] = nil
                }
                originals[recording.rawBatchID] = original
            }
        }
    }

    package static func hasVoiceEnergy(_ pcm: Data) -> Bool {
        guard pcm.count.isMultiple(of: 2) else { return false }
        return pcm.withUnsafeBytes { data in
            let frame = 320 // 20 ms at 16 kHz
            var consecutive = 0
            for begin in stride(from: 0, to: data.count / 2 - frame + 1, by: frame) {
                var sum: Double = 0
                var squares: Double = 0
                for index in begin..<(begin + frame) {
                    let sample = Double(Int16(littleEndian: data.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)))
                    sum += sample
                    squares += sample * sample
                }
                let mean = sum / Double(frame)
                let variance = squares / Double(frame) - mean * mean
                consecutive = variance >= 24 * 24 ? consecutive + 1 : 0
                if consecutive >= 4 { return true }
            }
            return false
        }
    }

    private func sign(_ text: String) -> Signature {
        HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)
    }

    /// The earlier full-file read must independently hear the entire closing
    /// phrase within the final five seconds. Do not extrapolate missing times
    /// or let a repeated noun earlier in the recording stand for this one.
    private func endings(in read: DetailedTranscriptionResult, duration: Double) -> [Int: Signature] {
        let raw = read.text.lowercased().split(whereSeparator: \.isWhitespace)
        let words = read.words
        guard read.wordTimingCoverage == .complete, (8...96).contains(words.count),
              raw.elementsEqual(words.map { $0.word.lowercased()[...] }) else { return [:] }
        var end = 0.0
        for word in words {
            guard word.start >= end, word.end > word.start, word.end <= duration else { return [:] }
            end = word.end
        }
        let labels = raw.map(ConversationOverlapCandidate.normalisedWord)
        var result: [Int: Signature] = [:]
        for count in 1...min(24, words.count - 2) {
            let start = words.count - count
            let token = words[start]
            guard token.start >= duration - 5, let confidence = token.confidence,
                  (0.75...1).contains(confidence) else { break }
            guard count >= 6 else { continue }
            let important = labels[start...].filter { $0.count >= 4 }
            // Neither an explicit repeated phrase nor a second occurrence of
            // a distinctive word is safe to infer from an untimed ending.
            guard important.count >= 3, Set(important).count == important.count,
                  Set(important).isDisjoint(with: labels[..<start]),
                  !labels[..<start].contains(labels[start]) else { continue }
            result[count] = sign(raw[(start - 2)...].joined(separator: " "))
        }
        return result
    }

    func remember(_ read: DetailedTranscriptionResult, pcm: Data, rowID: Int64, saved: String,
                  media: UntranscribedBatch.VerifiedMedia, authority: NativeMutationFence?,
                  excerptGrant: ConversationExcerptGrant? = nil) {
        let manifest = media.manifest
        guard let fence = media.privacyFence, !BackgroundProcessingContext.isCancelled,
              manifest.source.isNativeCaptureTrack, manifest.sampleRate == 16_000,
              manifest.sourceRanges.count == 1, let range = manifest.sourceRanges.first,
              range.batchStartSample == 0, range.source.isValid, range.source.sampleRate == 16_000,
              range.source.sampleCount == manifest.frameCount,
              rowID > 0, !saved.isEmpty, saved.utf8.count <= 2048,
              read.hasUnpromptedSmallSpeech, read.whisperArchitecture == .small, read.language == "en",
              read.duration == Double(manifest.frameCount) / 16_000, read.text.utf8.count <= 2048 else { return }
        // A mismatched input or any sound after the overlap rules out this
        // fast path before a page read can request the originals.
        let sharedBytes = 5 * 16_000 * MemoryLayout<Int16>.size
        guard manifest.frameCount > 80_000, manifest.frameCount <= 256_000,
              pcm.count == Int(manifest.frameCount) * MemoryLayout<Int16>.size else { return }
        let shared: Data
        let timed: [Int: Signature]
        if let authority {
            guard rowID == media.rowID, authority !== fence, excerptGrant?.allowsEndingCheck == true,
                  (224_000...256_000).contains(manifest.frameCount) else { return }
            timed = endings(in: read, duration: Double(manifest.frameCount) / 16_000)
            guard !timed.isEmpty else { return }
            shared = pcm.suffix(sharedBytes)
        } else {
            guard rowID != media.rowID, excerptGrant == nil, (80_001..<224_000).contains(manifest.frameCount),
                  read.words.isEmpty, read.wordTimingCoverage == .unavailable,
                  read.text.utf8.elementsEqual(saved.utf8) else { return }
            guard pcm.dropFirst(sharedBytes).allSatisfy({ $0 == 0 }) else { return }
            shared = pcm.prefix(sharedBytes)
            timed = [:]
        }
        let instant = now()
        let overlap: Signature
        let expiry: ContinuousClock.Instant
        if AudioRecoveryPath.isRecording(manifest.relativePath) {
            // A registered recovery WAV already contains the exact input.
            overlap = signature(shared)
            expiry = instant.advanced(by: .seconds(900))
        } else {
            guard let original = lock.withLock({ originals[media.rowID] }),
                  original.expires > instant, original.fence === fence,
                  original.manifest == manifest else { return }
            overlap = original.overlap
            expiry = original.expires
        }
        let entry = Entry(expires: expiry, manifest: manifest, current: media.isCurrent,
                          fence: fence, authority: authority, excerptGrant: excerptGrant,
                          sharedAudio: overlap, decodedAudio: signature(pcm),
                          wording: sign(saved), timings: timed)
        guard entry.current(), !BackgroundProcessingContext.isCancelled else { return }
        func add() throws {
            try fence.withAdmission {
                lock.withLock {
                    entries = entries.filter { $0.value.expires > instant }
                    if entries.count >= 128, let oldest = entries.min(by: { $0.value.expires < $1.value.expires }) {
                        entries[oldest.key] = nil
                    }
                    entries[rowID] = entry
                }
            }
        }
        if let authority { try? authority.withJoinedAdmission { try add() } }
        else { try? add() }
    }

    /// Return only exact row pairs from the same current visible page. No
    /// query of historical media or recogniser work takes place here.
    package func pairs(rows: [AudioTranscription], anchors: [Int64: ConversationAudioAnchor],
                       fence: NativeMutationFence) -> [Pair] {
        guard !Task.isCancelled, rows.count <= 512 else { return [] }
        let entries = lock.withLock { self.entries }
        guard !entries.isEmpty else { return [] }
        let time = now()
        let possible = rows.compactMap { row -> (row: AudioTranscription, anchor: ConversationAudioAnchor)? in
            guard let entry = entries[row.id], entry.fence === fence, entry.expires > time,
                  row.source == entry.manifest.source, row.audioPath == entry.manifest.relativePath,
                  row.isConversationOverlapRecording, row.transcriptionPass == 1, row.text.utf8.count <= 2048,
                  let anchor = anchors[row.id], anchor.source == row.source,
                  anchor.storeID == entry.manifest.nativeStoreID,
                  anchor.identity == entry.manifest.sourceRanges.first?.source,
                  sign(row.text) == entry.wording else { return nil }
            return (row, anchor)
        }
        let boundaries = Dictionary(grouping: possible) { recording in
            let identity = recording.anchor.identity
            let sample = recording.row.batchAudioPath == nil
                ? identity.startSample + identity.sampleCount - 80_000
                : identity.startSample
            return Boundary(recording.anchor, sample: sample)
        }
        var result: [Pair] = []
        for (later, b) in possible where later.batchAudioPath != nil {
            guard result.count < 2, let right = entries[later.id], right.authority == nil,
                  b.sentencePosition == .only, b.recognisedRanges.isEmpty,
                  let matches = boundaries[Boundary(b, sample: b.identity.startSample)], matches.count == 2,
                  let (first, a) = matches.first(where: { $0.row.batchAudioPath == nil }),
                  let left = entries[first.id], left.sharedAudio == right.sharedAudio,
                  let authority = left.authority,
                  a.requiresExactPreviewRange, let grant = a.excerptGrant,
                  left.excerptGrant == grant, grant.allowsEndingCheck,
                  let last = a.recognisedRanges.last, last.lowerBound >= b.identity.startSample,
                  let tail = a.recognisedText(at: a.recognisedRanges.count - 1, in: first.text),
                  ConversationOverlapCandidate.normalisedWords(tail).count >= 4 else { continue }
            let raw = first.text.lowercased().split(whereSeparator: \.isWhitespace)
            let spoken = later.text.lowercased().split(whereSeparator: \.isWhitespace)
            let length = spoken.count
            guard (6...24).contains(length), let signature = left.timings[length],
                  raw.count <= 96, raw.count == ConversationOverlapCandidate.normalisedWords(first.text).count,
                  let range = [length, length - 3].compactMap({ count -> Range<Int>? in
                      guard count >= 4, raw.count >= count + 2 else { return nil }
                      let i = raw.count - count
                      let sentence = (Array(raw[(i - 2)..<i]) + spoken).joined(separator: " ")
                      return self.sign(sentence) == signature ? i..<raw.count : nil
                  }).first(where: { range in
                      ConversationOverlapCandidate.sameTerminalPhrase(Array(raw[range]), spoken)
                  }) else { continue }
            let shared = b.identity.startSample..<(a.identity.startSample + a.identity.sampleCount)
            guard let candidate = ConversationOverlapCandidate(storeID: a.storeID, source: first.source,
                earlierRowID: first.id, laterRowID: later.id, earlierFile: a.identity, laterFile: b.identity,
                earlierTextSHA256: ConversationOverlapCandidate.textSHA256(first.text),
                laterTextSHA256: ConversationOverlapCandidate.textSHA256(later.text),
                samples: shared, words: raw[range].map(ConversationOverlapCandidate.normalisedWord),
                earlierWords: range, laterWords: spoken.indices, verificationWindow: shared,
                shortSuffix: (Array(raw[range]), spoken)) else { continue }
            let before = left.nonce, after = right.nonce, deadline = min(left.expires, right.expires)
            let available: @Sendable () -> Bool = { [weak self] in
                guard let self, self.now() < deadline, grant.allowsEndingCheck,
                      (try? authority.withJoinedAdmission { true }) == true,
                      (try? fence.withJoinedAdmission { true }) == true else { return false }
                return self.lock.withLock {
                    self.entries[candidate.earlierRowID]?.nonce == before &&
                    self.entries[candidate.laterRowID]?.nonce == after
                }
            }
            // File checks stay off the UI actor. The presentation guard only
            // rechecks expiry, current grants and both in-memory identities.
            let current: @Sendable () -> Bool = {
                !Task.isCancelled && left.current() && right.current() && available()
            }
            if current() {
                result.append(Pair(identity: .init(earlier: before, later: after), candidate: candidate,
                                   earlierMedia: left.manifest,
                                   laterMedia: right.manifest, isCurrent: current, permitsPresentation: available,
                                   matchesDecodes: { [weak self] earlier, later in
                                       guard let self, available() else { return false }
                                       return self.signature(earlier) == left.decodedAudio &&
                                           self.signature(later) == right.decodedAudio
                                   }))
            }
        }
        return result
    }
}
