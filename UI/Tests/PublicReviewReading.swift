import Database
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App
@testable import Retrace

/// Only the clock and quiet-time scheduling permission are supplied by the
/// harness. Real storage, speech, revision selection and projection run in order.
final class ConsumableBackgroundGrant: BackgroundActivityScheduling, @unchecked Sendable {
    private let lock = NSLock()
    private var available = true
    var allowsProcessing: Bool { lock.withLock { available } }
    func grant() { lock.withLock { available = true } }
    func start() {}
    func finish(deferred: Bool) { lock.withLock { available = false } }
    func invalidate() { finish(deferred: true) }
}

final class QuietGrantClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 0
    // Advance the rest BETWEEN turns only. Recognition time, including warmup,
    // must count against the same 15-second threshold used by the app.
    var now: TimeInterval { lock.withLock { value + ProcessInfo.processInfo.systemUptime } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

/// Never reads the installed store. Reuse the feed and previous reading just
/// like Live. A clean rebuild must agree with the updated page on every word.
@MainActor
final class PublicReviewReading {
    private let pageVerifier = ConversationOverlapVerifier()
    private let interval: DateInterval
    private let store: UUID
    private let sequence: String
    private let queries: AudioTranscriptionQueries
    private let lineage: ConversationAudioLineage
    private let originalIDs: [String: Int64]
    private let markers: TimelineMarkerService
    private let media: MarkerAudioMediaService
    private let output: AudioPrivacyOutput
    private let decoder: WhisperCppTranscriptionService
    private var feed = LiveTranscriptFeed()
    private var reading = ConversationReading()
    private var rendered = ConversationReading()
    private var verifiedReading = ConversationReading()
    private var verdicts: [ConversationOverlapVerifier.Verdict] = []

    init(interval: DateInterval, store: UUID, sequence: String, queries: AudioTranscriptionQueries,
         lineage: ConversationAudioLineage, originals: [AudioTranscription], markers: TimelineMarkerService,
         media: MarkerAudioMediaService, output: AudioPrivacyOutput, smallModel: URL) {
        self.interval = interval
        self.store = store
        self.sequence = sequence
        self.queries = queries
        self.lineage = lineage
        originalIDs = Dictionary(uniqueKeysWithValues: originals.compactMap { row in row.audioPath.map { ($0, row.id) } })
        self.markers = markers
        self.media = media
        self.output = output
        decoder = WhisperCppTranscriptionService(modelPath: smallModel.path, useGPU: false,
            modelResidency: .onDemand(idleTimeout: .seconds(45)))
        XCTAssertEqual(originalIDs.count, originals.count)
    }

    private struct Receipt: Encodable {
        struct Line: Encodable, Equatable {
            let id: Int64
            let text: String
            let pass: Int
        }
        let sequence: String
        let stage: String
        let recordings, indexed, checkedAnchors, overlapsToVerify: Int
        let lines: [Line]
        let verifiedPairs: Int?
        let proofs: [Int]?
    }

    private struct EvidenceReceipt: Encodable {
        struct Row: Encodable {
            let id, originalID: Int64
            let pass: Int
            let text: String
        }
        struct Candidate: Encodable {
            let earlierRowID, laterRowID: Int64
            let earlierStart, wordCount: Int
            let laterWordCount: Int?
            let laterFinalSpelling: String?
        }
        struct Tail: Encodable {
            let rowID, nextRowID: Int64
        }
        let sequence, stage: String
        let rows: [Row]
        let candidates: [Candidate]
        let tails: [Tail]
    }

    private struct PassageActions: Equatable {
        struct Alternative: Equatable {
            let rowID: Int64?
            let text: String
            let otherEnding: String?
        }
        let rowID, retainedExcerptID: Int64?
        let alternatives: [Alternative]
    }

    private func actions(in view: ConversationReading) -> [PassageActions] {
        view.rows(live: []).map { passage in
            PassageActions(rowID: passage.actionItem?.recording?.id, retainedExcerptID: passage.retainedExcerpt?.id,
                alternatives: passage.alternatives.map { alternative in
                    .init(rowID: alternative.passage.actionItem?.recording?.id,
                          text: alternative.passage.text, otherEnding: alternative.otherEnding)
                })
        }
    }

    private func evidenceReceipt(stage: String, rows: [Int64: AudioTranscription], anchors: [Int64: ConversationAudioAnchor],
                                 lines: [Receipt.Line]) throws -> EvidenceReceipt {
        let candidates = reading.overlapCandidates.map {
            EvidenceReceipt.Candidate(earlierRowID: $0.earlierRowID, laterRowID: $0.laterRowID,
                earlierStart: $0.earlierWords.lowerBound, wordCount: $0.words.count,
                laterWordCount: $0.shortReading?.count, laterFinalSpelling: $0.laterFinalSpelling)
        }
        let items = feed.items
        let excerpts = items.enumerated().compactMap { index, item in
            ConversationRecordingOverlap.Excerpt(index: index, row: item.recording,
                anchor: item.recording.flatMap { anchors[$0.id] })
        }
        let visible = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, $0.text) })
        let laterIDs = Set(candidates.map(\.laterRowID))
        let tails = ConversationRecordingOverlap.groups(of: excerpts).tails.sorted(by: { $0.key < $1.key }).compactMap { index, tail in
            guard let row = items[index].recording, let next = items[tail.next].recording,
                  laterIDs.contains(next.id), let shown = visible[row.id], visible[next.id] != nil,
                  row.text == shown + tail.suffix else { return nil as EvidenceReceipt.Tail? }
            return .init(rowID: row.id, nextRowID: next.id)
        }
        let ids = Set(candidates.flatMap { [$0.earlierRowID, $0.laterRowID] } + tails.map(\.rowID))
        let originals = try ids.sorted().map { id in
            let row = try XCTUnwrap(rows[id])
            let path = try XCTUnwrap(row.batchAudioPath ?? row.audioPath)
            let originalID = try XCTUnwrap(originalIDs[path])
            return EvidenceReceipt.Row(id: id, originalID: originalID, pass: row.transcriptionPass,
                text: row.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return EvidenceReceipt(sequence: sequence, stage: stage, rows: originals, candidates: candidates, tails: tails)
    }

    private func lines(in view: ConversationReading) throws -> [Receipt.Line] {
        try view.rows(live: []).reversed().map { passage in
            let row = try XCTUnwrap(passage.actionItem?.recording)
            return .init(id: row.id, text: passage.text, pass: row.transcriptionPass)
        }
    }

    func observe(_ stage: String) async throws {
        let page = try await queries.getContextPage(from: interval.start, to: interval.end, limit: 200)
        XCTAssertFalse(page.scanIncomplete)
        XCTAssertNil(page.nextCursor)
        let rows = page.entries
        let anchors = lineage.anchors(for: rows, storeID: store)
        let projection = LiveTranscriptProjection.make(recordings: rows, speakers: [], interval: interval)
        XCTAssertFalse(projection.truncated)
        feed = LiveTranscriptFeed(items: projection.items, previous: feed)
        reading = ConversationReading(feed: feed, anchors: anchors, previous: reading)
        let lines = try lines(in: reading)
        let cold = ConversationReading(feed: LiveTranscriptFeed(items: projection.items), anchors: anchors)
        XCTAssertEqual(lines, try self.lines(in: cold))
        XCTAssertEqual(actions(in: reading), actions(in: cold))
        XCTAssertFalse(lines.isEmpty)
        var verified = Set<String>()
        var indexed = 0
        for row in rows {
            let path = try XCTUnwrap(row.batchAudioPath ?? row.audioPath)
            guard originalIDs[path] != nil else { throw VoiceRecognitionError.invalidInput }
            let registered = try await markers.audioManifest(relativePath: path)
            let manifest = try XCTUnwrap(registered)
            if verified.insert(path).inserted {
                let bytes = try await media.verifiedBytes(for: manifest)
                let pcm = try ExactAudioDecoder.decodeRecording(bytes, expectedFrames: manifest.frameCount)
                XCTAssertEqual(pcm.count / 2, Int(manifest.frameCount))
            }
            if let anchor = anchors[row.id] {
                XCTAssertEqual(anchor.identity, manifest.sourceRanges.first?.source)
                XCTAssertEqual(anchor.storeID, store)
            }
            guard let term = row.text.split(whereSeparator: { !$0.isLetter }).max(by: { $0.count < $1.count })
                else { continue }
            let hits = try await queries.searchTranscriptions(query: String(term), limit: 200)
            guard hits.contains(where: { $0.id == row.id && $0.text == row.text }) else {
                XCTFail("Latest published words missing from the private search index")
                continue
            }
            indexed += 1
        }
        XCTAssertEqual(verified, Set(originalIDs.keys))
        let receipt = Receipt(sequence: sequence, stage: stage, recordings: verified.count,
            indexed: indexed, checkedAnchors: anchors.count,
            overlapsToVerify: reading.overlapCandidates.count, lines: lines, verifiedPairs: nil, proofs: nil)
        let encoded = try JSONEncoder().encode(receipt).base64EncodedString()
        print("PUBLIC_REVIEW_READING " + encoded)
        fflush(stdout)

        XCTAssertTrue(reading.overlapCandidates == cold.overlapCandidates)
        let currentRows = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let evidence = try evidenceReceipt(stage: stage, rows: currentRows, anchors: anchors, lines: lines)
        print("PUBLIC_REVIEW_EVIDENCE " + (try JSONEncoder().encode(evidence)).base64EncodedString())
        fflush(stdout)
        // Keep the unassisted reading above. Measure the actual first page
        // before running the separate full model audit. Both controls must
        // survive when a shorter recording becomes an alternate reading.
        let checked = await pageVerifier.checkingSavedEndings(rows: rows, anchors: anchors,
            agreement: output.readingAgreement, fence: try output.permit(),
            evidence: { try await self.currentEvidence(for: $0, rows: currentRows) },
            bytes: { [media] in try await media.verifiedBytes(for: $0, recordMetrics: false) })
        rendered = ConversationReading(feed: feed, anchors: checked, previous: rendered)
        let fresh = ConversationReading(feed: LiveTranscriptFeed(items: projection.items), anchors: checked)
        let visible = try self.lines(in: rendered)
        XCTAssertEqual(visible, try self.lines(in: fresh))
        XCTAssertEqual(actions(in: rendered), actions(in: fresh))
        let checkedIndices = reading.overlapCandidates.indices.filter {
            let item = reading.overlapCandidates[$0]
            // The page authenticates its own receipt. Acoustic requests carry
            // a separate, revocable grant. Require both to be live, then
            // compare the exact recording, ranges and words as the UI does.
            guard item.shortReading != nil, item.allowsCurrentComparison,
                  let saved = checked[item.laterRowID]?.checkedEnding?.candidate else { return false }
            return item.matchesPageEnding(saved)
        }
        let immediate = Receipt(sequence: sequence, stage: stage, recordings: verified.count,
            indexed: indexed, checkedAnchors: anchors.count, overlapsToVerify: reading.overlapCandidates.count,
            lines: visible, verifiedPairs: checkedIndices.count, proofs: checkedIndices)
        print("PUBLIC_REVIEW_FIRST_PAGE " + (try JSONEncoder().encode(immediate)).base64EncodedString())
        fflush(stdout)
        var proofs: [ConversationOverlapProof] = []
        var proofIndices: [Int] = []
        for (index, candidate) in reading.overlapCandidates.enumerated() {
            if let proof = try await verify(candidate, rows: currentRows) {
                proofs.append(proof)
                proofIndices.append(index)
            }
        }
        XCTAssertTrue(Set(checkedIndices).isSubset(of: Set(proofIndices)),
                      "A shortcut disagreed with the independent acoustic audit")
        let firstPage = ConversationReading(feed: feed, anchors: anchors,
            overlapProofs: checkedIndices.compactMap { index in
                proofs.first { $0.candidate == reading.overlapCandidates[index] }
            })
        XCTAssertEqual(visible, try self.lines(in: firstPage))
        XCTAssertEqual(actions(in: rendered), actions(in: firstPage))
        verifiedReading = ConversationReading(feed: feed, anchors: anchors,
            previous: verifiedReading, overlapProofs: proofs)
        let rebuilt = ConversationReading(feed: LiveTranscriptFeed(items: projection.items),
            anchors: anchors, overlapProofs: proofs)
        let verifiedLines = try self.lines(in: verifiedReading)
        XCTAssertEqual(verifiedLines, try self.lines(in: rebuilt))
        XCTAssertEqual(actions(in: verifiedReading), actions(in: rebuilt))
        let verifiedReceipt = Receipt(sequence: sequence, stage: stage, recordings: verified.count,
            indexed: indexed, checkedAnchors: anchors.count,
            overlapsToVerify: reading.overlapCandidates.count, lines: verifiedLines, verifiedPairs: proofs.count,
            proofs: proofIndices)
        print("PUBLIC_REVIEW_VERIFIED " + (try JSONEncoder().encode(verifiedReceipt)).base64EncodedString())
        fflush(stdout)
    }

    func close() async {
        await pageVerifier.invalidate(close: true)
        await decoder.cleanup()
    }

    private func verify(_ candidate: ConversationOverlapCandidate, rows: [Int64: AudioTranscription]) async throws
        -> ConversationOverlapProof? {
        let fence = try output.permit()
        let evidence = try await currentEvidence(for: candidate, rows: rows)
        let earlier = try await media.verifiedBytes(for: evidence.earlierMedia, recordMetrics: false)
        let later = try await media.verifiedBytes(for: evidence.laterMedia, recordMetrics: false)
        for verdict in verdicts.reversed() {
            if let cached = try verdict.reuse(for: candidate, evidence: evidence, fence: fence) {
                return cached.proof
            }
        }

        let language = ConversationOverlapVerifier.trustedLanguage(earlier: evidence.earlier, later: evidence.later)
        let decoder = self.decoder
        let proof = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate, earlierAAC: earlier, laterAAC: later) { pcm in
            try fence.withAdmission {}
            return try await decoder.recogniseConversationSegment(pcm, languageHint: language,
                locatingWords: candidate.verificationWindow != nil)
        }
        _ = try await media.verifiedBytes(for: evidence.earlierMedia, recordMetrics: false)
        _ = try await media.verifiedBytes(for: evidence.laterMedia, recordMetrics: false)
        guard try await currentEvidence(for: candidate, rows: rows) == evidence else {
            throw VoiceRecognitionError.invalidInput
        }
        try fence.withAdmission {}
        verdicts.append(.init(candidate: candidate, evidence: evidence, proof: proof, fence: fence))
        return proof
    }

    private func currentEvidence(for candidate: ConversationOverlapCandidate, rows: [Int64: AudioTranscription]) async throws
        -> ConversationOverlapVerifier.Evidence {
        guard candidate.storeID == store,
              let earlier = try await queries.getContextEntry(id: candidate.earlierRowID), earlier == rows[earlier.id],
              let later = try await queries.getContextEntry(id: candidate.laterRowID), later == rows[later.id],
              let earlierPath = ConversationOverlapVerifier.recordingPath(earlier, candidate: candidate, earlier: true),
              let laterPath = ConversationOverlapVerifier.recordingPath(later, candidate: candidate, earlier: false),
              earlierPath != laterPath, originalIDs[earlierPath] != nil, originalIDs[laterPath] != nil,
              let earlierMedia = try await markers.audioManifest(relativePath: earlierPath, recordMetrics: false),
              let laterMedia = try await markers.audioManifest(relativePath: laterPath, recordMetrics: false),
              earlierMedia.id != laterMedia.id,
              ConversationOverlapVerifier.matches(earlierMedia, path: earlierPath, file: candidate.earlierFile, candidate: candidate),
              ConversationOverlapVerifier.matches(laterMedia, path: laterPath, file: candidate.laterFile, candidate: candidate)
        else { throw VoiceRecognitionError.invalidInput }
        return .init(earlier: earlier, later: later, earlierMedia: earlierMedia, laterMedia: laterMedia)
    }
}
