import Foundation
import Processing
import Shared

/// The worker can propose a reading. Only the recorder can decide whether it
/// improves the exact words currently backed by the recording. Compare the
/// immutable hypotheses first. The catalogue applies user edits independently.
enum CompanionTranscriptSelection {
    /// A correction is authoritative only for its own sample range. An
    /// unedited neighbour can join it if the saved text independently
    /// supports that entire turn. Do not guess a boundary inside a sentence.
    static func admitsCorrection(_ edit: TranscriptWordingProjection, replacing raw: CompanionSpeakerEnrichment,
                                 for source: CompanionSpeakerRequest, after prior: CompanionSpeakerEnrichment?) -> Bool {
        let scope = source.sourceIdentity
        let turns = edit.enhancement.turns
        guard edit.pending.isEmpty, !edit.revisions.isEmpty, turns.count == raw.turns.count,
              (source.firstPassSourceIdentity ?? scope) == scope, raw.sourceIdentity == scope,
              raw.captureTrack == source.captureTrack, edit.enhancement.sourceIdentity == scope,
              edit.enhancement.captureTrack == source.captureTrack,
              edit.revisions.keys.allSatisfy({ turns.indices.contains($0) }) else { return false }
        for (i, turn) in raw.turns.enumerated() {
            guard let expected = try? TranscriptWordingProjection.samples(of: turn, in: scope),
                  edit.samples[i] == expected else { return false }
            if edit.revisions[i] == nil {
                guard turns[i].text == turn.text else { return false }
            }
        }
        if edit.revisions.count == turns.count { return true }
        func agreesOutsideLocks(_ text: String) -> Bool {
            guard !text.isEmpty, text.utf8.count <= 4_096, turns.count <= 256 else { return false }
            if TranscriptRevisionQuality.sameWords(text, edit.enhancement.enhancedText) { return true }
            var sentences = [String]()
            text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .bySentences) { part, _, _, stop in
                if let part { sentences.append(part) }
                if sentences.count > turns.count { stop = true }
            }
            guard sentences.count == turns.count,
                  TranscriptRevisionQuality.sameWords(text, sentences.joined(separator: " ")) else { return false }
            return turns.indices.allSatisfy { i in
                edit.revisions[i] != nil || TranscriptRevisionQuality.sameWords(sentences[i], turns[i].text)
            }
        }
        return agreesOutsideLocks(source.firstPassText) &&
            (prior.map { agreesOutsideLocks($0.enhancedText) } ?? true)
    }

    static func admits(_ candidate: CompanionSpeakerEnrichment, for request: CompanionSpeakerRequest,
                       after prior: CompanionSpeakerEnrichment? = nil) -> Bool {
        guard candidate.captureTrack == request.captureTrack,
              candidate.sourceIdentity == request.sourceIdentity else { return false }
        let text = candidate.enhancedText
        let turns = candidate.turns
        let saved = request.firstPassText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }

        // Live renders individual turns while other consumers can use the
        // aggregate. Neither is evidence for a different set of words.
        if !turns.isEmpty {
            let spoken = turns.map(\.text).joined(separator: " ")
            guard TranscriptRevisionQuality.sameWords(text, spoken) else { return false }
        }
        // An uncovered fragment carries the *whole* original batch text. No
        // wall-clock or character-count approximation may assign part of that
        // text to this fragment.
        if !saved.isEmpty, let original = request.firstPassSourceIdentity,
           original != request.sourceIdentity { return false }
        let previous = prior?.enhancedText ?? saved
        if TranscriptRevisionQuality.sameWords(saved, text) &&
            (previous == saved || TranscriptRevisionQuality.sameWords(previous, text)) { return true }
        let doubts: Set<CompanionReviewReason> = [.lowConfidence, .overlap, .unplaced, .blank]
        guard doubts.isDisjoint(with: candidate.reviewReasons ?? []),
              !turns.contains(where: { $0.speakerStatus == .overlap }) else { return false }
        // Use the weakest aligned recognition score, never voice similarity
        // or a model-size assumption. Missing timings cannot support a rewrite.
        var evidence: [(String, Double?)] = []
        for turn in turns {
            guard let words = turn.words, !words.isEmpty, words.count <= 512 - evidence.count else {
                evidence.removeAll()
                break
            }
            evidence.append(contentsOf: words.map { ($0.text, $0.asrProbability) })
        }
        let scores = evidence.compactMap { $0.1 }
        let confidence = scores.count == evidence.count ? scores.min() : nil
        func improves(_ baseline: String) -> Bool {
            TranscriptRevisionQuality.evaluate(stage: prior == nil ? .quality : .context,
                saved: baseline, candidate: text, confidence: confidence,
                candidateIsClean: true, wordEvidence: evidence).accept
        }
        return improves(saved) && (previous == saved || improves(previous))
    }

}
