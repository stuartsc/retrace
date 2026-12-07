import Foundation

/// Only native capture produces this observation. It describes every channel before
/// resampling, downmixing and quantisation. Absence includes legacy files and unknowns.
public struct OriginalZeroPCMFormat: Codable, Equatable, Sendable {
    public let sampleRate: Int
    public let channels: Int
    public init?(sampleRate: Int, channels: Int) {
        guard (8_000...384_000).contains(sampleRate), (1...32).contains(channels) else { return nil }
        self.sampleRate = sampleRate
        self.channels = channels
    }
    public var isValid: Bool { Self(sampleRate: sampleRate, channels: channels) != nil }
}

/// A full file of contiguous observed digital zero. This is a candidate for a
/// separate decode, overlap and reference audit. It never authorises an unlink.
public struct OriginalZeroAudioCoverage: Codable, Equatable, Sendable {
    public let version: Int
    public let track: AudioSource
    public let samples: LiveAudioSampleIdentity
    public let originalFormat: OriginalZeroPCMFormat
    public init(track: AudioSource, samples: LiveAudioSampleIdentity, originalFormat: OriginalZeroPCMFormat) {
        version = 1
        self.track = track
        self.samples = samples
        self.originalFormat = originalFormat
    }
    public func covers(track: AudioSource, frames: Int64, ranges: [AudioBatchSourceRange]) -> Bool {
        version == 1 && track.isNativeCaptureTrack && track == self.track && originalFormat.isValid &&
        samples.isValid && samples.sampleCount == frames && ranges.count == 1 &&
        ranges[0].batchStartSample == 0 && ranges[0].source == samples
    }
}

/// Result of an explicit read of a single recording. Evidence of quiet PCM or
/// even both capture and codec checks alone cannot establish reference safety.
public struct AudioBlankInspection: Codable, Sendable {
    public enum State: String, Codable, Sendable { case noOriginalChannelProof, encodedSignalPresent, captureAndDecodeVerified }
    public let state: State
    public let source: AudioSource
    public let framesChecked: Int64
    public let originalChannels: Int?
    public let storage: VerifiedBlankStorageReceipt?
    public init(_ state: State, source: AudioSource, framesChecked: Int64 = 0, originalChannels: Int? = nil, storage: VerifiedBlankStorageReceipt? = nil) {
        self.storage = storage
        self.state = state
        self.source = source
        self.framesChecked = framesChecked
        self.originalChannels = originalChannels
    }
}

public enum AudioBlankStoragePolicy {
    /// The switch stores its activation time. A file captured before that decision
    /// cannot become a candidate when the app or a quality worker restarts.
    public static let enabledSinceKey = "verifiedBlankStorageEnabledSinceV1"
    public static func allows(_ start: Date, enabledSince: Double) -> Bool {
        enabledSince.isFinite && enabledSince > 0 && start.timeIntervalSince1970 >= enabledSince
    }
}

public struct VerifiedBlankStorageReceipt: Codable, Equatable, Sendable {
    public let sharedExtents: Bool
    /// Blocks allocated to the retired private staging inode. A completed clone
    /// is independently playable. APFS can retain blocks for snapshots or other files.
    public let stagingAllocatedBytes: Int64
    public let observedVolumeFreeChange: Int64?
    public init(sharedExtents: Bool, stagingAllocatedBytes: Int64, observedVolumeFreeChange: Int64?) {
        self.sharedExtents = sharedExtents
        self.stagingAllocatedBytes = stagingAllocatedBytes
        self.observedVolumeFreeChange = observedVolumeFreeChange
    }
}

/// Verified staged media. The native row is committed before its unique public path is linked.
public struct ProspectiveBlankRecording: Sendable {
    public let id: UUID
    public let relativePath: String
    public let bytes: Int64
    public let start: Date
    public let end: Date
    public let proof: OriginalZeroAudioCoverage
    public let sha256: String
    public let privacySampleMap: AudioPrivacySampleMap?
    public init(id: UUID, relativePath: String, bytes: Int64, start: Date, end: Date, proof: OriginalZeroAudioCoverage, sha256: String, privacySampleMap: AudioPrivacySampleMap? = nil) {
        self.privacySampleMap = privacySampleMap
        self.id = id; self.relativePath = relativePath; self.bytes = bytes; self.start = start; self.end = end; self.proof = proof; self.sha256 = sha256
    }
}
