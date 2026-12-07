import Foundation

/// Only the IDs of rules enabled when microphone samples passed the playback and echo checks.
/// An old recording without this receipt cannot trigger an action during refinement.
public struct VoiceMarkerRuleStamp: Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let revision: UUID
    public init(_ rule: KeywordRule) { id = rule.id; revision = rule.revision }
}

public struct VoiceMarkerCaptureSpan: Codable, Equatable, Sendable {
    public let source: LiveAudioSampleIdentity
    public let rules: [VoiceMarkerRuleStamp]
    public init(source: LiveAudioSampleIdentity, rules: [VoiceMarkerRuleStamp]) {
        self.source = source; self.rules = rules
    }
}

public struct QualitySpokenMarker: Sendable {
    public let anchor: SpokenMarkerAnchor
    public let rule: KeywordRule
    public let phrase: String
    public let manifestIDs: [UUID]
    public init(anchor: SpokenMarkerAnchor, rule: KeywordRule, phrase: String, manifestIDs: [UUID]) {
        self.anchor = anchor; self.rule = rule; self.phrase = phrase; self.manifestIDs = manifestIDs
    }
}
