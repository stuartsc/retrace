import Foundation
import Shared

/// Runs only after the App owner has validated the retained request/result and current source.
enum CompanionTurnResolver {
    static func resolve(_ batch: CompanionSpeakerPresentation, reference: CompanionTurnReference,
                        calibration: CompanionNamingCalibration? = .shipped) throws -> CompanionTurnPresentation {
        try reference.validate()
        guard reference.nativeStoreID == batch.nativeStoreID, reference.jobID == batch.jobID,
              batch.turnReferences.indices.contains(reference.turnIndex),
              batch.turnReferences[reference.turnIndex] == reference,
              batch.enhancement.turns.indices.contains(reference.turnIndex), batch.hasMatchingTrackReferences else { throw CompanionError.staleEvidence }
        let turn = batch.enhancement.turns[reference.turnIndex], source = batch.enhancement.sourceIdentity
        let selected = try batch.turnSamples[reference.turnIndex] ?? TranscriptWordingProjection.samples(of: turn, in: source)
        let correction = batch.corrections.first { $0.speakerID == turn.speakerID }
        guard correction?.revision == reference.correctionRevision else { throw CompanionError.staleEvidence }
        let status: CompanionTurnSpeakerStatus
        let label: String
        if let name = batch.manualName(for: turn) { status = .manualName; label = name }
        else if turn.speakerStatus == .overlap { status = .overlap; label = turn.anonymousDisplayLabel }
        else if let name = turn.candidateName, calibration?.admits(turn, source: batch.enhancement.captureTrack,
                                                                    fingerprint: batch.enhancement.modelFingerprint) == true {
            status = .automaticName
            label = name
        } else if turn.speakerStatus == .suggested, let name = turn.candidateName {
            status = .suggestion
            label = "Suggested: " + name
        }
        else if turn.speakerID.contains(":cluster:") { status = .anonymous; label = turn.anonymousDisplayLabel }
        else { status = .unknown; label = turn.anonymousDisplayLabel }
        return .init(reference: reference, turn: turn, sourceIdentity: selected, displayLabel: label, speakerStatus: status,
            firstPassText: batch.firstPassText, firstPassSourceIdentity: batch.firstPassSourceIdentity,
            firstPassReferences: batch.firstPassReferences, sourceDependencies: batch.sourceDependencies,
            source: batch.enhancement.captureTrack)
    }
}
