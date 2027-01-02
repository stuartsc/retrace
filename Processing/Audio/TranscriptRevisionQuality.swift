import Foundation
import NaturalLanguage
import Shared

/// A comparison of two readings of the same recording, never an accuracy estimate.
/// Retains counts only. The words, prompt, media identifiers and hashes never enter diagnostics.
public struct TranscriptRevisionQuality: Sendable {
    public enum Stage: String, Sendable { case preview, firstPass, quality, context }
    private enum Reason: String, Sendable {
        case initial, equivalent, extensionAccepted, correction, corroboratedCorrection, corroboratedExtension, corroboratedTiming
        case bounds, empty, flagged, confidence, repetition, protectedTerm, loss, unsupported, masking, localSpelling, linkedOpening, sharedAudio
    }
    public let accept: Bool
    /// A clean full read can still drop speech or change a protected word.
    /// Keep this decision typed and separate from the diagnostic string.
    let requiresIndependentReading: Bool
    // Keep the chosen token positions. A second greedy alignment could
    // match a repeated opening word in a neighbour instead of this excerpt.
    private let retainedSpan: Range<Int>?
    public let measurement: String
    public var diagnostic: String { "\(measurement) gate=\(accept ? "eligible" : "keep")" }

    // Preserve the existing stricter rules for dates and future commitments.
    // Previously unguarded "yesterday" and "tonight" may still be recovered
    // at the outside of a partial, but never substituted inside it.
    private static let recoverableDays: Set<String> = ["yesterday", "tonight"]
    private static let relativeDays = recoverableDays.union(["today", "tomorrow"])
    private static let weekdays: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"
    ]
    private static let critical: Set<String> = Set([
        "yes", "no", "not", "without", "never", "neither", "nor", "none", "nothing", "cannot", "unable",
        "dont", "doesnt", "didnt", "cant", "couldnt", "wont", "wouldnt", "shouldnt", "isnt", "arent",
        "wasnt", "werent", "hasnt", "havent", "hadnt", "mustnt", "unless", "except", "only",
        "aint", "neednt", "mightnt", "shant", "hardly", "barely", "scarcely", "rarely", "seldom", "nope",
        "all", "any", "both", "each", "either", "every", "or",
        "half", "halves", "quarter", "quarters", "dozen", "dozens", "once", "twice",
        "approve", "approved", "disapprove", "disapproved", "decline", "declined", "accept", "reject",
        "send", "cancel", "delete", "allow", "deny", "refuse", "refused", "avoid", "prevent", "stop", "increase", "decrease", "before", "after",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven",
        "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
        "million", "billion", "trillion", "plus", "minus", "percent", "dollars", "cents", "am", "pm",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december", "today", "tomorrow"
    ]).union(weekdays)

    private static let modalVerbs: Set<String> = [
        "can", "could", "may", "might", "must", "shall", "should", "will", "would"
    ]

    // These words can also receive content-word tags. Keep common function
    // words, quantifiers and currency units out of the narrow exception.
    private static let corroborationProtectedWords: Set<String> = [
        "about", "above", "across", "along", "among", "around", "atop", "behind", "below", "beside", "beyond",
        "but", "down", "inside", "like", "near", "next", "off", "onto", "out", "outside", "over", "past",
        "round", "since", "through", "under", "until", "upon", "up", "via", "well",
        "and", "for", "from", "into", "than", "that", "the", "then", "this", "with", "within",
        "even", "ever", "how", "just", "quite", "still", "too", "very", "when", "where", "yet",
        "double", "enough", "few", "fewer", "least", "less", "many", "more", "most", "much", "several", "some", "triple",
        "cent", "dollar", "euro", "euros", "franc", "francs", "pence", "peso", "pesos", "pound", "pounds",
        "rupee", "rupees", "yen"
    ]

    private struct Token {
        let value: String
        let caseSensitiveSpelling: String?
        let protected: Bool
        let sentenceInitialCapital: Int?
        let terminal: Character?
    }

    /// Keep internal punctuation in numbers, identifiers and contractions. Sentence punctuation
    /// and case are not an improvement. Capitalisation alone at a sentence boundary is normal.
    private static func tokens(_ text: String) -> [Token] {
        let chars = Array(text)
        var result = [Token]()
        var i = 0
        var sentenceStart = true
        let marks = "$£€¥%+±"
        let numericDashes = "-−–"
        let titles: Set<String> = ["mr", "mrs", "ms", "miss", "dr", "prof", "st"]
        func startsWithDecimalPoint(at index: Int) -> Bool {
            index + 1 < chars.count && chars[index] == "." && chars[index + 1].isNumber
        }
        // The recogniser may space out a time, a ratio or a decimal. Keep
        // its separator in the comparison even if no other words changed.
        func separatesDigits(at index: Int) -> Bool {
            guard ".,:/-−–".contains(chars[index]), result.last?.value.last?.isNumber == true else {
                return false
            }
            var next = index + 1
            while next < chars.count && chars[next].isWhitespace { next += 1 }
            return next < chars.count && chars[next].isNumber
        }
        while i < chars.count {
            let c = chars[i]
            let numericDash = numericDashes.contains(c) && i + 1 < chars.count &&
                (chars[i + 1].isNumber || startsWithDecimalPoint(at: i + 1))
            if marks.contains(c) || numericDash || separatesDigits(at: i) {
                result.append(Token(value: String(c), caseSensitiveSpelling: nil, protected: true,
                                    sentenceInitialCapital: nil, terminal: nil))
                i += 1
                continue
            }
            guard c.isLetter || c.isNumber || startsWithDecimalPoint(at: i) else {
                if ".!?。！？".contains(c), c != "." || result.last.map({ !titles.contains($0.value) }) == true {
                    sentenceStart = true
                }
                i += 1
                continue
            }
            let start = i
            i += 1
            while i < chars.count {
                let char = chars[i]
                if char.isLetter || char.isNumber { i += 1; continue }
                guard i + 1 < chars.count else { break }
                let next = chars[i + 1]
                if ("'’".contains(char) && next.isLetter) ||
                    (".:_@/".contains(char) && (next.isLetter || next.isNumber)) ||
                    (char == "," && chars[i - 1].isNumber && next.isNumber) ||
                    (char == "-" && (next.isNumber || (chars[i - 1].isNumber && next.isLetter))) ||
                    ("−–".contains(char) && chars[i - 1].isNumber && next.isNumber) {
                    i += 1
                } else { break }
            }
            let spelling = String(chars[start..<i]).replacingOccurrences(of: "’", with: "'")
            let word = spelling.lowercased()
            let possibleName = c.isUppercase && i - start > 1 && !sentenceStart
            let internalCapital = chars[(start + 1)..<i].contains(where: { $0.isUppercase })
            let protected = possibleName || internalCapital || critical.contains(word) ||
                isNegativeContraction(word) || word.contains { $0.isNumber || "._@/:".contains($0) }
            result.append(Token(value: word, caseSensitiveSpelling: internalCapital ? spelling : nil, protected: protected,
                sentenceInitialCapital: sentenceStart && c.isUppercase && i - start > 1 ? start : nil,
                terminal: i < chars.count && ".!?".contains(chars[i]) ? chars[i] : nil))
            sentenceStart = false
        }
        return result
    }

    /// Only punctuation next to ordinary words can be disregarded when
    /// averaging lexical evidence. An empty field or part of a number is
    /// not a free pass for an otherwise unscored change.
    static func isProsePunctuation(at index: Int, in words: [TranscriptionWord]) -> Bool {
        let field = words[index].word
        guard !field.isEmpty, field.utf8.count <= 12, field.allSatisfy({ ".,!?;:…".contains($0) }) else {
            return false
        }
        for neighbour in [index - 1, index + 1] where words.indices.contains(neighbour) {
            let adjacent = words[neighbour].word
            guard adjacent.utf8.count <= 256 else { return false }
            let parts = tokens(adjacent)
            guard parts.count == 1, !parts[0].protected else { return false }
        }
        return true
    }

    private static func isNegativeContraction(_ word: String) -> Bool {
        word.hasSuffix("n't") || word.hasSuffix("nʼt")
    }

    /// The turn and aggregate views of one hypothesis must carry the same
    /// words. Compare linearly before considering any change to a saved draft.
    public static func sameWords(_ left: String, _ right: String) -> Bool {
        guard left.utf8.count <= 4_096, right.utf8.count <= 4_096,
              left.contains("*") == right.contains("*") else { return false }
        let a = tokens(left)
        guard !a.isEmpty, a.count <= 256 else { return false }
        if left == right { return true }
        let b = tokens(right)
        return a.count == b.count && zip(a, b).allSatisfy {
            $0.value == $1.value && $0.caseSensitiveSpelling == $1.caseSensitiveSpelling
        }
    }

    /// Only the companion's validated dual-crop path may use this append rule.
    /// A published prefix must retain the exact saved spelling and punctuation.
    public static func admitsCompanionTail(saved: String, candidate: String,
                                           words: [CompanionTimedWord], prefixWordCount: Int) -> Bool {
        guard (4...32).contains(prefixWordCount), (7...64).contains(words.count) else { return false }
        let added = words.count - prefixWordCount
        guard (3...32).contains(added),
              saved.utf8.count <= 4096, candidate.utf8.count <= 4096,
              !candidate.contains("*"),
              candidate.utf8.elementsEqual(words.map(\.text).joined(separator: " ").utf8),
              saved.utf8.elementsEqual(words.prefix(prefixWordCount).map(\.text).joined(separator: " ").utf8) else {
            return false
        }
        let old = tokens(saved), new = tokens(candidate)
        guard old.count == prefixWordCount, new.count == words.count,
              words.indices.allSatisfy({ index in
                  let recognised = tokens(words[index].text)
                  return recognised.count == 1 &&
                      recognised[0].value == new[index].value &&
                      recognised[0].caseSensitiveSpelling == new[index].caseSensitiveSpelling
              }),
              !(1...added).contains(where: { start in
                  old.indices.allSatisfy { old[$0].value == new[start + $0].value }
              }),
              repetitions(new).allSatisfy({ $0.upperBound <= prefixWordCount }) else { return false }
        return unmatchedProtectedTerms(new, in: candidate, matched: Set(0..<prefixWordCount)).isEmpty
    }

    /// Only an unmatched title-cased opener needs lexical classification. Keep
    /// ambiguous nouns and unclassified words protected along with recognised names.
    private static func unmatchedProtectedTerms(_ words: [Token], in text: String,
                                                matched: Set<Int>, recoveringPrefix: Bool = false) -> [Int] {
        var tagger: NLTagger?
        return words.indices.filter { index in
            guard !matched.contains(index) else { return false }
            let word = words[index]
            if word.protected { return true }
            guard let offset = word.sentenceInitialCapital else { return false }
            if tagger == nil {
                tagger = NLTagger(tagSchemes: [.nameTypeOrLexicalClass])
                tagger?.string = text
            }
            let start = text.index(text.startIndex, offsetBy: offset)
            let tag = tagger?.tag(at: start, unit: .word, scheme: .nameTypeOrLexicalClass).0
            // A partial recording often starts after "Please check" or "The team".
            // Only the opening article or request is eligible. The complete
            // timed extension still needs its own confidence and uniqueness checks.
            if recoveringPrefix, index == 0 {
                if tag == .determiner && (word.value == "the" || word.value == "an") { return false }
                if tag == .interjection && word.value == "please" { return false }
            }
            return tag != .verb && tag != .adjective && tag != .adverb
        }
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

    /// Track adjacent repeated words and phrases so a revision cannot rewrite a
    /// deliberate repetition as a different word or separate its occurrences.
    private static func repetitions(_ words: [Token]) -> [Range<Int>] {
        guard words.count >= 2 else { return [] }
        var runs = [Range<Int>]()
        // Walk backwards for each possible phrase length. A streak lets us
        // detect lengthy repeats without comparing each overlapping span again.
        for size in 1...(words.count / 2) {
            var matchingWords = 0
            for start in (0..<(words.count - size)).reversed() {
                if words[start].value == words[start + size].value {
                    matchingWords += 1
                    if matchingWords >= size { runs.append(start..<(start + size * 2)) }
                } else {
                    matchingWords = 0
                }
            }
        }
        return runs
    }

    public static func evaluate(stage: Stage, saved: String, candidate: String,
                                confidence: Double?, candidateIsClean: Bool,
                                wordEvidence: [(String, Double?)] = []) -> Self {
        evaluate(stage: stage, saved: saved, candidate: candidate, confidence: confidence,
                 candidateIsClean: candidateIsClean, wordEvidence: wordEvidence, timing: .ordinary)
    }

    /// A recognised addition belongs to this excerpt only if it does not
    /// reuse a neighbour's speech. The two unshared ends are independent.
    /// Never cut a string on approximate wording or infer a word position
    /// from the enclosing decoder window.
    func checkingSharedAudio(_ edges: NeighbouringSpeech?,
                             stage: Stage, saved: String, candidate: String,
                             reading: DetailedTranscriptionResult, timed: Bool) -> Self {
        guard accept, let span = retainedSpan, let edges else { return self }
        let new = Self.tokens(candidate)
        let leading = span.lowerBound > 0 && !edges.opening.isEmpty
        let trailing = span.upperBound < new.count && !edges.ending.isEmpty
        func hold() -> Self {
            Self.measured(false, .sharedAudio, stage: stage, confidence: nil,
                          oldCount: Self.tokens(saved).count, newCount: new.count, matched: span.count)
        }
        guard timed, reading.wordTimingCoverage == .complete,
              TranscriptionWordTimingCoverage.comparing(candidate, with: reading.words) == .complete else {
            return leading || trailing ? hold() : self
        }
        guard edges.sampleRate > 0 else { return hold() }
        // A repeated phrase can occur entirely in the other recording. A
        // lexical suffix may still be at the *opening* of this file. Check
        // actual word placement regardless of which end was extended.
        let shared = edges.opening + edges.ending
        let rate = Double(edges.sampleRate)
        var hasLocalAnchor = false
        var index = 0
        var end = 0.0
        for word in reading.words {
            guard end <= word.start, word.start < word.end, word.end <= Double(edges.sampleCount) / rate,
                  let lower = Int64(exactly: floor(word.start * rate)),
                  let upper = Int64(exactly: ceil(word.end * rate)), lower < upper else { return hold() }
            end = word.end
            let range = lower..<upper
            for token in Self.tokens(word.word) {
                guard index < new.count, new[index].value == token.value else { return hold() }
                if span.contains(index) {
                    // Allow edge jitter elsewhere, but require one whole
                    // retained word clear of all neighbours. A seam between
                    // decoder windows cannot identify a new utterance.
                    if !hasLocalAnchor && !shared.contains(where: { $0.overlaps(range) }) {
                        hasLocalAnchor = true
                    }
                } else if shared.contains(where: { $0.overlaps(range) }) {
                    return hold()
                }
                index += 1
            }
        }
        return index == new.count && hasLocalAnchor ? self : hold()
    }

    /// The full recording starts before this continuation. Publishing an
    /// untimed replacement breaks the shared input link even if every word
    /// was retained. Hold equivalent and opening-only readings for the
    /// independent reader. A genuine new ending still uses the usual gate.
    static func holdLinkedOpening(saved: String, candidate: String, confidence: Double?) -> Self? {
        let old = tokens(saved), new = tokens(candidate)
        guard !old.isEmpty, new.suffix(old.count).elementsEqual(old, by: { $0.value == $1.value }) else { return nil }
        return measured(false, .linkedOpening, stage: .firstPass, confidence: confidence,
                        oldCount: old.count, newCount: new.count, matched: old.count)
    }

    /// A second reading of the same short excerpt is not evidence that the
    /// rest of the file was covered. A genuine extension must still pass
    /// the normal first-reading comparison, including the protected terms.
    static func evaluateExcerptRepair(saved: String, candidate: String,
                                      confidence: Double?, candidateIsClean: Bool) -> Self {
        evaluate(stage: .firstPass, saved: saved, candidate: candidate, confidence: confidence,
                 candidateIsClean: candidateIsClean, wordEvidence: [], timing: .untimedRepair)
    }

    /// Only for an unfinished input still competing for its first save. The
    /// caller verifies the same start sample, a longer range and both hashes.
    /// Never use this to revise an already published or edited transcript.
    public static func admitsSettlingEnd(draft: String, longer: String) -> Bool {
        guard draft.utf8.count <= 512, longer.utf8.count <= 512,
              !longer.contains("*") || draft.contains("*") else { return false }
        let old = tokens(draft), new = tokens(longer)
        guard !old.isEmpty, old.count <= new.count, new.count <= 32 else { return false }
        let shared = zip(old, new).prefix { earlier, later in
            earlier.value == later.value && earlier.caseSensitiveSpelling == later.caseSensitiveSpelling
        }.count
        // Every existing word is preserved. Exact input growth can include
        // deliberate repeats in the new samples.
        if shared == old.count { return true }

        // A cut through the last word can leave a single tentative token.
        // Only the trailing token after a long intact prefix may settle into
        // a longer phrase, with no change of name, amount, date or intent.
        func unprotected(_ t: Token) -> Bool {
            !t.protected && t.sentenceInitialCapital == nil && !relativeDays.contains(t.value) &&
                !modalVerbs.contains(t.value) && t.value.allSatisfy(\.isLetter)
        }
        guard shared >= 7, shared == old.count - 1,
              (3...7).contains(new.count - shared), let last = old.last,
              last.value.count >= 2, unprotected(last), !corroborationProtectedWords.contains(last.value),
              new.dropFirst(shared).allSatisfy(unprotected),
              !new.dropFirst(shared).contains(where: { $0.value == last.value }),
              repetitions(new).allSatisfy({ $0.upperBound <= shared }) else { return false }
        return true
    }

    private enum Timing { case ordinary, timedExcerpt, timedFullReading, unverifiedExcerpt, untimedRepair }

    private static func plainWords(_ text: String, count: Int) -> [Substring]? {
        let words = text.split(whereSeparator: \.isWhitespace).map { field in
            // A question and an assertion can carry different instructions.
            if let last = field.last, ".,".contains(last) { return field.dropLast() }
            return field
        }
        guard words.count == count, words.allSatisfy({ word in
            !word.isEmpty && word.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) }
        }) else { return nil }
        return words
    }

    /// Sentence punctuation and title case can differ between recognisers.
    /// Keep acronym and mixed-case spelling distinct. The actual saved text
    /// and proposed replacement still go through the full protection rules.
    static func agreementWords(_ full: String) -> String? {
        guard full.utf8.count <= 4096 else { return nil }
        let count = full.split(whereSeparator: \.isWhitespace).count
        guard (6...256).contains(count), let words = plainWords(full, count: count) else { return nil }
        return words.map { word in
            word.dropFirst().contains(where: \.isUppercase) ? String(word) : word.lowercased()
        }.joined(separator: " ")
    }

    /// One agreement field per original whitespace field. Keep apostrophes
    /// and case, apart from a pronoun capitalised at the start of a quotation.
    static func spellingAgreementWords(_ text: String) -> [String]? {
        spellingFields(text)?.map { spellingAgreementWord($0, in: text) }
    }

    struct InteriorWord {
        let index: Int
        let replacement: String
        let corrected: String
        let span: Range<Double>
    }

    /// A saved excerpt may have a different opening and ending from the
    /// full recording. Only the word bounded by the same five unchanged
    /// neighbours in the draft, the reading and its actual timed tokens is
    /// a candidate. Only the unprompted quality reading can supply a fourth
    /// left anchor for one withheld time. Small and context must each locate
    /// all the ordinary anchors, including the unchanged function word.
    static func interiorWord(saved: String, windows: [Range<Int64>],
                             reading: DetailedTranscriptionResult,
                             unpromptedQuality: Bool = false) -> InteriorWord? {
        guard reading.language == "en", let architecture = reading.whisperArchitecture,
              reading.wordTimingCoverage != .unavailable,
              let duration = reading.duration, duration.isFinite, duration > 0, duration <= 30,
              let old = spellingFields(saved, maximum: 64), windows.count == old.count,
              let full = spellingFields(reading.text, maximum: 64),
              (6...64).contains(reading.words.count),
              reading.words.allSatisfy({ $0.word.utf8.count <= 34 && !$0.word.contains(where: \.isWhitespace) })
        else { return nil }
        let timedText = reading.words.map(\.word).joined(separator: " ")
        guard let timed = spellingFields(timedText, maximum: 64), timed.count == reading.words.count else { return nil }
        let before = old.map { $0.lowercased() }
        let after = full.map { $0.lowercased() }
        guard !hasPromptLanguage(before), !hasPromptLanguage(after) else { return nil }
        let positioned = timed.map { $0.lowercased() }
        func centres(_ words: [String], near i: Int) -> [Int] {
            (3..<(words.count - 2)).filter { j in
                before[(i - 3)..<i].elementsEqual(words[(j - 3)..<j]) &&
                    before[(i + 1)...(i + 2)].elementsEqual(words[(j + 1)...(j + 2)])
            }
        }
        var pair: (Int, Int)?
        for i in 3..<(old.count - 2) where (6...24).contains(old[i].utf8.count) {
            let candidates = centres(after, near: i)
            // A difference across two sentences cannot supply a word
            // location. Discard it before deciding whether this location
            // is unique. Two plausible interior changes still fail closed.
            guard candidates.count == 1, let j = candidates.first, before[i] != after[j],
                  !saved[old[i - 3].endIndex..<old[i + 2].startIndex].contains("."),
                  !reading.text[full[j - 3].endIndex..<full[j + 2].startIndex].contains(".")
            else { continue }
            guard pair == nil else { return nil }
            pair = (i, j)
        }
        guard let (i, j) = pair, centres(before, near: i) == [i],
              !spellingProtected(old[i]), !spellingProtected(full[j]),
              before[i].utf8.count == after[j].utf8.count,
              !before.contains(after[j]), after.filter({ $0 == after[j] }).count == 1 else { return nil }
        // A second mention can satisfy five neighbours even when the original
        // occurrence has an intervening word. Account for every occurrence of
        // the old word. Only matching flank positions (e.g. a contrast that
        // repeats a noun) can unambiguously describe a different mention.
        func unmatchedOriginal(_ words: [String], centre: Int) -> Bool {
            words.indices.contains { position in
                words[position] == before[i] && !((centre - 3)...(centre + 2)).contains(position)
            }
        }
        guard !unmatchedOriginal(before, centre: i), !unmatchedOriginal(after, centre: j) else { return nil }
        let original = Array(before[i].utf8), replacement = Array(after[j].utf8)
        let differences = original.indices.filter { original[$0] != replacement[$0] }
        guard let first = differences.first, let last = differences.last, first >= 2,
              last < before[i].utf8.count - 2, last - first < 2,
              !repetitions(tokens(saved)).contains(where: { $0.contains(i) }),
              !repetitions(tokens(reading.text)).contains(where: { $0.contains(j) })
        else { return nil }
        let matches = centres(positioned, near: i)
        let index: Int, left: Int, right: Int
        if matches.count == 1, let centre = matches.first, timed[centre] == full[j] {
            index = centre
            left = 3
            right = 2
        } else {
            // Whisper can withhold a zero-duration token. Require its unique
            // place in the otherwise complete reading and five actual timed
            // neighbours in this same input. Never supply a missing time.
            guard matches.isEmpty, unpromptedQuality, architecture == .largeV3Turbo,
                  reading.wordTimingCoverage == .partial, timed.count + 1 == full.count,
                  i >= 4, j >= 4, before[i - 4] == after[j - 4],
                  !saved[old[i - 4].endIndex..<old[i - 3].startIndex].contains("."),
                  !reading.text[full[j - 4].endIndex..<full[j - 3].startIndex].contains("."),
                  ["a", "an", "the", "by", "in", "of", "at", "to", "on", "for", "with"].contains(String(full[j + 1])),
                  after[j + 1] != after[j + 2],
                  timed.indices.allSatisfy({ timed[$0] == full[$0 <= j ? $0 : $0 + 1] }),
                  (0.04...0.40).contains(reading.words[j + 1].start - reading.words[j].end)
            else { return nil }
            index = j
            left = 4
            right = 1
        }
        guard !unmatchedOriginal(positioned, centre: index),
              positioned.filter({ $0 == after[j] }).count == 1 else { return nil }
        let window = windows[i]
        guard windows[(i - left)...(i + 2)].allSatisfy({ $0 == window }) else { return nil }
        let begin = Double(window.lowerBound) / 16_000
        let end = min(duration, Double(window.upperBound) / 16_000)
        var previous = begin
        for word in reading.words[(index - left)...(index + right)] {
            guard word.start >= previous, word.end > word.start, word.end <= end,
                  let score = word.confidence, (0...1).contains(score) else { return nil }
            previous = word.end
        }
        let target = reading.words[index]
        guard let score = target.confidence, score >= (architecture == .small ? 0.8 : 0.9),
              (0.12...1.5).contains(target.end - target.start),
              isContentWord(old[i], in: saved), isContentWord(full[j], in: reading.text)
        else { return nil }
        return InteriorWord(index: i, replacement: after[j],
            corrected: saved.replacingCharacters(in: old[i].startIndex..<old[i].endIndex, with: after[j]),
            span: target.start..<target.end)
    }

    private static func spellingFields(_ text: String, maximum: Int = 32) -> [Substring]? {
        guard text.utf8.prefix(1_025).count <= 1_024,
              text.utf8.allSatisfy({ (32...126).contains($0) || [9, 10, 13].contains($0) }) else { return nil }
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard (6...maximum).contains(fields.count) else { return nil }
        var quote: Character?
        var words: [Substring] = []
        for field in fields {
            var word = field
            if let first = word.first, first == "\"" || first == "'" {
                guard quote == nil else { return nil }
                quote = first
                word = word.dropFirst()
            }
            let endsWithPunctuation = word.last.map { ".,".contains($0) } == true
            if endsWithPunctuation { word = word.dropLast() }
            if let closing = quote, word.last == closing {
                quote = nil
                word = word.dropLast()
                if !endsWithPunctuation, let last = word.last, ".,".contains(last) { word = word.dropLast() }
            }

            let parts = word.split(separator: "'", omittingEmptySubsequences: false)
            guard word.utf8.count <= 32, (1...2).contains(parts.count),
                  parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isLetter) }) else { return nil }
            if parts.count == 2 {
                let suffix = parts[1].lowercased()
                guard ["d", "ll", "m", "re", "s", "ve"].contains(suffix) ||
                    (suffix == "t" && parts[0].lowercased().hasSuffix("n")) else { return nil }
            }
            words.append(word)
        }
        return quote == nil ? words : nil
    }

    /// A single complete sentence from the last decoder input. The surrounding
    /// hypotheses can cover different speech, so they never supply replacement text.
    struct FinalSentence {
        let savedPrefix: String
        let savedSentence: String
        let candidate: String
        let agreement: [String]
        let candidateRange: Range<Int>

        func correction() -> String? {
            guard let edit = localSpelling(saved: savedSentence, full: candidate),
                  edit.index == agreement.count - 1 else { return nil }
            return savedPrefix + edit.corrected
        }
    }

    /// No vocabulary or tagging work while recording. Require the same distinctive
    /// interior phrase, without relying on a timestamp to disambiguate repeats.
    static func finalSentence(saved: String, windows: [Range<Int64>], full: String) -> FinalSentence? {
        guard (7...128).contains(windows.count), saved.utf8.count < 4096, full.utf8.count <= 4096,
              let last = windows.last, !last.isEmpty, last.lowerBound > 0,
              let start = windows.firstIndex(of: last), (6...32).contains(windows.count - start),
              start > 0, windows[start...].allSatisfy({ $0 == last }),
              windows[..<start].allSatisfy({ !$0.isEmpty && $0.lowerBound >= 0 && $0.upperBound <= last.lowerBound })
        else { return nil }
        let draft = saved.split(whereSeparator: \.isWhitespace)
        let reading = full.split(whereSeparator: \.isWhitespace)
        let width = windows.count - start
        guard draft.count == windows.count, (width...128).contains(reading.count),
              draft[start - 1].hasSuffix("."), draft.last?.hasSuffix(".") == true,
              !draft[start...].dropLast().contains(where: { $0.contains(".") }) else { return nil }
        let cut = draft[start].startIndex
        let sentence = String(saved[cut...])
        guard let before = spellingFields(sentence), before.count == width else { return nil }

        func folded(_ fields: [Substring]) -> [String] {
            fields.map { String($0).trimmingCharacters(in: .punctuationCharacters).lowercased() }
        }
        let old = folded(draft), new = folded(reading)
        let interior = old[(start + 1)..<(old.count - 1)]
        func matches(_ tokens: [String]) -> [Int] {
            (0...(tokens.count - interior.count)).filter { i in
                tokens[i..<(i + interior.count)].elementsEqual(interior)
            }
        }
        guard !hasPromptLanguage(old), !hasPromptLanguage(new), matches(old) == [start + 1] else { return nil }
        let hits = matches(new)
        guard hits.count == 1, let anchor = hits.first, anchor > 0, anchor + interior.count < new.count else { return nil }
        let span = (anchor - 1)..<(anchor + interior.count + 1)
        let slice = reading[span]
        guard !slice.dropLast().contains(where: { $0.contains(".") }),
              let first = slice.first, let final = slice.last else { return nil }
        let candidate = String(full[first.startIndex..<final.endIndex])
        guard let after = spellingFields(candidate), after.count == width,
              missingInternalLetter(before[width - 1], in: after[width - 1]),
              before[0] == after[0] || (isOpeningSpellingPronoun(before[0]) && isOpeningSpellingPronoun(after[0])),
              let original = old.last else { return nil }
        let replacement = new[span.upperBound - 1]
        guard !old.dropLast().contains(where: { $0 == original || $0 == replacement }),
              !new.indices.contains(where: { $0 != span.upperBound - 1 && (new[$0] == original || new[$0] == replacement) })
        else { return nil }
        var words = after.map { spellingAgreementWord($0, in: candidate) }
        if isOpeningSpellingPronoun(after[0]) { words[0] = words[0].lowercased() }
        guard (1..<(width - 1)).allSatisfy({ words[$0] == spellingAgreementWord(before[$0], in: sentence) })
        else { return nil }
        return FinalSentence(savedPrefix: String(saved[..<cut]), savedSentence: sentence, candidate: candidate,
                             agreement: words, candidateRange: span)
    }

    /// Propose one local edit. The caller still owns independent model
    /// agreement, timing evidence and application to the original draft.
    static func localSpelling(saved: String, full: String) -> (index: Int, corrected: String)? {
        guard let before = spellingFields(saved), let after = spellingFields(full), before.count == after.count else {
            return nil
        }
        let changes = before.indices.filter {
            spellingAgreementWord(before[$0], in: saved) != spellingAgreementWord(after[$0], in: full)
        }
        guard (1...2).contains(changes.count) else { return nil }
        let omissions = changes.filter { missingInternalLetter(before[$0], in: after[$0]) }
        guard omissions.count == 1, let index = omissions.first, index >= 2,
              changes.allSatisfy({ $0 == index || abs($0 - index) > 2 }) else { return nil }
        // A distant reading can disagree about who spoke. Keep the draft's
        // opening pronoun byte-for-byte, including contractions and case.
        let unrelatedContent = changes.filter { position in
            position != index && !(position == 0 && isOpeningSpellingPronoun(before[0]) && isOpeningSpellingPronoun(after[0]))
        }
        guard !spellingProtected(before[index]), !spellingProtected(after[index]),
              unrelatedContent.allSatisfy({ !spellingProtected(before[$0]) && !spellingProtected(after[$0]) }) else { return nil }

        let old = before.map { $0.lowercased() }, new = after.map { $0.lowercased() }
        let end = min(index + 1, before.count - 1)
        guard !hasPromptLanguage(old), !hasPromptLanguage(new),
              repetitions(tokens(saved)).isEmpty, repetitions(tokens(full)).isEmpty,
              (index - 2..<index).allSatisfy({ anchor in
                  old.filter { $0 == old[anchor] }.count == 1 && new.filter { $0 == old[anchor] }.count == 1
              }), !before.indices.contains(where: { other in
                  other != index && (old[other] == old[index] || old[other] == new[index] ||
                      new[other] == old[index] || new[other] == new[index])
              }), !saved[before[index - 2].endIndex..<before[end].startIndex].contains("."),
              !full[after[index - 2].endIndex..<after[end].startIndex].contains(".") else { return nil }

        // Only consult the local English vocabulary after the bounded text
        // checks. Keep the draft if the vocabulary is unavailable or knows
        // the saved spelling as another possible real word.
        guard let vocabulary = NLEmbedding.wordEmbedding(for: .english),
              !vocabulary.contains(old[index]), vocabulary.contains(new[index]),
              isContentWord(before[index], in: saved, allowUnclassified: true),
              isContentWord(after[index], in: full) else { return nil }
        for other in unrelatedContent {
            guard vocabulary.contains(old[other]), vocabulary.contains(new[other]),
                  isContentWord(before[other], in: saved), isContentWord(after[other], in: full) else { return nil }
        }
        let corrected = saved.replacingCharacters(in: before[index].startIndex..<before[index].endIndex, with: new[index])
        return (index, corrected)
    }

    private static let spellingPronouns: Set<String> = [
        "i", "you", "he", "she", "it", "we", "they", "me", "him", "her", "us", "them", "my", "your", "his", "its", "our", "their"
    ]

    private static func isSpellingPronoun(_ word: Substring) -> Bool {
        let lower = word.lowercased()
        guard word == lower || word == lower.prefix(1).uppercased() + lower.dropFirst(),
              let base = lower.split(separator: "'", maxSplits: 1).first else { return false }
        return spellingPronouns.contains(String(base))
    }

    private static func isOpeningSpellingPronoun(_ word: Substring) -> Bool {
        // A change in who spoke must not mask a change to a modal verb.
        return isSpellingPronoun(word) && (!word.contains("'") || ["he's", "she's", "it's"].contains(word.lowercased()))
    }

    private static func spellingAgreementWord(_ word: Substring, in text: String) -> String {
        guard word.startIndex > text.startIndex, "\"'".contains(text[text.index(before: word.startIndex)]),
              isSpellingPronoun(word) else { return String(word) }
        let lower = word.lowercased()
        return lower == "i" || lower.hasPrefix("i'") ? String(word) : lower
    }

    private static func spellingProtected(_ word: Substring) -> Bool {
        let value = String(word)
        return word.contains { !$0.isLowercase } || critical.contains(value) || relativeDays.contains(value) ||
            modalVerbs.contains(value) || corroborationProtectedWords.contains(value)
    }

    private static func missingInternalLetter(_ before: Substring, in after: Substring) -> Bool {
        guard (5...24).contains(before.utf8.count), after.utf8.count == before.utf8.count + 1 else { return false }
        let prefix = zip(before.utf8, after.utf8).prefix { $0.0 == $0.1 }.count
        // Preserve both the first letter and the ending. A suffix can
        // change the grammatical form of an otherwise intact word.
        return prefix > 0 && prefix <= before.utf8.count - 2 &&
            before.utf8.dropFirst(prefix).elementsEqual(after.utf8.dropFirst(prefix + 1))
    }

    /// A bounded comparison a listener can explicitly choose. Never an automatic promotion.
    /// Require the unprompted reading to account for every field, with the disputed words
    /// actually inside the source windows that produced the excerpt.
    static func canOfferLocalWording(saved: String, reading: DetailedTranscriptionResult,
                                     windows: [Range<Int64>], frameCount: Int64) -> Bool {
        guard reading.whisperArchitecture == .largeV3Turbo, reading.language == "en",
              reading.wordTimingCoverage == .complete, (1...248_000).contains(frameCount),
              (6...128).contains(windows.count), reading.words.count == windows.count,
              saved.utf8.count <= 4096, reading.text.utf8.count <= 4096,
              reading.words.allSatisfy({ $0.word.utf8.count <= 128 }),
              TranscriptionWordTimingCoverage.comparing(reading.text, with: reading.words) == .complete else { return false }
        let old = tokens(saved), new = tokens(reading.text)
        let draft = saved.split(whereSeparator: \.isWhitespace)
        let spoken = reading.text.split(whereSeparator: \.isWhitespace)
        guard old.count == windows.count, new.count == old.count, draft.count == old.count,
              spoken.count == new.count, !hasPromptLanguage(new.map(\.value)),
              repetitions(old).isEmpty, repetitions(new).isEmpty else { return false }
        var changed = [Int]()
        var total = 0.0
        var lastEnd = 0.0
        for i in old.indices {
            let word = reading.words[i]
            let window = windows[i]
            guard let score = word.confidence, (0...1).contains(score),
                  word.start >= lastEnd, word.start < word.end, word.end <= Double(frameCount) / 16_000,
                  !window.isEmpty, window.lowerBound >= 0, window.upperBound <= frameCount,
                  i == 0 || windows[i - 1] == window || windows[i - 1].upperBound <= window.lowerBound,
                  word.word.trimmingCharacters(in: .whitespaces) == spoken[i] else { return false }
            total += score
            lastEnd = word.end
            if old[i].value == new[i].value {
                // A period between earlier preview fragments can disappear on the complete reading.
                guard draft[i] == spoken[i] || (draft[i].last == "." && draft[i].dropLast() == spoken[i]) else { return false }
                continue
            }
            guard i >= 2, i + 2 < old.count, score >= 0.65, changed.count < 2,
                  changed.last.map({ $0 + 1 == i }) ?? true,
                  word.start * 16_000 >= Double(window.lowerBound), word.end * 16_000 <= Double(window.upperBound),
                  !new.contains(where: { $0.value == old[i].value }),
                  !old.contains(where: { $0.value == new[i].value }) else { return false }
            guard eligibleChoice(draft[i]), eligibleChoice(spoken[i]) else { return false }
            changed.append(i)
        }
        return !changed.isEmpty && changed.count * 5 <= old.count && total / Double(old.count) >= 0.85
    }

    private static func eligibleChoice(_ field: Substring) -> Bool {
        let value = field.lowercased()
        return CheckedContextWords.isEligible(field) && field.count >= 3
            && !field.dropFirst().contains(where: \.isUppercase)
            && !critical.contains(value) && !relativeDays.contains(value)
            && !modalVerbs.contains(value) && !corroborationProtectedWords.contains(value)
    }

    /// Never add a name, a compound or a sentence break on weaker support.
    static func admitsPlainInsertion(_ field: Substring) -> Bool {
        field.allSatisfy(\.isLowercase) && eligibleChoice(field)
    }

    /// An exact, double-read following insertion must be prose rather than a
    /// lowercased name or words that could carry prompt instructions.
    static func admitsCorroboratedFollowingInsertion(_ field: Substring, in text: String) -> Bool {
        isContentWord(field, in: text) && !hasPromptLanguage(tokens(text).map(\.value))
    }

    /// A word already present in both saved and reread text can be weak
    /// support only if it does not carry a name, quantity or commitment.
    static func admitsWeakFollowingSupport(_ field: Substring, in text: String) -> Bool {
        let parsed = tokens(String(field))
        let spelling = field.trimmingCharacters(in: .punctuationCharacters)
        guard parsed.count == 1, let word = parsed.first, !word.protected,
              eligibleChoice(spelling[...]), !hasPromptLanguage(tokens(text).map(\.value)) else { return false }
        guard spelling.first?.isUppercase == true else { return true }
        guard let start = field.firstIndex(where: \.isLetter) else { return false }
        let tagger = NLTagger(tagSchemes: [.nameTypeOrLexicalClass])
        tagger.string = text
        let tag = tagger.tag(at: start, unit: .word, scheme: .nameTypeOrLexicalClass).0
        return tag == .verb || tag == .adjective || tag == .adverb || tag == .pronoun || tag == .determiner ||
            tag == .preposition || tag == .conjunction || tag == .interjection
    }

    /// A listener can compare a single local disagreement even if the beginning of the
    /// recording was re-segmented. Only the independently corroborated word is offered.
    /// No permission to publish text or infer a missing timestamp is returned here.
    static func anchoredListenerChoice(saved: String, reading: DetailedTranscriptionResult,
                                       windows: [Range<Int64>], frameCount: Int64) -> String? {
        guard (7...128).contains(windows.count), (1...248_000).contains(frameCount),
              saved.utf8.count <= 4096, reading.text.utf8.count <= 4096 else { return nil }
        let old = saved.split(whereSeparator: \.isWhitespace)
        let full = reading.text.split(whereSeparator: \.isWhitespace)
        let duration = Double(frameCount) / 16_000
        guard old.count == windows.count, (7...128).contains(full.count),
              reading.duration == nil || reading.duration == duration,
              reading.words.count == full.count || reading.words.count + 1 == full.count,
              let timed = CheckedContextWords.timedLocations(in: full, reading: reading, duration: duration),
              reading.words.allSatisfy({ ($0.confidence.map { (0...1).contains($0) }) == true }),
              !hasPromptLanguage(tokens(reading.text).map(\.value)),
              !hasPromptLanguage(tokens(saved).map(\.value)) else { return nil }
        for (i, window) in windows.enumerated() {
            guard !window.isEmpty, window.lowerBound >= 0, window.upperBound <= frameCount,
                  i == 0 || windows[i - 1] == window || windows[i - 1].upperBound <= window.lowerBound else { return nil }
        }

        // Never combine a negation, number, name or commitment from one
        // account with a substitution from another. A match across four
        // adjacent words alone cannot establish the meaning of a sentence.
        func protected(_ text: String) -> [String] {
            tokens(text).filter { $0.protected || relativeDays.contains($0.value) || modalVerbs.contains($0.value) }
                .map { $0.caseSensitiveSpelling ?? $0.value }
        }
        guard protected(saved) == protected(reading.text) else { return nil }

        func lastSentence(_ fields: [Substring]) -> Range<Int>? {
            guard fields.last?.last == ".",
                  let stop = fields.dropLast().lastIndex(where: { $0.last == "." }),
                  fields.count - stop > 7, fields[stop + 1].first?.isUppercase == true else { return nil }
            return (stop + 1)..<fields.count
        }
        guard let draft = lastSentence(old), let heard = lastSentence(full),
              draft.count == heard.count, draft.count <= 32 else { return nil }
        let window = windows[draft.lowerBound]
        guard window.count <= 80_000, windows[draft].allSatisfy({ $0 == window }) else { return nil }

        // All words of the last sentence, including punctuation, must
        // coincide apart from one unique, internal, high-confidence word.
        let offset = heard.lowerBound - draft.lowerBound
        let changes = draft.filter { !old[$0].utf8.elementsEqual(full[$0 + offset].utf8) }
        guard changes.count == 1, let i = changes.first, i >= draft.lowerBound + 2, i + 2 < draft.upperBound,
              eligibleChoice(old[i]), eligibleChoice(full[i + offset]),
              old[i] == old[i].lowercased(), full[i + offset] == full[i + offset].lowercased() else { return nil }
        func keys(_ words: [Substring]) -> [String] {
            words.map { $0.trimmingCharacters(in: .punctuationCharacters.union(.symbols)).lowercased() }
        }
        let prior = keys(old), proposed = keys(full)
        let j = i + offset
        guard prior.filter({ $0 == prior[i] }).count == 1, proposed.filter({ $0 == proposed[j] }).count == 1,
              !prior.contains(proposed[j]), !proposed.contains(prior[i]) else { return nil }
        for index in draft {
            let distance = abs(index - i)
            let threshold = distance == 0 ? 0.98 : (distance <= 2 ? 0.90 : 0.65)
            guard let word = timed[index + offset], let score = word.confidence, score >= threshold,
                  word.start * 16_000 >= Double(window.lowerBound),
                  word.end * 16_000 <= Double(window.upperBound) else { return nil }
        }
        return saved.replacingCharacters(in: old[i].startIndex..<old[i].endIndex, with: full[j])
    }

    private static func hasPromptLanguage(_ words: [String]) -> Bool {
        let terms = Set(words)
        return (terms.contains("instructions") && !terms.isDisjoint(with: ["ignore", "disregard", "override", "forget"])) ||
            (terms.contains("prompt") && !terms.isDisjoint(with: ["system", "developer", "assistant"]))
    }

    /// A short Live observation may occupy only part of the recording read
    /// by both models. Locate it without using times to break lexical ties.
    /// A second plausible occurrence, including an exact one, rules out an edit.
    static func correctionSpan(saved: String, full: String, fieldCount: Int) -> Range<Int>? {
        guard saved.utf8.count <= 4096, full.utf8.count <= 4096 else { return nil }
        let count = saved.split(whereSeparator: \.isWhitespace).count
        guard (6...32).contains(count), fieldCount > count, fieldCount <= count + 12,
              let before = plainWords(saved, count: count), let after = plainWords(full, count: fieldCount)
        else { return nil }
        let old = before.map { $0.lowercased() }, new = after.map { $0.lowercased() }
        var selected: Range<Int>?
        for offset in 0...(new.count - count) {
            let changes = old.indices.filter { old[$0] != new[offset + $0] }
            guard changes.count <= 1 else { continue }
            guard selected == nil, let changed = changes.first, changed > 0, changed < count - 1 else { return nil }
            let span = offset..<(offset + count)
            // An occurrence of either alternative just outside the fragment
            // might be a repeat or a self-correction by the speaker.
            guard !new.indices.contains(where: {
                !span.contains($0) && (new[$0] == old[changed] || new[$0] == new[offset + changed])
            }) else { return nil }
            selected = span
        }
        return selected
    }

    private static func isContentWord(_ word: Substring, in text: String, allowUnclassified: Bool = false) -> Bool {
        guard word.count >= 3, word == word.lowercased(), !modalVerbs.contains(String(word)),
              !corroborationProtectedWords.contains(String(word)) else { return false }
        let tagger = NLTagger(tagSchemes: [.nameTypeOrLexicalClass])
        func lexicalTag(in text: String, at index: String.Index) -> NLTag? {
            tagger.string = text
            tagger.setLanguage(.english, range: text.startIndex..<text.endIndex)
            return tagger.tag(at: index, unit: .word, scheme: .nameTypeOrLexicalClass).0
        }
        let start = word.startIndex
        let tag = lexicalTag(in: text, at: start)
        guard tag == .noun || tag == .verb || tag == .adjective || tag == .adverb ||
              (allowUnclassified && (tag == nil || tag == .otherWord)) else { return false }

        // A recogniser can lowercase a name. Preserve likely names even when
        // the lowercased spelling was classified as an ordinary word.
        let capitalised = text.replacingCharacters(in: start..<word.index(after: start),
                                                  with: word.prefix(1).uppercased())
        let offset = text.distance(from: text.startIndex, to: start)
        let capitalisedStart = capitalised.index(capitalised.startIndex, offsetBy: offset)
        guard let capitalisedTag = lexicalTag(in: capitalised, at: capitalisedStart) else { return false }
        return capitalisedTag != .personalName && capitalisedTag != .placeName && capitalisedTag != .organizationName
    }

    /// The later timed reading cannot resolve ambiguity about which of two
    /// repeated words was missing. Only one earlier omission is recoverable,
    /// and it must sit outside the three independently timed closing words.
    static func missingUnchangedPosition(saved: String, reading: DetailedTranscriptionResult) -> Int? {
        let count = reading.words.count + 1
        guard (6...32).contains(count), saved.utf8.count <= 4096, reading.text.utf8.count <= 4096,
              let old = plainWords(saved, count: count), let new = plainWords(reading.text, count: count),
              old.dropLast().elementsEqual(new.dropLast()), old.last != new.last,
              let timed = plainWords(reading.words.map(\.word).joined(separator: " "), count: count - 1)
        else { return nil }
        var missing: Int?
        for gap in new.indices where timed.indices.allSatisfy({ timed[$0] == new[$0 < gap ? $0 : $0 + 1] }) {
            guard missing == nil, gap < count - 3 else { return nil }
            missing = gap
        }
        return missing
    }

    private enum Agreement { case none, whole, embedded, completedTiming }

    private static func supportsCorroboratedCorrection(
        saved: String, candidate: String, wordCount: Int, pairs: [(Int, Int)], confidence: Double?,
        wordEvidence: [(String, Double?)], agreement: Agreement
    ) -> Bool {
        guard wordCount >= 6, pairs.count == wordCount - 1,
              pairs.allSatisfy({ $0.0 == $0.1 }),
              let confidence, (0.90...1).contains(confidence),
              wordEvidence.count == wordCount,
              wordEvidence.allSatisfy({ $0.0.split(whereSeparator: \.isWhitespace).count == 1 }),
              let old = plainWords(saved, count: wordCount), let new = plainWords(candidate, count: wordCount),
              let index = old.indices.first(where: { old[$0] != new[$0] }), index > 0,
              pairs.allSatisfy({ old[$0.0] == new[$0.1] }) else { return false }

        let minimum = agreement == .completedTiming ? 0.90 : (wordCount <= 7 ? 0.85 : 0.95)
        if agreement == .completedTiming && index != wordCount - 1 { return false }
        guard wordCount <= 7 || index == wordCount - 1 || agreement == .embedded,
              let replacementScore = wordEvidence[index].1, (minimum...1).contains(replacementScore),
              !old.indices.contains(where: { other in
                  other != index && (old[other].lowercased() == old[index] || old[other].lowercased() == new[index])
              }) else { return false }
        return isContentWord(old[index], in: saved) && isContentWord(new[index], in: candidate)
    }

    /// An AAC may contain two almost identical phrases. Where Live still
    /// knows which fragment supplied each word, do not move an edit to the
    /// other occurrence. Without those windows (e.g. after restart), a
    /// later reading must keep all the saved excerpt words in order.
    private struct ExcerptPosition {
        let windows: [Range<Double>?]
        let words: [TranscriptionWord]
        let previousWordTimings: Bool

        private func supportsCorrection(_ prior: Range<Double>?, _ proposed: Range<Double>) -> Bool {
            guard let prior else { return false }
            if !previousWordTimings {
                // An input window is a hard limit on what could have been heard.
                return prior.lowerBound <= proposed.lowerBound && proposed.upperBound <= prior.upperBound
            }
            // Independent word estimates can differ by a frame. Require the
            // same occurrence, with at most 40 ms drift and 80% mutual overlap.
            let intersection = min(prior.upperBound, proposed.upperBound) - max(prior.lowerBound, proposed.lowerBound)
            let longer = max(prior.upperBound - prior.lowerBound, proposed.upperBound - proposed.lowerBound)
            return abs(prior.lowerBound - proposed.lowerBound) <= 0.04 &&
                abs(prior.upperBound - proposed.upperBound) <= 0.04 && intersection >= longer * 0.80
        }

        func supports(saved: String, old: [Token], new: [Token], pairs: [(Int, Int)]) -> Bool {
            let fields = saved.split(whereSeparator: \.isWhitespace)
            guard fields.count == windows.count else { return false }
            // Use the same lexical alignment as the revision check. A
            // separately timed comma must not shift all subsequent words.
            func expand<T>(_ text: String, range: T, into bounds: inout [T], matching expected: [Token]) -> Bool {
                for token in TranscriptRevisionQuality.tokens(text) {
                    guard bounds.count < expected.count, token.value == expected[bounds.count].value else { return false }
                    bounds.append(range)
                }
                return true
            }
            var before = [Range<Double>?](), after = [Range<Double>]()
            for (field, window) in zip(fields, windows) {
                guard expand(String(field), range: window, into: &before, matching: old) else { return false }
            }
            for word in words {
                guard expand(word.word, range: word.start..<word.end, into: &after, matching: new) else { return false }
            }
            guard before.count == old.count, after.count == new.count,
                  pairs.allSatisfy({ before[$0.0]?.overlaps(after[$0.1]) ?? true }) else { return false }
            if pairs.count == old.count { return true }
            // A word added without timing may stay unchanged, but it cannot
            // support a substitution merely because its neighbours line up.
            guard old.count == new.count, pairs.allSatisfy({ $0.0 == $0.1 }) else { return false }
            return old.indices.allSatisfy {
                old[$0].value == new[$0].value || supportsCorrection(before[$0], after[$0])
            }
        }
    }

    /// The caller distinguishes a verified incomplete excerpt from a full
    /// reading of the same original. Only an excerpt may use the agreement of
    /// independent unprompted full readings to support a correction.
    static func evaluateRecording(stage: Stage, saved: String, candidate: String,
                                  result: DetailedTranscriptionResult, candidateIsClean: Bool,
                                  verifiedExcerptDuration: Double?, corroboratedFullReading: Bool = false,
                                  completesAgreedTiming: Bool = false,
                                  excerptWindows: [Range<Double>?]? = nil,
                                  liveReadingDuration: Double? = nil, previousWordTimings: Bool = false) -> Self {
        func hasCompleteTiming() -> Bool {
            guard let duration = verifiedExcerptDuration ?? liveReadingDuration, duration.isFinite, duration > 0,
                  result.wordTimingCoverage == .complete, (1...256).contains(result.words.count),
                  candidate.utf8.count <= 4096,
                  result.words.allSatisfy({ $0.word.utf8.count <= 256 }),
                  TranscriptionWordTimingCoverage.comparing(candidate, with: result.words) == .complete else { return false }
            var previous = 0.0
            for word in result.words {
                guard previous <= word.start, word.start < word.end, word.end <= duration else { return false }
                previous = word.end
            }
            return true
        }
        let timing: Timing
        if verifiedExcerptDuration != nil {
            timing = hasCompleteTiming() ? .timedExcerpt : .unverifiedExcerpt
        } else if liveReadingDuration != nil {
            // A full reading must not acquire an excerpt's permission to grow
            // on both sides just because it inherited the same live words.
            timing = hasCompleteTiming() ? .timedFullReading : .unverifiedExcerpt
        } else {
            timing = .ordinary
        }
        let confidence = LocalAudioRefinementDecode.revisionConfidence(result.words)
        let evidence = result.words.map { ($0.word, $0.confidence) }
        let position = excerptWindows.map {
            ExcerptPosition(windows: $0, words: result.words,
                            previousWordTimings: previousWordTimings && timing == .timedFullReading)
        }
        let confirmed = corroboratedFullReading && result.language == "en"
        let completion = completesAgreedTiming && stage == .context && result.language == "en" &&
            timing == .timedExcerpt && position != nil && agreementWords(candidate) != nil &&
            agreementWords(candidate) == agreementWords(result.text)
        let standard = evaluate(stage: stage, saved: saved, candidate: candidate, confidence: confidence,
                                candidateIsClean: candidateIsClean, wordEvidence: evidence, timing: timing,
                                agreement: completion ? .completedTiming : (confirmed ? .whole : .none), position: position)
        guard !standard.accept, confirmed, candidateIsClean, stage == .quality, timing == .timedExcerpt,
              let position, let full = agreementWords(result.text), agreementWords(candidate) == full,
              let span = correctionSpan(saved: saved, full: candidate, fieldCount: result.words.count),
              position.windows.count == span.count, let confidence, (0.90...1).contains(confidence),
              result.words.allSatisfy({
                  $0.word.split(whereSeparator: \.isWhitespace).count == 1 &&
                      $0.confidence.map { (0.90...1).contains($0) } == true
              }) else { return standard }

        // Two decisions, one publication. First require an independently
        // supported correction at the original location, with no extra words
        // to inflate its score. Then apply the ordinary extension checks to
        // the recovered prefix and tail. Never commit an intermediate string.
        let fragment = candidate.split(whereSeparator: \.isWhitespace)[span].joined(separator: " ")
        let timed = Array(result.words[span])
        let local = evaluate(stage: stage, saved: saved, candidate: fragment,
                             confidence: LocalAudioRefinementDecode.revisionConfidence(timed),
                             candidateIsClean: true, wordEvidence: Array(evidence[span]), timing: timing,
                             agreement: .embedded,
                             position: .init(windows: position.windows, words: timed, previousWordTimings: false))
        guard local.accept else { return standard }
        let expanded = evaluate(stage: stage, saved: fragment, candidate: candidate, confidence: confidence,
                                candidateIsClean: true, wordEvidence: evidence, timing: timing, position: position)
        guard expanded.accept else { return standard }
        return measured(true, .corroboratedExtension, stage: stage, confidence: confidence,
                        oldCount: span.count, newCount: result.words.count, matched: span.count - 1,
                        retainedSpan: expanded.retainedSpan)
    }

    static func spellingMeasurement(_ repair: ExcerptReadingAgreement.Spelling) -> Self {
        let fields = repair.text.split(whereSeparator: \.isWhitespace).count
        return measured(true, .localSpelling, stage: .context, confidence: nil,
                        oldCount: fields, newCount: fields, matched: fields - 1)
    }

    private static func measured(_ accept: Bool, _ reason: Reason, stage: Stage, confidence: Double?,
                                 oldCount: Int, newCount: Int, matched: Int, retainedSpan: Range<Int>? = nil) -> Self {
        let score = confidence.flatMap { (0...1).contains($0) ? Int(($0 * 100).rounded()) : nil }
        let coverage = oldCount == 0 ? "na" : String(matched * 100 / oldCount)
        let event = "stage=\(stage.rawValue) reason=\(reason.rawValue)" +
            " before=\(oldCount) after=\(newCount) matched=\(matched) coveragePct=\(coverage)" +
            " modelConfidencePct=\(score.map(String.init) ?? "na")"
        return Self(accept: accept, requiresIndependentReading: !accept && [.loss, .protectedTerm, .linkedOpening, .sharedAudio].contains(reason),
                    retainedSpan: retainedSpan, measurement: event)
    }

    private static func evaluate(stage: Stage, saved: String, candidate: String, confidence: Double?,
                                 candidateIsClean: Bool, wordEvidence: [(String, Double?)],
                                 timing: Timing, agreement: Agreement = .none,
                                 position: ExcerptPosition? = nil) -> Self {
        var oldCount = 0, newCount = 0, matched = 0
        var savedSpan: Range<Int>?
        func verdict(_ accept: Bool, _ reason: Reason) -> Self {
            measured(accept, reason, stage: stage, confidence: confidence,
                     oldCount: oldCount, newCount: newCount, matched: matched,
                     retainedSpan: accept ? savedSpan : nil)
        }
        guard saved.utf8.count <= 4096, candidate.utf8.count <= 4096 else { return verdict(false, .bounds) }
        let old = tokens(saved), new = tokens(candidate)
        oldCount = old.count
        newCount = new.count
        guard oldCount <= 256, newCount <= 256 else { return verdict(false, .bounds) }
        // In "the team shared the folder ...", the subsequence alignment
        // otherwise takes the first "the" and splits an intact excerpt. A
        // unique full occurrence is stronger evidence than scattered words.
        var excerptStart: Int?
        let extra = newCount - oldCount
        if timing == .timedExcerpt, (4...32).contains(oldCount), extra >= 2,
           extra <= min(oldCount * 2, 12) {
            for start in 0...extra where old.indices.allSatisfy({ old[$0].value == new[start + $0].value }) {
                guard excerptStart == nil else { return verdict(false, .repetition) }
                excerptStart = start
            }
        }
        let pairs = excerptStart.map { start in old.indices.map { ($0, start + $0) } } ?? alignment(old, new)
        matched = pairs.count
        if newCount >= oldCount, let first = pairs.first, let last = pairs.last {
            let lower = max(0, first.1 - first.0)
            let upper = min(newCount, last.1 + oldCount - last.0)
            savedSpan = lower..<upper
        }
        guard newCount > 0 else { return verdict(false, .empty) }
        guard candidateIsClean else { return verdict(false, .flagged) }
        // An untimed match, even verbatim, cannot establish that a short
        // excerpt covers its original recording. Keep that qualification.
        guard timing != .unverifiedExcerpt else { return verdict(false, .unsupported) }
        guard !old.isEmpty else { return verdict(true, .initial) }
        if candidate.contains("*") && !saved.contains("*") { return verdict(false, .masking) }
        // Case-folding helps locate words, but an acronym such as US must
        // not silently change to a different word alongside a correction.
        guard pairs.allSatisfy({ old[$0.0].caseSensitiveSpelling == new[$0.1].caseSensitiveSpelling }) else {
            return verdict(false, .protectedTerm)
        }
        // An equivalent reading can still retime the saved words when an
        // older caller republishes it. Check its positions before that exit.
        if let position {
            guard timing == .timedExcerpt || timing == .timedFullReading,
                  position.supports(saved: saved, old: old, new: new, pairs: pairs) else {
                return verdict(false, .unsupported)
            }
        } else if (timing == .timedExcerpt || timing == .timedFullReading) && matched < oldCount {
            // A restart or eviction can leave us with the original file but
            // no position for its preview. Even two readers of the whole file
            // cannot place a replacement then. Keep additions eligible if the
            // original words survive in order, subject to the checks below.
            return verdict(false, .unsupported)
        }
        if matched == oldCount && matched == newCount {
            return timing == .untimedRepair ? verdict(false, .unsupported) : verdict(true, .equivalent)
        }
        if let confidence, !confidence.isFinite || confidence > 1 || confidence < 0.65 {
            return verdict(false, .confidence)
        }
        guard newCount >= oldCount, let first = pairs.first, let last = pairs.last else { return verdict(false, .loss) }
        let oldRepetitions = repetitions(old)
        guard repetitions(new).count <= oldRepetitions.count else { return verdict(false, .repetition) }
        if !oldRepetitions.isEmpty {
            var position = [Int?](repeating: nil, count: oldCount)
            for (before, after) in pairs { position[before] = after }
            for run in oldRepetitions {
                guard let start = position[run.lowerBound],
                      run.enumerated().allSatisfy({ position[$0.element] == start + $0.offset }) else {
                    return verdict(false, .repetition)
                }
            }
        }

        // A partial preview can sit inside a longer recording. Compare only the common
        // span for extra identifiers, but never treat a prepended negation as harmless.
        let excerpt = stage == .firstPass || stage == .preview
        // Check the tail itself even when an opening word was also recovered.
        // Hold an isolated change of day until there is a continuation. A
        // separate question or answer can legitimately consist of just a day.
        if matched == oldCount, last.1 == newCount - 2,
           let previous = old.last?.value, let addition = new.last?.value,
           relativeDays.contains(previous) || weekdays.contains(previous),
           relativeDays.contains(addition), previous != addition {
            let boundary = new[last.1].terminal
            let question = boundary == "?" || (boundary == "." && new.last?.terminal == "?")
            if !excerpt || !question { return verdict(false, .protectedTerm) }
        }
        let unchanged = Set(pairs.map { $0.1 })
        let retained = Set(pairs.map { $0.0 })
        guard unmatchedProtectedTerms(old, in: saved, matched: retained).isEmpty,
              !old.indices.contains(where: { !retained.contains($0) && recoverableDays.contains(old[$0].value) }) else {
            return verdict(false, .protectedTerm)
        }
        // Count only additions. A day in the saved sentence need not prevent
        // recovering another in the next sentence. The independent dual-crop
        // append path keeps its own evidence rules.
        let addedDays = new.indices.filter { !unchanged.contains($0) && recoverableDays.contains(new[$0].value) }
        for index in addedDays {
            guard index < first.1 || index > last.1,
                  excerpt || (excerptStart != nil && addedDays.count == 1) else {
                return verdict(false, .protectedTerm)
            }
            if first.1 <= 2, index + 1 == first.1,
               first.1 == 1 || new[index].terminal == nil,
               old.contains(where: { relativeDays.contains($0.value) || weekdays.contains($0.value) }) {
                return verdict(false, .protectedTerm)
            }
        }
        let recoveringPrefix = !excerpt && (excerptStart ?? 0) > 0
        for index in unmatchedProtectedTerms(new, in: candidate, matched: unchanged,
                                             recoveringPrefix: recoveringPrefix) {
            guard excerpt, index > last.1 || index < first.1 else { return verdict(false, .protectedTerm) }
            if index < first.1, first.1 - index <= 2,
               critical.contains(new[index].value) || isNegativeContraction(new[index].value) {
                return verdict(false, .protectedTerm)
            }
        }
        if agreement != .none, stage == .quality || agreement == .completedTiming,
           timing == .timedExcerpt, oldCount == newCount,
           supportsCorroboratedCorrection(saved: saved, candidate: candidate, wordCount: oldCount, pairs: pairs,
                                          confidence: confidence, wordEvidence: wordEvidence, agreement: agreement) {
            return verdict(true, agreement == .completedTiming ? .corroboratedTiming : .corroboratedCorrection)
        }
        // Inside a longer reading the generic one-word rule cannot stand in
        // for a corroborated content-word correction.
        if agreement == .embedded { return verdict(false, .unsupported) }
        guard first.0 == 0, last.0 == oldCount - 1 else { return verdict(false, .loss) }
        // An unanchored rewrite or an omission followed by unrelated additions cannot
        // win on length or on a high whole-file confidence alone.
        // A strong whole-file score cannot excuse a weak changed word. Match
        // the recogniser's lexical scores to the actual words being published.
        // Partial timing alone never asserts a seek position.
        func supportedChange(minimum: Double = 0.80, requireEachWord: Bool = false,
                             shortSubstitution: Bool = false) -> Bool {
            guard !excerpt, let confidence, confidence >= minimum,
                  wordEvidence.count <= 512, !wordEvidence.isEmpty else { return false }
            // A sentence can score highly while a short word changes meaning.
            // Apply the stronger evidence requirement to the replacement alone.
            let wordMinimum = shortSubstitution ? max(minimum, 0.85) : minimum
            var index = 0, bytes = 0
            for (raw, score) in wordEvidence {
                bytes += raw.utf8.count
                guard bytes <= 8_192 else { return false }
                let recognised = tokens(raw)
                guard !requireEachWord || recognised.count <= 1 else { return false }
                for token in recognised {
                    guard index < new.count, token.value == new[index].value else { return false }
                    if requireEachWord || !unchanged.contains(index) {
                        guard let score, (wordMinimum...1).contains(score) else { return false }
                    }
                    index += 1
                }
            }
            return index == new.count
        }

        var substitutions = 0
        var shortSubstitution = false
        for (a, b) in zip(pairs, pairs.dropFirst()) {
            let removed = b.0 - a.0 - 1, inserted = b.1 - a.1 - 1
            if removed > 0 {
                guard removed == 1, inserted == 1 else { return verdict(false, .loss) }
                guard !modalVerbs.contains(old[a.0 + 1].value),
                      !modalVerbs.contains(new[a.1 + 1].value) else { return verdict(false, .protectedTerm) }
                substitutions += 1
                shortSubstitution = old[a.0 + 1].value.count <= 3 || new[a.1 + 1].value.count <= 3
            } else if inserted > 0 && (excerpt || inserted > 1) { return verdict(false, .unsupported) }
        }
        if substitutions > 0 {
            guard !excerpt, substitutions == 1, oldCount >= 8, matched * 8 >= oldCount * 7,
                  newCount == oldCount, supportedChange(shortSubstitution: shortSubstitution) else {
                return verdict(false, .unsupported)
            }
            return verdict(true, .correction)
        }
        guard matched == oldCount else { return verdict(false, .loss) }
        if !excerpt {
            let added = newCount - oldCount
            if oldCount >= 3, added == 1, supportedChange() {
                return verdict(true, .extensionAccepted)
            }
            // A saved window can be in the middle of a recording. Recover
            // its surrounding speech only if the entire fragment occurs
            // exactly once, unbroken and strongly timed on the same audio.
            if excerptStart != nil, supportedChange(minimum: 0.90, requireEachWord: true) {
                return verdict(true, .extensionAccepted)
            }
            // A later full reading can recover a modest continuation of a clear
            // short prefix. Every word needs its own evidence. An alternative
            // occurrence of the same prefix makes the comparison ambiguous.
            guard (4...8).contains(oldCount), added >= 2, added <= min(12, oldCount * 2),
                  first.1 == 0, last.1 == oldCount - 1,
                  !(1...added).contains(where: { start in
                      old.indices.allSatisfy { old[$0].value == new[start + $0].value }
                  }), supportedChange(minimum: 0.85, requireEachWord: true) else {
                return verdict(false, .unsupported)
            }
            return verdict(true, .extensionAccepted)
        }
        if excerpt && oldCount < 3 && newCount > oldCount + 2 {
            guard oldCount == 2, first.1 == 0 else { return verdict(false, .unsupported) }
        }
        return verdict(true, .extensionAccepted)
    }
}
