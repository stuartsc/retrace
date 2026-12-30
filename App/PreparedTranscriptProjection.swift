import CryptoKit
import Database
import Foundation
import Shared

public struct PreparedTranscriptTurn: Identifiable {
    public let presentation: CompanionSpeakerPresentation
    public let index: Int
    public let reference: CompanionTurnReference
    public let interval: DateInterval
    public fileprivate(set) var retainedExcerpt: AudioTranscription? = nil
    public var turn: CompanionSpeakerTurn { presentation.enhancement.turns[index] }
    public var id: String { "turn:\(reference.nativeStoreID):\(reference.jobID):\(reference.resultSHA256):\(index)" }
    public var speakerScopeID: String { "\(reference.nativeStoreID):\(reference.jobID):\(turn.speakerID)" }
    public var correction: CompanionSpeakerCorrection? { presentation.corrections.first { $0.speakerID == turn.speakerID } }
    public var displayLabel: String {
        if let name = presentation.manualName(for: turn) { return name }
        if let matched = TranscriptPreparation.automaticSpeakerName(turn, in: presentation) { return matched }
        return turn.anonymousDisplayLabel
    }
    /// The same checked integer interval and naming status used by exact turn playback.
    public var resolvedTurn: CompanionTurnPresentation? {
        try? CompanionTurnResolver.resolve(presentation, reference: reference)
    }
    public var statusText: String {
        if correction?.displayName != nil { return "Manual name" }
        if presentation.linkedVoices[turn.speakerID]?.displayName != nil { return "Linked by you" }
        if TranscriptPreparation.automaticSpeakerName(turn, in: presentation) != nil { return "Voice match" }
        switch turn.speakerStatus {
        case .suggested: return "Suggested: \(turn.candidateName ?? "unconfirmed identity")"
        case .overlap: return "Overlapping voices"
        case .unknown:
            if turn.continuitySpeakerID != nil { return "Anonymous · consecutive recordings" }
            return turn.speakerID.contains(":cluster:") ? "Anonymous · this recording" : "Unassigned"
        }
    }
}

public struct PreparedTranscriptOriginal: Identifiable {
    public let id: String
    public let presentation: CompanionSpeakerPresentation
    public let hasDisplayedTurns: Bool
    public fileprivate(set) var retainedExcerpt: AudioTranscription? = nil
    public var startedAt: Date {
        let source = presentation.firstPassSourceIdentity
        return source.approximateOrigin.addingTimeInterval(Double(source.startSample) / Double(source.sampleRate))
    }
}

public enum PreparedTranscriptItem: Identifiable {
    case recording(AudioTranscription)
    case turn(PreparedTranscriptTurn)
    case original(PreparedTranscriptOriginal)
    public var id: String {
        switch self {
        case .recording(let row): return "recording:\(row.source.rawValue):\(row.id)"
        case .turn(let turn): return turn.id
        case .original(let original): return original.id
        }
    }
    public var startedAt: Date {
        switch self {
        case .recording(let row): return row.startTime
        case .turn(let turn): return turn.interval.start
        case .original(let original): return original.startedAt
        }
    }
    public var recording: AudioTranscription? { if case .recording(let value) = self { return value }; return nil }
    public var turn: PreparedTranscriptTurn? { if case .turn(let value) = self { return value }; return nil }
    public var original: PreparedTranscriptOriginal? { if case .original(let value) = self { return value }; return nil }
}

public struct PreparedTranscriptProjection {
    public let items: [PreparedTranscriptItem]
    public let truncated: Bool

    public static func sameClockOrigin(_ lhs: Date, _ rhs: Date) -> Bool {
        lhs == rhs || CompanionWire.sameWireDate(lhs, rhs)
    }

    public static func coversOriginal(_ presentation: CompanionSpeakerPresentation) -> Bool {
        let source = presentation.enhancement.sourceIdentity
        let original = presentation.firstPassSourceIdentity
        guard presentation.hasMatchingTrackReferences, source.isValid, original.isValid else { return false }
        return source.recordingGeneration == original.recordingGeneration &&
            source.continuityID == original.continuityID && source.sampleRate == original.sampleRate &&
            source.approximateOrigin == original.approximateOrigin &&
            source.startSample <= original.startSample &&
            source.startSample + source.sampleCount >= original.startSample + original.sampleCount
    }

    /// Projection only: source validity belongs to the App reader. Equal wall times,
    /// text, labels or paths never establish recording or person identity.
    public static func make(recordings: [AudioTranscription], speakers: [CompanionSpeakerPresentation],
                     interval: DateInterval, recordingReferences: [V23TranscriptReference] = [], maximumTurns: Int = 500) -> Self {
        let repaired = Dictionary(grouping: speakers.filter {
            $0.processingStage == .repair && !$0.enhancement.enhancedText.isEmpty && $0.hasMatchingTrackReferences
        }, by: { $0.firstPassReferences.first?.rowID })
        let speakers = speakers.filter { item in
            guard item.processingStage == .quality else { return true }
            return !(repaired[item.firstPassReferences.first?.rowID] ?? []).contains {
                $0.enhancement.sourceIdentity == item.enhancement.sourceIdentity &&
                $0.firstPassReferences == item.firstPassReferences
            }
        }
        let bound = max(1, maximumTurns)
        var turns: [PreparedTranscriptTurn] = [], omitted = false
        for presentation in speakers {
            guard presentation.hasMatchingTrackReferences, presentation.turnReferences.count == presentation.enhancement.turns.count else { omitted = true; continue }
            let source = presentation.enhancement.sourceIdentity
            guard source.isValid else { omitted = true; continue }
            var count = 0
            for index in presentation.enhancement.turns.indices.reversed() {
                let turn = presentation.enhancement.turns[index], reference = presentation.turnReferences[index]
                guard reference.nativeStoreID == presentation.nativeStoreID, reference.jobID == presentation.jobID,
                      reference.turnIndex == index, turn.start.isFinite, turn.end.isFinite, turn.start >= 0,
                      turn.end > turn.start, turn.end <= Double(source.sampleCount) / Double(source.sampleRate) else { omitted = true; continue }
                let origin = source.approximateOrigin.addingTimeInterval(Double(source.startSample) / Double(source.sampleRate))
                let start = origin.addingTimeInterval(turn.start), end = origin.addingTimeInterval(turn.end)
                guard start < interval.end, end > interval.start else { continue }
                if count >= bound { omitted = true; break }
                turns.append(.init(presentation: presentation, index: index, reference: reference, interval: .init(start: start, end: end)))
                count += 1
            }
        }
        turns.sort { $0.interval.start == $1.interval.start ? $0.id < $1.id : $0.interval.start < $1.interval.start }
        if turns.count > bound { turns = Array(turns.suffix(bound)); omitted = true }
        let displayedJobs = Set(turns.map { $0.presentation.jobID })
        var originals: [PreparedTranscriptOriginal] = [], seen = Set<String>()
        for presentation in speakers where presentation.hasMatchingTrackReferences {
            // All proofs participate; a shared timestamp or a first matching row is insufficient.
            let proof = presentation.firstPassReferences.map { "\($0.nativeStoreID):\($0.source.rawValue):\($0.rowID):\($0.snapshotSHA256)" }.joined(separator: "|")
            let key = "original:" + SHA256.hash(data: Data(proof.utf8)).map { String(format: "%02x", $0) }.joined()
            guard seen.insert(key).inserted else { continue }
            originals.append(.init(id: key, presentation: presentation, hasDisplayedTurns: displayedJobs.contains(presentation.jobID)))
        }
        var covered: [Int64: [(V23TranscriptReference, UUID)]] = [:]
        for original in originals where (original.hasDisplayedTurns || !original.presentation.enhancement.enhancedText.isEmpty) && Self.coversOriginal(original.presentation) {
            for reference in original.presentation.firstPassReferences {
                covered[reference.rowID, default: []].append((reference, original.presentation.nativeStoreID))
            }
        }
        let proofsByID = Dictionary(recordingReferences.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
        var replacedExcerpts: [Int64: (V23TranscriptReference, AudioTranscription)] = [:]
        let retainedRows = recordings.filter { row in
            // Only an exact saved first-pass proof can be replaced; empty pending audio stays visible.
            guard ["transcribed", "needs_repair", "needs_review"].contains(row.transcriptStatus), row.transcriptionPass == 1 else { return true }
            guard let ownReference = proofsByID[row.id],
                  (try? CompanionTranscriptSnapshot.matchesFirstPass(ownReference, record: row, nativeStoreID: ownReference.nativeStoreID)) == true else { return true }
            guard (covered[row.id] ?? []).contains(where: { reference, store in
                reference == ownReference && store == ownReference.nativeStoreID
            }) else { return true }
            if AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags), WindowedExcerptAudioSelection(row) != nil {
                replacedExcerpts[row.id] = (ownReference, row)
            }
            return false
        }
        var excerptsByJob: [String: AudioTranscription] = [:]
        for index in originals.indices {
            let presentation = originals[index].presentation
            guard presentation.firstPassReferences.count == 1, let reference = presentation.firstPassReferences.first,
                  let (verified, excerpt) = replacedExcerpts[reference.rowID], reference == verified,
                  Self.coversOriginal(presentation) else { continue }
            originals[index].retainedExcerpt = excerpt
            excerptsByJob[presentation.jobID] = excerpt
        }
        // A single whole-recording action is enough for all displayed turns in this result.
        for index in turns.indices {
            turns[index].retainedExcerpt = excerptsByJob.removeValue(forKey: turns[index].presentation.jobID)
        }
        var items = retainedRows.map(PreparedTranscriptItem.recording) + originals.map(PreparedTranscriptItem.original) + turns.map(PreparedTranscriptItem.turn)
        items.sort {
            if $0.startedAt != $1.startedAt { return $0.startedAt > $1.startedAt }
            if let lhs = $0.recording, let rhs = $1.recording {
                return lhs.endTime == rhs.endTime ? lhs.id > rhs.id : lhs.endTime > rhs.endTime
            }
            return $0.id > $1.id
        }
        return .init(items: items, truncated: omitted)
    }
}
