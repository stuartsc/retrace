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
        let chosen = AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags)
        guard let flag = row.qualityFlags, chosen || AudioPreparationMetadata.isWindowedExcerpt(flag),
              row.id > 0, row.source.isNativeCaptureTrack, row.audioVariant == "raw", let path = row.audioPath,
              row.confidence == nil, row.sessionID == nil, row.detectedLanguage == nil,
              !row.text.isEmpty, row.endTime >= row.startTime else { return nil }
        if chosen {
            guard row.transcriptionPass == 3, row.transcriptStatus == "transcribed",
                  row.batchAudioPath?.utf8.elementsEqual(path.utf8) == true else { return nil }
        } else if !row.isSpellingRevision {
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
    /// Registered originals need the same verified bytes even when the full
    /// reader gets there before a late draft. Check their queue identity
    /// both sides of the file read. The writer checks it again after inference.
    static func readRegistered(_ batch: UntranscribedBatch, storeID: UUID, queries: AudioTranscriptionQueries,
                               markers: TimelineMarkerService, media: MarkerAudioMediaService) async throws
        -> (manifest: AudioMediaManifest, bytes: Data) {
        let recovery = batch.requiresVerifiedRecoveryMedia || AudioRecoveryPath.isRecording(batch.audioPath)
        if !recovery, batch.windowedExcerpt != nil {
            return try await WindowedExcerptAudio.readQuality(batch, storeID: storeID,
                queries: queries, markers: markers, media: media)
        }
        func matches(_ manifest: AudioMediaManifest) async throws -> Bool {
            if recovery { return try await queries.pendingRecoveryMediaMatches(batch, manifest: manifest) }
            guard batch.audioPath.hasSuffix(".m4a"), !manifest.hasRecoveryPCMOrigin else { return false }
            return try await queries.pendingRawBatchMatches(batch)
        }
        guard let manifest = try await markers.audioManifest(relativePath: batch.audioPath, recordMetrics: false),
              manifest.nativeStoreID == storeID, manifest.source == batch.source,
              try await matches(manifest) else {
            throw MarkerAudioMediaError.unavailable
        }
        let bytes: Data
        if batch.windowedExcerpt != nil {
            let verified = try await WindowedExcerptAudio.readQuality(batch, storeID: storeID,
                queries: queries, markers: markers, media: media)
            guard verified.manifest == manifest else { throw MarkerAudioMediaError.invalidMedia }
            bytes = verified.bytes
        } else {
            bytes = try await media.verifiedBytes(for: manifest, recordMetrics: false)
        }
        if batch.requiresVerifiedRecoveryMedia,
           try await markers.audioManifest(relativePath: batch.audioPath, recordMetrics: false) != manifest {
            throw MarkerAudioMediaError.unavailable
        }
        try BackgroundProcessingContext.checkCancellation()
        guard try await matches(manifest) else {
            throw MarkerAudioMediaError.unavailable
        }
        return (manifest, bytes)
    }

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
        func isCurrent(_ manifest: AudioMediaManifest) async throws -> Bool {
            guard let row = try await queries.getContextEntry(id: selection.rowID),
                  WindowedExcerptAudioSelection(row) == selection else { return false }
            if AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags) {
                return try await queries.originalForLocalWording(row, manifest: manifest) != nil
            }
            if row.isSpellingRevision {
                guard row.audioPath?.utf8.elementsEqual(selection.path.utf8) == true else { return false }
                return try await queries.matchesRetainedSpellingRevision(row)
            }
            return true
        }
        guard let manifest = try await markers.audioManifest(relativePath: selection.path),
              manifest.nativeStoreID == storeID, manifest.relativePath.utf8.elementsEqual(selection.path.utf8),
              manifest.source == selection.source, manifest.sampleRate == 16_000,
              manifest.sourceRanges.count == 1, let range = manifest.sourceRanges.first,
              range.batchStartSample == 0, range.source.isValid,
              range.source.sampleCount == manifest.frameCount, try await isCurrent(manifest) else { throw MarkerAudioMediaError.unavailable }
        let value = try await read(manifest)
        guard try await isCurrent(manifest) else { throw MarkerAudioMediaError.unavailable }
        try Task.checkCancellation()
        return value
    }
}
