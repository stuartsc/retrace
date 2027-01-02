import App
import Database
import Foundation
import Shared

struct ConversationPassage: Identifiable {
    let id: String
    let startedAt: Date
    let source: AudioSource
    var text: String
    let speaker: String?
    let item: LiveTranscriptItem?
    let traceID: UUID?
    var alternatives: [ConversationAlternative] = []
    var originalRecordingWording: String? = nil
    var earlierDraftEnding: String? = nil
    /// The original disputed decoder fragment, available through the draft disclosure.
    var earlierDraftFragment: String? = nil
    var earlierDraftReadings: [String] = []
    /// Only a confirmed expansion of the same short preview can use a compact label.
    /// Its complete first reading remains attached to the earlier recording.
    var compactEarlierDraft = false
    /// A growing draft can still play a verified original that contains all its samples.
    var liveOriginal: AudioTranscription?
    /// A speaker result has its own turn playback and can retain the earlier whole recording.
    var retainedExcerpt: AudioTranscription?
    var isLive: Bool { item == nil }
    var actionItem: LiveTranscriptItem? { item ?? liveOriginal.map { .recording($0) } }
    var isRecordingExcerpt: Bool {
        guard let row = actionItem?.recording else { return false }
        return AudioPreparationMetadata.isWindowedExcerpt(row.qualityFlags)
    }

    /// This is a visual grouping only. Each line keeps its recording, revision
    /// identity, timestamp, accessibility label and actions.
    func continues(_ previous: ConversationPassage?, calendar: Calendar = .current) -> Bool {
        guard let previous, previous.speaker == speaker, previous.source == source,
              previous.isLive == isLive, previous.isRecordingExcerpt == isRecordingExcerpt,
              calendar.isDate(previous.startedAt, equalTo: startedAt, toGranularity: .minute) else { return false }
        return (0...30).contains(previous.startedAt.timeIntervalSince(startedAt))
    }

    fileprivate func identified(by id: String) -> Self {
        .init(id: id, startedAt: startedAt, source: source, text: text,
              speaker: speaker, item: item, traceID: traceID, alternatives: alternatives,
              originalRecordingWording: originalRecordingWording, earlierDraftEnding: earlierDraftEnding,
              earlierDraftFragment: earlierDraftFragment, earlierDraftReadings: earlierDraftReadings,
              compactEarlierDraft: compactEarlierDraft,
              liveOriginal: liveOriginal, retainedExcerpt: retainedExcerpt)
    }
}

struct ConversationAlternative: Identifiable {
    let passage: ConversationPassage
    let anchor: ConversationAudioAnchor
    let otherEnding: String?
    var id: String { passage.id }
}

/// Only the few live insertions change as the recogniser revises its words.
/// Indexing a saved paragraph does not copy the retained history.
struct ConversationPassages: RandomAccessCollection {
    typealias Index = Int
    fileprivate let saved: [ConversationPassage]
    fileprivate let additions: [(position: Int, passage: ConversationPassage)]
    fileprivate let replacements: [Int: ConversationPassage]
    var startIndex: Int { 0 }
    var endIndex: Int { saved.count + additions.count }
    // SwiftUI can ask for every ID just to lay out a handful of visible lines.
    // Resolve directly into a saved row or overlay without copying either it
    // or its (potentially very large) neighbour during that traversal.
    func id(at index: Int) -> String {
        let location = location(of: index)
        if let live = location.live { return additions[live].passage.id }
        return replacements[location.saved]?.id ?? saved[location.saved].id
    }

    private func location(of index: Int) -> (saved: Int, live: Int?) {
        var preceding = 0
        for addition in additions {
            if addition.position == index { return (index - preceding, preceding) }
            if addition.position > index { break }
            preceding += 1
        }
        return (index - preceding, nil)
    }

    subscript(index: Int) -> ConversationPassage {
        let location = location(of: index)
        if let live = location.live { return additions[live].passage }
        return replacements[location.saved] ?? saved[location.saved]
    }
}

private struct ConversationClock: Hashable {
    let store: UUID
    let source: AudioSource
    let recordingGeneration: UUID
    let continuity: UUID
    let rate: Int

    init(_ store: UUID, _ source: AudioSource, _ identity: LiveAudioSampleIdentity) {
        self.store = store; self.source = source
        recordingGeneration = identity.recordingGeneration; continuity = identity.continuityID
        rate = identity.sampleRate
    }
}

private struct ConversationSpan {
    let clock: ConversationClock
    let origin: Date
    let samples: Range<Int64>
    let isWindowedPreview: Bool
}

private struct ConversationBounds: Hashable {
    let clock: ConversationClock
    let samples: Range<Int64>
    init(_ anchor: ConversationAudioAnchor) {
        clock = ConversationClock(anchor.storeID, anchor.source, anchor.identity)
        samples = anchor.identity.startSample..<(anchor.identity.startSample + anchor.identity.sampleCount)
    }
}

private struct SavedPassage {
    var passage: ConversationPassage
    let anchor: ConversationAudioAnchor?
    var retainedExcerptAnchor: ConversationAudioAnchor? = nil
    var canonicalID: String { passage.item?.id ?? passage.id }
    var hasManualWords: Bool {
        if let turn = passage.item?.turn {
            return turn.presentation.wordingRevisions[turn.index] != nil
        }
        return AudioPreparationMetadata.isLocalConfirmedWording(passage.item?.recording?.qualityFlags)
    }
}

/// Scoped to one validated reading snapshot. Only content-free identifiers and
/// sample intervals survive a refresh for matching old and new paragraphs.
@MainActor
final class ConversationReading {
    private struct Preview {
        let id: String
        let span: ConversationSpan
    }
    private struct ReprojectionState {
        let paragraphIDs: [String: String]
        let recentPreviews: [Preview]
    }
    private struct Bucket: Hashable {
        let clock: ConversationClock
        let number: Int64
        static let size: Int64 = 16_000 * 15
    }
    private var recentPreviews: [Preview] = []
    private var saved: [SavedPassage] = []
    private var paragraphs: [ConversationPassage] = []
    var savedCount: Int { currentProjection.paragraphs.count }
    var lastSavedID: String? { currentProjection.paragraphs.last?.id }

    /// Only suppress exact, standalone decoder cues in the conversation.
    /// Mixed speech, deliberate repetition and all original records survive.
    nonisolated static func spokenWords(_ text: String) -> String? {
        TranscriptDisplayText.spokenWords(text)
    }
    private var paragraphIndices = [String: Int]()
    private var passageIDsByRecording = [Int64: String]()
    var recordingPassageIDs: [Int64: String] { currentProjection.passageIDsByRecording }
    private var byItem = [String: Int]()
    private var byRecording = [ConversationBounds: [Int]]()
    private var bySample = [Bucket: [Int]]()
    private let currentEndings: [CheckedRecordingEnding]
    private let appliedShortEndings: [ConversationOverlapCandidate]
    private var reprojectEndings: ((ReprojectionState) -> ConversationReading)?
    private var fallback: ConversationReading?

    var hasPageEndings: Bool { !currentEndings.isEmpty }
    var needsEndingRefresh: Bool {
        currentEndings.contains { $0.candidate == nil } || appliedShortEndings.contains { !$0.allowsCurrentComparison }
    }

    private let overlapCache: ConversationRecordingOverlap.Cache
    private let projectedOverlapCandidates: [ConversationOverlapCandidate]
    var overlapCandidates: [ConversationOverlapCandidate] {
        currentProjection.projectedOverlapCandidates.filter(\.allowsCurrentComparison)
    }
    private var candidatesByPassageID = [String: [ConversationOverlapCandidate]]()

    convenience init(feed: LiveTranscriptFeed = .init(), anchors: [Int64: ConversationAudioAnchor] = [:],
                     previous: ConversationReading? = nil, restoredPassageIDs: [Int64: String] = [:],
                     overlapProofs: [ConversationOverlapProof] = [], preferredPassageID: String? = nil) {
        self.init(feed: feed, anchors: anchors, previous: previous?.currentProjection, restoredPassageIDs: restoredPassageIDs,
                  overlapProofs: overlapProofs, preferredPassageID: preferredPassageID, reprojection: nil)
    }

    private init(feed: LiveTranscriptFeed, anchors: [Int64: ConversationAudioAnchor], previous: ConversationReading?,
                 restoredPassageIDs: [Int64: String], overlapProofs: [ConversationOverlapProof],
                 preferredPassageID: String?, reprojection: ReprojectionState?) {
        currentEndings = anchors.values.compactMap(\.checkedEnding)
        recentPreviews = reprojection?.recentPreviews ?? previous?.recentPreviews ?? []
        let overlaps = Self.groupOverlappingRecordings(Self.highestRevisions(feed.items.compactMap { Self.passage($0, anchors: anchors) }),
            previous: previous?.overlapCache, proofs: overlapProofs)
        saved = overlaps.rows
        overlapCache = overlaps.projection.cache
        projectedOverlapCandidates = overlaps.projection.candidates
        appliedShortEndings = overlaps.projection.appliedShortEndings
        if !currentEndings.isEmpty || !appliedShortEndings.isEmpty {
            // A pinned page can outlive either way of verifying its closing.
            // Reproject the originals with the checks that are still current.
            reprojectEndings = { state in
                let cleared = anchors.mapValues { anchor in
                    var copy = anchor
                    if copy.checkedEnding?.candidate == nil { copy.checkedEnding = nil }
                    return copy
                }
                return ConversationReading(feed: feed, anchors: cleared, previous: nil, restoredPassageIDs: restoredPassageIDs,
                    overlapProofs: overlapProofs, preferredPassageID: preferredPassageID, reprojection: state)
            }
        }
        for index in saved.indices {
            let item = saved[index]
            byItem[item.canonicalID] = index
            for alternative in item.passage.alternatives {
                if let itemID = alternative.passage.item?.id { byItem[itemID] = index }
            }
            guard let anchor = item.anchor else { continue }
            let key = ConversationBounds(anchor)
            byRecording[key, default: []].append(index)
            for indexed in [anchor, item.retainedExcerptAnchor].compactMap({ $0 }) {
                guard !indexed.recognisedRanges.isEmpty || !indexed.nativeUpdateRanges.isEmpty else { continue }
                for number in (indexed.samples.lowerBound / Bucket.size)...((indexed.samples.upperBound - 1) / Bucket.size) {
                    let bucket = Bucket(clock: key.clock, number: number)
                    if bySample[bucket]?.last != index { bySample[bucket, default: []].append(index) }
                }
            }
        }
        let earlier = Dictionary(grouping: recentPreviews.compactMap { entry in
            (uniqueSavedIndex(for: entry.span) ?? extendingExcerpt(for: entry.span)).map { ($0, entry) }
        }, by: { $0.0 })
        let retainedIDs = Set(reprojection.map { Array($0.paragraphIDs.values) } ?? [])
        var proposed = [String?]()
        for index in saved.indices {
            let item = saved[index]
            if let inherited = reprojection?.paragraphIDs[item.canonicalID] {
                proposed.append(inherited)
                continue
            }
            var inherited = previous.flatMap { Self.predecessor(of: item, previous: $0, preferred: preferredPassageID) }
            if let row = item.passage.item?.recording ?? item.passage.retainedExcerpt, let restored = restoredPassageIDs[row.id],
               inherited == nil || inherited != preferredPassageID {
                inherited = restored
            } else if inherited == nil {
                let priorSlots = Set(item.passage.alternatives.compactMap { alternate in
                    (alternate.passage.item?.recording ?? alternate.passage.retainedExcerpt).flatMap { restoredPassageIDs[$0.id] }
                })
                if priorSlots.count == 1 { inherited = priorSlots.first }
            }
            if inherited == nil, let anchor = item.anchor {
                let certain = earlier[index]?.map(\.1) ?? []
                if certain.count == 1, let preview = certain.first { inherited = preview.id }
                else if let preview = certain.first(where: { Self.matchesExactPreviewRange($0.span, in: anchor) }) {
                    inherited = preview.id
                }
            }
            // A restored alternate cannot compete with the paragraph that
            // already owns this visible ID.
            proposed.append(inherited.flatMap { retainedIDs.contains($0) ? nil : $0 })
        }
        let counts = Dictionary(proposed.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        for index in saved.indices {
            guard let inherited = proposed[index], counts[inherited] == 1,
                  byItem[inherited] == nil || byItem[inherited] == index else { continue }
            saved[index].passage = saved[index].passage.identified(by: inherited)
        }
        paragraphs = saved.map(\.passage)
        paragraphIndices = Dictionary(uniqueKeysWithValues: paragraphs.indices.map { (paragraphs[$0].id, $0) })
        for passage in paragraphs {
            if let row = passage.item?.recording ?? passage.retainedExcerpt { passageIDsByRecording[row.id] = passage.id }
            for alternative in passage.alternatives {
                if let row = alternative.passage.item?.recording ?? alternative.passage.retainedExcerpt {
                    passageIDsByRecording[row.id] = passage.id
                }
            }
        }
        for candidate in projectedOverlapCandidates {
            let earlier = passageIDsByRecording[candidate.earlierRowID]
            let later = passageIDsByRecording[candidate.laterRowID]
            if let earlier { candidatesByPassageID[earlier, default: []].append(candidate) }
            if let later, earlier != later { candidatesByPassageID[later, default: []].append(candidate) }
        }
    }

    func overlapCandidates(forPassageID id: String) -> [ConversationOverlapCandidate] {
        (currentProjection.candidatesByPassageID[id] ?? []).filter(\.allowsCurrentComparison)
    }

    private var currentProjection: ConversationReading {
        guard needsEndingRefresh, let reprojectEndings else { return self }
        if let fallback, !fallback.needsEndingRefresh { return fallback }
        let shown = fallback ?? self
        let ids = Dictionary(shown.saved.map { ($0.canonicalID, $0.passage.id) }, uniquingKeysWith: { current, _ in current })
        let replacement = reprojectEndings(.init(paragraphIDs: ids, recentPreviews: shown.recentPreviews)).currentProjection
        fallback = replacement
        return replacement
    }

    private struct LocatedPassage: Hashable {
        let recording: ConversationBounds
        let samples: Range<Int64>
    }

    /// Speaker metadata may replace the recording row without changing a word.
    /// Only its proven original owns the decoder inputs. Never apply their
    /// byte offsets to edited text, a second voice, or a partial speaker read.
    private static func excerptInput(_ saved: SavedPassage) -> (AudioTranscription, ConversationAudioAnchor)? {
        if let row = saved.passage.item?.recording, let anchor = saved.anchor {
            return (row, anchor)
        }
        guard let row = saved.passage.retainedExcerpt, let original = saved.retainedExcerptAnchor,
              let anchor = saved.anchor, let item = saved.passage.item,
              let result = item.turn?.presentation ?? item.original?.presentation,
              result.wordingRevisions.isEmpty, result.firstPassReferences.count == 1,
              result.nativeStoreID == original.storeID, result.enhancement.captureTrack == row.source,
              PreparedTranscriptProjection.coversOriginal(result),
              result.enhancement.turns.count == (item.turn == nil ? 0 : 1),
              item.turn?.turn.speakerStatus != .overlap,
              encloses(anchor.samples, original.samples),
              result.enhancement.enhancedText.utf8.elementsEqual(row.text.utf8),
              saved.passage.text.utf8.elementsEqual(row.text.utf8) else { return nil }
        // Both projections that attach a retained excerpt have already
        // revalidated the current first-pass receipt for this native row.
        return (row, original)
    }

    private static func groupOverlappingRecordings(_ source: [SavedPassage], previous: ConversationRecordingOverlap.Cache?,
        proofs: [ConversationOverlapProof]) -> (rows: [SavedPassage], projection: ConversationRecordingOverlap.Projection) {
        let recordings = source.indices.compactMap { index in
            ConversationRecordingOverlap.Recording(index: index, row: source[index].passage.item?.recording,
                                                   anchor: source[index].anchor, previous: previous)
        }
        let excerpts = source.indices.compactMap { index -> ConversationRecordingOverlap.Excerpt? in
            guard let (row, anchor) = excerptInput(source[index]) else { return nil }
            return .init(index: index, row: row, anchor: anchor)
        }
        var growth = ConversationRecordingOverlap.groups(of: excerpts)
        let overlap = ConversationRecordingOverlap.project(recordings, previous: previous, proofs: proofs, growth: &growth)
        guard !growth.alternatives.isEmpty || !growth.tails.isEmpty || !overlap.continuations.isEmpty else { return (source, overlap) }
        var rows = source, folded = Set<Int>()
        for (index, continuation) in overlap.continuations {
            rows[index].passage.originalRecordingWording = source[index].passage.text
            rows[index].passage.text = continuation.text
        }
        for (primary, alternatives) in growth.alternatives {
            for alternative in alternatives {
                let original = source[alternative.index]
                guard let anchor = original.anchor else { continue }
                let passage = original.passage.identified(by: "alternative:" + original.canonicalID)
                rows[primary].passage.alternatives.append(.init(passage: passage, anchor: anchor, otherEnding: alternative.otherEnding))
                folded.insert(alternative.index)
            }
        }
        for (index, end) in growth.tails where !folded.contains(index) && !folded.contains(end.next) {
            let text = rows[index].passage.text
            guard text.utf8.count > end.suffix.utf8.count,
                  text.utf8.suffix(end.suffix.utf8.count).elementsEqual(end.suffix.utf8),
                  let prefix = String(bytes: text.utf8.dropLast(end.suffix.utf8.count), encoding: .utf8),
                  let earlierSpeech = Self.spokenWords(prefix) else { continue }
            rows[index].passage.originalRecordingWording = source[index].passage.text
            rows[index].passage.text = earlierSpeech
            rows[index].passage.earlierDraftEnding = end.earlierEnding
            rows[index].passage.earlierDraftFragment = end.earlierFragment
            rows[index].passage.earlierDraftReadings = end.earlierReadings
            rows[index].passage.compactEarlierDraft = end.compactEarlierDraft
        }
        return (rows.indices.compactMap { folded.contains($0) ? nil : rows[$0] }, overlap)
    }

    /// The local refiner and the speaker worker can publish independently. A
    /// single matched speaker turn may name the same timed local text. Distinct
    /// speakers or ambiguous segmentation keep their separate evidence actions.
    private static func highestRevisions(_ input: [SavedPassage]) -> [SavedPassage] {
        var buckets = [LocatedPassage: [Int]]()
        for index in input.indices {
            // Spelling revisions retain a decoder input window without sentence timing.
            guard input[index].passage.item?.recording?.isSpellingRevision != true,
                  let anchor = input[index].anchor, anchor.recognisedRanges == [anchor.samples] else { continue }
            let key = LocatedPassage(recording: ConversationBounds(anchor), samples: anchor.samples)
            buckets[key, default: []].append(index)
        }
        var result = input, omitted = Set<Int>()
        for candidates in buckets.values where candidates.count == 2 {
            guard let sentence = candidates.first(where: { input[$0].passage.item?.recording != nil }),
                  let turn = candidates.first(where: { input[$0].passage.item?.turn != nil }),
                  let row = input[sentence].passage.item?.recording,
                  let entry = input[turn].passage.item?.turn,
                  let a = input[sentence].anchor, let b = input[turn].anchor,
                  PreparedTranscriptProjection.sameClockOrigin(a.identity.approximateOrigin, b.identity.approximateOrigin) else { continue }
            if row.transcriptionPass == 1 {
                guard entry.presentation.firstPassReferences.contains(where: {
                    (try? CompanionTranscriptSnapshot.matchesFirstPass($0, record: row, nativeStoreID: b.storeID)) == true
                }) else { continue }
            }
            let speakerPass = entry.presentation.processingStage == .repair ? 3 : 2
            // A speaker name is independent of the words. An exact edit wins
            // over an automatic reading. Equally ranked recognisers disagreeing
            // about the words cannot overwrite a verified local sentence.
            let localEdit = input[sentence].hasManualWords
            let turnEdit = input[turn].hasManualWords
            let identical = input[sentence].passage.text.utf8.elementsEqual(input[turn].passage.text.utf8)
            if localEdit && turnEdit && !identical { continue }
            let prefersSpeaker = turnEdit || (!localEdit && (row.transcriptionPass < speakerPass ||
                (row.transcriptionPass == speakerPass && identical)))
            if prefersSpeaker {
                if turnEdit, row.transcriptionPass > 1, row.audioPath != nil || row.batchAudioPath != nil {
                    // Keep native playback. The edited turn cannot borrow the
                    // earlier text or its input offsets to shorten a neighbour.
                    result[turn].passage.retainedExcerpt = row
                } else if AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags), WindowedExcerptAudioSelection(row) != nil {
                    result[turn].passage.retainedExcerpt = row
                    if a.requiresExactPreviewRange { result[turn].retainedExcerptAnchor = a }
                }
                omitted.insert(sentence)
            } else {
                let chosen = input[sentence].passage
                result[sentence].passage = .init(id: chosen.id, startedAt: chosen.startedAt, source: chosen.source,
                    text: chosen.text, speaker: input[turn].passage.speaker, item: chosen.item, traceID: nil)
                omitted.insert(turn)
            }
        }
        return omitted.isEmpty ? result : result.indices.compactMap { omitted.contains($0) ? nil : result[$0] }
    }

    private static func predecessor(of item: SavedPassage, previous: ConversationReading, preferred: String?) -> String? {
        func earlierSlot(for id: String, anchor: ConversationAudioAnchor?) -> String? {
            guard let index = previous.byItem[id] else { return nil }
            let prior = previous.saved[index]
            let priorAnchor = prior.canonicalID == id ? prior.anchor :
                prior.passage.alternatives.first(where: { $0.passage.item?.id == id })?.anchor
            if let current = anchor, let old = priorAnchor {
                guard ConversationBounds(current) == ConversationBounds(old),
                      PreparedTranscriptProjection.sameClockOrigin(current.identity.approximateOrigin, old.identity.approximateOrigin) else { return nil }
            }
            return prior.passage.id
        }
        let primarySlot = earlierSlot(for: item.canonicalID, anchor: item.anchor)
        if let primarySlot, preferred == nil || preferred == primarySlot { return primarySlot }
        let priorSlots = Set(item.passage.alternatives.compactMap { alternative in
            alternative.passage.item.flatMap { earlierSlot(for: $0.id, anchor: alternative.anchor) }
        })
        if let preferred, priorSlots.contains(preferred) { return preferred }
        if let primarySlot { return primarySlot }
        if priorSlots.count == 1 { return priorSlots.first }
        let presentation = item.passage.item?.turn?.presentation ?? item.passage.item?.original?.presentation
        if let anchor = item.anchor, let candidates = previous.byRecording[ConversationBounds(anchor)] {
            let prior = candidates.filter { index in
                let candidate = previous.saved[index]
                guard let old = candidate.anchor, PreparedTranscriptProjection.sameClockOrigin(
                    old.identity.approximateOrigin, anchor.identity.approximateOrigin) else { return false }
                if let presentation, let row = candidate.passage.item?.recording,
                   AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags) {
                    return presentation.firstPassReferences.contains {
                        (try? CompanionTranscriptSnapshot.matchesFirstPass($0, record: row, nativeStoreID: presentation.nativeStoreID)) == true
                    }
                }
                return true
            }
            let exact = prior.filter { previous.saved[$0].anchor?.samples == anchor.samples }
            if exact.count == 1 { return previous.saved[exact[0]].passage.id }
            let related = prior.filter { index in
                guard let old = previous.saved[index].anchor else { return false }
                return old.recognisedRanges.count == 1 && anchor.recognisedRanges.count == 1 &&
                    (Self.encloses(old.recognisedRanges[0], anchor.recognisedRanges[0]) ||
                     Self.encloses(anchor.recognisedRanges[0], old.recognisedRanges[0]))
            }
            if related.count == 1 { return previous.saved[related[0]].passage.id }
        }
        // The exact current first-pass receipt also covers rows without PCM metadata.
        guard let presentation,
              item.passage.item?.turn == nil || presentation.enhancement.turns.count == 1,
              PreparedTranscriptProjection.coversOriginal(presentation), presentation.firstPassReferences.count == 1,
              let reference = presentation.firstPassReferences.first,
              let index = previous.byItem["recording:\(reference.source.rawValue):\(reference.rowID)"] else { return nil }
        let prior = previous.saved[index].passage
        let row = prior.item?.recording?.id == reference.rowID ? prior.item?.recording :
            prior.alternatives.compactMap { $0.passage.item?.recording }.first { $0.id == reference.rowID }
        guard let row, (try? CompanionTranscriptSnapshot.matchesFirstPass(reference, record: row,
            nativeStoreID: presentation.nativeStoreID)) == true else { return nil }
        return prior.id
    }

    private static func passage(_ item: LiveTranscriptItem, anchors: [Int64: ConversationAudioAnchor]) -> SavedPassage? {
        guard LiveTranscriptFeed.savedWords(in: item) != nil else { return nil }
        let text: String, source: AudioSource
        var speaker: String?, anchor: ConversationAudioAnchor?
        switch item {
        case .recording(let row):
            text = row.text; source = row.source
            if let proof = anchors[row.id], proof.source == source { anchor = proof }
        case .turn(let entry):
            guard let resolved = entry.resolvedTurn else { return nil }
            text = entry.turn.text; source = resolved.source
            if resolved.speakerStatus != .unknown { speaker = resolved.displayLabel }
            let identity = resolved.sourceIdentity
            let original = entry.presentation.firstPassSourceIdentity
            if identity.isValid, original.isValid,
               ConversationClock(entry.reference.nativeStoreID, source, original) == ConversationClock(entry.reference.nativeStoreID, source, identity),
               PreparedTranscriptProjection.sameClockOrigin(original.approximateOrigin, identity.approximateOrigin) {
                anchor = .init(storeID: entry.reference.nativeStoreID, source: source, identity: original,
                               samples: identity.startSample..<(identity.startSample + identity.sampleCount))
            }
        case .original(let original):
            let presentation = original.presentation
            text = presentation.enhancement.enhancedText; source = presentation.enhancement.captureTrack
            let identity = presentation.enhancement.sourceIdentity
            if identity.isValid, PreparedTranscriptProjection.coversOriginal(presentation) {
                // Recording-level words without turn timings cannot displace an utterance.
                let recording = presentation.firstPassSourceIdentity
                anchor = .init(storeID: presentation.nativeStoreID, source: source, identity: recording,
                               samples: recording.startSample..<(recording.startSample + recording.sampleCount), recognisedRanges: [])
            }
        }
        guard let words = (item.recording != nil ? spokenWords(text) : LiveTranscriptFeed.readableWords(text)) else { return nil }
        let retainedExcerpt = item.turn?.retainedExcerpt ?? item.original?.retainedExcerpt
        let retainedExcerptAnchor = retainedExcerpt.flatMap { row -> ConversationAudioAnchor? in
            guard let anchor, let original = anchors[row.id], original.requiresExactPreviewRange,
                  ConversationBounds(original) == ConversationBounds(anchor),
                  PreparedTranscriptProjection.sameClockOrigin(original.identity.approximateOrigin,
                    anchor.identity.approximateOrigin) else { return nil }
            return original
        }
        return .init(passage: .init(id: item.id, startedAt: item.startedAt, source: source, text: words,
                                    speaker: speaker, item: item, traceID: nil, retainedExcerpt: retainedExcerpt), anchor: anchor,
                     retainedExcerptAnchor: retainedExcerptAnchor)
    }

    private static func encloses(_ outer: Range<Int64>, _ inner: Range<Int64>) -> Bool {
        outer.lowerBound <= inner.lowerBound && inner.upperBound <= outer.upperBound
    }

    private static func matchesExactPreviewRange(_ span: ConversationSpan, in anchor: ConversationAudioAnchor) -> Bool {
        anchor.recognisedRanges.contains(span.samples) ||
            (!span.isWindowedPreview && anchor.nativeUpdateRanges.contains(span.samples))
    }

    private static func matchesExactPreviewRange(_ span: ConversationSpan, in passage: SavedPassage) -> Bool {
        if let anchor = passage.anchor, matchesExactPreviewRange(span, in: anchor) { return true }
        return span.isWindowedPreview && passage.retainedExcerptAnchor?.recognisedRanges.contains(span.samples) == true
    }

    private func uniqueSavedIndex(for span: ConversationSpan) -> Int? {
        let bucket = Bucket(clock: span.clock, number: span.samples.lowerBound / Bucket.size)
        let candidates = (bySample[bucket] ?? []).filter { index in
            guard let anchor = saved[index].anchor, PreparedTranscriptProjection.sameClockOrigin(anchor.identity.approximateOrigin, span.origin) else { return false }
            if Self.matchesExactPreviewRange(span, in: saved[index]) { return true }
            if span.isWindowedPreview, let original = saved[index].retainedExcerptAnchor,
               original.recognisedRanges.contains(where: { $0.lowerBound == span.samples.lowerBound && span.samples.upperBound < $0.upperBound }) {
                return true
            }
            if !anchor.requiresExactPreviewRange { return anchor.recognisedRanges.contains { Self.encloses($0, span.samples) } }
            // A saved revision of the same growing fallback input can reach the reader
            // while its shorter live prefix is still on screen. A native utterance or
            // speech in the gap between two saved inputs stays independent.
            return span.isWindowedPreview && saved[index].passage.item?.recording.flatMap(WindowedExcerptAudioSelection.init) != nil &&
                anchor.recognisedRanges.contains { $0.lowerBound == span.samples.lowerBound && span.samples.upperBound < $0.upperBound }
        }
        if candidates.count == 1 { return candidates[0] }
        let exact = candidates.filter { Self.matchesExactPreviewRange(span, in: saved[$0]) }
        return exact.count == 1 ? exact[0] : nil
    }

    /// Only an exact model-input prefix can be the earlier draft of this growing window.
    /// An enclosing file, a wall time or a matching word cannot establish this relationship.
    private func extendingExcerpt(for span: ConversationSpan) -> Int? {
        guard span.isWindowedPreview else { return nil }
        let bucket = Bucket(clock: span.clock, number: span.samples.lowerBound / Bucket.size)
        let candidates = (bySample[bucket] ?? []).filter { index in
            guard let (row, anchor) = Self.excerptInput(saved[index]),
                  anchor.requiresExactPreviewRange, anchor.recognisedRanges == [anchor.samples],
                  anchor.samples.lowerBound == span.samples.lowerBound, anchor.samples.upperBound < span.samples.upperBound,
                  span.samples.upperBound <= anchor.identity.startSample + anchor.identity.sampleCount,
                  PreparedTranscriptProjection.sameClockOrigin(anchor.identity.approximateOrigin, span.origin) else { return false }
            return WindowedExcerptAudioSelection(row) != nil
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// A final quiet buffer can extend the same decoder input without changing
    /// a word. The entire saved paragraph and its other inputs are still current.
    private func unchangedFinalExcerpt(for span: ConversationSpan, grant: ConversationExcerptGrant?, words: String) -> Int? {
        guard span.isWindowedPreview, let grant else { return nil }
        let bucket = Bucket(clock: span.clock, number: span.samples.lowerBound / Bucket.size)
        let candidates = (bySample[bucket] ?? []).filter { index in
            guard let (recording, anchor) = Self.excerptInput(saved[index]), anchor.requiresExactPreviewRange, anchor.excerptGrant == grant,
                  anchor.recognisedRanges.count > 1, let last = anchor.recognisedRanges.last,
                  last.lowerBound == span.samples.lowerBound, last.upperBound < span.samples.upperBound,
                  span.samples.upperBound <= anchor.identity.startSample + anchor.identity.sampleCount,
                  PreparedTranscriptProjection.sameClockOrigin(anchor.identity.approximateOrigin, span.origin) else { return false }
            return WindowedExcerptAudioSelection(recording) != nil
        }
        guard candidates.count == 1, let index = candidates.first, let (recording, anchor) = Self.excerptInput(saved[index]),
              let lastWords = anchor.recognisedText(at: anchor.recognisedRanges.count - 1, in: recording.text),
              lastWords.utf8.elementsEqual(words.utf8) else { return nil }
        return index
    }

    func rows(live: [LiveConversationLine], includeSaved: Bool = true) -> ConversationPassages {
        let projection = currentProjection
        if projection !== self { return projection.rows(live: live, includeSaved: includeSaved) }
        var pending: [(passage: ConversationPassage, span: ConversationSpan?, covered: Int?, growing: Int?)] = []
        for line in live {
            let update = line.update, identity = update.source
            guard identity.isValid, update.startSample >= identity.startSample, update.endSample > update.startSample,
                  let words = Self.spokenWords(update.text) else { continue }
            let stream = "\(line.storeID?.uuidString ?? "unbound"):\(line.source.rawValue):\(identity.recordingGeneration):\(identity.continuityID)"
            let id = "live:\(stream):" + (update.previewTraceID?.uuidString ?? String(update.startSample))
            let span = line.storeID.map { ConversationSpan(clock: .init($0, line.source, identity), origin: identity.approximateOrigin,
                                                           samples: update.startSample..<update.endSample, isWindowedPreview: line.isWindowedPreview) }
            if let span {
                recentPreviews.removeAll { $0.id == id }
                recentPreviews.append(.init(id: id, span: span))
                if recentPreviews.count > 32 { recentPreviews.removeFirst() }
            }
            let passage = ConversationPassage(id: id, startedAt: line.approximateStart, source: line.source,
                                              text: words, speaker: nil, item: nil, traceID: update.previewTraceID)
            let covered = includeSaved ? span.flatMap { uniqueSavedIndex(for: $0) ??
                unchangedFinalExcerpt(for: $0, grant: update.excerptGrant, words: words) } : nil
            let growing = includeSaved && covered == nil ? span.flatMap(extendingExcerpt) : nil
            pending.append((passage, span, covered, growing))
        }
        if !includeSaved {
            return .init(saved: [], additions: pending.enumerated().map { ($0.offset, $0.element.passage) }, replacements: [:])
        }
        let counts = Dictionary(pending.compactMap(\.covered).map { ($0, 1) }, uniquingKeysWith: +)
        let extending = Dictionary(pending.compactMap(\.growing).map { ($0, 1) }, uniquingKeysWith: +)
        var additions = [(position: Int, passage: ConversationPassage)]()
        var replacements = [Int: ConversationPassage]()
        var lastSavedIndex = 0
        // The live publisher has already ordered the tracks by native presentation
        // time. Preserve that ordering even when their approximate wall dates cross.
        for row in pending {
            if let index = row.covered, let span = row.span, let anchor = saved[index].anchor,
               counts[index] == 1 || saved[index].passage.id == row.passage.id ||
                    anchor.requiresExactPreviewRange || Self.matchesExactPreviewRange(span, in: saved[index]) { continue }
            if let index = row.growing, extending[index] == 1 {
                var passage = row.passage.identified(by: saved[index].passage.id)
                // Only the earlier words have a confirmed speaker. Keep the
                // original audio and alternate, without extending the name.
                passage.liveOriginal = Self.excerptInput(saved[index])?.0
                passage.alternatives = saved[index].passage.alternatives
                replacements[index] = passage
                continue
            }
            if let index = paragraphIndices[row.passage.id], let span = row.span, let anchor = saved[index].anchor,
               !saved[index].hasManualWords,
               span.clock == ConversationBounds(anchor).clock,
               PreparedTranscriptProjection.sameClockOrigin(span.origin, anchor.identity.approximateOrigin),
               !anchor.requiresExactPreviewRange, anchor.recognisedRanges.count == 1,
               Self.encloses(span.samples, anchor.recognisedRanges[0]) {
                // The same open utterance grew past its saved extent. Only the live
                // action belongs to the longer words; the shorter file cannot play them.
                replacements[index] = row.passage
                continue
            }
            var low = lastSavedIndex, high = paragraphs.count
            while low < high {
                let middle = low + (high - low) / 2
                if paragraphs[middle].startedAt > row.passage.startedAt { low = middle + 1 }
                else { high = middle }
            }
            lastSavedIndex = low
            let text = paragraphIndices[row.passage.id] != nil ? row.passage.identified(by: row.passage.id + ":unsettled") : row.passage
            additions.append((low + additions.count, text))
        }
        return .init(saved: paragraphs, additions: additions, replacements: replacements)
    }
}
