import Foundation

/// Presentation lineage only. Navigation still resolves the original action reference.
/// A range may enclose unaligned speech; it never establishes individual word timing.
public struct ConversationAudioAnchor: Equatable, Sendable {
    public let storeID: UUID
    public let source: AudioSource
    public let identity: LiveAudioSampleIdentity
    public let samples: Range<Int64>
    public let recognisedRanges: [Range<Int64>]
    public let requiresExactPreviewRange: Bool

    public init?(storeID: UUID, source: AudioSource, identity: LiveAudioSampleIdentity, samples: Range<Int64>,
                 recognisedRanges: [Range<Int64>]? = nil, requiresExactPreviewRange: Bool = false) {
        guard source.isNativeCaptureTrack, identity.isValid, !samples.isEmpty,
              samples.lowerBound >= identity.startSample,
              samples.upperBound <= identity.startSample + identity.sampleCount else { return nil }
        let ranges = recognisedRanges ?? [samples]
        guard ranges.count <= 128, ranges.allSatisfy({ !$0.isEmpty && samples.lowerBound <= $0.lowerBound && $0.upperBound <= samples.upperBound }) else { return nil }
        self.recognisedRanges = ranges
        self.requiresExactPreviewRange = requiresExactPreviewRange
        self.storeID = storeID
        self.source = source
        self.identity = identity
        self.samples = samples
    }
}
