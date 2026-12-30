import Foundation
import Shared

/// Identifies saved preview words that an independent reading can corroborate
/// as spelling hints. The caller owns media, decode provenance and revocation.
enum CheckedContextWords {
    private static let sampleRate = 16_000.0
    private static let maximumFrames: Int64 = 248_000 // 15.5 seconds at 16 kHz
    private static let maximumWords = 256
    private static let maximumBytes = 4_096
    private static let maximumRunWords = 12
    private static let maximumRuns = 8

    private static let protected: Set<String> = [
        "no", "not", "never", "neither", "nor", "none", "nothing", "without", "cannot", "unless", "except",
        "nobody", "nowhere", "nope", "nay", "hardly", "barely", "scarcely", "rarely", "seldom", "only",
        "aint", "arent", "cant", "couldnt", "didnt", "doesnt", "dont", "hadnt", "hasnt", "havent", "isnt",
        "mightnt", "mustnt", "neednt", "shant", "shouldnt", "wasnt", "werent", "wont", "wouldnt",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty",
        "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million",
        "billion", "trillion", "quadrillion", "nought", "nil", "first", "second", "third", "fourth", "fifth",
        "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth",
        "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth", "twentieth", "thirtieth", "fortieth",
        "fiftieth", "sixtieth", "seventieth", "eightieth", "ninetieth", "hundredth", "thousandth", "millionth",
        "billionth", "trillionth", "quadrillionth", "half", "halves", "quarter", "dozen", "once", "twice",
        "double", "triple", "plus", "minus", "percent", "point", "decimal", "oh"
    ]

    private static let anchorStopWords: Set<String> = [
        "about", "after", "again", "before", "could", "should", "their", "there", "these", "those", "through",
        "where", "which", "while", "would"
    ]
    private static let edgeMarks = CharacterSet.punctuationCharacters.union(.symbols)

    private struct Match: Hashable {
        let saved: Range<Int>
        let full: Range<Int>
    }

    static func runs(saved: String, windows: [Range<Int64>], reading: DetailedTranscriptionResult,
                     frameCount: Int64) -> [Range<Int>] {
        guard (1...maximumFrames).contains(frameCount), reading.whisperArchitecture == .largeV3Turbo,
              reading.language == "en", (3...maximumWords).contains(windows.count),
              let old = fields(in: saved), old.count == windows.count, let full = fields(in: reading.text)
        else { return [] }
        let duration = Double(frameCount) / sampleRate
        guard reading.duration == nil || reading.duration == duration,
              let locations = timedLocations(in: full, reading: reading, duration: duration) else { return [] }

        var previous: Range<Int64>?
        for window in windows {
            guard !window.isEmpty, 0 <= window.lowerBound, window.upperBound <= frameCount else { return [] }
            if let previous, previous != window, previous.upperBound > window.lowerBound { return [] }
            previous = window
        }

        // Ignore outer punctuation and case when looking for competing
        // occurrences. This key can only disqualify a match, never make one.
        let oldKeys = old.map(ambiguityKey)
        let fullKeys = full.map(ambiguityKey)
        let oldOccurrences = Dictionary(grouping: old.indices, by: { oldKeys[$0] })
        let fullOccurrences = Dictionary(grouping: full.indices, by: { fullKeys[$0] })
        let eligible = old.map(isEligible)
        let ordinary = old.indices.map { eligible[$0] && old[$0] == oldKeys[$0] && old[$0].utf8.count >= 2 }

        func supported(_ savedIndex: Int, _ fullIndex: Int, in fragment: Range<Int64>) -> Bool {
            guard old.indices.contains(savedIndex), full.indices.contains(fullIndex), eligible[savedIndex],
                  windows[savedIndex] == fragment, old[savedIndex].utf8.elementsEqual(full[fullIndex].utf8),
                  let word = locations[fullIndex], let score = word.confidence, (0.85...1).contains(score)
            else { return false }
            return Double(fragment.lowerBound) / sampleRate <= word.start &&
                word.end <= Double(fragment.upperBound) / sampleRate
        }

        var matches: [Match: Set<Int>] = [:]
        for index in old.indices where ordinary[index] {
            let key = oldKeys[index]
            guard key.utf8.count >= 5, !anchorStopWords.contains(key), oldOccurrences[key]?.count == 1,
                  let occurrences = fullOccurrences[key], occurrences.count == 1, let position = occurrences.first,
                  supported(index, position, in: windows[index]) else { continue }

            let fragment = windows[index]
            let offset = position - index
            var lower = index
            var upper = index + 1
            while supported(lower - 1, lower - 1 + offset, in: fragment) { lower -= 1 }
            while supported(upper, upper + offset, in: fragment) { upper += 1 }
            let match = Match(saved: lower..<upper, full: (lower + offset)..<(upper + offset))
            matches[match, default: []].insert(index)
        }

        var result: [Range<Int>] = []
        var savedEnd = 0
        var fullEnd = 0
        for (match, anchors) in matches.sorted(by: { $0.key.saved.lowerBound < $1.key.saved.lowerBound }) {
            guard savedEnd <= match.saved.lowerBound, fullEnd <= match.full.lowerBound else { return [] }
            savedEnd = match.saved.upperBound
            fullEnd = match.full.upperBound

            // Keep the entire supported phrase when it fits. A longer
            // phrase supplies its first bounded stretch that still has an anchor.
            guard result.count < maximumRuns else { continue }
            for start in match.saved {
                let range = start..<min(start + maximumRunWords, match.saved.upperBound)
                let ordinaryWords = Set(range.filter { ordinary[$0] }.map { oldKeys[$0] })
                if anchors.contains(where: range.contains), ordinaryWords.count >= 3 {
                    result.append(range)
                    break
                }
            }
        }
        return result
    }

    private static func fields(in text: String) -> [Substring]? {
        guard text.utf8.prefix(maximumBytes + 1).count <= maximumBytes else { return nil }
        let parts = text.split(maxSplits: maximumWords, whereSeparator: \.isWhitespace)
        return (3...maximumWords).contains(parts.count) ? parts : nil
    }

    private static func ambiguityKey(_ field: Substring) -> String {
        field.trimmingCharacters(in: edgeMarks).lowercased()
    }

    private static func isEligible(_ field: Substring) -> Bool {
        guard (1...48).contains(field.utf8.count),
              field.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return false }
        let lower = field.lowercased()
        guard !protected.contains(lower), lower.last != "s" || !protected.contains(String(lower.dropLast())) else { return false }
        // With only letters, an upper-case Roman numeral is still a number.
        return !field.allSatisfy { "IVXLCDM".contains($0) }
    }

    private static func timedLocations(in full: [Substring], reading: DetailedTranscriptionResult,
                                       duration: Double) -> [TranscriptionWord?]? {
        guard reading.wordTimingCoverage != .unavailable, (3...full.count).contains(reading.words.count),
              reading.wordTimingCoverage != .complete || full.count == reading.words.count else { return nil }

        var labels: [Substring] = []
        var previousEnd = 0.0
        for word in reading.words {
            guard word.word.utf8.prefix(129).count <= 128,
                  previousEnd <= word.start, word.start < word.end, word.end <= duration else { return nil }
            let parts = word.word.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 1, let label = parts.first else { return nil }
            labels.append(label)
            previousEnd = word.end
        }

        // The leftmost and rightmost legal alignments bound every ordered
        // placement. A timed field that moves between them is ambiguous.
        var earliest: [Int] = []
        var position = 0
        for label in labels {
            while position < full.count, !full[position].utf8.elementsEqual(label.utf8) { position += 1 }
            guard position < full.count else { return nil }
            earliest.append(position)
            position += 1
        }

        var locations = [TranscriptionWord?](repeating: nil, count: full.count)
        position = full.count - 1
        for index in labels.indices.reversed() {
            while position >= 0, !full[position].utf8.elementsEqual(labels[index].utf8) { position -= 1 }
            guard position >= 0 else { return nil }
            if earliest[index] == position { locations[position] = reading.words[index] }
            position -= 1
        }
        return locations
    }
}
