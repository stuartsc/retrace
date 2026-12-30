import App
import CryptoKit
import Database
import Foundation
import Shared
import XCTest
@testable import Retrace

/// Projects the saved page and final preview captured by PublicStreamReplayTests.
/// The handoff is the public replay's bounded JSON receipt, passed in memory.
@MainActor
final class PublicStreamPresentationTests: XCTestCase {
    private struct Input: Decodable {
        struct Row: Decodable {
            let id: Int64
            let text: String
            let startTime, endTime, createdAt: Date
            let path: String
            let status: String
            let qualityFlags: String?
            let original: LiveAudioSampleIdentity
            let excerpt: Excerpt?
        }

        struct Excerpt: Decodable {
            let samples: Range<Int64>
            let windows: [Range<Int64>]
            let lengths: [Int]
            let grant: Int
            let link: PublicStreamExcerptLink?
        }

        struct Preview: Decodable {
            struct Span: Decodable {
                let start, end: Int64
                let text: String
            }

            let span: Span
            let source: LiveAudioSampleIdentity
            let trace: UUID?
            let tap: UInt64?
            let final: Bool
            let grant: Int?
        }

        let spacing: String
        let sequenceSHA256: String?
        let storeID: UUID
        let start, end: Date
        let rows: [Row]
        let preview: [Preview]
    }

    private struct Output: Encodable {
        struct Recording: Encodable {
            let rowID: Int64
            let fileSamples: Range<Int64>
            let recognisedWindows: [Range<Int64>]
        }

        struct Passage: Encodable {
            struct Alternative: Encodable {
                let rowID: Int64?
                let text: String
                let otherEnding: String?
            }

            let rowID: Int64?
            let live: Bool
            let trace: UUID?
            let text: String
            let originalRecordingWording: String?
            let earlierDraftEnding: String?
            let earlierDraftFragment: String?
            let earlierDraftReadings: [String]?
            let alternatives: [Alternative]

            init(_ passage: ConversationPassage) {
                rowID = passage.actionItem?.recording?.id
                live = passage.isLive
                trace = passage.traceID
                text = passage.text
                originalRecordingWording = passage.originalRecordingWording
                earlierDraftEnding = passage.earlierDraftEnding
                earlierDraftFragment = passage.earlierDraftFragment
                earlierDraftReadings = passage.earlierDraftReadings.isEmpty ? nil : passage.earlierDraftReadings
                alternatives = passage.alternatives.map {
                    Alternative(rowID: $0.passage.item?.recording?.id, text: $0.passage.text, otherEnding: $0.otherEnding)
                }
            }
        }

        struct OverlapCandidate: Encodable {
            let earlierRowID, laterRowID: Int64
            let samples: Range<Int64>
            let words: [String]
        }

        let spacing: String
        let inputSHA256: String?
        let recordings: [Recording]
        let history: [Passage]
        let liveAndHistory: [Passage]
        let unverifiedOverlapCandidates: [OverlapCandidate]
    }

    func testPublicConversationPresentation() throws {
        guard let encoded = ProcessInfo.processInfo.environment["RETRACE_PACED_PRESENTATION_INPUT"] else {
            throw XCTSkip("Supply the PACED_PRESENTATION_INPUT receipt from the pinned public stream replay")
        }
        guard encoded.utf8.count <= 64_000, let data = Data(base64Encoded: encoded) else {
            throw VoiceRecognitionError.invalidInput
        }
        let input = try JSONDecoder().decode(Input.self, from: data)
        guard ["room", "adjacent"].contains(input.spacing), input.start < input.end,
              (1...16).contains(input.rows.count), input.preview.count <= 16 else {
            throw VoiceRecognitionError.invalidInput
        }
        let links = input.rows.compactMap { $0.excerpt?.link }
        let aliases = Set(links.map(\.lastInput) + links.compactMap(\.extendsInput))
        guard (links.isEmpty || input.sequenceSHA256 != nil),
              links.allSatisfy({ $0.lastInput != $0.extendsInput }),
              aliases == Set(0..<aliases.count) else {
            throw VoiceRecognitionError.invalidInput
        }
        let inputIDs = Dictionary(uniqueKeysWithValues: aliases.map { ($0, UUID()) })
        func visualLink(_ link: PublicStreamExcerptLink) throws -> ConversationExcerptLink {
            let last = try XCTUnwrap(inputIDs[link.lastInput])
            let extends = try link.extendsInput.map { try XCTUnwrap(inputIDs[$0]) }
            return ConversationExcerptLink(lastInputID: last, extendsInputID: extends)
        }
        let interval = DateInterval(start: input.start, end: input.end)
        var grants: [Int: ConversationExcerptGrant] = [:]
        func visualGrant(_ id: Int) -> ConversationExcerptGrant {
            if let grant = grants[id] { return grant }
            // Only preserve equality between instances. No captured permission or
            // operating-system access can be restored by this wire format.
            let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
            grants[id] = grant
            return grant
        }
        let rows = input.rows.map { row in
            AudioTranscription(id: row.id, sessionID: nil, text: row.text, startTime: row.startTime,
                endTime: row.endTime, source: .microphone, confidence: nil, createdAt: row.createdAt,
                audioPath: row.path, transcriptStatus: row.status, qualityFlags: row.qualityFlags)
        }
        var anchors: [Int64: ConversationAudioAnchor] = [:]
        for row in input.rows {
            guard let excerpt = row.excerpt else { continue }
            anchors[row.id] = try XCTUnwrap(ConversationAudioAnchor(storeID: input.storeID, source: .microphone,
                identity: row.original, samples: excerpt.samples, recognisedRanges: excerpt.windows,
                requiresExactPreviewRange: true, excerptGrant: visualGrant(excerpt.grant),
                recognisedUTF8Lengths: excerpt.lengths, excerptLink: try excerpt.link.map(visualLink)))
        }
        var snapshot = LiveTranscriptionSnapshot()
        snapshot.enabled = true
        snapshot.nativeStoreID = input.storeID
        snapshot.sources[.microphone] = .init(source: .microphone, state: .windowedPreview, spans: input.preview.map {
            // The production reader compares only tap time when ordering this view.
            let timing = $0.tap.map { LivePreviewRecognitionTiming(tapContinuousNanos: $0,
                callbackContinuousNanos: nil, appendContinuousNanos: nil, partialContinuousNanos: $0, uncertaintyNanos: nil) }
            return VoiceRecognitionUpdate(source: $0.source, startSample: $0.span.start, endSample: $0.span.end,
                text: $0.span.text, tokens: [], isFinal: $0.final, timing: timing, previewTraceID: $0.trace,
                excerptGrant: $0.grant.map(visualGrant))
        })
        let projection = LiveTranscriptProjection.make(recordings: rows, speakers: [], interval: interval)
        XCTAssertFalse(projection.truncated)
        let reading = ConversationReading(feed: LiveTranscriptFeed(items: projection.items), anchors: anchors)
        let live = LiveConversationLine.conversation(in: snapshot)
        // The display is newest first. Export its actual primary text in spoken order.
        let history = reading.rows(live: []).reversed().map(Output.Passage.init)
        let liveAndHistory = reading.rows(live: live).reversed().map(Output.Passage.init)
        XCTAssertFalse(history.isEmpty)
        let recordings = try input.rows.map { row in
            guard row.original.isValid else { throw VoiceRecognitionError.invalidInput }
            let count = row.original.sampleCount
            let start = row.original.startSample
            return Output.Recording(rowID: row.id, fileSamples: start..<(start + count),
                                    recognisedWindows: row.excerpt?.windows ?? [])
        }.sorted { $0.fileSamples.lowerBound < $1.fileSamples.lowerBound }
        let unresolved = reading.overlapCandidates.map {
            Output.OverlapCandidate(earlierRowID: $0.earlierRowID, laterRowID: $0.laterRowID,
                                    samples: $0.samples, words: $0.words)
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let output = Output(spacing: input.spacing, inputSHA256: input.sequenceSHA256 == nil ? nil : digest,
                            recordings: recordings, history: history,
                            liveAndHistory: liveAndHistory, unverifiedOverlapCandidates: unresolved)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(output).base64EncodedString()
        fflush(stdout)
        try FileHandle.standardOutput.write(contentsOf: Data("PACED_PRESENTATION \(payload)\n".utf8))
    }
}
