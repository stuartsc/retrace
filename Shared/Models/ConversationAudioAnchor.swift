import Foundation

/// Identifies the permissions under which a local excerpt was recognised. The
/// reader can compare the original grants but cannot use them to publish data.
public struct ConversationExcerptGrant: Sendable, Equatable {
    private let lane: NativeMutationFence
    private let output: NativeMutationFence?
    private let feature: NativeMutationFence?
    // This never authorises a live publication. Only an exact, committed
    // excerpt can be looked up by the saved-page reader. Its authority is
    // separate because the capture lane closes before the last AAC is saved.
    package var savedComparison: NativeMutationFence?

    public init(lane: NativeMutationFence, output: NativeMutationFence?, feature: NativeMutationFence?) {
        self.lane = lane
        self.output = output
        self.feature = feature
    }

    package var allowsEndingCheck: Bool {
        // A grant can share its underlying fence with the privacy or lane
        // owner. Never recursively acquire a lock to check those identities.
        let read = feature == nil ? lane : savedComparison ?? lane
        for fence in [read, output, feature].compactMap({ $0 }) {
            guard (try? fence.withJoinedAdmission { true }) == true else { return false }
        }
        return true
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lane === rhs.lane && lhs.output === rhs.output && lhs.feature === rhs.feature
    }
}

/// Process-local identities for decoder inputs selected for an original excerpt.
/// An extension identifies the exact preceding input whose PCM matches the opening.
/// A tail keeps its identity while it expands within its original recording reservation.
public struct ConversationExcerptLink: Equatable, Sendable {
    public let lastInputID: UUID
    public let extendsInputID: UUID?

    public init(lastInputID: UUID, extendsInputID: UUID?) {
        self.lastInputID = lastInputID
        self.extendsInputID = extendsInputID
    }
}

/// Page-bound, never serialised. Recheck the in-memory grants at projection
/// as they can retire between loading the audio and drawing the updated page.
package final class CheckedRecordingEnding: Equatable, Sendable {
    package struct Identity: Hashable, Sendable {
        package let earlier: UUID
        package let later: UUID

        package init(earlier: UUID, later: UUID) { self.earlier = earlier; self.later = later }
    }

    private let proof: ConversationOverlapProof
    private let identity: Identity
    private let available: @Sendable () -> Bool

    package init(_ proof: ConversationOverlapProof, identity: Identity, available: @escaping @Sendable () -> Bool) {
        self.identity = identity
        self.proof = proof
        self.available = available
    }

    package static func == (lhs: CheckedRecordingEnding, rhs: CheckedRecordingEnding) -> Bool {
        lhs === rhs || (lhs.identity == rhs.identity && lhs.proof == rhs.proof)
    }

    package var candidate: ConversationOverlapCandidate? { available() ? proof.candidate : nil }
}

/// Presentation lineage only. Navigation still resolves the original action reference.
/// A range may enclose unaligned speech; it never establishes individual word timing.
public struct ConversationAudioAnchor: Equatable, Sendable {
    public enum SentencePosition: Equatable, Sendable {
        case unknown
        case only
        case first(followingStart: Int64)
        case interior
        case last(precedingEnd: Int64)
    }

    public let storeID: UUID
    public let source: AudioSource
    public let identity: LiveAudioSampleIdentity
    public let samples: Range<Int64>
    public let recognisedRanges: [Range<Int64>]
    /// Only a native update with the same complete bounds can claim a match.
    /// Speech in gaps between recognised runs has its own identity.
    public let nativeUpdateRanges: [Range<Int64>]
    public let requiresExactPreviewRange: Bool
    public let excerptGrant: ConversationExcerptGrant?
    public let excerptLink: ConversationExcerptLink?
    /// The current lineage authenticated the unchanged final decoder
    /// fragment against the retained original. Never restored from dates.
    public let permitsSpellingRevisionEndingLink: Bool
    /// A saved sentence's millisecond bounds, expanded for timestamp rounding.
    /// They can rule out an overlap. They cannot prove identical input, replace
    /// a live draft or anchor an individual word after a restart.
    public let savedSentenceEnvelope: Range<Int64>?
    /// Position in the committed recording transcript, including the adjacent
    /// sample boundary needed to rule out a second overlap. A restored partial
    /// envelope cannot supply this information.
    public let sentencePosition: SentencePosition
    /// Lengths of the decoder results joined with one space when the draft was saved.
    public let recognisedUTF8Lengths: [Int]
    /// A page-local verification for exactly these rows. It never changes a
    /// playback anchor or the stored words. A new page rechecks both originals.
    package var checkedEnding: CheckedRecordingEnding?

    public init?(storeID: UUID, source: AudioSource, identity: LiveAudioSampleIdentity, samples: Range<Int64>,
                 recognisedRanges: [Range<Int64>]? = nil, nativeUpdateRanges: [Range<Int64>] = [],
                 requiresExactPreviewRange: Bool = false,
                 excerptGrant: ConversationExcerptGrant? = nil, recognisedUTF8Lengths: [Int] = [],
                 savedSentenceEnvelope: Range<Int64>? = nil, sentencePosition: SentencePosition = .unknown,
                 excerptLink: ConversationExcerptLink? = nil,
                 permitsSpellingRevisionEndingLink: Bool = false) {
        guard source.isNativeCaptureTrack, identity.isValid, !samples.isEmpty,
              samples.lowerBound >= identity.startSample,
              samples.upperBound <= identity.startSample + identity.sampleCount else { return nil }
        switch sentencePosition {
        case .first(let followingStart):
            guard (samples.upperBound..<(identity.startSample + identity.sampleCount)).contains(followingStart) else { return nil }
        case .last(let precedingEnd):
            guard precedingEnd > identity.startSample, precedingEnd <= samples.lowerBound else { return nil }
        default: break
        }
        let ranges = recognisedRanges ?? [samples]
        if let envelope = savedSentenceEnvelope {
            guard ranges.isEmpty, !requiresExactPreviewRange, excerptGrant == nil, sentencePosition == .unknown,
                  samples.lowerBound == identity.startSample, samples.count == identity.sampleCount,
                  !envelope.isEmpty, samples.lowerBound <= envelope.lowerBound,
                  envelope.upperBound <= samples.upperBound else { return nil }
        }
        self.savedSentenceEnvelope = savedSentenceEnvelope
        self.sentencePosition = sentencePosition
        guard ranges.count <= 128, ranges.allSatisfy({ !$0.isEmpty && samples.lowerBound <= $0.lowerBound && $0.upperBound <= samples.upperBound }) else { return nil }
        if !nativeUpdateRanges.isEmpty {
            guard !requiresExactPreviewRange, excerptGrant == nil, recognisedUTF8Lengths.isEmpty,
                  sentencePosition == .unknown, savedSentenceEnvelope == nil, recognisedRanges != nil,
                  nativeUpdateRanges.count <= 128 else { return nil }
            var last = samples.lowerBound
            for update in nativeUpdateRanges {
                guard !update.isEmpty, last <= update.lowerBound, update.upperBound <= samples.upperBound else { return nil }
                last = update.upperBound
            }
        }
        self.nativeUpdateRanges = nativeUpdateRanges
        guard recognisedUTF8Lengths.isEmpty || (recognisedUTF8Lengths.count == ranges.count &&
            recognisedUTF8Lengths.allSatisfy { (1...16_384).contains($0) } &&
            recognisedUTF8Lengths.reduce(0, +) + ranges.count - 1 <= 16_384) else { return nil }
        if let excerptLink {
            guard requiresExactPreviewRange, excerptGrant != nil, !recognisedUTF8Lengths.isEmpty,
                  sentencePosition == .unknown, excerptLink.extendsInputID != excerptLink.lastInputID else { return nil }
        }
        self.recognisedUTF8Lengths = recognisedUTF8Lengths
        self.recognisedRanges = ranges
        self.requiresExactPreviewRange = requiresExactPreviewRange
        self.excerptGrant = excerptGrant
        guard !permitsSpellingRevisionEndingLink || (excerptLink != nil && ranges.count > 1) else { return nil }
        self.excerptLink = excerptLink
        self.permitsSpellingRevisionEndingLink = permitsSpellingRevisionEndingLink
        self.storeID = storeID
        self.source = source
        self.identity = identity
        self.samples = samples
    }

    /// Resolve one model result against the exact saved row with all intervening
    /// separators checked. No copy of the recognised words lives in the lineage cache.
    public func recognisedText(at index: Int, in rawText: String) -> String? {
        guard recognisedUTF8Lengths.indices.contains(index),
              rawText.utf8.count == recognisedUTF8Lengths.reduce(0, +) + recognisedUTF8Lengths.count - 1 else { return nil }
        let bytes = Array(rawText.utf8)
        var offset = 0
        var selected: Range<Int>?
        for (part, length) in recognisedUTF8Lengths.enumerated() {
            if part > 0 {
                guard bytes[offset] == 0x20 else { return nil }
                offset += 1
            }
            let end = offset + length
            if part == index { selected = offset..<end }
            offset = end
        }
        return selected.flatMap { String(bytes: bytes[$0], encoding: .utf8) }
    }
}

/// Input windows already used by neighbouring saved text, clipped to the
/// selected recording. These bounds can veto an addition. They are not
/// word times, permission to read another recording, or a reason to trim it.
package struct NeighbouringSpeech: Equatable, Sendable {
    package let sampleRate: Int
    package let sampleCount: Int64
    package let opening: [Range<Int64>]
    package let ending: [Range<Int64>]

    package init(sampleRate: Int, sampleCount: Int64, opening: [Range<Int64>], ending: [Range<Int64>]) {
        self.sampleRate = sampleRate
        self.sampleCount = sampleCount
        self.opening = opening
        self.ending = ending
    }
}
