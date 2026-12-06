import App
import CryptoKit
import Database
import Foundation
import Processing
import Shared
import Storage

enum ExcerptReplayMode: String {
    case fullRecording = "full-recording"
    case earlyStop = "stop-at-first-window"

    func prepare(_ tracks: [Data]) throws -> [Data] {
        let frames = self == .fullRecording ? 240_000 : 19_200
        return try tracks.map { original in
            guard original.count >= 19_200 * 2, original.count <= 240_000 * 2 else { throw FixtureError.invalidInput }
            if self == .earlyStop { return Data(original.prefix(frames * 2)) }
            return original + Data(repeating: 0, count: frames * 2 - original.count)
        }
    }
}

struct ExcerptSearchObservation: Encodable {
    let source: String
    let rawRecordingID: Int64
    let recordedFrames: Int64
    let encodedSHA256: String
    let actualSearchTerm: String?
    let matchedReferenceTerm: String?
    let savedText: String?
    let passStage: String?
    let provisional: Bool
    let lastCaptureOfferToPostCommitLookupMilliseconds: Double
    let commitToExactSearchLowerMilliseconds: Double?
    let commitToExactSearchUpperMilliseconds: Double?
}

struct SavedExcerptReplayReceipt: Encodable {
    struct Track: Encodable {
        let search: ExcerptSearchObservation
        let outcome: String
        let decodedAudioMatch: ExcerptAudioMatch
        let nonemptyWindowsReturnedAfterLookup: Int
        let firstLateWindowMilliseconds: Double?
    }
    let mode: String
    let searchPath = "Timeline native full-text search and exact selection"
    let tracks: [Track]
}

/// AAC is lossy. Compare its complete timeline-aligned decoded PCM with both
/// independently pinned source tracks. Silence, swapped channels and shifts
/// that destroy waveform agreement cannot attest the recording.
struct ExcerptAudioMatch: Encodable {
    let sourceCosine: Double
    let otherTrackCosine: Double

    static func compare(_ samples: UnsafeBufferPointer<Int16>, source: Data, other: Data) -> Self? {
        guard !samples.isEmpty, source.count == samples.count * 2, other.count == source.count else { return nil }
        func cosine(with pcm: Data) -> Double? {
            pcm.withUnsafeBytes { bytes in
                var dot: Int64 = 0, referenceEnergy: Int64 = 0, decodedEnergy: Int64 = 0
                for (i, sample) in samples.enumerated() {
                    let reference = Int64(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
                    let value = Int64(sample)
                    dot += reference * value
                    referenceEnergy += reference * reference
                    decodedEnergy += value * value
                }
                guard referenceEnergy > 0, decodedEnergy > 0 else { return nil }
                return Double(dot) / (Double(referenceEnergy) * Double(decodedEnergy)).squareRoot()
            }
        }
        guard let intended = cosine(with: source), let other = cosine(with: other), intended >= 0.85,
              intended - other >= 0.20 else { return nil }
        return .init(sourceCosine: intended, otherTrackCosine: other)
    }
}

/// Collect the real provider's one post-save decision, with neither a new
/// inference nor a second reservation. Concurrent native window callbacks are
/// owned by the production ledger. This collector only records its output.
final class WindowedExcerptReplay: @unchecked Sendable {
    struct Lookup {
        let recording: NativeFirstPassBatch
        let text: String?
        let finished: UInt64
    }
    let ledger: WindowedRecordingExcerpts
    let adapter: DataAdapter
    let markers: TimelineMarkerService
    let media: MarkerAudioMediaService
    private let storeID: UUID
    private let mode: ExcerptReplayMode
    private let lock = NSLock()
    private var observations: [Int64: [Lookup]] = [:]

    init(mode: ExcerptReplayMode, database: DatabaseManager, storageRoot: URL) async throws {
        self.mode = mode
        let id = try await database.activityStoreID()
        self.storeID = id
        self.ledger = WindowedRecordingExcerpts(storeID: id,
            enabled: UserDefaults.standard.bool(forKey: WindowedRecordingExcerpts.preferenceKey))
        self.markers = TimelineMarkerService(storageRoot: storageRoot, nativeStoreID: { id })
        self.media = MarkerAudioMediaService(storageRoot: storageRoot, markers: markers, nativeStoreID: { id })
        self.adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: storageRoot.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: storageRoot.path), database: database)
        try await adapter.initialize()
    }

    func take(_ recording: NativeFirstPassBatch, originalPCM: Data) -> WindowedRecordingExcerpt? {
        let result = ledger.take(for: recording, originalPCM: originalPCM)
        let value = Lookup(recording: recording, text: result?.text, finished: AudioCaptureClock.nowNanos())
        lock.withLock { observations[recording.rawBatchID, default: []].append(value) }
        return result
    }

    private func lookup(for entry: PersistedAudioBatchReceipt) throws -> Lookup {
        let recorded = lock.withLock { observations[entry.rawBatchID] ?? [] }
        guard recorded.count == 1, let lookup = recorded.first,
              lookup.recording.source == entry.source, lookup.recording.relativePath == entry.relativePath,
              lookup.recording.frameCount == entry.frameCount, entry.sourceRanges == [lookup.recording.range] else {
            throw FixtureError.incompleteRecording
        }
        return lookup
    }

    func search(_ entry: PersistedAudioBatchReceipt, queries: AudioTranscriptionQueries,
                lastCaptureOffer: UInt64) async throws -> ExcerptSearchObservation {
        let observed = try lookup(for: entry)
        let recording = observed.recording
        guard observed.finished >= lastCaptureOffer else { throw FixtureError.invalidInput }
        let lookupMilliseconds = Double(observed.finished - lastCaptureOffer) / 1_000_000
        guard let manifest = try await markers.audioManifest(relativePath: entry.relativePath),
              manifest.nativeStoreID == storeID, manifest.source == entry.source, manifest.frameCount == entry.frameCount,
              manifest.sha256 == recording.encodedSHA256, manifest.sourceRanges.count == 1,
              let mapping = manifest.sourceRanges.first, mapping.batchStartSample == 0,
              mapping.source.recordingGeneration == recording.range.source.recordingGeneration,
              mapping.source.continuityID == recording.range.source.continuityID,
              mapping.source.startSample == recording.range.source.startSample,
              mapping.source.sampleCount == entry.frameCount, mapping.source.sampleRate == entry.sampleRate else {
            throw FixtureError.incompleteRecording
        }
        let verifiedBytes = try await media.verifiedBytes(for: manifest)
        let digest = SHA256.hash(data: verifiedBytes).map { String(format: "%02x", $0) }.joined()
        guard let row = try await queries.getContextEntry(id: entry.rawBatchID),
              row.source == entry.source, row.audioPath == entry.relativePath,
              digest == recording.encodedSHA256 else {
            throw FixtureError.incompleteRecording
        }
        let referenceTerms = entry.source == .microphone ? ["approve", "purple", "banana", "courier"] :
            ["disapprove", "invoice", "seven", "7", "dollars", "keira"]
        let actualWords = normalized(row.text)
        let reference = referenceTerms.filter { actualWords.contains($0) }
        let revision = TranscriptPreparation.revision(row)
        guard row.text == (observed.text ?? "") else { throw FixtureError.invalidInput }
        if observed.text != nil {
            guard row.qualityFlags == AudioPreparationMetadata.windowedExcerpt, revision?.stage == .preview,
                  revision?.provisional == true, revision?.speakerStatus == "unassigned",
                  revision?.speakerConfidence == nil, row.confidence == nil else { throw FixtureError.invalidInput }
        } else if revision != nil { throw FixtureError.invalidInput }
        var tried = Set<String>(), term: String?, lower: Double?, upper: Double?
        // Search the recogniser's own words even when every reference word was
        // misheard. Failure to match the oracle is separate from an FTS miss.
        for token in reference + actualWords where tried.insert(token).inserted {
            let page = try await adapter.searchAudio(query: .init(text: token, filters: .none, limit: 8))
            guard let hit = page.hits.first(where: { $0.record.id == entry.rawBatchID }) else { continue }
            let exact = try await adapter.resolveAudioSearchHit(hit)
            guard let text = observed.text, hit.displayText == text, row.text == text,
                  exact.id == entry.rawBatchID, exact.audioPath == entry.relativePath, exact.source == entry.source,
                  exact.qualityFlags == AudioPreparationMetadata.windowedExcerpt, exact.confidence == nil,
                  let revision = hit.transcriptRevision, revision.stage == .preview, revision.provisional,
                  revision.speakerStatus == "unassigned", revision.speakerConfidence == nil else {
                throw FixtureError.invalidInput
            }
            term = token
            let finished = AudioCaptureClock.nowNanos()
            guard lastCaptureOffer <= observed.finished && observed.finished <= finished else { throw FixtureError.invalidInput }
            // The final PCM offer precedes the raw INSERT. The provider inspects
            // the original recording only after that INSERT has committed.
            lower = Double(finished - observed.finished) / 1_000_000
            upper = Double(finished - lastCaptureOffer) / 1_000_000
            break
        }
        return .init(source: entry.source.rawValue, rawRecordingID: entry.rawBatchID, recordedFrames: entry.frameCount,
                     encodedSHA256: recording.encodedSHA256, actualSearchTerm: term,
                     matchedReferenceTerm: term.flatMap { reference.contains($0) ? $0 : nil }, savedText: observed.text,
                     passStage: revision?.stage.rawValue, provisional: revision?.provisional ?? false,
                     lastCaptureOfferToPostCommitLookupMilliseconds: lookupMilliseconds,
                     commitToExactSearchLowerMilliseconds: lower, commitToExactSearchUpperMilliseconds: upper)
    }

    func close() async throws {
        await adapter.shutdown()
        try await markers.close()
    }

    func finish(entries: [PersistedAudioBatchReceipt], early: [AudioSource: ExcerptSearchObservation],
                decodedAudio: [AudioSource: ExcerptAudioMatch],
                snapshot: LiveTranscriptionSnapshot, queries: AudioTranscriptionQueries) async throws -> SavedExcerptReplayReceipt {
        guard Set(entries.map(\.source)) == [.microphone, .system], entries.count == 2 else { throw FixtureError.incompleteRecording }
        var tracks: [SavedExcerptReplayReceipt.Track] = []
        for entry in entries.sorted(by: { $0.source.rawValue < $1.source.rawValue }) {
            let lookup = try lookup(for: entry)
            guard let search = early[entry.source], let audio = decodedAudio[entry.source],
                  let current = try await queries.getContextEntry(id: entry.rawBatchID),
                  current.text == (lookup.text ?? ""), current.audioPath == entry.relativePath else { throw FixtureError.invalidInput }
            let range = lookup.recording.range.source
            let late = (snapshot.sources[entry.source]?.spans ?? []).filter {
                !$0.text.isEmpty && !$0.isFinal && $0.source.recordingGeneration == range.recordingGeneration &&
                    $0.source.continuityID == range.continuityID && $0.startSample >= range.startSample &&
                    $0.endSample <= range.startSample + range.sampleCount && ($0.timing?.partialContinuousNanos ?? 0) > lookup.finished
            }
            if lookup.text == nil {
                // Query the words actually returned, including a wrong first word.
                let tokens = Set(late.flatMap { normalized($0.text) })
                for token in tokens {
                    let page = try await adapter.searchAudio(query: .init(text: token, filters: .none, limit: 8))
                    guard !page.hits.contains(where: { $0.record.id == entry.rawBatchID }) else { throw FixtureError.invalidInput }
                }
            }
            let firstLate = late.compactMap { $0.timing?.partialContinuousNanos }.min()
            let outcome: String
            if search.actualSearchTerm != nil { outcome = "correctSourceSearchAndRecording" }
            else if lookup.text != nil { outcome = "savedTextMissingFromIndex" }
            else if !late.isEmpty { outcome = "lateWordsStayedLiveOnly" }
            else { outcome = "noEligibleOrObservedLateWindow" }
            tracks.append(.init(search: search, outcome: outcome, decodedAudioMatch: audio, nonemptyWindowsReturnedAfterLookup: late.count,
                firstLateWindowMilliseconds: firstLate.map { Double($0 - lookup.finished) / 1_000_000 }))
        }
        return .init(mode: mode.rawValue, tracks: tracks)
    }
}
