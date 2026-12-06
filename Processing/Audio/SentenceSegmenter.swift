import Foundation
import Shared

/// Segments transcription words into sentences for timeline playback
/// Owner: PROCESSING agent (Audio subdirectory)
public struct SentenceSegmenter {

    /// Represents a segmented sentence with timing information
    public struct Sentence {
        public let text: String
        public let startTime: Double      // Relative to chunk start (seconds)
        public let endTime: Double        // Relative to chunk start (seconds)
        public let words: [TranscriptionWord]
        public let confidence: Double?

        public init(text: String, startTime: Double, endTime: Double, words: [TranscriptionWord], confidence: Double?) {
            self.text = text
            self.startTime = startTime
            self.endTime = endTime
            self.words = words
            self.confidence = confidence
        }
    }

    /// Segment words into sentences based on punctuation and pauses
    /// - Parameters:
    ///   - words: Array of transcription words with timestamps
    ///   - fullText: Complete transcription text (for validation and fallback)
    /// - Returns: Array of sentences with timing information
    public static func segment(
        words: [TranscriptionWord],
        fullText: String,
        fallbackDuration: TimeInterval? = nil,
        wordTimingCoverage: TranscriptionWordTimingCoverage = .complete
    ) -> [Sentence] {
        guard hasCompleteTiming(words, text: fullText, coverage: wordTimingCoverage, duration: fallbackDuration) else {
            let text = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let duration = fallbackDuration, duration.isFinite, duration > 0 else { return [] }
            return [Sentence(text: text, startTime: 0, endTime: duration, words: [], confidence: nil)]
        }

        var sentences: [Sentence] = []
        var currentWords: [TranscriptionWord] = []
        var currentText = ""

        for (index, word) in words.enumerated() {
            currentWords.append(word)
            currentText += (currentText.isEmpty ? "" : " ") + word.word

            // Check if this word ends a sentence (primary method)
            let endsWithPunctuation = hasSentenceTerminator(word.word)

            // Check for very long pause (>1.5s) to next word — only real sentence breaks, not natural mid-thought pauses
            let hasLongPause: Bool
            if index < words.count - 1 {
                let nextWord = words[index + 1]
                hasLongPause = (nextWord.start - word.end) > 1.5
            } else {
                hasLongPause = false
            }

            // Hard safety limit only — force break if a single run gets absurdly long (~60 words)
            let tooManyWords = currentWords.count >= 60

            // Check if this is the last word
            let isLastWord = index == words.count - 1

            // Minimum word count — don't emit fragments shorter than 4 words unless forced
            let minWordsReached = currentWords.count >= 4

            // End sentence if any condition is met — but require minWords unless we've hit a hard limit
            let shouldEnd = (endsWithPunctuation && minWordsReached) ||
                            (hasLongPause && minWordsReached) ||
                            tooManyWords ||
                            isLastWord
            if shouldEnd {
                let probabilities = currentWords.compactMap(\.confidence).filter { (0...1).contains($0) }
                let confidence = probabilities.isEmpty ? nil : probabilities.reduce(0, +) / Double(probabilities.count)
                sentences.append(Sentence(
                    text: currentText.trimmingCharacters(in: .whitespaces),
                    startTime: currentWords.first!.start,
                    endTime: currentWords.last!.end,
                    words: currentWords,
                    confidence: confidence
                ))

                currentWords = []
                currentText = ""
            }
        }

        return sentences
    }

    /// A history row can use lexical intervals only when they cover the entire
    /// hypothesis and belong to the supplied recording. Some providers time just
    /// part of a hypothesis or return multiple words in one supported native span.
    static func hasCompleteTiming(_ words: [TranscriptionWord], text: String,
                                  coverage: TranscriptionWordTimingCoverage, duration: TimeInterval?) -> Bool {
        guard coverage == .complete, !words.isEmpty else { return false }
        if let duration, !duration.isFinite || duration <= 0 { return false }
        var previousEnd = 0.0
        for word in words {
            guard word.start.isFinite, word.end.isFinite, word.start >= previousEnd,
                  word.end > word.start, duration.map({ word.end <= $0 }) ?? true else { return false }
            previousEnd = word.end
        }
        return TranscriptionWordTimingCoverage.comparing(text, with: words) == .complete
    }

    /// Check if a word ends with sentence-terminating punctuation
    private static func hasSentenceTerminator(_ word: String) -> Bool {
        return word.hasSuffix(".") ||
               word.hasSuffix("?") ||
               word.hasSuffix("!") ||
               word.hasSuffix(":") ||
               word.hasSuffix(";") ||
               word.hasSuffix(".\u{201D}") ||  // period + closing quote
               word.hasSuffix("?\u{201D}") ||  // question mark + closing quote
               word.hasSuffix("!\u{201D}")     // exclamation + closing quote
    }
}
