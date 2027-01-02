import Database
import Foundation
import Shared

/// Presentation stage is independent of whether the recording has been saved.
public enum TranscriptPreparation {
    public static func revision(_ row: AudioTranscription) -> AudioTranscriptRevision? {
        guard row.transcriptionPass > 0, !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if row.qualityFlags?.split(separator: ",").contains(Substring(AudioPreparationMetadata.spellingRevisionToken)) == true {
            guard row.isSpellingRevision else { return nil }
            return .init(stage: .preview, provisional: true)
        }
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
        let revision = revision(row)
        if let label = checkedWordingLabel(row, revision: revision) { return label }
        guard let revision else {
            return row.transcriptStatus == "pending" ? "Text pending" : "Audio saved · no readable text"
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

    public static func recordingWindowLabel(_ row: AudioTranscription) -> String? {
        if row.qualityFlags != nil, let label = checkedWordingLabel(row, revision: revision(row)) { return label }
        if let state = recordingQueueState(row) {
            switch state {
            case .queued: return "Awaiting first text"
            case .quietQueued: return "Likely quiet · awaiting text"
            case .quiet: return "Likely quiet"
            }
        }
        switch row.transcriptStatus.lowercased() {
        case "pending": return "Text not ready — waiting for background processing"
        case "needs_repair", "needs_review":
            if row.text.isEmpty { return row.transcriptStatus == "needs_repair" ? "Needs another pass" : "No words saved" }
            return "Draft · improving text"
        case "transcribed" where row.transcriptionPass <= 1: return "Draft"
        default: return nil
        }
    }

    package enum RecordingQueueState {
        case queued, quietQueued, quiet
    }

    package static func recordingQueueState(_ row: AudioTranscription) -> RecordingQueueState? {
        guard row.transcriptionPass == 1, row.source.isNativeCaptureTrack,
              row.qualityFlags != AudioPreparationMetadata.verifiedBlank else { return nil }
        if row.transcriptStatus == "pending", row.text.isEmpty {
            return row.qualityFlags == AudioPreparationMetadata.lowEnergyPending ? .quietQueued : .queued
        }
        if row.transcriptStatus == "probable_silence", row.text.utf8.count <= 32 {
            switch row.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "", "[silence]", "[blank_audio]", "[no audio]": return .quiet
            default: break
            }
        }
        return nil
    }

    private static func checkedWordingLabel(_ row: AudioTranscription, revision: AudioTranscriptRevision?) -> String? {
        if row.qualityFlags == AudioPreparationMetadata.verifiedBlank { return "Verified blank" }
        if revision?.stage == .resolved, AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags) {
            return "Wording you confirmed"
        }
        guard let revision, let qualityFlags = row.qualityFlags else { return nil }
        if qualityFlags == AudioPreparationMetadata.windowedExcerpt {
            return row.transcriptStatus == "needs_repair" ? "Draft excerpt · full transcript being checked" : "Draft excerpt · full transcript pending"
        }
        if AudioPreparationMetadata.isReviewedWindowedExcerpt(qualityFlags) {
            return "Draft excerpt · no full transcript available"
        }
        let flags = qualityFlags.split(separator: ",")
        guard revision.stage == .preview, ["transcribed", "needs_review"].contains(row.transcriptStatus),
              !flags.contains(Substring(AudioPreparationMetadata.firstPassRepairPending)),
              flags.contains(Substring(AudioPreparationMetadata.wordReview)) else { return nil }
        if flags.contains(Substring(AudioPreparationMetadata.contextRequested)),
           !flags.contains(Substring(AudioPreparationMetadata.contextReview)) {
            return "Original draft kept · context check pending"
        }
        return "Reviewed · original draft kept"
    }
}

extension TranscriptPreparation {
    /// Local comparison receipts describe work performed, independent of which
    /// wording is displayed. A rejected replacement can leave a draft unchanged.
    package struct LoadedChecks: Equatable, Sendable {
        package fileprivate(set) var withWords = 0
        package fileprivate(set) var checked = 0
        package fileprivate(set) var withContext = 0
        package fileprivate(set) var keptDraft = 0
        package fileprivate(set) var awaitingContext = 0
    }

    /// One authorised snapshot of one store. Sentence rows share a recording.
    /// Never use overlapping times or equal text to deduplicate different files.
    package static func loadedChecks(_ rows: [AudioTranscription]) -> LoadedChecks {
        struct Recording: Hashable {
            let source: AudioSource
            let path: Data
        }
        struct Reading {
            let pass: Int
            var checked: Bool
            var contextual: Bool
            var requested: Bool
        }
        var readings: [Recording: Reading] = [:]
        for row in rows {
            if Task.isCancelled { return .init() }
            guard row.source.isNativeCaptureTrack, (1...3).contains(row.transcriptionPass),
                  row.endTime > row.startTime,
                  let path = row.batchAudioPath.flatMap({ $0.isEmpty ? nil : $0 }) ?? row.audioPath,
                  !path.isEmpty, path.utf8.count <= 1024, !path.utf8.contains(0),
                  row.text.utf8.count <= 131_072, TranscriptDisplayText.spokenWords(row.text) != nil else { continue }
            let pass = row.transcriptionPass
            switch row.transcriptStatus {
            case "transcribed", "needs_review", "language_uncertain": break
            // A failed attempt leaves the previously saved wording intact.
            case "refinement_failed" where pass < 3, "refinement_skipped" where pass < 3: break
            case "pending" where pass == 1 && row.qualityFlags == AudioPreparationMetadata.windowedExcerpt: break
            case "needs_repair" where pass == 1: break
            default: continue
            }
            let flags = (row.qualityFlags ?? "").split(separator: ",")
            if flags.contains(Substring(AudioPreparationMetadata.spellingRevisionToken)) && !row.isSpellingRevision { continue }
            let provisional = row.transcriptStatus == "pending" || row.transcriptStatus == "needs_repair" ||
                flags.contains(Substring(AudioPreparationMetadata.firstPassRepairPending)) ||
                flags.contains(Substring(AudioPreparationMetadata.windowedExcerpt))
            if pass > 1 && provisional { continue }
            let kept = !provisional && !row.transcriptStatus.hasPrefix("refinement_") &&
                flags.contains(Substring(AudioPreparationMetadata.wordReview))
            let checked = pass >= 2 || kept
            // The same receipt is appended to the original input when a
            // comparison keeps pass one, or a contextual read keeps pass two.
            let contextual = (pass == 3 && !AudioPreparationMetadata.isLocalConfirmedWording(row.qualityFlags)) ||
                (pass == 2 && kept) ||
                (pass == 1 && checked && flags.contains(Substring(AudioPreparationMetadata.contextReview)))
            let requested = pass == 1 && kept && flags.contains(Substring(AudioPreparationMetadata.contextRequested))
            let key = Recording(source: row.source, path: Data(path.utf8))
            var value = Reading(pass: pass, checked: checked, contextual: contextual, requested: requested)
            if let saved = readings[key] {
                if saved.pass > pass { continue }
                if saved.pass == pass {
                    // A partial or inconsistent set of receipts cannot prove a
                    // whole recording was checked. Require every loaded sentence.
                    value.checked = checked && saved.checked
                    value.contextual = contextual && saved.contextual
                    value.requested = requested && saved.requested
                }
            }
            readings[key] = value
        }
        var result = LoadedChecks()
        result.withWords = readings.count
        for reading in readings.values where reading.checked {
            result.checked += 1
            if reading.pass == 1 { result.keptDraft += 1 }
            if reading.contextual { result.withContext += 1 }
            else if reading.requested { result.awaitingContext += 1 }
        }
        return result
    }
}
