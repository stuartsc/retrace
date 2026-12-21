import Foundation

/// A comparison of two readings of the same recording, never an accuracy estimate.
/// Retains counts only. The words, prompt, media identifiers and hashes never enter diagnostics.
public struct TranscriptRevisionQuality: Sendable {
    public enum Stage: String, Sendable { case preview, firstPass, quality, context }
    private enum Reason: String, Sendable {
        case initial, equivalent, extensionAccepted, correction
        case bounds, empty, flagged, confidence, repetition, protectedTerm, loss, unsupported, masking
    }
    public let accept: Bool
    public let measurement: String
    public var diagnostic: String { "\(measurement) gate=\(accept ? "eligible" : "keep")" }

    private static let critical: Set<String> = [
        "yes", "no", "not", "without", "never", "neither", "nor", "none", "nothing", "cannot",
        "dont", "doesnt", "didnt", "cant", "couldnt", "wont", "wouldnt", "shouldnt", "isnt", "arent",
        "wasnt", "werent", "hasnt", "havent", "hadnt", "mustnt", "unless", "except", "only",
        "approve", "approved", "disapprove", "disapproved", "decline", "declined", "accept", "reject",
        "send", "cancel", "delete", "allow", "deny", "refuse", "refused", "avoid", "prevent", "stop", "increase", "decrease", "before", "after",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
        "million", "billion", "trillion", "plus", "minus", "percent", "dollars", "cents", "am", "pm",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "today", "tomorrow",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december"
    ]

    private struct Token {
        let value: String
        let protected: Bool
    }

    /// Keep internal punctuation in numbers, identifiers and contractions. Sentence punctuation
    /// and case are not an improvement. Treat a capital inside a sentence as a possible name.
    private static func tokens(_ text: String) -> [Token] {
        let chars = Array(text.replacingOccurrences(of: "’", with: "'"))
        var result = [Token]()
        var i = 0
        let marks = "$£€¥%+"
        while i < chars.count {
            let c = chars[i]
            if marks.contains(c) || (c == "-" && i + 1 < chars.count && chars[i + 1].isNumber) {
                result.append(Token(value: String(c), protected: true))
                i += 1
                continue
            }
            guard c.isLetter || c.isNumber else { i += 1; continue }
            let start = i
            i += 1
            while i < chars.count {
                let char = chars[i]
                if char.isLetter || char.isNumber { i += 1; continue }
                guard i + 1 < chars.count else { break }
                let next = chars[i + 1]
                if (char == "'" && next.isLetter) ||
                    (".:_@/".contains(char) && (next.isLetter || next.isNumber)) ||
                    (",-".contains(char) && chars[i - 1].isNumber && next.isNumber) {
                    i += 1
                } else { break }
            }
            let word = String(chars[start..<i]).lowercased()
            let isName = c.isUppercase && i - start > 1 &&
                (!result.isEmpty || chars[(start+1)..<i].contains(where: { $0.isUppercase }))
            result.append(Token(value: word, protected: isName || critical.contains(word) ||
                word.hasSuffix("n't") || word.contains { $0.isNumber || "._@/:".contains($0) }))
        }
        return result
    }

    private static func alignment(_ old: [Token], _ new: [Token]) -> [(Int, Int)] {
        let stride = new.count + 1
        var lengths = [Int](repeating: 0, count: (old.count + 1) * stride)
        for i in old.indices.reversed() {
            for j in new.indices.reversed() {
                let k = i * stride + j
                lengths[k] = old[i].value == new[j].value
                    ? lengths[k + stride + 1] + 1 : max(lengths[k + stride], lengths[k + 1])
            }
        }
        var pairs = [(Int, Int)]()
        var i = 0, j = 0
        while i < old.count && j < new.count {
            if old[i].value == new[j].value {
                pairs.append((i, j)); i += 1; j += 1
            } else if lengths[(i + 1) * stride + j] > lengths[i * stride + j + 1] {
                i += 1
            } else { j += 1 }
        }
        return pairs
    }

    /// A new repeated phrase in a rewrite needs better evidence. Do not remove a
    /// repetition already present in the source or infer silence from a rejection.
    private static func repeats(_ words: [Token]) -> Int {
        guard words.count >= 4 else { return 0 }
        var repeats = 0
        for size in 1...min(10, words.count / 2) {
            for start in 0...(words.count - size * 2) {
                if size == 1 && (start + 2 >= words.count || words[start].value != words[start+2].value) { continue }
                if (0..<size).allSatisfy({ words[start+$0].value == words[start+size+$0].value }) { repeats += 1 }
            }
        }
        return repeats
    }

    public static func evaluate(stage: Stage, saved: String, candidate: String,
                                confidence: Double?, candidateIsClean: Bool,
                                wordEvidence: [(String, Double?)] = []) -> Self {
        var oldCount = 0, newCount = 0, matched = 0
        let score = confidence.flatMap { (0...1).contains($0) ? Int(($0 * 100).rounded()) : nil }
        func verdict(_ accept: Bool, _ reason: Reason) -> Self {
            let coverage = oldCount == 0 ? "na" : String(matched * 100 / oldCount)
            let event = "stage=\(stage.rawValue) reason=\(reason.rawValue)" +
                " before=\(oldCount) after=\(newCount) matched=\(matched) coveragePct=\(coverage)" +
                " modelConfidencePct=\(score.map(String.init) ?? "na")"
            return Self(accept: accept, measurement: event)
        }
        guard saved.utf8.count <= 4096, candidate.utf8.count <= 4096 else { return verdict(false, .bounds) }
        let old = tokens(saved), new = tokens(candidate)
        oldCount = old.count
        newCount = new.count
        guard oldCount <= 256, newCount <= 256 else { return verdict(false, .bounds) }
        let pairs = alignment(old, new)
        matched = pairs.count
        guard newCount > 0 else { return verdict(false, .empty) }
        guard candidateIsClean else { return verdict(false, .flagged) }
        guard !old.isEmpty else { return verdict(true, .initial) }
        if candidate.contains("*") && !saved.contains("*") { return verdict(false, .masking) }
        if matched == oldCount && matched == newCount { return verdict(true, .equivalent) }
        if let confidence, !confidence.isFinite || confidence > 1 || confidence < 0.65 {
            return verdict(false, .confidence)
        }
        guard newCount >= oldCount, let first = pairs.first, let last = pairs.last else { return verdict(false, .loss) }
        guard repeats(new) <= repeats(old) else { return verdict(false, .repetition) }

        // A partial preview can sit inside a longer recording. Compare only the common
        // span for extra identifiers, but never treat a prepended negation as harmless.
        let excerpt = stage == .firstPass || stage == .preview
        let unchanged = Set(pairs.map { $0.1 })
        let addedCritical = new.indices.filter { new[$0].protected && !unchanged.contains($0) }
        let retained = Set(pairs.map { $0.0 })
        if old.indices.contains(where: { old[$0].protected && !retained.contains($0) }) {
            return verdict(false, .protectedTerm)
        }
        for index in addedCritical {
            guard excerpt, index > last.1 || index < first.1 else { return verdict(false, .protectedTerm) }
            if index < first.1, first.1 - index <= 2,
               critical.contains(new[index].value) || new[index].value.hasSuffix("n't") {
                return verdict(false, .protectedTerm)
            }
        }
        guard first.0 == 0, last.0 == oldCount - 1 else { return verdict(false, .loss) }
        // An unanchored rewrite or an omission followed by unrelated additions cannot
        // win on length or on a high whole-file confidence alone.
        // A strong whole-file score cannot excuse a weak changed word. Match
        // the recogniser's lexical scores to the actual words being published.
        // Partial timing alone never asserts a seek position.
        func supportedChange() -> Bool {
            guard !excerpt, let confidence, confidence >= 0.80,
                  wordEvidence.count <= 512, !wordEvidence.isEmpty else { return false }
            var index = 0, bytes = 0
            for (raw, score) in wordEvidence {
                bytes += raw.utf8.count
                guard bytes <= 8_192 else { return false }
                for token in tokens(raw) {
                    guard index < new.count, token.value == new[index].value else { return false }
                    if !unchanged.contains(index) {
                        guard let score, (0.80...1).contains(score) else { return false }
                    }
                    index += 1
                }
            }
            return index == new.count
        }

        var substitutions = 0
        for (a, b) in zip(pairs, pairs.dropFirst()) {
            let removed = b.0 - a.0 - 1, inserted = b.1 - a.1 - 1
            if removed > 0 {
                guard removed == 1, inserted == 1 else { return verdict(false, .loss) }
                substitutions += 1
            } else if inserted > 0 && (excerpt || inserted > 1) { return verdict(false, .unsupported) }
        }
        if substitutions > 0 {
            guard !excerpt, substitutions == 1, oldCount >= 8, matched * 8 >= oldCount * 7,
                  newCount == oldCount, supportedChange() else { return verdict(false, .unsupported) }
            return verdict(true, .correction)
        }
        guard matched == oldCount else { return verdict(false, .loss) }
        if !excerpt && (oldCount < 3 || newCount - oldCount != 1 || !supportedChange()) {
            return verdict(false, .unsupported)
        }
        if excerpt && oldCount < 3 && newCount > oldCount + 2 {
            guard oldCount == 2, first.1 == 0 else { return verdict(false, .unsupported) }
        }
        return verdict(true, .extensionAccepted)
    }
}
