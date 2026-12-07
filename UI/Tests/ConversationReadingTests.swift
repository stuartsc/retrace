import App
import Database
import Foundation
import Shared
import XCTest
@testable import Retrace

@MainActor
final class ConversationReadingTests: XCTestCase {
    private let store = UUID()
    private let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
        startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: Date(timeIntervalSince1970: 1_765_000_000.123456))

    func testRevisedPreviewSavedAndGrowingAgainKeepOneParagraphAndTheRightActions() throws {
        let trace = UUID(), original = ConversationReading()
        let early = preview("Approve", 100..<200, trace: trace)
        let slot = try XCTUnwrap(original.rows(live: [early]).first?.id)
        let row = recording(1, "Approve the invoice.")
        let saved = ConversationReading(feed: .init(items: [.recording(row)]), anchors: [row.id: try anchor(100..<200)], previous: original)
        let savedLine = try XCTUnwrap(saved.rows(live: [early]).first)
        XCTAssertEqual(savedLine.id, slot)
        XCTAssertEqual(savedLine.item?.recording?.id, row.id)
        XCTAssertNil(savedLine.traceID)
        let extended = preview("Approve the invoice tomorrow.", 100..<350, trace: trace)
        let continuing = saved.rows(live: [extended])
        XCTAssertEqual(continuing.count, 1)
        XCTAssertEqual(continuing.first?.id, slot)
        XCTAssertEqual(continuing.first?.text, extended.update.text)
        XCTAssertNil(continuing.first?.item, "The shorter file cannot play the extended live words")
        XCTAssertEqual(continuing.first?.traceID, trace)
        XCTAssertEqual(saved.rows(live: []).first?.item?.recording?.id, row.id)
    }

    func testRepeatedWordsOtherTracksClocksAndPartialOverlapsStayIndependent() throws {
        let row = recording(2, "Yes.")
        let saved = ConversationReading(feed: .init(items: [.recording(row)]), anchors: [row.id: try anchor(100..<200)])
        let otherContinuity = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration, continuityID: UUID(),
            startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: source.approximateOrigin)
        let otherGeneration = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: source.continuityID,
            startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: source.approximateOrigin)
        let conflictingOrigin = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
            startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: source.approximateOrigin.addingTimeInterval(1))
        let previews = [preview("Yes.", 100..<200), preview("Yes.", 210..<240), preview("Yes.", 180..<230),
                        preview("Yes.", 100..<200, track: .system), preview("Yes.", 100..<200, nativeStore: UUID()),
                        preview("Yes.", 100..<200, identity: otherContinuity), preview("Yes.", 100..<200, identity: otherGeneration),
                        preview("Yes.", 100..<200, identity: conflictingOrigin)]
        let all = saved.rows(live: previews)
        XCTAssertEqual(all.count, 8)
        XCTAssertEqual(all.filter(\.isLive).count, 7)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
    }

    func testBroadUntimedOrAmbiguousEvidenceDoesNotEraseDistinctUtterances() throws {
        let row = recording(3, "A saved recording")
        let a = preview("First", 10..<70), b = preview("Second", 100..<150), c = preview("Third", 180..<240)
        let history = LiveTranscriptFeed(items: [.recording(row)])
        let untimed = ConversationReading(feed: history, anchors: [row.id: try anchor(0..<240_000, ranges: [])])
        XCTAssertEqual(untimed.rows(live: [c, b, a]).count, 4)
        let enclosing = ConversationReading(feed: history, anchors: [row.id: try anchor(0..<250)])
        XCTAssertEqual(enclosing.rows(live: [c, b, a]).count, 4)
        let finalised = ConversationReading(feed: history, anchors: [row.id: try anchor(0..<240_000, ranges: [10..<70, 100..<150])])
        XCTAssertEqual(finalised.rows(live: [c, b, a]).map(\.text), ["Third", "A saved recording"])
        let localWindow = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: 0..<250, recognisedRanges: [0..<100, 100..<250], requiresExactPreviewRange: true))
        let excerpt = ConversationReading(feed: history, anchors: [row.id: localWindow])
        XCTAssertEqual(excerpt.rows(live: [a]).count, 2, "An untimed window cannot claim a narrower native utterance")
        XCTAssertEqual(excerpt.rows(live: [preview("Actual short window", 0..<100)]).count, 1)
        let second = recording(4, "Different observation")
        let ambiguous = ConversationReading(feed: .init(items: [.recording(row), .recording(second)]),
            anchors: [row.id: try anchor(0..<250), second.id: try anchor(0..<250)])
        XCTAssertEqual(ambiguous.rows(live: [a]).count, 3)
    }

    func testActualWireDateRoundTripCanJoinButConflictingClockOriginCannot() throws {
        let encode = JSONEncoder(), decode = JSONDecoder()
        encode.dateEncodingStrategy = .millisecondsSince1970
        decode.dateDecodingStrategy = .millisecondsSince1970
        let stored = try decode.decode(Date.self, from: encode.encode(source.approximateOrigin))
        XCTAssertTrue(PreparedTranscriptProjection.sameClockOrigin(stored, source.approximateOrigin))
        XCTAssertFalse(PreparedTranscriptProjection.sameClockOrigin(stored.addingTimeInterval(0.001), source.approximateOrigin))
    }

    func testLocalQualityAndManualSpeakerRevisionKeepOneHistoryPassage() throws {
        let input = recording(5, "Go to the pier.")
        let local = recording(6, "Go to the pier, please.", pass: 3)
        let receipt = try anchor(16_000..<32_000)
        let pending = ConversationReading(feed: .init(items: [.recording(input)]), anchors: [input.id: receipt])
        let reference = try CompanionTranscriptSnapshot.reference(for: input, nativeStoreID: store)
        let job = String(repeating: "a", count: 64), digest = String(repeating: "b", count: 64)
        let speakerID = job + ":cluster:0"
        let turn = CompanionSpeakerTurn(start: 1, end: 2, text: "Go to the pier", speakerID: speakerID,
            speakerLabel: "Speaker 1", speakerStatus: .unknown)
        let correction = CompanionSpeakerCorrection(nativeStoreID: store, speakerID: speakerID, sourceIdentity: source,
            revision: UUID(), displayName: "Marian", personID: nil, updatedAt: Date())
        let speaker = CompanionSpeakerPresentation(jobID: job, nativeStoreID: store, firstPassText: input.text,
            enhancement: .init(sourceIdentity: source, firstPassSHA256: digest, enhancedText: turn.text,
                               turns: [turn], automaticNamesCalibrated: false, modelFingerprint: digest),
            corrections: [correction], firstPassReferences: [reference], turnReferences: [
                .init(nativeStoreID: store, jobID: job, resultSHA256: digest, turnIndex: 0, correctionRevision: correction.revision)])
        let items = PreparedTranscriptProjection.make(recordings: [local], speakers: [speaker],
            interval: .init(start: source.approximateOrigin, duration: 16)).items
        let revised = ConversationReading(feed: .init(items: items), anchors: [local.id: receipt], previous: pending).rows(live: [])
        XCTAssertEqual(revised.count, 1)
        XCTAssertEqual(revised.first?.text, local.text)
        XCTAssertEqual(revised.first?.speaker, "Marian")
        XCTAssertEqual(revised.first?.item?.recording?.id, local.id)
        XCTAssertEqual(revised.first?.id, pending.rows(live: []).first?.id)
    }

    private func anchor(_ samples: Range<Int64>, ranges: [Range<Int64>]? = nil) throws -> ConversationAudioAnchor {
        try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
                                              samples: samples, recognisedRanges: ranges))
    }
    private func preview(_ text: String, _ samples: Range<Int64>, track: AudioSource = .microphone,
                         trace: UUID = UUID(), nativeStore: UUID? = nil, identity: LiveAudioSampleIdentity? = nil) -> LiveConversationLine {
        .init(source: track, update: .init(source: identity ?? source, startSample: samples.lowerBound, endSample: samples.upperBound,
            text: text, tokens: [], isFinal: false, previewTraceID: trace), storeID: nativeStore ?? store)
    }
    private func recording(_ id: Int64, _ text: String, pass: Int = 1) -> AudioTranscription {
        .init(id: id, sessionID: nil, text: text, startTime: source.approximateOrigin,
              endTime: source.approximateOrigin.addingTimeInterval(15), source: .microphone, confidence: nil,
              createdAt: source.approximateOrigin, audioPath: "audio/fixture.m4a", batchAudioPath: "audio/fixture.m4a",
              transcriptionPass: pass)
    }
}
