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

    public static func automaticSpeakerName(_ turn: CompanionSpeakerTurn, in presentation: CompanionSpeakerPresentation) -> String? {
        guard CompanionNamingCalibration.shipped?.admits(turn, source: presentation.enhancement.captureTrack,
            fingerprint: presentation.enhancement.modelFingerprint) == true else { return nil }
        return turn.candidateName
    }

    public static func revision(_ presentation: CompanionSpeakerPresentation,
                                turn: CompanionSpeakerTurn? = nil) -> AudioTranscriptRevision {
        let stage: AudioTranscriptPassStage = presentation.processingStage == .repair && presentation.pendingWording.isEmpty ? .resolved : .verified
        let status: String
        if let turn {
            if presentation.manualName(for: turn) != nil {
                status = "manual"
            } else if automaticSpeakerName(turn, in: presentation) != nil {
                status = "automatic"
            } else if turn.speakerStatus == .unknown && turn.speakerID.contains(":cluster:") {
                status = "anonymous"
            } else { status = turn.speakerStatus.rawValue }
        } else { status = presentation.enhancement.turns.isEmpty ? "unassigned" : "per_turn" }
        let confidence = status == "automatic" ? turn.flatMap {
            CompanionNamingCalibration.shipped?.measuredPrecision(for: $0,
                source: presentation.enhancement.captureTrack, fingerprint: presentation.enhancement.modelFingerprint)
        } : nil
        return .init(stage: stage, provisional: false, speakerStatus: status, speakerConfidence: confidence,
                     speakerSimilarity: turn?.similarity)
    }

    static func wireFields(_ revision: AudioTranscriptRevision?, id: String) -> [String: RetraceJSON] {
        ["pass_stage": revision.map { .string($0.stage.rawValue) } ?? .null,
         "provisional": .bool(revision?.provisional == true),
         "revision_id": revision == nil ? .null : .string(id),
         "speaker_status": .string(revision?.speakerStatus ?? "unassigned"),
         "speaker_confidence": revision?.speakerConfidence.map(RetraceJSON.number) ?? .null,
         "speaker_confidence_basis": revision?.speakerConfidence == nil ? .null : .string("minimum_held_out_route_precision"),
         "speaker_cosine_similarity": revision?.speakerSimilarity.map(RetraceJSON.number) ?? .null]
    }

    static func revisionID(_ item: CompanionSpeakerPresentation) throws -> String {
        let result = try item.turnReferences.first?.resultSHA256 ?? CompanionWire.digest(CompanionWire.encode(item.enhancement))
        let corrections = item.corrections.map { $0.revision.uuidString }.sorted()
        let wording = (item.wordingSnapshot.map { [$0] } ?? []) + Set(item.linkedVoices.values.map(\.snapshot)).sorted()
        return CompanionWire.digest(try CompanionWire.encode([item.jobID, result] + corrections + wording))
    }

    public static func label(_ row: AudioTranscription) -> String {
        if row.qualityFlags == AudioPreparationMetadata.verifiedBlank { return "Verified blank" }
        guard let revision = revision(row) else {
            return row.transcriptStatus == "pending" ? "Text pending" : "Audio saved · no readable text"
        }
        if row.qualityFlags == AudioPreparationMetadata.windowedExcerpt {
            return row.transcriptStatus == "needs_repair" ? "Draft excerpt · full transcript being checked" : "Draft excerpt · full transcript pending"
        }
        if AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags) {
            return "Draft excerpt · no full transcript available"
        }
        if revision.stage == .preview, row.transcriptStatus == "needs_review" {
            let flags = Set((row.qualityFlags ?? "").split(separator: ",").map(String.init))
            if flags.contains(AudioPreparationMetadata.wordReview),
               !flags.contains(AudioPreparationMetadata.contextRequested) || flags.contains(AudioPreparationMetadata.contextReview) {
                return "Reviewed · original draft kept"
            }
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
