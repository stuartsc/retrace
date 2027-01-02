import CryptoKit
import Foundation

/// A single interrupted capture. Never infer this information from a recording
/// filename. There is no text, voice embedding or second copy of the audio here.
public struct RecoveryRecording: Codable, Equatable, Sendable {
    public let id: UUID
    public let relativePath: String
    public let bytes: Int64
    public let start: Date
    public let end: Date
    public let source: AudioSource
    public let frameCount: Int64
    public let sha256: String
    public let sourceRanges: [AudioBatchSourceRange]
    public let sourceMappingIncomplete: Bool
    public let privacySampleMap: AudioPrivacySampleMap?
    public let deferForLowEnergy: Bool
    public let originalZeroCoverage: OriginalZeroAudioCoverage?

    package static let registeredAACMaximumFrames: Int64 = 120 * 16_000
    package static let registeredAACMaximumBytes = 16 * 1_024 * 1_024

    package var isRegisteredAAC: Bool { RegisteredAACPath.journalID(relativePath) != nil }

    public init(id: UUID, relativePath: String, bytes: Int64, start: Date, end: Date,
                source: AudioSource, frameCount: Int64, sha256: String,
                sourceRanges: [AudioBatchSourceRange], sourceMappingIncomplete: Bool,
                privacySampleMap: AudioPrivacySampleMap?, deferForLowEnergy: Bool,
                originalZeroCoverage: OriginalZeroAudioCoverage? = nil) {
        self.id = id
        self.relativePath = relativePath
        self.bytes = bytes
        self.start = start
        self.end = end
        self.source = source
        self.frameCount = frameCount
        self.sha256 = sha256
        self.sourceRanges = sourceRanges
        self.sourceMappingIncomplete = sourceMappingIncomplete
        self.privacySampleMap = privacySampleMap
        self.deferForLowEnergy = deferForLowEnergy
        self.originalZeroCoverage = originalZeroCoverage
    }

    public var isValid: Bool {
        let captureDateRange = 0.001...253_402_300_799.0
        let aacID = RegisteredAACPath.journalID(relativePath)
        guard source.isNativeCaptureTrack, captureDateRange.contains(start.timeIntervalSince1970),
              sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              relativePath.hasPrefix("audio/"), sourceRanges.count <= 256 else { return false }
        let baseName = "/batch_\(Int64(start.timeIntervalSince1970 * 1000))_\(source.rawValue)_\(id.uuidString.lowercased())"
        if let aacID {
            // The file's exact frames still identify this capture if the wall clock steps back.
            guard aacID == id, relativePath.hasSuffix(baseName + RegisteredAACPath.suffix),
                  (1...Self.registeredAACMaximumFrames).contains(frameCount),
                  (1...Int64(Self.registeredAACMaximumBytes)).contains(bytes),
                  captureDateRange.contains(end.timeIntervalSince1970), !sourceRanges.isEmpty else { return false }
            if let originalZeroCoverage {
                guard !sourceMappingIncomplete, originalZeroCoverage.covers(track: source, frames: frameCount,
                    ranges: sourceRanges) else { return false }
            }
        } else {
            guard AudioRecoveryPath.isRecording(relativePath), relativePath.hasSuffix(baseName + "_recovery.wav"),
                  (1...960_000).contains(frameCount), bytes == frameCount * 2 + 52,
                  end >= start, end.timeIntervalSince1970 <= captureDateRange.upperBound,
                  originalZeroCoverage == nil else { return false }
        }
        var last: Int64 = 0
        for range in sourceRanges {
            guard range.source.isValid, range.batchStartSample >= last,
                  range.batchStartSample <= frameCount - range.source.sampleCount else { return false }
            last = range.batchStartSample + range.source.sampleCount
        }
        if let map = privacySampleMap {
            guard map.frames(in: 0..<UInt64.max, boot: map.boot, frameCount: frameCount) == 0..<frameCount else { return false }
        }
        return true
    }

    /// Bind the idempotency receipt to the complete capture, including clocks.
    public var commitment: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
