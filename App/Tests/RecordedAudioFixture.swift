import Foundation
import Processing
import Shared
@testable import Storage
import XCTest
@testable import App

extension MarkerAudioMediaService {
    /// The isolated writeFullBatch fixtures bypass AudioProcessingManager, which
    /// normally stages the track and sample clock when the AAC encoder refuses.
    /// Exercise the real journal, catalogue and retirement checks for WAVE too.
    @discardableResult
    func registerAuthoredBatch(_ receipt: PersistedAudioBatchReceipt, markerCoverage: [VoiceMarkerCaptureSpan] = []) async throws -> AudioMediaManifest {
        guard AudioRecoveryPath.isRecording(receipt.relativePath) else {
            return try await register(receipt, markerCoverage: markerCoverage)
        }
        let name = receipt.fileURL.lastPathComponent.split(separator: "_")
        let id = try XCTUnwrap(UUID(uuidString: String(name[3])))
        let data = try Data(contentsOf: receipt.fileURL)
        let original = RecoveryRecording(id: id, relativePath: receipt.relativePath, bytes: receipt.fileSize,
            start: receipt.startTimestamp, end: receipt.endTimestamp, source: receipt.source,
            frameCount: receipt.frameCount, sha256: Self.hash(data), sourceRanges: receipt.sourceRanges,
            sourceMappingIncomplete: receipt.sourceMappingIncomplete, privacySampleMap: receipt.privacySampleMap,
            deferForLowEnergy: false)
        let journal = RecoveryRecordingStore(root: root)
        try journal.begin(original)
        let result = try await register(receipt, markerCoverage: markerCoverage)
        try journal.finish(original)
        return result
    }
}
