import App
import Database
import Foundation
import Shared

/// Organises alternative first-pass readings of intersecting original audio.
/// Neither a word's time nor a new, merged transcript is inferred from the text.
enum ConversationRecordingOverlap {
    struct Recording {
        let index: Int
        fileprivate let path: String
        fileprivate let anchor: ConversationAudioAnchor
        fileprivate let file: Range<Int64>
        fileprivate let timed: Range<Int64>?
        fileprivate let words: [String]
        fileprivate let lastWord: String

        init?(index: Int, row: AudioTranscription?, anchor: ConversationAudioAnchor?) {
            guard let row, let anchor, row.source == anchor.source, let path = row.batchAudioPath,
                  !path.isEmpty, path == row.audioPath, row.transcriptionPass == 1,
                  row.transcriptStatus == "transcribed", row.audioVariant == "raw",
                  !anchor.requiresExactPreviewRange else { return nil }
            let clip = anchor.identity
            let rate = Int64(clip.sampleRate)
            let file = clip.startSample..<(clip.startSample + clip.sampleCount)
            guard (anchor.recognisedRanges.isEmpty && anchor.samples == file) || anchor.recognisedRanges == [anchor.samples],
                  (14 * rate ... 16 * rate).contains(clip.sampleCount), row.text.utf8.count <= 2_048 else { return nil }
            let tokens = row.text.split(whereSeparator: \.isWhitespace).compactMap { token -> (String, String)? in
                let raw = String(token)
                let key = raw.trimmingCharacters(in: .punctuationCharacters).lowercased()
                return key.isEmpty ? nil : (key, raw)
            }
            guard tokens.count <= 96, let last = tokens.last else { return nil }
            self.index = index
            self.path = path
            self.anchor = anchor
            self.file = file
            self.timed = anchor.recognisedRanges.first
            self.words = tokens.map(\.0)
            self.lastWord = last.1
        }
    }

    struct Alternative {
        let index: Int
        let otherEnding: String?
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
        for main in recordings where !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1,
                  let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main),
                  let a = main.timed, let b = later.timed, a == b, main.words == later.words else { continue }
            // A short repeated utterance is folded only with the same recognised
            // samples in both original recordings.
            result[main.index] = [Alternative(index: later.index, otherEnding: nil)]
            used.formUnion([main.index, later.index])
        }
        for main in recordings where main.timed == nil && !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1,
                  let earlier = neighbour(ends[Edge(main, at: main.file.lowerBound + shared)], of: main),
                  let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main),
                  earlier.timed == nil, later.timed == nil,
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
        for main in recordings where main.timed == nil && !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1 else { continue }
            let earlier = neighbour(ends[Edge(main, at: main.file.lowerBound + shared)], of: main)
            let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main)
            let alternatives = [(earlier, true), (later, false)].compactMap { neighbour, leading -> Alternative? in
                guard let neighbour, neighbour.timed == nil, neighbour.words.count < main.words.count,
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
        for main in recordings where main.timed == nil && !used.contains(main.index) {
            let shared = 5 * Int64(main.anchor.identity.sampleRate)
            guard starts[Edge(main, at: main.file.lowerBound)]?.count == 1,
                  let later = neighbour(starts[Edge(main, at: main.file.upperBound - shared)], of: main), later.timed == nil,
                  hasAlternateEnding(earlier: main.words, later: later.words) else { continue }
            // The later file may contain part of a word beyond the earlier file's end.
            // Show its changed ending with its own playback. Keep both complete readings.
            result[main.index] = [Alternative(index: later.index, otherEnding: later.lastWord)]
            used.formUnion([main.index, later.index])
        }
        return result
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
              min(previous.count, ending.count) >= 3, previous != ending,
              previous.utf8.count <= 32, ending.utf8.count <= 32 else { return false }
        let earlierEdge = Array(earlier.suffix(later.count).dropLast())
        let laterEdge = Array(later.dropLast())
        guard let head = earlierEdge.first, head.count >= 4,
              let newHead = laterEdge.first,
              (head == newHead || head + "s" == newHead || newHead + "s" == head),
              earlierEdge.dropFirst().elementsEqual(laterEdge.dropFirst()),
              hasUniqueMatch(earlierEdge, in: earlier) else { return false }
        // A small spelling difference can distinguish two plausible endings.
        // Arbitrarily different words remain independent; neither reading wins an edit.
        let edits = ending.difference(from: previous)
        return edits.insertions.count <= 1 && edits.removals.count <= 1
    }
}
