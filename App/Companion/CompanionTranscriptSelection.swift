import Foundation
import Processing
import Shared

/// The worker can propose a reading. Only the recorder can decide whether it
/// improves the exact words currently backed by the recording. Compare the
/// immutable hypotheses first. The catalogue applies user edits independently.
enum CompanionTranscriptSelection {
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
        let previous = prior?.enhancedText ?? saved
        if TranscriptRevisionQuality.sameWords(saved, text) &&
            (previous == saved || TranscriptRevisionQuality.sameWords(previous, text)) { return true }
        // An uncovered fragment carries the *whole* original batch text. No
        // wall-clock or character-count approximation may assign part of that
        // text to this fragment.
        if !saved.isEmpty, let original = request.firstPassSourceIdentity,
           original != request.sourceIdentity { return false }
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
