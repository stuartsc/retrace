import Foundation

/// Identifies the permissions under which a local excerpt was recognised. The
/// reader can compare the original grants but cannot use them to publish data.
public struct ConversationExcerptGrant: Sendable, Equatable {
    private let lane: NativeMutationFence
    private let output: NativeMutationFence?
    private let feature: NativeMutationFence?

    public init(lane: NativeMutationFence, output: NativeMutationFence?, feature: NativeMutationFence?) {
        self.lane = lane
        self.output = output
        self.feature = feature
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lane === rhs.lane && lhs.output === rhs.output && lhs.feature === rhs.feature
    }
}

/// Presentation lineage only. Navigation still resolves the original action reference.
/// A range may enclose unaligned speech; it never establishes individual word timing.
public struct ConversationAudioAnchor: Equatable, Sendable {
    public let storeID: UUID
    public let source: AudioSource
    public let identity: LiveAudioSampleIdentity
    public let samples: Range<Int64>
    public let recognisedRanges: [Range<Int64>]
    public let requiresExactPreviewRange: Bool
    public let excerptGrant: ConversationExcerptGrant?

    public init?(storeID: UUID, source: AudioSource, identity: LiveAudioSampleIdentity, samples: Range<Int64>,
                 recognisedRanges: [Range<Int64>]? = nil, requiresExactPreviewRange: Bool = false,
                 excerptGrant: ConversationExcerptGrant? = nil) {
        guard source.isNativeCaptureTrack, identity.isValid, !samples.isEmpty,
              samples.lowerBound >= identity.startSample,
              samples.upperBound <= identity.startSample + identity.sampleCount else { return nil }
        let ranges = recognisedRanges ?? [samples]
        guard ranges.count <= 128, ranges.allSatisfy({ !$0.isEmpty && samples.lowerBound <= $0.lowerBound && $0.upperBound <= samples.upperBound }) else { return nil }
        self.recognisedRanges = ranges
        self.requiresExactPreviewRange = requiresExactPreviewRange
        self.excerptGrant = excerptGrant
        self.storeID = storeID
        self.source = source
        self.identity = identity
        self.samples = samples
    }
}
