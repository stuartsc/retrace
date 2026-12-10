import App
import Database
import Foundation
import Shared

/// Organises alternative first-pass readings of intersecting original audio.
/// Shared samples constrain text comparisons. The reader never assigns a time to
/// an individual word or changes what was saved for either original.
enum ConversationRecordingOverlap {
    struct Recording {
        let index: Int
        fileprivate let path: String
        fileprivate let anchor: ConversationAudioAnchor
        fileprivate let file: Range<Int64>
        fileprivate let timed: Range<Int64>?
        fileprivate let words: [String]
        fileprivate let text: String
        fileprivate let wordRanges: [Range<String.Index>]
        fileprivate let supportsShortAlternatives: Bool

        fileprivate var lastWord: String { String(text[wordRanges[words.count - 1]]) }

        init?(index: Int, row: AudioTranscription?, anchor: ConversationAudioAnchor?) {
            guard let row, let anchor, row.source == anchor.source, let path = row.audioPath,
                  !path.isEmpty, row.transcriptionPass == 1, row.audioVariant == "raw",
                  row.sessionID == nil else { return nil }
            let isExcerpt = WindowedExcerptAudioSelection(row) != nil
            if isExcerpt {
                guard ["pending", "needs_repair", "needs_review"].contains(row.transcriptStatus) else { return nil }
            } else {
                guard path == row.batchAudioPath, ["transcribed", "needs_review"].contains(row.transcriptStatus),
                      !anchor.requiresExactPreviewRange else { return nil }
            }
            let clip = anchor.identity
            let rate = Int64(clip.sampleRate)
            let file = clip.startSample..<(clip.startSample + clip.sampleCount)
            guard (14 * rate ... 16 * rate).contains(clip.sampleCount), row.text.utf8.count <= 2_048,
                  anchor.recognisedRanges.isEmpty ? anchor.samples == file :
                    isExcerpt || anchor.recognisedRanges == [anchor.samples] else { return nil }
            let text = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokens = Self.tokens(in: text)
            guard !tokens.isEmpty, tokens.count <= 96 else { return nil }
            self.index = index
            self.path = path
            self.anchor = anchor
            self.file = file
            self.timed = anchor.recognisedRanges.first
            self.text = text
            wordRanges = tokens.map(\.range)
            words = tokens.map(\.key)
            supportsShortAlternatives = !isExcerpt && row.transcriptStatus == "transcribed"
        }

        private static func tokens(in text: String) -> [(key: String, range: Range<String.Index>)] {
            text.split(whereSeparator: \.isWhitespace).compactMap { token in
                let key = token.trimmingCharacters(in: .punctuationCharacters).lowercased()
                return key.isEmpty ? nil : (key, token.startIndex..<token.endIndex)
            }
        }

        fileprivate func edgeWordCount(leading: Bool) -> Int? {
            let ranges = anchor.recognisedRanges
            guard ranges.count > 1 else { return words.count }
            guard let index = leading ? ranges.indices.first : ranges.indices.last,
                  let edgeText = anchor.recognisedText(at: index, in: text) else { return nil }
            return Self.tokens(in: edgeText).count
        }
    }

    struct Alternative {
        let index: Int
        var otherEnding: String? = nil
        var otherWording: String? = nil
    }

    struct Continuation {
        let text: String
        let otherWording: String?
    }

    struct Excerpt {
        let index: Int
        fileprivate let original: WindowedExcerptAudioSelection
        fileprivate let anchor: ConversationAudioAnchor
        fileprivate let grant: ConversationExcerptGrant

        init?(index: Int, row: AudioTranscription?, anchor: ConversationAudioAnchor?) {
            guard let row, let original = WindowedExcerptAudioSelection(row), let anchor, let grant = anchor.excerptGrant,
                  anchor.source == row.source, anchor.requiresExactPreviewRange,
                  anchor.recognisedRanges.first?.lowerBound == anchor.samples.lowerBound,
                  anchor.recognisedRanges.last?.upperBound == anchor.samples.upperBound,
                  zip(anchor.recognisedRanges, anchor.recognisedRanges.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else { return nil }
            self.index = index
            self.original = original
            self.anchor = anchor
            self.grant = grant
        }
    }

    private struct Edge: Hashable {
        let store: UUID
        let source: AudioSource
        let generation: UUID
        let continuity: UUID
        let rate: Int
        let sample: Int64

        init(_ record: Recording, at sample: Int64) {
            self.init(record.anchor, at: sample)
        }

        init(_ anchor: ConversationAudioAnchor, at sample: Int64) {
            store = anchor.storeID
            source = anchor.source
            generation = anchor.identity.recordingGeneration
            continuity = anchor.identity.continuityID
            rate = anchor.identity.sampleRate
            self.sample = sample
        }
    }

    /// A fallback window can grow beyond the end of its first AAC. Both archived
    /// texts and actions survive, while the wider input owns the paragraph.
    static func groups(of excerpts: [Excerpt]) -> [Int: [Alternative]] {
        let inputs = excerpts.flatMap { original in original.anchor.recognisedRanges.map { (original: original, samples: $0) } }
        let starts = Dictionary(grouping: inputs) { Edge($0.original.anchor, at: $0.samples.lowerBound) }
        var result = [Int: [Alternative]]()
        // Only fold a single input. An aggregate can contain independent words
        // elsewhere in its original, with no individual word timings to split it.
        for shorter in excerpts where shorter.anchor.recognisedRanges.count == 1 {
            let range = shorter.anchor.samples
            guard let matches = starts[Edge(shorter.anchor, at: range.lowerBound)], matches.count == 2,
                  let longer = matches.first(where: { $0.samples.upperBound > range.upperBound })?.original,
                  shorter.grant == longer.grant, shorter.original.path != longer.original.path,
                  shorter.original.rowID != longer.original.rowID,
                  shorter.anchor.identity.startSample != longer.anchor.identity.startSample,
                  PreparedTranscriptProjection.sameClockOrigin(shorter.anchor.identity.approximateOrigin, longer.anchor.identity.approximateOrigin)
            else { continue }
            // The shared first sample proves both originals contain the passage.
            // Keep the other inputs of the longer original intact as one paragraph.
            result[longer.index, default: []].append(Alternative(index: shorter.index, otherEnding: nil))
        }
        return result
    }

    static func groups(in recordings: [Recording]) -> [Int: [Alternative]] {
        // An ambiguous edge (for example, two sentences from one file) cannot choose either row.
        let starts = Dictionary(grouping: recordings, by: { Edge($0, at: $0.file.lowerBound) })
        let ends = Dictionary(grouping: recordings, by: { Edge($0, at: $0.file.upperBound) })
        var result: [Int: [Alternative]] = [:], used = Set<Int>()
        func neighbour(_ options: [Recording]?, of record: Recording) -> Recording? {
            guard let options, options.count == 1, let next = options.first, next.path != record.path,
                  !used.contains(next.index), PreparedTranscriptProjection.sameClockOrigin(
                    next.anchor.identity.approximateOrigin, record.anchor.identity.approximateOrigin) else { return nil }
            return next
        }
        for main in recordings where main.supportsShortAlternatives && !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1,
                  let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main),
                  later.supportsShortAlternatives, let a = main.timed, let b = later.timed,
                  a == b, main.words == later.words else { continue }
            // A short repeated utterance is folded only with the same recognised
            // samples in both original recordings.
            result[main.index] = [Alternative(index: later.index, otherEnding: nil)]
            used.formUnion([main.index, later.index])
        }
        for main in recordings where main.supportsShortAlternatives && main.timed == nil && !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1,
                  let earlier = neighbour(ends[Edge(main, at: main.file.lowerBound + shared)], of: main),
                  let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main),
                  earlier.supportsShortAlternatives, later.supportsShortAlternatives, earlier.timed == nil, later.timed == nil,
                  distinctive(earlier.words, minimum: 3), distinctive(later.words, minimum: 3),
                  earlier.path != later.path, earlier.words != later.words,
                  earlier.words.count + later.words.count <= main.words.count,
                  main.words.starts(with: earlier.words), main.words.suffix(later.words.count).elementsEqual(later.words),
                  hasUniqueMatch(earlier.words, in: main.words), hasUniqueMatch(later.words, in: main.words)
            else { continue }
            result[main.index] = [earlier, later].map { Alternative(index: $0.index, otherEnding: nil) }
            used.formUnion([earlier.index, main.index, later.index])
        }
        // A page can end between the three recordings. A distinctive, complete
        // reading at the correct edge can be shown with its longer neighbour.
        for main in recordings where main.supportsShortAlternatives && main.timed == nil && !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1 else { continue }
            let earlier = neighbour(ends[Edge(main, at: main.file.lowerBound + shared)], of: main)
            let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main)
            let alternatives = [(earlier, true), (later, false)].compactMap { neighbour, leading -> Alternative? in
                guard let neighbour, neighbour.supportsShortAlternatives, neighbour.timed == nil,
                      neighbour.words.count < main.words.count,
                      distinctive(neighbour.words, minimum: 4),
                      leading ? main.words.starts(with: neighbour.words) : main.words.suffix(neighbour.words.count).elementsEqual(neighbour.words),
                      hasUniqueMatch(neighbour.words, in: main.words) else { return nil }
                return Alternative(index: neighbour.index, otherEnding: nil)
            }
            // If both edges match they must be independently corroborated above.
            guard alternatives.count == 1, let only = alternatives.first else { continue }
            result[main.index] = [only]
            used.formUnion([main.index, only.index])
        }
        for main in recordings where main.supportsShortAlternatives && main.timed == nil && !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1,
                  let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main),
                  later.supportsShortAlternatives, later.timed == nil,
                  hasAlternateEnding(earlier: main.words, later: later.words) else { continue }
            // The later file may contain part of a word beyond the earlier file's end.
            // Show its changed ending with its own playback. Keep both complete readings.
            result[main.index] = [Alternative(index: later.index, otherEnding: later.lastWord)]
            used.formUnion([main.index, later.index])
        }
        return result
    }

    /// Compare only the two edges of consecutive originals. Both excerpts stay
    /// tied to their own saved row. An unprinted prefix is available on that row.
    static func continuations(in recordings: [Recording], alternatives: inout [Int: [Alternative]]) -> [Int: Continuation] {
        let starts = Dictionary(grouping: recordings) { Edge($0, at: $0.file.lowerBound) }
        let ends = Dictionary(grouping: recordings) { Edge($0, at: $0.file.upperBound) }
        var folded = Set(alternatives.values.flatMap { $0.map(\.index) })
        var printedFrom = [Int: Int]()
        var continuations = [Int: Continuation]()
        for earlier in recordings.sorted(by: { $0.file.lowerBound < $1.file.lowerBound }) {
            let sharedSamples = 5 * Int64(earlier.anchor.identity.sampleRate)
            guard !folded.contains(earlier.index), starts[Edge(earlier, at: earlier.file.lowerBound)]?.count == 1,
                  ends[Edge(earlier, at: earlier.file.upperBound)]?.count == 1,
                  let following = starts[Edge(earlier, at: earlier.file.upperBound - sharedSamples)],
                  following.count == 1, let later = following.first, !folded.contains(later.index),
                  ends[Edge(later, at: later.file.upperBound)]?.count == 1, earlier.path != later.path,
                  earlier.file.lowerBound < later.file.lowerBound, earlier.file.upperBound < later.file.upperBound,
                  PreparedTranscriptProjection.sameClockOrigin(earlier.anchor.identity.approximateOrigin,
                                                               later.anchor.identity.approximateOrigin),
                  hasSharedEdgeSamples(earlier, later),
                  let match = alignment(earlier, later), match.earlierStart >= (printedFrom[earlier.index] ?? 0)
            else { continue }
            let changed = match.changedWord.map { String(later.text[later.wordRanges[$0]]) }
            if match.laterCount < later.words.count {
                let start = later.wordRanges[match.laterCount].lowerBound
                continuations[later.index] = Continuation(text: String(later.text[start...]), otherWording: changed)
                printedFrom[later.index] = match.laterCount
            } else if alternatives[later.index] == nil {
                let isEnding = match.changedWord == later.words.count - 1
                alternatives[earlier.index, default: []].append(.init(index: later.index,
                    otherEnding: isEnding ? changed : nil, otherWording: isEnding ? nil : changed))
                folded.insert(later.index)
            }
        }
        return continuations
    }

    private static func hasSharedEdgeSamples(_ earlier: Recording, _ later: Recording) -> Bool {
        if let firstGrant = earlier.anchor.excerptGrant, let secondGrant = later.anchor.excerptGrant,
           firstGrant != secondGrant { return false }
        let tail = earlier.anchor.recognisedRanges.last ?? earlier.file
        let head = later.anchor.recognisedRanges.first ?? later.file
        let lower = max(later.file.lowerBound, tail.lowerBound, head.lowerBound)
        let upper = min(earlier.file.upperBound, tail.upperBound, head.upperBound)
        return upper - lower >= Int64(earlier.anchor.identity.sampleRate)
    }

    private struct Alignment {
        let earlierStart: Int
        let laterCount: Int
        let changedWord: Int?
        let exactWords: Int
        let edits: Int
        let trailingWords: Int
        let hasAlternateEnding: Bool
        var rank: (Int, Int, Int, Int) { (exactWords, hasAlternateEnding ? 1 : 0, -edits, -trailingWords) }
    }

    private static func alignment(_ earlier: Recording, _ later: Recording) -> Alignment? {
        guard let tailWordCount = earlier.edgeWordCount(leading: false),
              let headWordCount = later.edgeWordCount(leading: true) else { return nil }
        let minimum = earlier.timed == nil || later.timed == nil ? 7 : 6
        let maximum = 24
        guard tailWordCount >= minimum, headWordCount >= minimum else { return nil }

        var best: Alignment?
        var ambiguous = false
        for trailingWords in 0...1 {
            let earlierEnd = earlier.words.count - trailingWords
            guard tailWordCount - trailingWords >= minimum else { continue }
            for earlierCount in minimum...min(maximum, tailWordCount - trailingWords) {
                let earlierStart = earlierEnd - earlierCount
                let tail = earlier.words[earlierStart..<earlierEnd]
                let lower = max(minimum, earlierCount - 1), upper = min(maximum, headWordCount, earlierCount + 1)
                guard lower <= upper else { continue }
                for laterCount in lower...upper {
                    // Two untimed whole-file readings can contain separate
                    // repetitions. Require an anchored continuation on one side.
                    guard earlierStart > 0 || laterCount < later.words.count else { continue }
                    let head = later.words.prefix(laterCount)
                    guard let proof = matchEdges(tail, head), proof.exactWords >= minimum,
                          trailingWords == 0 || (proof.edits == 0 && proof.exactWords >= 10),
                          hasUniqueMatch(proof.distinctiveWords, in: earlier.words),
                          hasUniqueMatch(proof.distinctiveWords, in: later.words) else { continue }
                    let ending = proof.changedWord == laterCount - 1
                    if ending, laterCount < later.words.count {
                        guard let a = tail.last, let b = head.last, nearbySpelling(a, b) else { continue }
                    }
                    let match = Alignment(earlierStart: earlierStart, laterCount: laterCount,
                        changedWord: proof.changedWord, exactWords: proof.exactWords, edits: proof.edits,
                        trailingWords: trailingWords, hasAlternateEnding: ending)
                    if let previous = best, previous.rank >= match.rank {
                        if previous.rank == match.rank { ambiguous = true }
                    } else {
                        best = match
                        ambiguous = false
                    }
                }
            }
        }
        return ambiguous ? nil : best
    }

    private static func matchEdges(_ earlier: ArraySlice<String>, _ later: ArraySlice<String>) ->
        (exactWords: Int, edits: Int, changedWord: Int?, distinctiveWords: [String])? {
        let common = min(earlier.count, later.count)
        let prefix = zip(earlier, later).prefix { $0 == $1 }.count
        if prefix == common, earlier.count == later.count {
            let words = Array(later)
            guard distinctiveAnchor(words) else { return nil }
            return (common, 0, nil, words)
        }
        let suffix = zip(earlier.reversed(), later.reversed()).prefix { $0 == $1 }.count
        guard prefix > 0 else { return nil }
        // A single inside edit may be a competing hypothesis. At the end of
        // both readings, retain a differing last word as an alternate ending.
        let sameLength = earlier.count == later.count
        let exact = sameLength ? common - 1 : common
        let lastWordDiffers = sameLength && suffix == 0 && prefix == exact
        guard (suffix > 0 || lastWordDiffers), prefix + suffix >= exact else { return nil }
        let run = Array(prefix >= suffix ? later.prefix(prefix) : later.suffix(suffix))
        guard distinctiveAnchor(run) else { return nil }
        return (exact, 1, earlier.count <= later.count ? prefix : nil, run)
    }

    private static func distinctiveAnchor(_ words: [String]) -> Bool {
        words.count >= 4 && Set(words).count >= max(4, words.count / 2) &&
            words.filter { $0.count >= 4 }.count >= 2
    }

    private static func nearbySpelling(_ first: String, _ second: String) -> Bool {
        guard min(first.count, second.count) >= 3, first.utf8.count <= 32, second.utf8.count <= 32 else { return false }
        let edits = second.difference(from: first)
        return edits.insertions.count <= 1 && edits.removals.count <= 1
    }

    private static func distinctive(_ words: [String], minimum: Int) -> Bool {
        (minimum...20).contains(words.count) && Set(words).count >= 3 && words.contains { $0.count >= 4 }
    }

    private static func hasUniqueMatch(_ fragment: [String], in words: [String]) -> Bool {
        guard fragment.count <= words.count else { return false }
        var matches = 0
        for start in 0...(words.count - fragment.count) where words[start..<(start + fragment.count)].elementsEqual(fragment) {
            matches += 1
            if matches > 1 { return false }
        }
        return matches == 1
    }

    private static func hasAlternateEnding(earlier: [String], later: [String]) -> Bool {
        guard (4...16).contains(later.count), earlier.count > later.count,
              let previous = earlier.last, let ending = later.last,
              previous != ending, nearbySpelling(previous, ending) else { return false }
        let earlierEdge = Array(earlier.suffix(later.count).dropLast())
        let laterEdge = Array(later.dropLast())
        guard let head = earlierEdge.first, head.count >= 4,
              let newHead = laterEdge.first,
              (head == newHead || head + "s" == newHead || newHead + "s" == head),
              earlierEdge.dropFirst().elementsEqual(laterEdge.dropFirst()),
              hasUniqueMatch(earlierEdge, in: earlier) else { return false }
        // A small spelling difference can distinguish two plausible endings.
        // Arbitrarily different words remain independent; neither reading wins an edit.
        return true
    }
}
