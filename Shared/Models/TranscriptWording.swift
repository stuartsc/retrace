import Foundation

/// A user correction is tied to original samples, independent of recognition boundaries.
public struct TranscriptWordingEdit: Codable, Sendable {
    public let revision: UUID
    public let originJobID: String
    public let source: AudioSource
    public let samples: LiveAudioSampleIdentity
    /// Nil records the undo revision, so a stale editor cannot overwrite it.
    public let text: String?
    public init(revision: UUID, originJobID: String, source: AudioSource, samples: LiveAudioSampleIdentity, text: String?) {
        self.revision = revision
        self.originJobID = originJobID
        self.source = source
        self.samples = samples
        self.text = text
    }
}

/// A saved alternative whose words cannot yet be assigned safely around a user edit.
/// Its samples enclose the source evidence; the text is never indexed as settled wording.
public struct TranscriptWordingHypothesis: Codable, Equatable, Sendable {
    public let text: String
    public let source: LiveAudioSampleIdentity
    public let recordingLevel: Bool
}

public struct TranscriptWordingProjection: Sendable {
    public let enhancement: CompanionSpeakerEnrichment
    public let snapshot: String?
    public let revisions: [Int: UUID]
    public let samples: [Int: LiveAudioSampleIdentity]
    public let pending: [TranscriptWordingHypothesis]
    public let originJobIDs: Set<String>
    public init(_ enhancement: CompanionSpeakerEnrichment, snapshot: String? = nil,
                revisions: [Int: UUID] = [:], samples: [Int: LiveAudioSampleIdentity] = [:], originJobIDs: Set<String> = [], pending: [TranscriptWordingHypothesis] = []) {
        self.pending = pending
        self.originJobIDs = originJobIDs
        self.enhancement = enhancement
        self.snapshot = snapshot
        self.revisions = revisions
        self.samples = samples
    }

    /// Both playback and editing enclose the same model-estimated boundary exactly once.
    public static func samples(of turn: CompanionSpeakerTurn, in source: LiveAudioSampleIdentity) throws -> LiveAudioSampleIdentity {
        try samples(startSeconds: turn.start, endSeconds: turn.end, in: source)
    }

    private static func samples(startSeconds: Double, endSeconds: Double, in source: LiveAudioSampleIdentity) throws -> LiveAudioSampleIdentity {
        let rate = Double(source.sampleRate)
        guard source.isValid, startSeconds.isFinite, endSeconds.isFinite, startSeconds >= 0, startSeconds < endSeconds,
              endSeconds <= Double(source.sampleCount) / rate else { throw CompanionError.invalidPayload }
        let start = Int64(floor(startSeconds * rate))
        let end = min(source.sampleCount, Int64(ceil(endSeconds * rate)))
        return .init(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
                     startSample: source.startSample + start, sampleCount: end - start,
                     sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin)
    }

    /// Edits can also select a retained contiguous run of timestamped words after a longer turn was split around another lock.
    public static func matchingTurn(in value: CompanionSpeakerEnrichment, range target: LiveAudioSampleIdentity,
                                    speakerID: String? = nil) throws -> CompanionSpeakerTurn? {
        for turn in value.turns where speakerID == nil || turn.speakerID == speakerID {
            let full = try samples(of: turn, in: value.sourceIdentity)
            guard full.recordingGeneration == target.recordingGeneration, full.continuityID == target.continuityID,
                  full.sampleRate == target.sampleRate, full.startSample <= target.startSample,
                  target.startSample + target.sampleCount <= full.startSample + full.sampleCount else { continue }
            if full.startSample == target.startSample && full.sampleCount == target.sampleCount { return turn }
            guard let words = turn.words else { continue }
            try turn.validateWords()
            let covered = try words.filter { word in
                let span = try samples(startSeconds: word.start, endSeconds: word.end, in: value.sourceIdentity)
                return span.startSample >= target.startSample && span.startSample + span.sampleCount <= target.startSample + target.sampleCount
            }
            guard let first = covered.first, let last = covered.last else { continue }
            let span = try samples(startSeconds: first.start, endSeconds: last.end, in: value.sourceIdentity)
            guard span.startSample == target.startSample, span.sampleCount == target.sampleCount else { continue }
            return .init(start: first.start, end: last.end, text: covered.map(\.text).joined(separator: " "), speakerID: turn.speakerID,
                speakerLabel: turn.speakerLabel, speakerStatus: turn.speakerStatus, candidateName: turn.candidateName, personID: turn.personID,
                similarity: turn.similarity, continuitySpeakerID: turn.continuitySpeakerID, continuitySpeakerLabel: turn.continuitySpeakerLabel, words: covered)
        }
        return nil
    }

    /// Preserve timed words outside a lock. Older sentence-only or crossing hypotheses
    /// remain available with their source in Details while the saved user wording holds.
    public static func apply(_ enhancement: CompanionSpeakerEnrichment, edits: [TranscriptWordingEdit],
                             origins: [String: CompanionSpeakerEnrichment], snapshot: String?) throws -> Self {
        let active = edits.filter { $0.text != nil }
        guard !active.isEmpty else { return .init(enhancement, snapshot: snapshot) }
        let scope = enhancement.sourceIdentity
        typealias Entry = (turn: CompanionSpeakerTurn, samples: LiveAudioSampleIdentity, revision: UUID?)
        func entries(_ value: CompanionSpeakerEnrichment) throws -> [Entry] {
            try value.turns.map { ($0, try samples(of: $0, in: value.sourceIdentity), nil) }
        }
        func range(_ identity: LiveAudioSampleIdentity) -> Range<Int64> {
            identity.startSample..<(identity.startSample + identity.sampleCount)
        }
        func displayed(_ entry: Entry, text: String) -> CompanionSpeakerTurn {
            let turn = entry.turn, sample = entry.samples
            let start = sample.startSample - scope.startSample
            return .init(start: Double(start) / Double(scope.sampleRate), end: Double(start + sample.sampleCount) / Double(scope.sampleRate),
                         text: text, speakerID: turn.speakerID, speakerLabel: turn.speakerLabel, speakerStatus: turn.speakerStatus,
                         candidateName: turn.candidateName, personID: turn.personID, similarity: turn.similarity,
                         continuitySpeakerID: turn.continuitySpeakerID, continuitySpeakerLabel: turn.continuitySpeakerLabel)
        }
        let current = try entries(enhancement)
        let locks = active.map { range($0.samples) }
        let crossesLock: (Entry) -> Bool = { row in locks.contains { $0.overlaps(range(row.samples)) } }
        var selected = current.filter { !crossesLock($0) }
        let crossing = current.filter(crossesLock)
        var pending = [TranscriptWordingHypothesis]()
        if current.isEmpty && !enhancement.enhancedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pending.append(.init(text: enhancement.enhancedText, source: scope, recordingLevel: true))
        }
        for row in crossing {
            try row.turn.validateWords()
            let extent = range(row.samples)
            if locks.contains(where: { $0.lowerBound <= extent.lowerBound && $0.upperBound >= extent.upperBound }) { continue }
            guard let words = row.turn.words else {
                pending.append(.init(text: row.turn.text, source: row.samples, recordingLevel: false))
                continue
            }
            var run = [CompanionTimedWord]()
            func finishRun() throws {
                guard let first = run.first, let last = run.last else { return }
                let anchor = try samples(startSeconds: first.start, endSeconds: last.end, in: scope)
                let item: Entry = (row.turn, anchor, nil)
                selected.append((displayed(item, text: run.map(\.text).joined(separator: " ")), anchor, nil))
                run.removeAll(keepingCapacity: true)
            }
            for word in words {
                let anchor = try samples(startSeconds: word.start, endSeconds: word.end, in: scope)
                let r = range(anchor)
                if locks.contains(where: { $0.overlaps(r) }) {
                    try finishRun()
                    if !locks.contains(where: { $0.lowerBound <= r.lowerBound && r.upperBound <= $0.upperBound }) {
                        pending.append(.init(text: word.text, source: anchor, recordingLevel: false))
                    }
                } else {
                    // A silent gap between two words may itself contain a locked turn.
                    if let prior = run.last {
                        let previous = try samples(startSeconds: prior.start, endSeconds: prior.end, in: scope)
                        let gapStart = previous.startSample + previous.sampleCount
                        if gapStart < r.lowerBound, locks.contains(where: { $0.overlaps(gapStart..<r.lowerBound) }) { try finishRun() }
                    }
                    run.append(word)
                }
            }
            try finishRun()
        }
        var originalCandidates: [Entry] = []
        for edit in active {
            guard let original = origins[edit.originJobID], original.captureTrack == enhancement.captureTrack,
                  original.sourceIdentity.recordingGeneration == scope.recordingGeneration,
                  original.sourceIdentity.continuityID == scope.continuityID,
                  original.sourceIdentity.sampleRate == scope.sampleRate else { throw CompanionError.staleEvidence }
            let baseline = try entries(original)
            let editRange = range(edit.samples)
            // A neighbouring 5 s overlap may contain only part of the edited turn.
            // Its complete turn remains visible in the recording which encloses it.
            if range(scope).lowerBound <= editRange.lowerBound, editRange.upperBound <= range(scope).upperBound {
                guard let anchor = try matchingTurn(in: original, range: edit.samples), let text = edit.text else {
                    throw CompanionError.staleEvidence
                }
                selected.append((displayed((anchor, edit.samples, nil), text: text), edit.samples, edit.revision))
            }
            originalCandidates += baseline.filter { candidate in
                let r = range(candidate.samples)
                return r.lowerBound >= range(scope).lowerBound && r.upperBound <= range(scope).upperBound &&
                    !crossesLock(candidate) && (current.isEmpty || crossing.contains { range($0.samples).overlaps(r) })
            }
        }
        for candidate in originalCandidates {
            guard !selected.contains(where: { range($0.samples).overlaps(range(candidate.samples)) }) else { continue }
            selected.append(candidate)
        }
        guard selected.count <= 4096 else { throw CompanionError.capacityExceeded }
        selected.sort { ($0.samples.startSample, $0.turn.speakerID) < ($1.samples.startSample, $1.turn.speakerID) }
        let turns = selected.map { displayed($0, text: $0.turn.text) }
        let output = CompanionSpeakerEnrichment(sourceIdentity: scope, firstPassSHA256: enhancement.firstPassSHA256,
            enhancedText: turns.map(\.text).joined(separator: " "), turns: turns,
            automaticNamesCalibrated: enhancement.automaticNamesCalibrated, modelFingerprint: enhancement.modelFingerprint,
            source: enhancement.captureTrack)
        var revisions: [Int: UUID] = [:], anchored: [Int: LiveAudioSampleIdentity] = [:]
        for (i, row) in selected.enumerated() { revisions[i] = row.revision; anchored[i] = row.samples }
        return .init(output, snapshot: snapshot, revisions: revisions, samples: anchored, originJobIDs: Set(active.map(\.originJobID)), pending: pending)
    }
}
