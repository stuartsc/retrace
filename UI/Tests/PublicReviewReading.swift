import Database
import Foundation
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
    private let interval: DateInterval
    private let store: UUID
    private let sequence: String
    private let queries: AudioTranscriptionQueries
    private let lineage: ConversationAudioLineage
    private let paths: Set<String>
    private let markers: TimelineMarkerService
    private let media: MarkerAudioMediaService
    private var feed = LiveTranscriptFeed()
    private var reading = ConversationReading()

    init(interval: DateInterval, store: UUID, sequence: String, queries: AudioTranscriptionQueries,
         lineage: ConversationAudioLineage, originals: [AudioTranscription], markers: TimelineMarkerService,
         media: MarkerAudioMediaService) {
        self.interval = interval
        self.store = store
        self.sequence = sequence
        self.queries = queries
        self.lineage = lineage
        self.paths = Set(originals.compactMap(\.audioPath))
        self.markers = markers
        self.media = media
        XCTAssertEqual(paths.count, originals.count)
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
        XCTAssertFalse(lines.isEmpty)
        var verified = Set<String>()
        var indexed = 0
        for row in rows {
            let path = try XCTUnwrap(row.batchAudioPath ?? row.audioPath)
            guard paths.contains(path) else { throw VoiceRecognitionError.invalidInput }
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
        XCTAssertEqual(verified, paths)
        let receipt = Receipt(sequence: sequence, stage: stage, recordings: verified.count,
            indexed: indexed, checkedAnchors: anchors.count,
            overlapsToVerify: reading.overlapCandidates.count, lines: lines)
        let encoded = try JSONEncoder().encode(receipt).base64EncodedString()
        print("PUBLIC_REVIEW_READING " + encoded)
        fflush(stdout)
    }
}
