import Foundation

public enum AudioTranscriptPassStage: String, Codable, Sendable {
    case preview, verified, resolved
}

/// Describes how the text was produced. Speaker certainty is independent of
/// speech recognition, and only a calibrated naming probability belongs here.
public struct AudioTranscriptRevision: Equatable, Sendable {
    public let stage: AudioTranscriptPassStage
    public let provisional: Bool
    public let speakerStatus: String
    public let speakerSimilarity: Double?
    public let speakerConfidence: Double?
    public init(stage: AudioTranscriptPassStage, provisional: Bool, speakerStatus: String = "unassigned",
                speakerConfidence: Double? = nil, speakerSimilarity: Double? = nil) {
        self.stage = stage
        self.provisional = provisional
        self.speakerStatus = speakerStatus
        self.speakerConfidence = speakerConfidence
        self.speakerSimilarity = speakerSimilarity
    }
}
