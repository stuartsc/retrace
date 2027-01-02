import App
import Shared
import Database
import Foundation

/// The bounded recording page shared by initial panel opens and later refreshes.
struct TranscriptRecordingPage: Sendable {
    let transcriptions: [AudioTranscription]
    let isTruncated: Bool
    var recordingSummary: String? = nil
    var publication: TranscriptPublicationGuard? = nil
    var speakers: [CompanionSpeakerPresentation] = []
    var references: [V23TranscriptReference] = []
    var enrichmentNotice: String? = nil
    /// The second read owns a separate observation opened before loading the recordings.
    var enriched: (@Sendable () async throws -> TranscriptRecordingPage)? = nil
}

/// Describes saved rows on this page, never scheduler admission or a
/// microphone measurement. One file can appear as multiple sentence rows.
struct RecordingCounts: Equatable, Sendable {
    private(set) var withWords = 0
    private(set) var awaiting = 0
    private(set) var likelyQuiet = 0
    private(set) var blank = 0
    private(set) var noWords = 0

    init(_ rows: [AudioTranscription]) throws {
        struct Recording: Hashable {
            let source: AudioSource
            let path: Data
        }
        enum State: Int { case quiet, awaiting, noWords, blank, words }
        var saved: [Recording: State] = [:]
        for row in rows {
            try Task.checkCancellation()
            guard row.source.isNativeCaptureTrack, row.endTime > row.startTime,
                  let path = row.batchAudioPath.flatMap({ $0.isEmpty ? nil : $0 }) ?? row.audioPath,
                  !path.isEmpty, path.utf8.count <= 1_024, !path.utf8.contains(0), !path.contains("\\"),
                  path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  row.text.utf8.count <= 131_072 else { continue }
            let key = Recording(source: row.source, path: Data(path.utf8))
            let state: State
            if row.qualityFlags == AudioPreparationMetadata.verifiedBlank { state = .blank }
            else if let queue = TranscriptPreparation.recordingQueueState(row) {
                switch queue {
                case .queued: state = .awaiting
                case .quiet, .quietQueued: state = .quiet
                }
            } else if row.transcriptStatus != "probable_silence", TranscriptDisplayText.spokenWords(row.text) != nil {
                state = .words
            } else if ["needs_review", "needs_repair", "refinement_failed"].contains(row.transcriptStatus) {
                state = .noWords
            } else { continue }
            if let previous = saved[key], previous.rawValue >= state.rawValue { continue }
            saved[key] = state
        }
        for state in saved.values {
            switch state {
            case .words: withWords += 1
            case .awaiting: awaiting += 1
            case .quiet: likelyQuiet += 1
            case .blank: blank += 1
            case .noWords: noWords += 1
            }
        }
    }
}

enum TranscriptRecordingLoadError: Error { case unavailable }

enum TranscriptRecordingLoader {
    static let windowSeconds: TimeInterval = 30 * 60
    static let maximumRows = 1_000
    private static let maximumFirstPassRows = 500

    /// Only originals that could replace a draft need native proof. Project the
    /// same bounded set of speaker turns as the view before spending any reads.
    static func replacementReferences(_ speakers: [CompanionSpeakerPresentation],
                                      at timestamp: Date) -> [V23TranscriptReference] {
        guard !speakers.isEmpty else { return [] }
        let interval = DateInterval(start: timestamp.addingTimeInterval(-windowSeconds),
                                    end: timestamp.addingTimeInterval(windowSeconds))
        let projection = PreparedTranscriptProjection.make(recordings: [], speakers: speakers, interval: interval)
        return projection.items.compactMap(\.original).filter {
            ($0.hasDisplayedTurns || !$0.presentation.enhancement.enhancedText.isEmpty) &&
                PreparedTranscriptProjection.coversOriginal($0.presentation)
        }.flatMap { $0.presentation.firstPassReferences }
    }

    /// Selects potential joins before requesting current references from the native reader.
    /// Only the reader can establish that the referenced store and row are still current.
    static func firstPassRows(in rows: [AudioTranscription], matching references: [V23TranscriptReference]) -> [AudioTranscription] {
        guard !references.isEmpty else { return [] }
        let referencesByRowID = Dictionary(grouping: references, by: \.rowID)
        var candidates: [AudioTranscription] = []
        for row in rows {
            guard let proofs = referencesByRowID[row.id], proofs.contains(where: { proof in
                proof.source == row.source &&
                    (try? CompanionTranscriptSnapshot.matchesFirstPass(proof, record: row, nativeStoreID: proof.nativeStoreID)) == true
            }) else { continue }
            candidates.append(row)
            // The exact reference service accepts at most 500 rows per read.
            if candidates.count == maximumFirstPassRows { break }
        }
        return candidates
    }

    static func load(queries: AudioTranscriptionQueries, at timestamp: Date) async throws -> TranscriptRecordingPage {
        try Task.checkCancellation()
        let rows = try await queries.getTranscriptions(
            from: timestamp.addingTimeInterval(-windowSeconds),
            to: timestamp.addingTimeInterval(windowSeconds),
            limit: maximumRows + 1,
            includeActivityRows: true
        )
        return try page(from: rows)
    }

    /// Panel reads use the shared read-only reader, never the writer connection.
    static func load(reader: LiveAudioContextReader, at timestamp: Date) async throws -> TranscriptRecordingPage {
        try Task.checkCancellation()
        let rows = try await reader.getTranscriptions(
            from: timestamp.addingTimeInterval(-windowSeconds),
            to: timestamp.addingTimeInterval(windowSeconds),
            limit: maximumRows + 1,
            includeActivityRows: true
        )
        return try page(from: rows)
    }

    private static func page(from rows: [AudioTranscription]) throws -> TranscriptRecordingPage {
        try Task.checkCancellation()
        // The existing query returns the latest rows wholly within this window.
        // Keep one overflow sentinel so the panel never implies this is a complete page.
        let visible = Array(rows.prefix(maximumRows))
        let counts = try RecordingCounts(visible)
        return TranscriptRecordingPage(
            transcriptions: visible,
            isTruncated: rows.count > maximumRows,
            recordingSummary: TranscriptPresentationPolicy.recordingSummary(counts)
        )
    }
}
