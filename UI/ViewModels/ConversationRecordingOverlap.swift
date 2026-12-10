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
        fileprivate let anchor: ConversationAudioAnchor
        fileprivate let file: Range<Int64>
        fileprivate let words: [String]
        fileprivate let text: String
        fileprivate let wordRanges: [Range<String.Index>]

        init?(index: Int, row: AudioTranscription?, anchor: ConversationAudioAnchor?, previous: Cache?) {
            guard let row, let anchor, row.source == anchor.source, let path = row.audioPath,
                  !path.isEmpty, row.transcriptionPass == 1, row.audioVariant == "raw", row.sessionID == nil else { return nil }
            if let cached = previous?.recordings[row.id], cached.row == row, cached.anchor == anchor {
                self = cached
                self.index = index
                unchanged = true
                return
            }
            let isExcerpt = WindowedExcerptAudioSelection(row) != nil
            if isExcerpt {
                guard ["pending", "needs_repair", "needs_review"].contains(row.transcriptStatus) else { return nil }
            } else {
                guard path == row.batchAudioPath, ["transcribed", "needs_review"].contains(row.transcriptStatus),
                      !anchor.requiresExactPreviewRange else { return nil }
            }
            let source = anchor.identity
            let rate = Int64(source.sampleRate)
            let file = source.startSample..<(source.startSample + source.sampleCount)
            guard (14 * rate ... 16 * rate).contains(source.sampleCount), row.text.utf8.count <= 2_048,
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
            self.text = text
            words = tokens.map(\.0)
            wordRanges = tokens.map(\.1)
        }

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
            guard let row, let original = WindowedExcerptAudioSelection(row), let anchor, let grant = anchor.excerptGrant,
                  anchor.source == row.source, anchor.requiresExactPreviewRange,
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
            if anchor.recognisedRanges.count == 1 { return ConversationOverlapCandidate.normalisedWords(row.text) }
            guard let text = anchor.recognisedText(at: index, in: row.text) else { return nil }
            return ConversationOverlapCandidate.normalisedWords(text)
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

    /// Same-start, same-grant model-input growth is a revision of one decoder
    /// input. A unique prefix can retain a final-word correction as the input grows.
    static func groups(of excerpts: [Excerpt]) -> [Int: [Alternative]] {
        let inputs = excerpts.flatMap { original in
            original.anchor.recognisedRanges.enumerated().map { (original: original, index: $0.offset, samples: $0.element) }
        }
        let starts = Dictionary(grouping: inputs) { Edge($0.original.anchor, at: $0.samples.lowerBound) }
        var result = [Int: [Alternative]]()
        for shorter in excerpts where shorter.anchor.recognisedRanges.count == 1 {
            let range = shorter.anchor.samples
            guard let matches = starts[Edge(shorter.anchor, at: range.lowerBound)], matches.count == 2,
                  let match = matches.first(where: { $0.samples.upperBound > range.upperBound }) else { continue }
            let longer = match.original
            guard shorter.grant == longer.grant, shorter.original.path != longer.original.path,
                  shorter.original.rowID != longer.original.rowID,
                  shorter.anchor.identity.startSample != longer.anchor.identity.startSample,
                  PreparedTranscriptProjection.sameClockOrigin(shorter.anchor.identity.approximateOrigin, longer.anchor.identity.approximateOrigin),
                  let shortWords = shorter.words(at: 0), !shortWords.isEmpty,
                  let longWords = longer.words(at: match.index), isGrowingInputReading(shortWords, in: longWords) else { continue }
            result[longer.index, default: []].append(Alternative(index: shorter.index))
        }
        return result
    }

    private static func isGrowingInputReading(_ earlier: [String], in later: [String]) -> Bool {
        guard later.count >= earlier.count else { return false }
        let prefix = Array(later.prefix(earlier.count))
        if prefix == earlier { return hasUniqueMatch(prefix, in: later) }
        // Only the last word of the shorter, already located input can be
        // completed or corrected here. A different earlier phrase stays visible.
        guard earlier.count > 1, earlier.dropLast().elementsEqual(prefix.dropLast()),
              let oldEnding = earlier.last, let newEnding = prefix.last else { return false }
        let stem = zip(oldEnding, newEnding).prefix { $0 == $1 }.count
        guard stem >= 4, oldEnding.count - stem <= 1, newEnding.count - stem <= 2 else { return false }
        return hasUniqueMatch(prefix, in: later)
    }

    fileprivate struct Pair: Hashable {
        let earlier: Int64
        let later: Int64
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
        fileprivate var neighbours: [Pair] = []
        fileprivate var comparisons: [Pair: Comparison] = [:]
    }

    struct Projection {
        let candidates: [ConversationOverlapCandidate]
        let continuations: [Int: Continuation]
        let cache: Cache
    }

    static func project(_ recordings: [Recording], previous: Cache?, proofs: [ConversationOverlapProof],
                        alternatives: inout [Int: [Alternative]]) -> Projection {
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
        var folded = Set(alternatives.values.flatMap { $0.map(\.index) })
        var printedFrom = [Int: Int]()
        var candidates = [ConversationOverlapCandidate]()
        var continuations = [Int: Continuation]()
        for key in cache.neighbours {
            guard let earlier = cache.recordings[key.earlier], let later = cache.recordings[key.later] else { continue }
            let comparison: Comparison
            if let cached = cache.comparisons[key] {
                comparison = cached
            } else if earlier.unchanged, later.unchanged, let retained = previous?.comparisons[key] {
                comparison = retained
                cache.comparisons[key] = retained
            } else {
                comparison = Comparison(match: compare(earlier, later))
                cache.comparisons[key] = comparison
            }
            guard let match = comparison.match else { continue }
            if let candidate = match.candidate {
                candidates.append(candidate)
                guard verified[key]?.contains(where: { $0.candidate == candidate }) == true else { continue }
            }
            guard !folded.contains(earlier.index), !folded.contains(later.index),
                  match.earlierWords.lowerBound >= (printedFrom[earlier.index] ?? 0) else { continue }
            if match.laterCount < later.words.count {
                let start = later.wordRanges[match.laterCount].lowerBound
                continuations[later.index] = Continuation(text: String(later.text[start...]))
                printedFrom[later.index] = match.laterCount
            } else if alternatives[later.index] == nil {
                alternatives[earlier.index, default: []].append(.init(index: later.index, otherEnding: match.alternateEnding))
                folded.insert(later.index)
            }
        }
        return Projection(candidates: candidates, continuations: continuations, cache: cache)
    }

    private static func neighbours(in recordings: [Recording]) -> [Pair] {
        let starts = Dictionary(grouping: recordings) { Edge($0.anchor, at: $0.file.lowerBound) }
        let ends = Dictionary(grouping: recordings) { Edge($0.anchor, at: $0.file.upperBound) }
        // Use original sample order rather than the row timestamps. A later
        // fold may only reuse words still displayed on the earlier row.
        return recordings.sorted(by: { $0.file.lowerBound < $1.file.lowerBound }).compactMap { earlier in
            let sharedSamples = 5 * Int64(earlier.anchor.identity.sampleRate)
            guard starts[Edge(earlier.anchor, at: earlier.file.lowerBound)]?.count == 1,
                  ends[Edge(earlier.anchor, at: earlier.file.upperBound)]?.count == 1,
                  let following = starts[Edge(earlier.anchor, at: earlier.file.upperBound - sharedSamples)],
                  following.count == 1, let later = following.first,
                  ends[Edge(later.anchor, at: later.file.upperBound)]?.count == 1,
                  earlier.row.audioPath != later.row.audioPath,
                  earlier.file.lowerBound < later.file.lowerBound, earlier.file.upperBound < later.file.upperBound,
                  PreparedTranscriptProjection.sameClockOrigin(earlier.anchor.identity.approximateOrigin,
                                                               later.anchor.identity.approximateOrigin) else { return nil }
            return Pair(earlier: earlier.row.id, later: later.row.id)
        }
    }

    private static func compare(_ earlier: Recording, _ later: Recording) -> Match? {
        if let a = earlier.anchor.excerptGrant, let b = later.anchor.excerptGrant, a != b { return nil }
        let shared = later.file.lowerBound..<earlier.file.upperBound
        let tailInput = earlier.edgeInput(leading: false), headInput = later.edgeInput(leading: true)
        // Known decoder runs outside the shared audio cannot read the same moment.
        if let tailInput, !tailInput.samples.overlaps(shared) { return nil }
        if let headInput, !headInput.samples.overlaps(shared) { return nil }

        if let tailInput, let headInput, tailInput.samples == headInput.samples,
           !earlier.anchor.requiresExactPreviewRange || earlier.anchor.excerptGrant != nil,
           !later.anchor.requiresExactPreviewRange || later.anchor.excerptGrant != nil,
           shared.lowerBound <= tailInput.samples.lowerBound, tailInput.samples.upperBound <= shared.upperBound {
            return directMatch(earlier, later, tailCount: tailInput.count, headCount: headInput.count)
        }

        guard let range = matchingEdge(earlier.words, later.words, minimum: 2, allowTrailingWord: true,
                                       tailCount: tailInput?.count, headCount: headInput?.count) else { return nil }
        let words = Array(earlier.words[range])
        guard Set(words).count >= 2, hasUniqueMatch(words, in: earlier.words), hasUniqueMatch(words, in: later.words),
              let candidate = ConversationOverlapCandidate(storeID: earlier.anchor.storeID, source: earlier.anchor.source,
                earlierRowID: earlier.row.id, laterRowID: later.row.id, earlierFile: earlier.anchor.identity,
                laterFile: later.anchor.identity, earlierTextSHA256: ConversationOverlapCandidate.textSHA256(earlier.row.text),
                laterTextSHA256: ConversationOverlapCandidate.textSHA256(later.row.text), samples: shared, words: words,
                earlierWords: range, laterWords: 0..<range.count) else { return nil }
        return Match(earlierWords: range, laterCount: range.count, alternateEnding: nil, candidate: candidate)
    }

    private static func directMatch(_ earlier: Recording, _ later: Recording, tailCount: Int, headCount: Int) -> Match? {
        if let range = matchingEdge(earlier.words, later.words, minimum: 1, allowTrailingWord: false,
                                    tailCount: tailCount, headCount: headCount),
           range.count == tailCount, range.count == headCount {
            let words = Array(earlier.words[range])
            guard hasUniqueMatch(words, in: earlier.words), hasUniqueMatch(words, in: later.words) else { return nil }
            return Match(earlierWords: range, laterCount: range.count, alternateEnding: nil, candidate: nil)
        }

        // Equal decoder input samples can establish an alternative ending.
        // Preserve the conflicting word as an explicit alternative and retain
        // the complete saved reading. Internal discrepancies stay separate.
        guard (4...24).contains(headCount), tailCount == headCount, headCount == later.words.count,
              earlier.words.last != later.words.last else { return nil }
        let start = earlier.words.count - headCount
        let sharedWords = Array(later.words.dropLast())
        guard earlier.words[start..<(earlier.words.count - 1)].elementsEqual(sharedWords),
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
