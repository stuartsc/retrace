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
