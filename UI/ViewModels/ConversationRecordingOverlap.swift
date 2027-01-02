import App
import Database
import Foundation
import Shared

/// Compares consecutive native originals. The file overlap only locates the
/// audio to verify. It never determines where an untimed reading was spoken.
enum ConversationRecordingOverlap {
    struct Recording {
        private(set) var index: Int
        fileprivate var unchanged = false
        fileprivate let row: AudioTranscription
        fileprivate var anchor: ConversationAudioAnchor
        fileprivate let file: Range<Int64>
        private let isExcerpt: Bool
        fileprivate let words: [String]
        fileprivate let text: String
        fileprivate let wordRanges: [Range<String.Index>]

        init?(index: Int, row: AudioTranscription?, anchor: ConversationAudioAnchor?, previous: Cache?) {
            guard let row, let anchor, row.source == anchor.source else { return nil }
            if let cached = previous?.recordings[row.id], cached.row == row, cached.anchor == anchor {
                self = cached
                self.index = index
                self.anchor = anchor
                unchanged = true
                return
            }
            guard row.isConversationOverlapRecording else { return nil }
            let isExcerpt = row.batchAudioPath == nil || row.isSpellingRevision
            guard isExcerpt || !anchor.requiresExactPreviewRange else { return nil }
            let source = anchor.identity
            let rate = Int64(source.sampleRate)
            let file = source.startSample..<(source.startSample + source.sampleCount)
            // Flush can leave five seconds of overlap plus a short fresh
            // interval. Admit an untimed, sole first reading only to the
            // separate acoustic check below, never as an ordinary neighbour.
            let short = source.sampleCount > 5 * rate && source.sampleCount < 14 * rate &&
                !isExcerpt && row.transcriptionPass == 1 && anchor.sentencePosition == .only &&
                anchor.recognisedRanges.isEmpty
            guard short || (14 * rate ... 16 * rate).contains(source.sampleCount), row.text.utf8.count <= 2_048,
                  (anchor.recognisedRanges.isEmpty ? anchor.samples == file :
                    isExcerpt || anchor.recognisedRanges == [anchor.samples]) else { return nil }
            let text = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokens = text.split(whereSeparator: \.isWhitespace).compactMap { token -> (String, Range<String.Index>)? in
                let word = ConversationOverlapCandidate.normalisedWord(token)
                return word.isEmpty ? nil : (word, token.startIndex..<token.endIndex)
            }
            guard !tokens.isEmpty, tokens.count <= 96 else { return nil }
            self.index = index
            self.row = row
            self.anchor = anchor
            self.file = file
            self.isExcerpt = isExcerpt
            self.text = text
            words = tokens.map(\.0)
            wordRanges = tokens.map(\.1)
        }

        fileprivate var sentenceSamples: Range<Int64>? {
            guard !isExcerpt else { return nil }
            if anchor.recognisedRanges == [anchor.samples] { return anchor.samples }
            // The outer millisecond on each side only accounts for timestamp
            // rounding. It cannot create a match or make consecutive rows clash.
            let margin = Int64(anchor.identity.sampleRate / 1_000)
            guard let envelope = anchor.savedSentenceEnvelope, envelope.count > 2 * margin else { return nil }
            return (envelope.lowerBound + margin)..<(envelope.upperBound - margin)
        }

        fileprivate var isWholeRecordingReading: Bool {
            isExcerpt || anchor.sentencePosition == .only
        }

        fileprivate func spelling(of range: Range<Int>) -> [Substring] {
            let start = range.lowerBound == 0 ? text.startIndex : wordRanges[range.lowerBound - 1].upperBound
            let end = range.upperBound == words.count ? text.endIndex : wordRanges[range.upperBound].lowerBound
            // Keep punctuation attached to the phrase, including standalone signs.
            return text[start..<end].lowercased().split(whereSeparator: \.isWhitespace)
        }

        fileprivate func followsNegation(before index: Int) -> Bool {
            for position in (0..<index).reversed() {
                let raw = text[wordRanges[position].lowerBound..<wordRanges[position + 1].lowerBound]
                if let last = raw.last(where: { !$0.isWhitespace }), ".?!".contains(last) { return false }
                let word = words[position]
                if Self.negations.contains(word) || word.hasSuffix("n't") || word.hasSuffix("n’t") { return true }
            }
            return false
        }

        private static let negations: Set<String> = ["no", "not", "never", "neither", "nor", "without", "cannot"]

        fileprivate func edgeInput(leading: Bool) -> (samples: Range<Int64>, count: Int)? {
            let ranges = anchor.recognisedRanges
            guard let index = leading ? ranges.indices.first : ranges.indices.last else { return nil }
            if ranges.count == 1 { return (ranges[index], words.count) }
            guard let text = anchor.recognisedText(at: index, in: row.text) else { return nil }
            return (ranges[index], ConversationOverlapCandidate.normalisedWords(text).count)
        }
    }

    struct Alternative {
        let index: Int
        var otherEnding: String? = nil
    }

    struct Continuation {
        let text: String
    }

    struct Excerpt {
        let index: Int
        fileprivate let row: AudioTranscription
        fileprivate let original: WindowedExcerptAudioSelection
        fileprivate let anchor: ConversationAudioAnchor
        fileprivate let grant: ConversationExcerptGrant

        init?(index: Int, row: AudioTranscription?, anchor: ConversationAudioAnchor?) {
            guard let row, let original = WindowedExcerptAudioSelection(row), row.isConversationOverlapRecording,
                  let anchor, let grant = anchor.excerptGrant, anchor.source == row.source, anchor.requiresExactPreviewRange,
                  anchor.recognisedRanges.first?.lowerBound == anchor.samples.lowerBound,
                  anchor.recognisedRanges.last?.upperBound == anchor.samples.upperBound,
                  zip(anchor.recognisedRanges, anchor.recognisedRanges.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound })
            else { return nil }
            self.index = index
            self.row = row
            self.original = original
            self.anchor = anchor
            self.grant = grant
        }

        fileprivate func words(at index: Int) -> [String]? {
            guard let text = anchor.recognisedRanges.count == 1
                ? row.text : anchor.recognisedText(at: index, in: row.text) else { return nil }
            return ConversationRecordingOverlap.draftWords(text)
        }
    }

    private struct Edge: Hashable {
        let store: UUID
        let source: AudioSource
        let generation: UUID
        let continuity: UUID
        let rate: Int
        let sample: Int64

        init(_ anchor: ConversationAudioAnchor, at sample: Int64) {
            store = anchor.storeID
            source = anchor.source
            generation = anchor.identity.recordingGeneration
            continuity = anchor.identity.continuityID
            rate = anchor.identity.sampleRate
            self.sample = sample
        }
    }

    struct Tail {
        let next: Int
        let suffix: String
        var earlierEnding: String? = nil
        var earlierFragment: String? = nil
        var earlierReadings: [String] = []
        var compactEarlierDraft = false
    }

    /// Same-start, same-grant model-input growth is a revision of one decoder input.
    struct Growth {
        var alternatives = [Int: [Alternative]]()
        // A row may contain other speech before a provisional last window.
        // Only that window can be covered by the growing input of its neighbour.
        var tails = [Int: Tail]()
    }

    static func groups(of excerpts: [Excerpt]) -> Growth {
        let inputs = excerpts.flatMap { original in
            original.anchor.recognisedRanges.enumerated().map { (original: original, index: $0.offset, samples: $0.element) }
        }
        let starts = Dictionary(grouping: inputs) { Edge($0.original.anchor, at: $0.samples.lowerBound) }
        let links = excerpts.compactMap(\.anchor.excerptLink)
        let lastInputs = Dictionary(grouping: links, by: \.lastInputID)
        let extensions = Dictionary(grouping: links.compactMap(\.extendsInputID), by: { $0 })
        var result = Growth()
        for shorter in excerpts {
            let last = shorter.anchor.recognisedRanges.count - 1
            guard last >= 0,
                  !shorter.row.isSpellingRevision || shorter.anchor.permitsSpellingRevisionEndingLink else { continue }
            let range = shorter.anchor.recognisedRanges[last]
            guard let matches = starts[Edge(shorter.anchor, at: range.lowerBound)], matches.count == 2,
                  let match = matches.first(where: { $0.samples.upperBound > range.upperBound }) else { continue }
            let longer = match.original
            guard shorter.grant == longer.grant, shorter.original.path != longer.original.path,
                  shorter.original.rowID != longer.original.rowID,
                  shorter.anchor.identity.startSample != longer.anchor.identity.startSample,
                  PreparedTranscriptProjection.sameClockOrigin(shorter.anchor.identity.approximateOrigin, longer.anchor.identity.approximateOrigin),
                  let shortWords = shorter.words(at: last), !shortWords.isEmpty,
                  let longWords = longer.words(at: match.index) else { continue }
            let linkedInput = shorter.anchor.excerptLink.map { link in
                longer.anchor.excerptLink?.extendsInputID == link.lastInputID &&
                    lastInputs[link.lastInputID]?.count == 1 && extensions[link.lastInputID]?.count == 1
            } == true
            // A re-bound ending can only be superseded by its actual
            // longer reading. Similar words or clock positions alone cannot do it.
            if shorter.row.isSpellingRevision {
                guard linkedInput, match.index == 0, last > 0,
                      shorter.anchor.identity.startSample < longer.anchor.identity.startSample,
                      shorter.anchor.recognisedText(at: last, in: shorter.row.text) != nil else { continue }
            }
            if longer.row.isSpellingRevision {
                // The rebind proves only the untouched opening. Use the same
                // granted input pair and keep the revised ending on its row.
                guard linkedInput, match.index == 0, longer.anchor.recognisedRanges.count > 1,
                      shorter.anchor.identity.startSample < longer.anchor.identity.startSample,
                      longer.anchor.recognisedText(at: 0, in: longer.row.text) != nil else { continue }
            }
            if last == 0 {
                guard isGrowingInputReading(shortWords, in: longWords) else { continue }
                result.alternatives[longer.index, default: []].append(Alternative(index: shorter.index))
                continue
            }
            // The earlier draft needs byte-exact fragment lengths to shorten it.
            guard shorter.anchor.identity.startSample < longer.anchor.identity.startSample,
                  match.index == 0,
                  let tail = shorter.anchor.recognisedText(at: last, in: shorter.row.text) else { continue }
            if longWords.starts(with: shortWords), hasUniqueMatch(shortWords, in: longWords) {
                result.tails[shorter.index] = Tail(next: longer.index, suffix: " " + tail)
            } else if let ending = earlierEnding(shortWords, in: longWords, tail: tail) {
                result.tails[shorter.index] = Tail(next: longer.index, suffix: " " + tail, earlierEnding: ending)
            } else if supportsDisputedGrowth(shorter, longer, earlierInput: range, longerInput: match.samples,
                                             tail: tail, short: shortWords, long: longWords) {
                // A matching clock identifies one utterance, not the right
                // spelling. Keep disputed words visible with their own audio.
                let fields = tail.split(whereSeparator: \.isWhitespace)
                guard fields.count == shortWords.count, longWords.count > fields.count else { continue }
                var readings = [String]()
                var start = 0
                while start < shortWords.count {
                    if shortWords[start] == longWords[start] { start += 1; continue }
                    var end = start + 1
                    while end < shortWords.count, shortWords[end] != longWords[end] { end += 1 }
                    readings.append(String(tail[fields[start].startIndex..<fields[end - 1].endIndex]))
                    start = end
                }
                guard !readings.isEmpty, readings.count <= 2, readings.allSatisfy({ $0.utf8.count <= 80 }) else { continue }
                result.tails[shorter.index] = Tail(next: longer.index, suffix: " " + tail, earlierFragment: tail,
                                                  earlierReadings: readings)
            } else if linkedInput,
                      let revision = confirmedRevision(shorter, longer, earlierInput: range,
                                                       longerInput: match.samples, tail: tail) {
                // The additional audio can change both the wording and the
                // number of words. Keep the whole first reading visible. Never
                // assign a time to an inferred word or substitute it in storage.
                result.tails[shorter.index] = Tail(next: longer.index, suffix: " " + tail,
                                                  earlierFragment: tail, earlierReadings: [tail],
                                                  compactEarlierDraft: revision == .compact)
            }
        }
        return result
    }

    private enum ConfirmedRevision {
        case standard, compact
    }

    /// The recorder compared the shorter decoder input with the first samples
    /// of the longer one. Only the shorter input has to fit both recordings.
    /// Require distinctive shared wording so unrelated or repeated phrases
    /// stay as separate readings.
    private static func confirmedRevision(_ earlier: Excerpt, _ later: Excerpt,
                                          earlierInput: Range<Int64>, longerInput: Range<Int64>,
                                          tail: String) -> ConfirmedRevision? {
        let a = earlier.anchor.identity, b = later.anchor.identity
        let end = a.startSample + a.sampleCount
        guard a.sampleRate == 16_000, end - b.startSample == 80_000, end < b.startSample + b.sampleCount,
              longerInput.count <= 80_000, tail.utf8.count <= 256,
              let next = later.anchor.recognisedText(at: 0, in: later.row.text), next.utf8.count <= 512
        else { return nil }
        let before = tail.split(whereSeparator: \.isWhitespace)
        let after = next.split(whereSeparator: \.isWhitespace)
        guard (3...32).contains(before.count), (3...32).contains(after.count),
              !after.starts(with: before) else { return nil }
        if !later.row.isSpellingRevision, earlierInput.count <= 24_000,
           longerInput.count >= 2 * earlierInput.count,
           revisedVeryShortPrefix(tail, next) { return .compact }

        // Longest common contiguous run. Count occurrences on both sides.
        // Backwards iteration keeps the previous row in one bounded array.
        var lengths = Array(repeating: 0, count: after.count + 1)
        var best = 0, bestEnd = 0, ties = 0
        for i in before.indices {
            for j in after.indices.reversed() {
                let length = before[i].utf8.elementsEqual(after[j].utf8) ? lengths[j] + 1 : 0
                lengths[j + 1] = length
                if length > best {
                    best = length
                    bestEnd = i + 1
                    ties = 1
                } else if length == best {
                    ties += 1
                }
            }
        }
        guard ties == 1 else { return nil }
        if best >= 3 {
            let shared = before[(bestEnd - best)..<bestEnd].contains { $0.count >= 5 && $0.allSatisfy(\.isLetter) }
            return shared ? .standard : nil
        }
        guard best == 2, revisedShortOpening(before, after, shorterText: tail, longerText: next) else { return nil }
        return .standard
    }

    /// A short, linked PCM prefix can gain context without retaining a long
    /// exact phrase. Only consider small changes in place around unique words.
    private static func revisedVeryShortPrefix(_ shorterText: String, _ longerText: String) -> Bool {
        let before = shorterText.dropLast().split(separator: " ", omittingEmptySubsequences: false)
        let after = longerText.split(separator: " ", omittingEmptySubsequences: false)
        guard shorterText.hasSuffix("."), (6...10).contains(before.count),
              ((before.count + 2)...32).contains(after.count),
              let first = before.first, after.first == first else { return false }
        let opening = first.hasSuffix(",") ? first.dropLast() : first
        guard opening.utf8.count >= 4, asciiDraftWord(opening, allowsInitialCapital: true),
              before.dropFirst().allSatisfy({ asciiDraftWord($0) }),
              after.prefix(before.count).dropFirst().allSatisfy({ asciiDraftWord($0) }) else { return false }
        var startsSentence = false
        for token in after.dropFirst(before.count) {
            let endsSentence = token.last.map { ".?!".contains($0) } == true
            let letters = endsSentence ? token.dropLast() : token
            guard asciiDraftWord(letters, allowsInitialCapital: startsSentence),
                  !startsSentence || letters.utf8.first.map({ (65...90).contains($0) }) == true else { return false }
            startsSentence = endsSentence
        }

        let oldWords = draftWords(shorterText), newWords = draftWords(longerText)
        let aligned = zip(oldWords, newWords)
        let changes = aligned.enumerated().filter { $0.element.0 != $0.element.1 }
        guard (2...3).contains(changes.count), let firstChange = changes.first, firstChange.offset < 4,
              aligned.allSatisfy({ old, new in
                  !isProtectedOpeningWord(old, additionalWords: protectedPrefixWords) &&
                      !isProtectedOpeningWord(new, additionalWords: protectedPrefixWords)
              }),
              changes.allSatisfy({ index, pair in
                  let (old, new) = pair
                  return index == oldWords.count - 1 ? similarPrefixWords(old, new) : similarInteriorWords(old, new)
              }) else { return false }

        let anchors = aligned.filter { $0.0 == $0.1 && $0.0.utf8.count >= 3 }.map(\.0)
        return anchors.dropFirst().contains { !weakPrefixAnchors.contains($0) } && anchors.allSatisfy { word in
            oldWords.filter { $0 == word }.count == 1 && newWords.filter { $0 == word }.count == 1
        }
    }

    private static let weakPrefixAnchors: Set<String> = [
        "and", "are", "but", "for", "from", "had", "has", "have", "her", "him", "his", "its", "our", "she",
        "that", "the", "their", "them", "then", "there", "these", "they", "this", "those", "was", "were",
        "when", "where", "which", "who", "with", "you", "your"
    ]

    private static let protectedPrefixWords: Set<String> = ["bought", "lost", "paid", "sent", "sold", "spent", "won"]

    private static func similarInteriorWords(_ old: String, _ new: String) -> Bool {
        let a = old.utf8, b = new.utf8
        if a.count == b.count {
            return a.count <= 3 && zip(a, b).filter { $0 != $1 }.count == 1
        }
        if a.count == b.count + 1 { return a.dropLast().elementsEqual(b) }
        return b.count == a.count + 1 && b.dropLast().elementsEqual(a)
    }

    private static func similarPrefixWords(_ old: String, _ new: String) -> Bool {
        let a = old.utf8, b = new.utf8
        guard abs(a.count - b.count) <= 1 else { return false }
        if a.count <= 3, b.count <= 3 { return a.first == b.first || a.last == b.last }
        return a.prefix(2).elementsEqual(b.prefix(2))
    }

    /// Both inputs contain a four-word clause at the same sample. A distinctive
    /// ending and similar openings let the reader show one clause with the full
    /// earlier draft. The words and playback for each original stay available.
    private static func revisedShortOpening(_ before: [Substring], _ after: [Substring],
                                            shorterText: String, longerText: String) -> Bool {
        guard before.count == 4, after.count >= 6, before[2] == after[2], before[3] == after[3],
              asciiDraftWord(before[2]), before[3].hasSuffix("."),
              before[3].count >= 6, asciiDraftWord(before[3].dropLast()),
              before[0].lowercased() != after[0], before[1] != after[1],
              asciiDraftWord(before[0], allowsInitialCapital: true), asciiDraftWord(before[1]),
              asciiDraftWord(after[0]), asciiDraftWord(after[1]),
              after[4].first?.isUppercase == true,
              asciiDraftWord(after[4], allowsInitialCapital: true),
              hasUniqueMatch([String(before[2]), String(before[3].dropLast())], in: draftWords(longerText)),
              !shorterText.utf8.contains(where: { (28...31).contains($0) }),
              !longerText.utf8.contains(where: { (28...31).contains($0) })
        else { return false }
        let nextWord = after[5]
        let nextLetters = nextWord.last.map { ".,;:?!".contains($0) } == true ? nextWord.dropLast() : nextWord
        guard asciiDraftWord(nextLetters, allowsInitialCapital: true) else { return false }

        return zip(before.prefix(2), after.prefix(2)).allSatisfy { old, new in
            let earlier = old.lowercased(), later = String(new)
            return !isProtectedOpeningWord(earlier) && !isProtectedOpeningWord(later) &&
                similarOpeningWords(earlier, later)
        }
    }

    private static func asciiDraftWord(_ token: Substring, allowsInitialCapital: Bool = false) -> Bool {
        guard let first = token.utf8.first else { return false }
        return ((97...122).contains(first) || (allowsInitialCapital && (65...90).contains(first))) &&
            token.utf8.dropFirst().allSatisfy { (97...122).contains($0) }
    }

    private static let protectedOpeningWords: Set<String> = [
        "above", "after", "ahead", "away", "back", "backward", "backwards", "before", "behind", "below", "beneath",
        "beside", "bottom", "down", "east", "eastern", "forward", "forwards", "front", "inside", "left", "lower",
        "north", "northern", "out", "outside", "over", "right", "south", "southern", "top", "under", "up", "upper",
        "west", "western", "within", "northeast", "northeastern", "northwest", "northwestern",
        "southeast", "southeastern", "southwest", "southwestern", "eastbound", "northbound", "southbound", "westbound",
        "can", "could", "may", "might", "must", "ought", "shall", "should", "will", "would"
    ]

    private static func isProtectedOpeningWord(_ word: String, additionalWords: Set<String> = []) -> Bool {
        func protected(_ stem: String) -> Bool {
            protectedDraftWords.contains(stem) || protectedOpeningWords.contains(stem) || additionalWords.contains(stem)
        }

        if protected(word) { return true }
        for suffix in ["s", "es", "d", "ed", "ing", "ies", "ied", "ward", "wards"] where word.hasSuffix(suffix) {
            let stem = word.dropLast(suffix.count)
            if protected(String(stem)) { return true }
            if suffix == "ies" || suffix == "ied" {
                if protected(String(stem) + "y") { return true }
            } else if suffix == "ed" || suffix == "ing" {
                if protected(String(stem) + "e") { return true }
                if stem.last == stem.dropLast().last, protected(String(stem.dropLast())) { return true }
            }
        }
        return false
    }

    private static func similarOpeningWords(_ earlier: String, _ later: String) -> Bool {
        let a = Array(earlier.utf8), b = Array(later.utf8)
        guard (4...12).contains(a.count), (4...12).contains(b.count),
              a.prefix(2).elementsEqual(b.prefix(2)) || a.suffix(2).elementsEqual(b.suffix(2)) else { return false }
        // Use insertions and deletions as the edit budget. Retain at least
        // three letters in order and at least half of each word.
        var longest = Array(repeating: 0, count: b.count + 1)
        for letter in a {
            var diagonal = 0
            for index in b.indices {
                let above = longest[index + 1]
                longest[index + 1] = letter == b[index] ? diagonal + 1 : max(above, longest[index])
                diagonal = above
            }
        }
        let kept = longest[b.count]
        return kept >= 3 && kept * 2 >= max(a.count, b.count) && a.count + b.count - kept * 2 <= 5
    }

    /// Only display a changed ending separately when all the preceding words
    /// of that exact decoder input have a single, unambiguous position. Never
    /// silently replace an amount or an initial. Both raw readings stay linked.
    private static func earlierEnding(_ short: [String], in long: [String], tail: String) -> String? {
        guard (6...32).contains(short.count), long.count > short.count,
              let old = short.last, let raw = tail.split(whereSeparator: \.isWhitespace).last,
              raw.first?.isLowercase == true, old.allSatisfy(\.isLetter) else { return nil }
        let prefix = Array(short.dropLast())
        guard Set(prefix).count >= 4, long.starts(with: prefix),
              hasUniqueMatch(prefix, in: long) else { return nil }
        let current = long[prefix.count]
        guard current != old, current.allSatisfy(\.isLetter), !long.dropFirst(prefix.count).contains(old) else { return nil }
        let unfinished = old.count == 1 && (raw.hasSuffix("...") || raw.hasSuffix("…")) &&
            current.count >= 3 && current.hasPrefix(old)
        let changedEdge = min(current.count, old.count) >= 5 && abs(current.count - old.count) == 1 &&
            (old.hasSuffix(current) || current.hasSuffix(old))
        guard unfinished || changedEdge else { return nil }
        return String(raw)
    }

    private static func draftWords(_ text: String) -> [String] {
        // Search normalisation folds ordinals and strips important signs.
        // Here only closing prose punctuation can be ignored.
        text.split(whereSeparator: \.isWhitespace).map { token in
            var end = token
            while let mark = end.last, ".,;:?!…".contains(mark) { end.removeLast() }
            return (end.isEmpty ? token : end).lowercased()
        }
    }

    /// A draft can disagree with a longer decode of the same input. Require
    /// both full input windows in the physical overlap and independent, unique
    /// word anchors on either side of the uncertain spelling. The older words
    /// remain an explicit alternative and cannot be used as new transcript text.
    private static func supportsDisputedGrowth(_ earlier: Excerpt, _ later: Excerpt,
                                              earlierInput: Range<Int64>, longerInput: Range<Int64>,
                                              tail: String, short: [String], long: [String]) -> Bool {
        let a = earlier.anchor.identity, b = later.anchor.identity
        let earlierEnd = a.startSample + a.sampleCount
        guard earlierEnd - b.startSample == 5 * Int64(a.sampleRate),
              earlierEnd < b.startSample + b.sampleCount,
              longerInput.lowerBound >= b.startSample, longerInput.upperBound <= earlierEnd,
              longerInput.upperBound - earlierInput.upperBound <= Int64(a.sampleRate),
              earlier.row.text.utf8.count <= 2_048, later.row.text.utf8.count <= 2_048,
              later.anchor.recognisedText(at: 0, in: later.row.text) != nil,
              (8...16).contains(short.count), long.count > short.count, long.count <= 24,
              long.last?.allSatisfy(\.isLetter) == true,
              short.filter(isProtectedDraftWord) == long.filter(isProtectedDraftWord) else { return false }
        let raw = tail.split(whereSeparator: \.isWhitespace)
        let leadingCount = zip(short, long).prefix { $0 == $1 }.count
        guard leadingCount >= 4, leadingCount < short.count - 1,
              supportedDraftSpelling(raw[leadingCount], old: short[leadingCount], new: long[leadingCount]) else { return false }
        let followingStart = leadingCount + 1
        let followingCount = zip(short.dropFirst(followingStart), long.dropFirst(followingStart)).prefix { $0 == $1 }.count
        let boundary = followingStart + followingCount
        guard followingCount >= 3 else { return false }
        let matchedWords = leadingCount + followingCount
        if boundary < short.count {
            guard (matchedWords + 1) * 10 >= 7 * short.count,
                  let last = raw.last, last.hasSuffix("...") || last.hasSuffix("…"),
                  let final = short.last else { return false }
            let ending = expandedDraftContraction(final) ?? [final]
            guard let end = long.indices.dropFirst(boundary).first(where: { long[$0...].starts(with: ending) }),
                  end + ending.count < long.count, hasUniqueMatch(ending, in: long),
                  supportsDraftBoundary(short[boundary..<(short.count - 1)], long[boundary..<end]) else { return false }
        }
        let leading = Array(short[..<leadingCount]), following = Array(short[followingStart..<boundary])
        let meaningfulWords = Set((leading + following).filter { $0.count >= 5 && $0.allSatisfy(\.isLetter) })
        let originals = [draftWords(earlier.row.text), draftWords(later.row.text)]
        return meaningfulWords.count >= 3 && originals.allSatisfy {
            hasUniqueMatch(leading, in: $0) && hasUniqueMatch(following, in: $0)
        }
    }

    // Keep the internal disagreement small. An initialism and a spelled word
    // may have the same consonants. For two ordinary words require a common
    // beginning and end as well, so a similar-sounding word alone cannot match.
    private static func supportedDraftSpelling(_ raw: Substring, old: String, new: String) -> Bool {
        let letters = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:?!…"))
        let initialism = (2...4).contains(letters.utf8.count) && letters.utf8.allSatisfy { (65...90).contains($0) }
        guard (4...12).contains(new.utf8.count), new.utf8.allSatisfy({ (97...122).contains($0) }),
              initialism || hasSingleVowelDifference(old, new) else { return false }
        func consonants(_ word: String) -> String {
            let letters = Array(word)
            var result = ""
            for index in letters.indices {
                let letter = letters[index]
                if "aeiou".contains(letter) { continue }
                let next = index + 1 < letters.count ? letters[index + 1] : " "
                let sound = switch letter {
                case "x": "ks"
                case "c": "eiy".contains(next) ? "s" : "k"
                default: String(letter)
                }
                for consonant in sound where result.last != consonant { result.append(consonant) }
            }
            return result
        }
        let key = consonants(old)
        return key.count >= 2 && key == consonants(new)
    }

    private static func hasSingleVowelDifference(_ old: String, _ new: String) -> Bool {
        guard (4...12).contains(old.utf8.count), old.utf8.allSatisfy({ (97...122).contains($0) }),
              old.prefix(3) == new.prefix(3), old.last == new.last, abs(old.count - new.count) == 1 else { return false }
        let shorter = old.count < new.count ? old : new
        let longer = old.count < new.count ? new : old
        let shared = zip(old, new).prefix { $0 == $1 }.count
        guard let added = longer.dropFirst(shared).first, "aeiou".contains(added) else { return false }
        return shorter.dropFirst(shared) == longer.dropFirst(shared + 1)
    }

    private static func expandedDraftContraction(_ word: String) -> [String]? {
        let parts = word.replacingOccurrences(of: "’", with: "'").split(separator: "'", omittingEmptySubsequences: false)
        guard parts.count == 2, ["i", "you", "we", "they"].contains(parts[0]) else { return nil }
        let auxiliary = ["m": "am", "re": "are", "ve": "have", "ll": "will"]
        guard let expanded = auxiliary[String(parts[1])] else { return nil }
        return [String(parts[0]), expanded]
    }

    /// An unfinished clause can split the same initial sound across different
    /// words. Allow only one content word with an intact stem and at most one
    /// connecting word on each side of the comparison.
    private static func supportsDraftBoundary(_ old: ArraySlice<String>, _ new: ArraySlice<String>) -> Bool {
        if old == new { return true }
        guard old.count <= 2, new.count <= 2 else { return false }
        let connectors: Set<String> = ["a", "an", "the", "to", "of", "for", "in", "on", "at", "by", "from", "and", "or", "as"]
        let oldContent = old.filter { !connectors.contains($0) }, newContent = new.filter { !connectors.contains($0) }
        guard oldContent.count == 1, newContent.count == 1, let a = oldContent.first, let b = newContent.first,
              min(a.count, b.count) >= 4, abs(a.count - b.count) <= 3,
              a.allSatisfy(\.isLetter), b.allSatisfy(\.isLetter) else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    private static func isProtectedDraftWord(_ word: String) -> Bool {
        if word.contains(where: { $0.isNumber || "%‰+±−-".contains($0) }) ||
            word.unicodeScalars.contains(where: { $0.properties.generalCategory == .currencySymbol }) { return true }
        let plain = word.trimmingCharacters(in: .punctuationCharacters).replacingOccurrences(of: "’", with: "'")
        return plain.hasSuffix("n't") || protectedDraftWords.contains(plain)
    }

    private static let protectedDraftWords: Set<String> = [
        "no", "not", "never", "neither", "nor", "without", "cannot", "none", "nothing", "nobody", "nowhere", "hardly",
        "dont", "doesnt", "didnt", "cant", "couldnt", "wont", "wouldnt", "shouldnt", "isnt", "arent", "wasnt", "werent",
        "hasnt", "havent", "hadnt", "mustnt",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
        "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion", "trillion",
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "half", "quarter",
        "minus", "negative", "plus", "percent", "percentage", "dollar", "dollars", "cents", "pound", "pounds", "euros",
        "euro", "yen", "rupee", "rupees", "usd", "aud", "cad", "nzd", "eur", "gbp", "jpy", "inr",
        "accept", "allow", "approve", "arm", "authorise", "authorize", "block", "cancel", "charge", "close", "decline",
        "delete", "deny", "disable", "disarm", "enable", "erase", "execute", "grant", "halt", "hold", "kill", "lock",
        "open", "pause", "pay", "publish", "reject", "release", "remove", "reset", "resume", "revoke", "send", "shut",
        "start", "stop", "submit", "transfer", "unlock", "upload", "withdraw"
    ]

    private static func isGrowingInputReading(_ earlier: [String], in later: [String]) -> Bool {
        guard later.count >= earlier.count else { return false }
        let prefix = Array(later.prefix(earlier.count))
        if prefix == earlier { return hasUniqueMatch(prefix, in: later) }
        // Only the last word of the shorter, already located input can be
        // completed or corrected here. A different earlier phrase stays visible.
        guard earlier.count > 1, earlier.dropLast().elementsEqual(prefix.dropLast()),
              let oldEnding = earlier.last, let newEnding = prefix.last,
              oldEnding.allSatisfy(\.isLetter), newEnding.allSatisfy(\.isLetter) else { return false }
        let stem = zip(oldEnding, newEnding).prefix { $0 == $1 }.count
        guard stem >= 4, oldEnding.count - stem <= 1, newEnding.count - stem <= 2 else { return false }
        return hasUniqueMatch(prefix, in: later)
    }

    fileprivate struct Pair: Hashable {
        let earlier: Int64
        let later: Int64
    }

    fileprivate struct Neighbour: Hashable {
        enum ComparisonKind { case recording, sentence, boundarySentence, sentenceToExcerpt, shortReading }
        let pair: Pair
        let kind: ComparisonKind

        init(_ earlier: Recording, _ later: Recording, kind: ComparisonKind) {
            self.pair = Pair(earlier: earlier.row.id, later: later.row.id)
            self.kind = kind
        }
    }

    private struct LocatedSentence {
        let recording: Recording
        let samples: Range<Int64>
    }

    fileprivate struct Match {
        let earlierWords: Range<Int>
        let laterCount: Int
        let alternateEnding: String?
        let candidate: ConversationOverlapCandidate?
    }

    fileprivate struct Comparison {
        let match: Match?
    }

    struct Cache {
        fileprivate var recordings: [Int64: Recording] = [:]
        fileprivate var neighbours: [Neighbour] = []
        fileprivate var comparisons: [Neighbour: Comparison] = [:]
    }

    struct Projection {
        let candidates: [ConversationOverlapCandidate]
        let appliedShortEndings: [ConversationOverlapCandidate]
        let continuations: [Int: Continuation]
        let cache: Cache
    }

    static func project(_ recordings: [Recording], previous: Cache?, proofs: [ConversationOverlapProof],
                        growth: inout Growth) -> Projection {
        let verified = Dictionary(grouping: proofs.prefix(128)) { Pair(earlier: $0.candidate.earlierRowID, later: $0.candidate.laterRowID) }
        var cache = Cache()
        for recording in recordings { cache.recordings[recording.row.id] = recording }
        if let previous, previous.recordings.count == cache.recordings.count,
           cache.recordings.count == recordings.count, recordings.allSatisfy(\.unchanged) {
            cache.neighbours = previous.neighbours
            cache.comparisons = previous.comparisons
        } else {
            cache.neighbours = neighbours(in: recordings)
        }
        var folded = Set(growth.alternatives.values.flatMap { $0.map(\.index) })
        var printedFrom = [Int: Int]()
        var candidates = [ConversationOverlapCandidate]()
        var appliedShortEndings = [ConversationOverlapCandidate]()
        var continuations = [Int: Continuation]()
        for neighbour in cache.neighbours {
            let pair = neighbour.pair
            guard let earlier = cache.recordings[pair.earlier], let later = cache.recordings[pair.later] else { continue }
            if growth.tails[earlier.index]?.next == later.index { continue }
            let endingGrant: ConversationExcerptGrant?
            if neighbour.kind == .shortReading {
                guard let grant = earlier.anchor.excerptGrant, grant.allowsEndingCheck,
                      later.anchor.excerptGrant.map({ $0 == grant }) ?? true else { continue }
                endingGrant = grant
            } else {
                endingGrant = nil
            }
            let comparison: Comparison
            if let cached = cache.comparisons[neighbour] {
                comparison = cached
            } else if earlier.unchanged, later.unchanged, let retained = previous?.comparisons[neighbour] {
                comparison = retained
                cache.comparisons[neighbour] = retained
            } else {
                let match: Match?
                switch neighbour.kind {
                case .recording: match = compareEdges(earlier, later)
                case .sentence, .boundarySentence:
                    match = compareSentences(earlier, later, atBoundary: neighbour.kind == .boundarySentence)
                case .sentenceToExcerpt:
                    match = compareSentenceToExcerpt(earlier, later)
                case .shortReading:
                    match = compareShortReading(earlier, later, shared: later.file.lowerBound..<earlier.file.upperBound)
                }
                comparison = Comparison(match: match)
                cache.comparisons[neighbour] = comparison
            }
            guard let match = comparison.match else { continue }
            var appliedEnding: ConversationOverlapCandidate?
            if let candidate = match.candidate {
                let candidate = endingGrant.map { candidate.bindingEndingGrant($0) } ?? candidate
                guard candidate.allowsCurrentComparison else { continue }
                if candidate.shortReading == nil ||
                    later.anchor.checkedEnding.flatMap(\.candidate).map(candidate.matchesPageEnding) != true {
                    candidates.append(candidate)
                    guard verified[pair]?.contains(where: { $0.candidate == candidate }) == true else { continue }
                }
                if candidate.shortReading != nil { appliedEnding = candidate }
            }
            guard !folded.contains(earlier.index), !folded.contains(later.index),
                  match.earlierWords.lowerBound >= (printedFrom[earlier.index] ?? 0) else { continue }
            if match.laterCount < later.words.count {
                let start = later.wordRanges[match.laterCount].lowerBound
                continuations[later.index] = Continuation(text: String(later.text[start...]))
                printedFrom[later.index] = match.laterCount
            } else if growth.alternatives[later.index] == nil {
                if let appliedEnding {
                    guard appliedEnding.allowsCurrentComparison else { continue }
                    appliedShortEndings.append(appliedEnding)
                    if let spoken = spokenEnding(earlier, later, shared: match.earlierWords,
                                                 printedFrom: printedFrom[earlier.index] ?? 0) {
                        continuations[earlier.index] = Continuation(text: spoken)
                    }
                }
                growth.alternatives[earlier.index, default: []].append(.init(index: later.index, otherEnding: match.alternateEnding))
                folded.insert(later.index)
            }
        }
        return Projection(candidates: candidates, appliedShortEndings: appliedShortEndings,
                          continuations: continuations, cache: cache)
    }

    /// Only a checked, fully folded closing recording can supply the speaker's
    /// own wording here. Keep any earlier overlap cut and both original rows.
    private static func spokenEnding(_ earlier: Recording, _ later: Recording,
                                     shared: Range<Int>, printedFrom: Int) -> String? {
        guard later.words.count == shared.count + 3, printedFrom <= shared.lowerBound else { return nil }
        let left = earlier.spelling(of: shared)
        let right = later.spelling(of: later.words.indices)
        guard left.count == shared.count, right.count == later.words.count,
              ConversationOverlapCandidate.sameTerminalPhrase(left, right),
              let offset = left.firstIndex(where: { $0.hasSuffix(".5") }) else { return nil }
        let token = earlier.wordRanges[shared.lowerBound + offset]
        let phrase = later.wordRanges[offset].lowerBound..<later.wordRanges[offset + 3].upperBound
        let start = printedFrom == 0 ? earlier.text.startIndex : earlier.wordRanges[printedFrom].lowerBound
        return String(earlier.text[start..<token.lowerBound]) + String(later.text[phrase])
            + String(earlier.text[token.upperBound...])
    }

    private static func neighbours(in recordings: [Recording]) -> [Neighbour] {
        let starts = Dictionary(grouping: recordings) { Edge($0.anchor, at: $0.file.lowerBound) }
        let ends = Dictionary(grouping: recordings) { Edge($0.anchor, at: $0.file.upperBound) }
        var splitRecordings = [Edge: [LocatedSentence]]()
        if starts.count < recordings.count {
            for (edge, rows) in starts where rows.count > 1 {
                guard let original = rows.first, ends[Edge(original.anchor, at: original.file.upperBound)]?.count == rows.count else { continue }
                splitRecordings[edge] = orderedSentences(rows, original: original)
            }
        }

        // Visit each original once in sample order. A later fold may only reuse
        // words that remain displayed on the earlier original.
        var neighbours = [Neighbour]()
        for earlier in recordings.sorted(by: { $0.file.lowerBound < $1.file.lowerBound }) {
            let start = Edge(earlier.anchor, at: earlier.file.lowerBound)
            let sharedSamples = 5 * Int64(earlier.anchor.identity.sampleRate)
            let next = Edge(earlier.anchor, at: earlier.file.upperBound - sharedSamples)
            guard let earlyRows = starts[start], earlyRows.first?.row.id == earlier.row.id,
                  ends[Edge(earlier.anchor, at: earlier.file.upperBound)]?.count == earlyRows.count,
                  let laterRows = starts[next], let later = laterRows.first,
                  ends[Edge(later.anchor, at: later.file.upperBound)]?.count == laterRows.count,
                  earlier.row.audioPath != later.row.audioPath,
                  earlier.file.lowerBound < later.file.lowerBound, earlier.file.upperBound < later.file.upperBound,
                  PreparedTranscriptProjection.sameClockOrigin(earlier.anchor.identity.approximateOrigin,
                                                               later.anchor.identity.approximateOrigin) else { continue }
            guard earlier.file.count >= 14 * earlier.anchor.identity.sampleRate else { continue }
            if later.file.count < 14 * later.anchor.identity.sampleRate {
                if earlyRows.count == 1, laterRows.count == 1, earlier.anchor.requiresExactPreviewRange,
                   earlier.row.transcriptionPass == 1 {
                    neighbours.append(Neighbour(earlier, later, kind: .shortReading))
                }
                continue
            }
            // A single timed sentence has the same positioning obligation
            // as the last sentence of a split recording.
            let mixed = laterRows.count == 1 && later.row.transcriptionPass == 1 &&
                later.anchor.requiresExactPreviewRange && earlier.sentenceSamples != nil
            if !mixed, earlyRows.count == 1, laterRows.count == 1, earlier.isWholeRecordingReading, later.isWholeRecordingReading {
                neighbours.append(Neighbour(earlier, later, kind: .recording))
                continue
            }
            let first = earlyRows.count == 1 ? orderedSentences(earlyRows, original: earlier) : splitRecordings[start]
            guard let first else { continue }
            if mixed, let tail = first.last {
                neighbours.append(Neighbour(tail.recording, later, kind: .sentenceToExcerpt))
                continue
            }
            let second = laterRows.count == 1 ? orderedSentences(laterRows, original: later) : splitRecordings[next]
            guard let second else { continue }
            let shared = later.file.lowerBound..<earlier.file.upperBound
            neighbours.append(contentsOf: sentenceNeighbours(first, second, shared: shared))
        }
        return neighbours
    }

    private static func orderedSentences(_ rows: [Recording], original: Recording) -> [LocatedSentence]? {
        var sentences = [LocatedSentence]()
        for row in rows {
            guard row.row.audioPath == original.row.audioPath, row.row.transcriptionPass == original.row.transcriptionPass,
                  row.anchor.identity == original.anchor.identity, let samples = row.sentenceSamples else { return nil }
            sentences.append(LocatedSentence(recording: row, samples: samples))
        }
        sentences.sort { $0.samples.lowerBound < $1.samples.lowerBound }
        guard zip(sentences, sentences.dropFirst()).allSatisfy({ $0.samples.upperBound <= $1.samples.lowerBound }) else { return nil }
        return sentences
    }

    private static func sentenceNeighbours(_ earlier: [LocatedSentence], _ later: [LocatedSentence],
                                           shared: Range<Int64>) -> [Neighbour] {
        var positions = [(earlier: Int, later: Int)]()
        var earlyHits = [Int](repeating: 0, count: earlier.count)
        var lateHits = [Int](repeating: 0, count: later.count)
        var i = 0, j = 0
        // Each side is ordered and has disjoint rows. Reject the entire
        // relationship for a row that overlaps multiple opposing sentences.
        while i < earlier.count, j < later.count {
            let a = earlier[i].samples, b = later[j].samples
            if max(a.lowerBound, b.lowerBound, shared.lowerBound) < min(a.upperBound, b.upperBound, shared.upperBound) {
                positions.append((i, j))
                earlyHits[i] += 1
                lateHits[j] += 1
            }
            if a.upperBound <= b.upperBound { i += 1 }
            if b.upperBound <= a.upperBound { j += 1 }
        }
        guard !positions.isEmpty else { return [] }
        let earlyPhrases = Dictionary(earlier.map { ($0.recording.words, 1) }, uniquingKeysWith: +)
        let latePhrases = Dictionary(later.map { ($0.recording.words, 1) }, uniquingKeysWith: +)
        return positions.compactMap { pair in
            guard earlyHits[pair.earlier] == 1, lateHits[pair.later] == 1 else { return nil }
            let a = earlier[pair.earlier], b = later[pair.later]
            if !sameExactSentenceSamples(a, b, shared: shared) {
                guard earlyPhrases[a.recording.words] == 1, latePhrases[b.recording.words] == 1 else { return nil }
            }
            let boundary = pair.earlier == earlier.count - 1 && pair.later == 0
                && hasUnambiguousBoundary(a, b, shared: shared)
            return Neighbour(a.recording, b.recording, kind: boundary ? .boundarySentence : .sentence)
        }
    }

    private static func hasUnambiguousBoundary(_ earlier: LocatedSentence, _ later: LocatedSentence,
                                               shared: Range<Int64>) -> Bool {
        // The committed pass can rule out overlapping siblings missing from
        // the page. Since its sentences are disjoint, only the closest matters.
        let laterStart = max(later.samples.lowerBound, shared.lowerBound)
        switch earlier.recording.anchor.sentencePosition {
        case .only: break
        case .last(let precedingEnd) where precedingEnd <= laterStart: break
        default: return false
        }
        let earlierEnd = min(earlier.samples.upperBound, shared.upperBound)
        switch later.recording.anchor.sentencePosition {
        case .only: return true
        case .first(let followingStart): return followingStart >= earlierEnd
        default: return false
        }
    }

    private static func sameExactSentenceSamples(_ earlier: LocatedSentence, _ later: LocatedSentence,
                                                 shared: Range<Int64>) -> Bool {
        earlier.samples == later.samples &&
            earlier.recording.anchor.recognisedRanges == [earlier.samples] &&
            later.recording.anchor.recognisedRanges == [later.samples] &&
            shared.lowerBound <= earlier.samples.lowerBound && earlier.samples.upperBound <= shared.upperBound
    }

    private static func compareSentences(_ earlier: Recording, _ later: Recording, atBoundary: Bool) -> Match? {
        guard let a = earlier.sentenceSamples, let b = later.sentenceSamples else { return nil }
        let shared = later.file.lowerBound..<earlier.file.upperBound
        let words = earlier.words
        let allWords = words.indices
        guard max(a.lowerBound, b.lowerBound, shared.lowerBound) < min(a.upperBound, b.upperBound, shared.upperBound) else { return nil }
        if words != later.words {
            // One recording can end mid-sentence while its neighbour carries
            // on. This never gives permission to trim an interior sentence.
            guard atBoundary,
                  let range = matchingEdge(words, later.words, minimum: 2, allowTrailingWord: false,
                                           tailCount: nil, headCount: nil),
                  !earlier.followsNegation(before: range.lowerBound),
                  earlier.spelling(of: range) == later.spelling(of: 0..<range.count) else { return nil }
            return corroboratedMatch(earlier, later, words: range, shared: shared)
        }
        guard (1...24).contains(words.count),
              earlier.spelling(of: allWords) == later.spelling(of: allWords) else { return nil }
        if sameExactSentenceSamples(LocatedSentence(recording: earlier, samples: a),
                                    LocatedSentence(recording: later, samples: b), shared: shared) {
            return Match(earlierWords: allWords, laterCount: words.count, alternateEnding: nil, candidate: nil)
        }
        return corroboratedMatch(earlier, later, words: allWords, shared: shared)
    }

    private static func compareSentenceToExcerpt(_ earlier: Recording, _ later: Recording) -> Match? {
        let sentence = earlier.anchor.samples
        guard earlier.anchor.identity.sampleRate == 16_000, earlier.anchor.recognisedRanges == [sentence],
              Excerpt(index: later.index, row: later.row, anchor: later.anchor) != nil,
              let head = later.edgeInput(leading: true) else { return nil }
        let shared = later.file.lowerBound..<earlier.file.upperBound
        let opening = max(head.samples.lowerBound, shared.lowerBound)
        let lower = max(sentence.lowerBound, opening)
        let upper = min(sentence.upperBound, head.samples.upperBound, shared.upperBound)
        // The committed position also accounts for an earlier sentence missing from the page.
        switch earlier.anchor.sentencePosition {
        case .only: break
        case .last(let precedingEnd) where precedingEnd <= opening: break
        default: return nil
        }
        guard upper - lower >= 8_000,
              let range = matchingEdge(earlier.words, later.words, minimum: 2, allowTrailingWord: false,
                                       tailCount: nil, headCount: head.count) else { return nil }
        // A phrase heard elsewhere in the shared audio cannot verify these two readings.
        return corroboratedMatch(earlier, later, words: range, shared: shared, verificationWindow: lower..<upper)
    }

    private static func compareEdges(_ earlier: Recording, _ later: Recording) -> Match? {
        if let a = earlier.anchor.excerptGrant, let b = later.anchor.excerptGrant, a != b { return nil }
        let shared = later.file.lowerBound..<earlier.file.upperBound
        let tailInput = earlier.edgeInput(leading: false), headInput = later.edgeInput(leading: true)
        // Known decoder runs outside the shared audio cannot read the same moment.
        if let tailInput, !tailInput.samples.overlaps(shared) { return nil }
        if let headInput, !headInput.samples.overlaps(shared) { return nil }
        if let tailInput, let headInput, !tailInput.samples.overlaps(headInput.samples) { return nil }

        // Equal bounds alone do not establish that a spelling revision kept
        // the matching fragment. A later comparison needs fresh audio proof.
        if !earlier.row.isSpellingRevision, !later.row.isSpellingRevision,
           let tailInput, let headInput, tailInput.samples == headInput.samples,
           !earlier.anchor.requiresExactPreviewRange || earlier.anchor.excerptGrant != nil,
           !later.anchor.requiresExactPreviewRange || later.anchor.excerptGrant != nil,
           shared.lowerBound <= tailInput.samples.lowerBound, tailInput.samples.upperBound <= shared.upperBound {
            if let direct = directMatch(earlier, later, tailCount: tailInput.count, headCount: headInput.count) { return direct }
            if earlier.row.transcriptionPass == 1, later.row.transcriptionPass == 1 { return nil }
        }

        let bothFirstPass = earlier.row.transcriptionPass == 1 && later.row.transcriptionPass == 1
        guard let range = matchingEdge(earlier.words, later.words, minimum: 2, allowTrailingWord: bothFirstPass,
                                       tailCount: tailInput?.count, headCount: headInput?.count) else { return nil }
        // A trailing non-match normally stays on screen. Only extend the candidate
        // across a regional variant within both decoder inputs, never into the next
        // utterance. The audio verifier must still hear the entire extended phrase.
        if bothFirstPass, range.count >= 10, range.upperBound == earlier.words.count - 1,
           later.words.indices.contains(range.count), let last = earlier.words.last,
           ConversationOverlapCandidate.regionalSpellings(last, later.words[range.count]) {
            guard range.count < 24, range.count < (headInput?.count ?? later.words.count),
                  !earlier.followsNegation(before: range.lowerBound) else { return nil }
            // Normalisation can drop a minus, a unit or a question mark. Require
            // literal agreement everywhere except the final word itself, including
            // any freestanding symbols between that word and the continuation.
            let a = earlier.spelling(of: range.lowerBound..<earlier.words.count)
            let b = later.spelling(of: 0..<(range.count + 1))
            guard a.dropLast().elementsEqual(b.dropLast()),
                  let old = a.last, let new = b.last, old.hasPrefix(last),
                  new.hasPrefix(later.words[range.count]) else { return nil }
            let punctuation = old.dropFirst(last.count)
            guard ["", ".", ",", "?", "!"].contains(String(punctuation)),
                  new.dropFirst(later.words[range.count].count) == punctuation else { return nil }
            return corroboratedMatch(earlier, later, words: range, shared: shared, extendSpelling: true)
        }
        return corroboratedMatch(earlier, later, words: range, shared: shared)
    }

    /// A flush can start part-way through the penultimate decoder input.
    /// Locate the complete later reading, including that fragment. Never
    /// cut a prefix off a short file or let its duration prove a duplicate.
    private static func compareShortReading(_ earlier: Recording, _ later: Recording,
                                             shared: Range<Int64>) -> Match? {
        let inputs = earlier.anchor.recognisedRanges
        guard (4...24).contains(later.words.count),
              let last = inputs.last, shared.lowerBound <= last.lowerBound, last.upperBound <= shared.upperBound,
              let final = earlier.anchor.recognisedText(at: inputs.count - 1, in: earlier.row.text)
        else { return nil }
        var length = ConversationOverlapCandidate.normalisedWords(final).count
        guard length > 0 else { return nil }
        if inputs.count >= 2 {
            let previous = inputs.count - 2
            if inputs[previous].overlaps(shared), inputs[previous].upperBound <= last.lowerBound,
               let text = earlier.anchor.recognisedText(at: previous, in: earlier.row.text) {
                length += ConversationOverlapCandidate.normalisedWords(text).count
            }
        }
        for count in [later.words.count, later.words.count - 3] where count >= 4 && count <= length && count <= earlier.words.count {
            let range = (earlier.words.count - count)..<earlier.words.count
            let words = Array(earlier.words[range])
            guard !earlier.followsNegation(before: range.lowerBound),
                  hasUniqueMatch(words, in: earlier.words),
                  words == later.words || !earlier.words.indices.contains(where: {
                      earlier.words[$0...].starts(with: later.words)
                  }),
                  let candidate = ConversationOverlapCandidate(storeID: earlier.anchor.storeID, source: earlier.anchor.source,
                      earlierRowID: earlier.row.id, laterRowID: later.row.id, earlierFile: earlier.anchor.identity,
                      laterFile: later.anchor.identity, earlierTextSHA256: ConversationOverlapCandidate.textSHA256(earlier.row.text),
                      laterTextSHA256: ConversationOverlapCandidate.textSHA256(later.row.text), samples: shared,
                      words: words, earlierWords: range, laterWords: later.words.indices, verificationWindow: shared,
                      shortSuffix: (earlier.spelling(of: range), later.spelling(of: later.words.indices))),
                  candidate.shortReading == later.words else { continue }
            return Match(earlierWords: range, laterCount: later.words.count, alternateEnding: nil, candidate: candidate)
        }
        return nil
    }

    /// The discovery tokens discard punctuation. Check the actual displayed
    /// words before hiding anything, even if both recognisers shared an input.
    private static func canJoin(_ earlier: Recording, _ later: Recording, _ range: Range<Int>) -> Bool {
        guard !earlier.followsNegation(before: range.lowerBound) else { return false }
        let a = earlier.spelling(of: range)
        let b = later.spelling(of: 0..<range.count)
        if a == b { return true }
        guard earlier.row.transcriptionPass == 1, later.row.transcriptionPass == 1,
              a.count == b.count else { return false }
        func plain(_ word: Substring) -> String {
            var token = word
            if let last = token.last, ".,!".contains(last) { token = token.dropLast() }
            // Preserve signs, units and questions. Only a bare digit ordinal
            // may match its written form, for example '5th' with 'fifth'.
            if token.first?.isNumber == true, token.allSatisfy({ $0.isNumber || $0.isLetter }) {
                return ConversationOverlapCandidate.normalisedWord(token)
            }
            return String(token)
        }
        return zip(a, b).allSatisfy { $0 == $1 || plain($0) == plain($1) }
    }

    private static func corroboratedMatch(_ earlier: Recording, _ later: Recording, words range: Range<Int>,
                                          shared: Range<Int64>, extendSpelling: Bool = false,
                                          verificationWindow: Range<Int64>? = nil) -> Match? {
        let words = Array(earlier.words[range])
        let earlierRange = range.lowerBound..<(range.upperBound + (extendSpelling ? 1 : 0))
        let laterRange = 0..<earlierRange.count
        guard canJoin(earlier, later, range),
              Set(words).count >= 2, hasUniqueMatch(words, in: earlier.words), hasUniqueMatch(words, in: later.words),
              let candidate = ConversationOverlapCandidate(storeID: earlier.anchor.storeID, source: earlier.anchor.source,
                earlierRowID: earlier.row.id, laterRowID: later.row.id, earlierFile: earlier.anchor.identity,
                laterFile: later.anchor.identity, earlierTextSHA256: ConversationOverlapCandidate.textSHA256(earlier.row.text),
                laterTextSHA256: ConversationOverlapCandidate.textSHA256(later.row.text), samples: shared,
                words: Array(earlier.words[earlierRange]), earlierWords: earlierRange, laterWords: laterRange,
                laterFinalSpelling: extendSpelling ? later.words[range.count] : nil,
                verificationWindow: verificationWindow) else { return nil }
        return Match(earlierWords: earlierRange, laterCount: laterRange.count, alternateEnding: nil, candidate: candidate)
    }

    private static func directMatch(_ earlier: Recording, _ later: Recording, tailCount: Int, headCount: Int) -> Match? {
        if let range = matchingEdge(earlier.words, later.words, minimum: 1, allowTrailingWord: false,
                                    tailCount: tailCount, headCount: headCount),
           range.count == tailCount, range.count == headCount {
            let words = Array(earlier.words[range])
            guard canJoin(earlier, later, range),
                  hasUniqueMatch(words, in: earlier.words), hasUniqueMatch(words, in: later.words) else { return nil }
            return Match(earlierWords: range, laterCount: range.count, alternateEnding: nil, candidate: nil)
        }

        // Only the initial readings can show a conflicting word as an
        // alternative ending from equal decoder inputs.
        guard earlier.row.transcriptionPass == 1, later.row.transcriptionPass == 1,
              (4...24).contains(headCount), tailCount == headCount, headCount == later.words.count,
              earlier.words.last != later.words.last else { return nil }
        let start = earlier.words.count - headCount
        let sharedWords = Array(later.words.dropLast())
        guard canJoin(earlier, later, start..<(earlier.words.count - 1)),
              earlier.words[start..<(earlier.words.count - 1)].elementsEqual(sharedWords),
              hasUniqueMatch(sharedWords, in: earlier.words), hasUniqueMatch(sharedWords, in: later.words) else { return nil }
        let ending = String(later.text[later.wordRanges[headCount - 1]])
        return Match(earlierWords: start..<earlier.words.count, laterCount: headCount, alternateEnding: ending, candidate: nil)
    }

    private static func matchingEdge(_ earlier: [String], _ later: [String], minimum: Int,
                                     allowTrailingWord: Bool, tailCount: Int?, headCount: Int?) -> Range<Int>? {
        let limit = min(24, tailCount ?? earlier.count, headCount ?? later.count)
        guard limit >= minimum else { return nil }
        func match(endingAt end: Int, minimum: Int, limit: Int) -> Range<Int>? {
            for count in stride(from: limit, through: minimum, by: -1) {
                let start = end - count
                // Almost all unrelated edges are rejected by these two words.
                guard earlier[start] == later[0], earlier[end - 1] == later[count - 1],
                      earlier[start..<end].elementsEqual(later.prefix(count)) else { continue }
                return start..<end
            }
            return nil
        }
        let suffix = match(endingAt: earlier.count, minimum: minimum, limit: limit)
        let trailingLimit = min(limit, (tailCount ?? earlier.count) - 1)
        if allowTrailingWord, trailingLimit >= 10,
           let trailing = match(endingAt: earlier.count - 1, minimum: 10, limit: trailingLimit),
           trailing.count > (suffix?.count ?? 0) { return trailing }
        return suffix
    }

    private static func hasUniqueMatch(_ fragment: [String], in words: [String]) -> Bool {
        guard fragment.count <= words.count else { return false }
        var matches = 0
        for start in 0...(words.count - fragment.count)
        where words[start] == fragment[0] && words[start..<(start + fragment.count)].elementsEqual(fragment) {
            matches += 1
            if matches > 1 { return false }
        }
        return matches == 1
    }
}
