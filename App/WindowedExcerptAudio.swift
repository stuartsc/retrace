import Database
import Foundation
import Shared

/// A saved window is untimed. Its audio action opens the entire original recording.
public struct WindowedExcerptAudioSelection: Equatable, Sendable {
    public let rowID: Int64
    public let source: AudioSource
    public let path: String
    private let text: Data
    private let start, end, created: Date
    private let flag, status: String

    public init?(_ row: AudioTranscription) {
        guard let flag = row.qualityFlags, AudioPreparationMetadata.isWindowedExcerpt(flag),
              row.id > 0, row.source.isNativeCaptureTrack, row.audioVariant == "raw", let path = row.audioPath,
              row.confidence == nil, row.sessionID == nil, row.detectedLanguage == nil,
              !row.text.isEmpty, row.endTime >= row.startTime else { return nil }
        if !row.isSpellingRevision {
            guard row.transcriptionPass == 1, row.batchAudioPath == nil,
                  !flag.split(separator: ",").contains(Substring(AudioPreparationMetadata.spellingRevisionToken)) else { return nil }
        }
        self.rowID = row.id
        self.source = row.source
        self.path = path
        self.text = Data(row.text.utf8)
        self.start = row.startTime
        self.end = row.endTime
        self.created = row.createdAt
        self.flag = flag
        self.status = row.transcriptStatus
    }
}

enum WindowedExcerptAudio {
    static func readQuality(_ batch: UntranscribedBatch, storeID: UUID, queries: AudioTranscriptionQueries,
                            markers: TimelineMarkerService, media: MarkerAudioMediaService) async throws
        -> (manifest: AudioMediaManifest, bytes: Data) {
        guard let excerpt = batch.windowedExcerpt, let row = try await queries.getContextEntry(id: batch.id), row.transcriptionPass == 1,
              row.text == excerpt.text, row.audioPath == batch.audioPath, row.source == batch.source,
              let selection = WindowedExcerptAudioSelection(row) else { throw MarkerAudioMediaError.unavailable }
        return try await withRegisteredMedia(selection, storeID: storeID, queries: queries, markers: markers) { manifest in
            let bytes = try await media.verifiedBytes(for: manifest)
            return (manifest, bytes)
        }
    }

    static func read(_ selection: WindowedExcerptAudioSelection, storeID: UUID,
                     queries: AudioTranscriptionQueries, markers: TimelineMarkerService,
                     media: MarkerAudioMediaService) async throws -> Data {
        try await withRegisteredMedia(selection, storeID: storeID, queries: queries, markers: markers) { manifest in
            try await media.verifiedBytes(for: manifest)
        }
    }

    /// The context store permanently binds a batch pathname to one manifest. Reading the
    /// currently visible row on each side also fences deletion, review and replacement.
    static func withRegisteredMedia<T: Sendable>(_ selection: WindowedExcerptAudioSelection, storeID: UUID,
        queries: AudioTranscriptionQueries, markers: TimelineMarkerService,
        read: @Sendable (AudioMediaManifest) async throws -> T) async throws -> T {
        func isCurrent() async throws -> Bool {
            guard let row = try await queries.getContextEntry(id: selection.rowID),
                  WindowedExcerptAudioSelection(row) == selection else { return false }
            if row.isSpellingRevision {
                guard row.audioPath?.utf8.elementsEqual(selection.path.utf8) == true else { return false }
                return try await queries.matchesRetainedSpellingRevision(row)
            }
            return true
        }
        guard try await isCurrent(), let manifest = try await markers.audioManifest(relativePath: selection.path),
              manifest.nativeStoreID == storeID, manifest.relativePath.utf8.elementsEqual(selection.path.utf8),
              manifest.source == selection.source, manifest.sampleRate == 16_000,
              manifest.sourceRanges.count == 1, let range = manifest.sourceRanges.first,
              range.batchStartSample == 0, range.source.isValid,
              range.source.sampleCount == manifest.frameCount else { throw MarkerAudioMediaError.unavailable }
        let value = try await read(manifest)
        guard try await isCurrent() else { throw MarkerAudioMediaError.unavailable }
        try Task.checkCancellation()
        return value
    }
}
