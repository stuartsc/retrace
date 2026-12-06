import Database
import Foundation
import Shared

/// Presentation stage is independent of whether the recording has been saved.
public enum TranscriptPreparation {
    public static func revision(_ row: AudioTranscription) -> AudioTranscriptRevision? {
        guard row.transcriptionPass > 0, !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let stage: AudioTranscriptPassStage
        switch row.transcriptionPass {
        case 1: stage = .preview
        case 2: stage = .verified
        default: stage = .resolved
        }
        return .init(stage: stage, provisional: stage == .preview || row.transcriptStatus != "transcribed")
    }

    public static func revision(_ presentation: CompanionSpeakerPresentation,
                                turn: CompanionSpeakerTurn? = nil) -> AudioTranscriptRevision {
        let stage: AudioTranscriptPassStage = presentation.processingStage == .repair ? .resolved : .verified
        let status: String
        if let turn {
            if presentation.corrections.contains(where: { $0.speakerID == turn.speakerID && $0.displayName != nil }) {
                status = "manual"
            } else if turn.speakerStatus == .unknown && turn.speakerID.contains(":cluster:") {
                status = "anonymous"
            } else { status = turn.speakerStatus.rawValue }
        } else { status = presentation.enhancement.turns.isEmpty ? "unassigned" : "per_turn" }
        return .init(stage: stage, provisional: false, speakerStatus: status)
    }

    static func wireFields(_ revision: AudioTranscriptRevision?, id: String) -> [String: RetraceJSON] {
        ["pass_stage": revision.map { .string($0.stage.rawValue) } ?? .null,
         "provisional": .bool(revision?.provisional == true),
         "revision_id": revision == nil ? .null : .string(id),
         "speaker_status": .string(revision?.speakerStatus ?? "unassigned"),
         "speaker_confidence": revision?.speakerConfidence.map(RetraceJSON.number) ?? .null]
    }

    static func revisionID(_ item: CompanionSpeakerPresentation) throws -> String {
        let result = try item.turnReferences.first?.resultSHA256 ?? CompanionWire.digest(CompanionWire.encode(item.enhancement))
        let corrections = item.corrections.map { $0.revision.uuidString }.sorted()
        return CompanionWire.digest(try CompanionWire.encode([item.jobID, result] + corrections))
    }

    public static func label(_ row: AudioTranscription) -> String {
        guard let revision = revision(row) else {
            return row.transcriptStatus == "pending" ? "Text pending" : "Audio saved · no readable text"
        }
        if row.qualityFlags == AudioPreparationMetadata.windowedExcerpt {
            return row.transcriptStatus == "needs_repair" ? "Draft excerpt · full recording in repair" : "Draft excerpt · full recording pending"
        }
        if row.qualityFlags == AudioPreparationMetadata.reviewedWindowedExcerpt {
            return "Draft excerpt · no full transcript available"
        }
        switch row.transcriptStatus {
        case "pending", "needs_repair", "needs_review": return "Draft · improving text"
        default:
            switch revision.stage {
            case .preview: return "Draft"
            case .verified: return "Refined transcript"
            case .resolved: return "Reviewed transcript"
            }
        }
    }
}
