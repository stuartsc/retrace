import Database
import Foundation
import Shared
import Storage

/// Read the exact registration selected by Conversation and hand the player
/// an independent waveform. No file URL leaves this read.
enum RecoveryAudioPlayback {
    static func read(_ row: AudioTranscription, root: URL, database: DatabaseManager,
                     markers: TimelineMarkerService, media: MarkerAudioMediaService,
                     privacy: NativeMutationFence) async throws -> Data {
        try privacy.withAdmission {}
        guard let path = row.audioPath, row.source.isNativeCaptureTrack,
              row.batchAudioPath == nil || row.batchAudioPath == path,
              let connection = await database.getConnection() else { throw MarkerAudioMediaError.unavailable }
        let queries = AudioTranscriptionQueries(db: connection)
        guard try await queries.getContextEntry(id: row.id) == row else { throw MarkerAudioMediaError.invalidMedia }
        let original = AudioRecoveryPath.isRecording(path)
        let manifest = try await markers.audioManifest(relativePath: path, recordMetrics: false)
        let saved: AudioPrivacyPlaybackSpan
        let bytes: Data
        if original {
            let frames: Int64
            if let manifest {
                frames = manifest.frameCount
                bytes = try await media.verifiedBytes(for: manifest, recordMetrics: false)
            } else {
                // Only a writer receipt for an explicitly unmapped original
                // can authorise playback without a separate context entry.
                bytes = try MarkerAudioMediaService.readBytes(relativePath: path, root: root)
                frames = Int64(try AudioFileDecoder.decodeRecoveryPCM(bytes).data.count / 2)
            }
            guard let span = try await database.originalWavePlaybackSpan(rowID: row.id, path: path, source: row.source,
                manifest: manifest, frames: frames) else { throw MarkerAudioMediaError.invalidMedia }
            saved = span
        } else {
            guard let span = try await database.privacyPlaybackSpan(rowID: row.id, path: path),
                  let manifest, manifest.source == row.source, manifest.relativePath == path,
                  manifest.sha256 == span.digest, manifest.frameCount == span.frames, manifest.sampleRate == 16_000
            else { throw MarkerAudioMediaError.invalidMedia }
            saved = span
            bytes = try await media.verifiedBytes(for: manifest, recordMetrics: false)
        }
        guard MarkerAudioMediaService.hash(bytes) == saved.digest else { throw MarkerAudioMediaError.invalidMedia }
        try privacy.withAdmission {}
        let wave = try AudioFileDecoder.playbackWave(fromVerified: bytes, isOriginalPCM: original,
            frames: saved.frames, range: saved.playbackFrames)
        guard try await queries.getContextEntry(id: row.id) == row,
              try await markers.audioManifest(relativePath: path, recordMetrics: false) == manifest
        else { throw MarkerAudioMediaError.invalidMedia }
        if original {
            guard try await database.originalWavePlaybackSpan(rowID: row.id, path: path, source: row.source,
                manifest: manifest, frames: saved.frames) == saved else { throw MarkerAudioMediaError.invalidMedia }
        } else {
            guard try await database.privacyPlaybackSpan(rowID: row.id, path: path) == saved
            else { throw MarkerAudioMediaError.invalidMedia }
        }
        return try privacy.withAdmission { wave }
    }
}
