import App
import AppKit
import CryptoKit
import SwiftUI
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

    func testOnlyVisibleRevisionsOfTheSamePassageReportWordRetentionWithoutText() throws {
        let trace = UUID(), original = ConversationReading()
        let early = preview("Review privately without interfering", 100..<200, trace: trace)
        let live = try XCTUnwrap(original.rows(live: [early]).first)
        let before = ConversationRevisionSample(live)
        let row = recording(1, "Review privately with interfering.")
        let saved = ConversationReading(feed: .init(items: [.recording(row)]), anchors: [row.id: try anchor(100..<200)], previous: original)
        let next = ConversationRevisionSample(try XCTUnwrap(saved.rows(live: [early]).first))
        let event = try XCTUnwrap(next.change(from: before))
        XCTAssertTrue(event.contains("from=preview stage=firstPass"))
        XCTAssertTrue(event.contains("reason=protectedTerm"))
        XCTAssertTrue(event.contains("coveragePct=75"))
        XCTAssertFalse(event.contains("decision="))
        XCTAssertFalse(event.contains("privately"))
        XCTAssertFalse(event.contains(trace.uuidString))
        XCTAssertNil(before.change(from: before))
        var longer = live
        longer.text += " further"
        XCTAssertNil(ConversationRevisionSample(longer).change(from: before))
        let other = ConversationReading().rows(live: [preview("Other", 100..<200, track: .system, trace: UUID())])
        XCTAssertNil(ConversationRevisionSample(try XCTUnwrap(other.first)).change(from: before))
    }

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

    func testSavedNativeUpdateWithSoundCueReplacesOnlyItsExactLiveUpdate() throws {
        try checkNativeHandover(wordRanges: [8_000..<12_000, 12_000..<16_000])
        try checkNativeHandover(wordRanges: [])
    }

    private func checkNativeHandover(wordRanges: [Range<Int64>]) throws {
        let flags = AudioPreparationMetadata.nativeFirstPassPending + "," + AudioPreparationMetadata.firstPassRepairPending
        let row = AudioTranscription(id: 46, sessionID: nil, text: "[music] go go", startTime: source.approximateOrigin,
            endTime: source.approximateOrigin.addingTimeInterval(15), source: .microphone, confidence: nil,
            createdAt: source.approximateOrigin, audioPath: "audio/native.m4a",
            transcriptStatus: "needs_repair", qualityFlags: flags)
        let fullUpdate: Range<Int64> = 0..<16_000
        let receipt = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: 0..<240_000, recognisedRanges: wordRanges, nativeUpdateRanges: [fullUpdate]))
        let native = preview(row.text, fullUpdate)
        let gap = preview("Wait here.", 0..<8_000)
        let windowed = preview(row.text, fullUpdate, windowed: true)
        let otherTrack = preview(row.text, fullUpdate, track: .system)
        let otherStore = preview(row.text, fullUpdate, nativeStore: UUID())
        let otherContinuity = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration, continuityID: UUID(),
            startSample: source.startSample, sampleCount: source.sampleCount, sampleRate: source.sampleRate,
            approximateOrigin: source.approximateOrigin)
        let conflictingOrigin = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
            startSample: source.startSample, sampleCount: source.sampleCount, sampleRate: source.sampleRate,
            approximateOrigin: source.approximateOrigin.addingTimeInterval(1))
        let independent = [gap, windowed, otherTrack, otherStore, preview(row.text, fullUpdate, identity: otherContinuity),
                           preview(row.text, fullUpdate, identity: conflictingOrigin)]
        let original = ConversationReading()
        let prior = original.rows(live: [native] + independent)
        let liveID = try XCTUnwrap(prior.first { $0.traceID == native.update.previewTraceID }?.id)
        let saved = ConversationReading(feed: .init(items: [.recording(row)]), anchors: [row.id: receipt], previous: original)
        let confirmed = try XCTUnwrap(saved.rows(live: [native]).only)
        XCTAssertEqual(confirmed.id, liveID)
        XCTAssertEqual(confirmed.text, row.text)
        XCTAssertEqual(confirmed.item?.recording, row)

        let concurrent = saved.rows(live: [native] + independent)
        XCTAssertEqual(concurrent.count, independent.count + 1)
        XCTAssertEqual(Set(concurrent.compactMap(\.traceID)), Set(independent.compactMap { $0.update.previewTraceID }))

        let competing = recording(47, "[music] go now")
        let ambiguous = ConversationReading(feed: .init(items: [.recording(row), .recording(competing)]),
            anchors: [row.id: receipt, competing.id: receipt], previous: original)
        let unresolved = ambiguous.rows(live: [native])
        XCTAssertEqual(unresolved.count, 3)
        XCTAssertEqual(unresolved.first(where: \.isLive)?.id, liveID)
    }

    func testSavedShortExcerptAndGrowingDraftKeepOneParagraphInEitherArrivalOrder() throws {
        let row = recordingExcerpt("The train", id: 41)
        let receipt = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: 1_600..<20_000, recognisedRanges: [1_600..<20_000], requiresExactPreviewRange: true))
        let feed = LiveTranscriptFeed(items: [.recording(row)])
        let trace = UUID()
        let initial = preview("The train", 1_600..<20_000, trace: trace, windowed: true)
        let extended = preview("The train reaches Winton before noon.", 1_600..<68_800, trace: trace, windowed: true)
        for prior in [initial, extended] {
            let live = ConversationReading()
            let originalID = try XCTUnwrap(live.rows(live: [prior]).only?.id)
            let saved = ConversationReading(feed: feed, anchors: [row.id: receipt], previous: live)
            let update = try XCTUnwrap(saved.rows(live: [extended]).only)
            XCTAssertEqual(update.id, originalID)
            XCTAssertEqual(update.text, extended.update.text)
            XCTAssertEqual(update.traceID, trace)
            XCTAssertTrue(update.isLive)
            XCTAssertTrue(update.isRecordingExcerpt)
            XCTAssertEqual(update.actionItem?.recording, row, "The full original remains playable while its words grow")
            XCTAssertEqual(saved.rows(live: []).only?.text, row.text)
        }
        let openedAfterCommit = ConversationReading(feed: feed, anchors: [row.id: receipt])
        let current = try XCTUnwrap(openedAfterCommit.rows(live: [extended]).only)
        XCTAssertEqual(current.id, openedAfterCommit.rows(live: []).only?.id)
        XCTAssertEqual(current.actionItem?.recording, row)
        let finished = recording(46, "The train reaches Winton before noon.", pass: 2, path: try XCTUnwrap(row.audioPath))
        let complete = ConversationReading(feed: .init(items: [.recording(finished)]), anchors: [finished.id: try anchor(1_600..<68_800)],
                                           previous: openedAfterCommit)
        let settled = try XCTUnwrap(complete.rows(live: [extended]).only)
        XCTAssertFalse(settled.isLive)
        XCTAssertFalse(settled.isRecordingExcerpt)
        XCTAssertEqual(settled.actionItem?.recording, finished)
        XCTAssertEqual(settled.id, current.id)
    }

    func testSavedWiderWindowsSupersedeTheirShorterFallbackInputsAndKeepOtherSpeech() throws {
        let row = recordingExcerpt("She selected seats. The tickets are here.", id: 45)
        let anchor = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: 0..<128_000, recognisedRanges: [0..<48_000, 80_000..<128_000], requiresExactPreviewRange: true))
        let saved = ConversationReading(feed: .init(items: [.recording(row)]), anchors: [row.id: anchor])
        let first = preview("She selected", 0..<20_000, windowed: true)
        let second = preview("The tickets", 80_000..<96_000, windowed: true)
        let uncovered = preview("Look outside.", 48_000..<72_000, windowed: true)
        XCTAssertEqual(Set(saved.rows(live: [first, second, uncovered]).map(\.text)), [row.text, uncovered.update.text])
        let native = preview("Words from another recogniser", 0..<20_000)
        XCTAssertEqual(Set(saved.rows(live: [native]).map(\.text)), [row.text, native.update.text])
    }

    func testGrowingExcerptAcrossTwoSavedOriginalsStaysOnePassageAfterLiveExpires() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: NativeMutationFence())
        let a = try window(47, at: 0, text: "She packs", excerpts: [192_000..<224_000], grant: grant)
        let b = try window(48, at: 160_080, text: "She packed the turquoise vase for Tuesday.",
                           excerpts: [192_000..<272_000], grant: grant)
        let trace = UUID(), live = ConversationReading()
        let early = preview(a.row.text, 192_000..<224_000, trace: trace, windowed: true)
        let slot = try XCTUnwrap(live.rows(live: [early]).only?.id)
        let first = readWindows([a], previous: live)
        XCTAssertEqual(first.rows(live: [early]).only?.id, slot)
        let longer = preview(b.row.text, 192_000..<272_000, trace: trace, windowed: true)
        let growing = preview("She packed the turquoise vase for Tuesday morning.", 192_000..<304_000, trace: trace, windowed: true)
        for order in [[b, a], [a, b]] {
            let reader = readWindows(order, previous: first)
            for current in [[longer], []] {
                let shown = try XCTUnwrap(reader.rows(live: current).only)
                XCTAssertEqual(shown.id, slot)
                XCTAssertEqual(shown.text, b.row.text)
                XCTAssertEqual(shown.actionItem?.recording, b.row)
                let earlier = try XCTUnwrap(shown.alternatives.only)
                XCTAssertEqual(earlier.passage.text, a.row.text)
                XCTAssertEqual(earlier.passage.actionItem?.recording, a.row)
                XCTAssertEqual(earlier.anchor, a.anchor)
                XCTAssertNotEqual(earlier.passage.actionItem?.recording?.audioPath, shown.actionItem?.recording?.audioPath)
            }
            let next = try XCTUnwrap(reader.rows(live: [growing]).only)
            XCTAssertEqual(next.text, growing.update.text)
            XCTAssertEqual(next.actionItem?.recording, b.row)
            XCTAssertEqual(next.alternatives.only?.passage.actionItem?.recording, a.row)
            XCTAssertEqual(reader.recordingPassageIDs, [a.row.id: slot, b.row.id: slot])
            XCTAssertEqual(readWindows(order).rows(live: []).only?.actionItem?.recording, b.row)
        }
        let unrelated = try window(59, at: 160_080, text: "She carried the turquoise vase for Tuesday.",
                                   excerpts: [192_000..<272_000], grant: grant)
        XCTAssertEqual(Set(readWindows([unrelated, a]).rows(live: []).map(\.text)), [unrelated.row.text, a.row.text])
    }

    func testSavedShorterPassageReadsOnceWithItsExtensionAndTheOtherWordsInTheLaterRecording() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: NativeMutationFence())
        let earlierRange: Range<Int64> = 488_160..<556_800
        let inputs: [Range<Int64>] = [488_160..<559_920, 559_920..<631_920, 631_920..<711_840]
        let earlier = try window(53, at: 320_100, text: "Green ticket", excerpts: [earlierRange], grant: grant)
        let clauses = ["Green ticket.", "Pack the kettle.", "Someone is at the door."]
        let later = try window(54, at: 480_180, text: clauses.joined(separator: " "), excerpts: inputs,
            grant: grant, lengths: clauses.map { $0.utf8.count })
        let saved = readWindows([earlier])
        let slot = try XCTUnwrap(saved.rows(live: []).only?.id)
        for order in [[earlier, later], [later, earlier]] {
            let reader = readWindows(order, previous: saved)
            let earlyDraft = preview(earlier.row.text, earlierRange, identity: earlier.anchor.identity, windowed: true)
            let laterDraft = preview("Someone is at the door.", inputs[2], identity: later.anchor.identity, windowed: true)
            for live in [[laterDraft, earlyDraft], []] {
                let paragraph = try XCTUnwrap(reader.rows(live: live).only)
                XCTAssertEqual(paragraph.id, slot)
                XCTAssertEqual(paragraph.text, later.row.text)
                XCTAssertEqual(paragraph.actionItem?.recording, later.row)
                let alternate = try XCTUnwrap(paragraph.alternatives.only)
                XCTAssertEqual(alternate.passage.text, earlier.row.text)
                XCTAssertEqual(alternate.passage.actionItem?.recording, earlier.row)
            }
        }
        let middle = try window(57, at: 400_000, text: "Pack the", excerpts: [559_920..<599_920], grant: grant)
        XCTAssertEqual(readWindows([middle, later]).rows(live: []).only?.alternatives.only?.passage.actionItem?.recording, middle.row)
        let unrelated = try window(55, at: 320_100, text: "Keep the red ticket as well. Green ticket.",
                                   excerpts: [432_000..<451_200, earlierRange], grant: grant)
        XCTAssertEqual(Set(readWindows([later, unrelated]).rows(live: []).map(\.text)), [later.row.text, unrelated.row.text])
        let differentGrant = try window(56, at: 320_100, text: earlier.row.text, excerpts: [earlierRange],
                                        grant: .init(lane: NativeMutationFence(), output: nil, feature: NativeMutationFence()))
        XCTAssertEqual(readWindows([later, differentGrant]).rows(live: []).count, 2)
    }

    func testGrowingTailOfMultiWindowDraftKeepsEarlierSpeechOnceAndBothPlaybackActions() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let first = ["Réserver deux cafés.", "Go, go, go.", "We should check"]
        let next = ["We should check the order.", "Remember the address."]
        let earlier = try window(501, at: 0, text: first.joined(separator: " "),
            excerpts: [8_000..<77_000, 77_000..<176_000, 176_000..<211_000], grant: grant,
            lengths: first.map { $0.utf8.count })
        let later = try window(502, at: 160_040, text: next.joined(separator: " "),
            excerpts: [176_000..<255_000, 255_000..<322_000], grant: grant, lengths: next.map { $0.utf8.count })
        let before = readWindows([earlier])
        let slot = try XCTUnwrap(before.rows(live: []).only?.id)
        for order in [[earlier, later], [later, earlier]] {
            let reader = readWindows(order, previous: before)
            XCTAssertTrue(reader.overlapCandidates.isEmpty, "The growing decoder window needs no second model")
            for live in [[], [preview(first[2], 176_000..<211_000, identity: earlier.anchor.identity, windowed: true)]] {
                let rows = reader.rows(live: live)
                XCTAssertEqual(rows.count, 2)
                let before = try XCTUnwrap(rows.first { $0.actionItem?.recording?.id == 501 })
                let after = try XCTUnwrap(rows.first { $0.actionItem?.recording?.id == 502 })
                XCTAssertEqual(after.text, later.row.text)
                XCTAssertEqual(before.text, first.dropLast().joined(separator: " "))
                XCTAssertEqual(before.originalRecordingWording, earlier.row.text)
                XCTAssertEqual(before.id, slot)
            }
            XCTAssertEqual(readWindows([earlier], previous: reader).rows(live: []).only?.text, earlier.row.text)
        }
    }

    func testMultiWindowGrowthNeedsAnExactUniqueStartGrantAndSafeWording() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let other = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let first = ["Keep the meeting.", "Do not approve"]
        let earlier = try window(502, at: 0, text: first.joined(separator: " "),
            excerpts: [100_000..<171_000, 180_000..<210_000], grant: grant, lengths: first.map { $0.utf8.count })
        let phrase = "Do not approve the transfer."
        let range: [Range<Int64>] = [180_000..<249_000]
        for later in [
            try window(503, at: 160_000, text: phrase, excerpts: range, grant: other),
            try window(503, at: 160_000, text: phrase, continuity: UUID(), excerpts: range, grant: grant),
            try window(503, at: 160_000, text: phrase, excerpts: [180_001..<249_000], grant: grant),
            try window(503, at: 160_000, text: phrase, excerpts: [180_000..<210_000], grant: grant),
            try window(503, at: 160_000, text: "Do approve the transfer.", excerpts: range, grant: grant),
            try window(503, at: 160_000, text: "Do not approve. Do not approve.", excerpts: range, grant: grant)
        ] {
            let rows = readWindows([later, earlier]).rows(live: [])
            XCTAssertEqual(rows.map(\.text), [later.row.text, earlier.row.text])
        }
        let a = try window(503, at: 160_000, text: phrase, excerpts: range, grant: grant)
        let b = try window(504, at: 160_032, text: phrase, excerpts: range, grant: grant)
        XCTAssertEqual(readWindows([b, a, earlier]).rows(live: []).last?.text, earlier.row.text)
    }

    func testSharedAudioStartCannotTurnAMinusIntoAPlusOrHideAnInitial() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        for (tail, laterText) in [
            ("Set it to -5.", "Set it to 5 for today."),
            ("Set it to −5.", "Set it to 5 for today."),
            ("Set it to - 5.", "Set it to 5 for today."),
            ("We paid $42.", "We paid 42 last year."),
            ("The target was 50%.", "The target was 50 for today."),
            ("The grade was A…", "The grade was average."),
            ("The person was J...", "The person was Jack yesterday."),
            ("Here is my number 12456.", "Here is my number 124567 today.")
        ] {
            let longer = try window(516, at: 160_000, text: laterText, excerpts: [180_000..<252_000], grant: grant)
            for multiple in [true, false] {
                let fragments = multiple ? ["Where is it?", tail] : [tail]
                let original = try window(515, at: 0, text: fragments.joined(separator: " "),
                    excerpts: multiple ? [8_000..<99_000, 180_000..<210_000] : [180_000..<210_000],
                    grant: grant, lengths: fragments.map { $0.utf8.count })
                XCTAssertEqual(readWindows([longer, original]).rows(live: []).map(\.text),
                               [laterText, original.row.text], tail)
            }
        }
    }

    func testLongGrowingDraftShowsItsUncertainEndingOnceAndKeepsBothRecordings() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        for (tail, laterText, earlierEnding) in [
            ("We saw the waves turn around.", "We saw the waves turn round. Then we left.", "around."),
            ("A runner was due to arrive a…", "A runner was due to arrive after lunch.", "a…")
        ] {
            let parts = ["Go, go, go!", tail]
            let earlier = try window(591, at: 0, text: parts.joined(separator: " "),
                excerpts: [10_000..<50_000, 168_000..<212_000], grant: grant, lengths: parts.map { $0.utf8.count })
            let later = try window(592, at: 160_000, text: laterText, excerpts: [168_000..<248_000], grant: grant)
            let rows = readWindows([later, earlier]).rows(live: [])
            XCTAssertEqual(rows.map(\.text), [laterText, parts[0]])
            XCTAssertEqual(rows.last?.originalRecordingWording, earlier.row.text)
            XCTAssertEqual(rows.last?.earlierDraftEnding, earlierEnding)
            XCTAssertEqual(rows.map { $0.actionItem?.recording?.id }, [592, 591])
        }
    }

    func testShortDisputedGrowthKeepsBothOriginalsAndOnlyDisclosesTheEarlierDraft() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let oldInput: Range<Int64> = 178_000..<222_000, grownInput: Range<Int64> = 178_000..<232_000
        let opening = "Keep the folded map."
        for (draft, extensionText, disputed) in [
            ("After careful review, the depot KS is not entirely ready to report. We’re…",
             "After careful review, the depot case is not entirely ready report for... We are already working.",
             ["KS", "to report. We’re…"]),
            ("After careful review the harbour colour looked unusually bright yesterday.",
             "After careful review the harbour color looked unusually bright yesterday beneath the floodlights.",
             ["colour"]),
            ("After careful review engineers discovered the plans were missing from the secured hangar yesterday.",
             "After careful review engineers discovered the planes were missing from the secured hangar yesterday after a complete inspection.",
             ["plans"])
        ] {
            let earlier = try window(593, at: 0, text: opening + " " + draft,
                excerpts: [12_000..<170_000, oldInput], grant: grant, lengths: [opening.utf8.count, draft.utf8.count])
            let later = try window(594, at: 160_080, text: extensionText,
                excerpts: [grownInput], grant: grant, lengths: [extensionText.utf8.count])
            let original = readWindows([earlier])
            let originalID = try XCTUnwrap(original.rows(live: []).only?.id)
            let reader = readWindows([later, earlier], previous: original)
            let reloaded = readWindows([later, earlier], previous: reader)
            let oldPreview = preview(draft, oldInput, identity: earlier.anchor.identity, windowed: true, grant: grant)
            let latest = preview(extensionText, grownInput, identity: later.anchor.identity, windowed: true, grant: grant)
            let liveOnly = reader.rows(live: [latest], includeSaved: false)
            XCTAssertEqual(liveOnly.only?.text, extensionText)
            XCTAssertTrue(liveOnly.only?.isLive == true)
            for cached in [reader, reloaded] {
                XCTAssertTrue(cached.overlapCandidates.isEmpty)
                for live in [[], [oldPreview], [latest, oldPreview]] {
                    let rows = cached.rows(live: live)
                    XCTAssertEqual(rows.map(\.text), [extensionText, opening])
                    XCTAssertEqual(rows.last?.id, originalID)
                    XCTAssertEqual(rows.last?.earlierDraftFragment, draft)
                    XCTAssertEqual(rows.last?.earlierDraftReadings, disputed)
                    XCTAssertNil(rows.last?.earlierDraftEnding)
                    XCTAssertEqual(rows.last?.originalRecordingWording, earlier.row.text)
                    XCTAssertEqual(rows.compactMap { $0.actionItem?.recording }, [later.row, earlier.row])
                    XCTAssertNil(rows.first?.earlierDraftFragment)
                }
            }
            let restored = readWindows([earlier], previous: reloaded).rows(live: [])
            XCTAssertEqual(restored.only?.text, earlier.row.text)
            XCTAssertEqual(restored.only?.id, originalID)
            XCTAssertNil(restored.only?.earlierDraftFragment)

            let changedText = extensionText.replacingOccurrences(of: "After careful review", with: "After a meeting")
            let changed = try window(594, at: 160_080, text: changedText,
                excerpts: [grownInput], grant: grant, lengths: [changedText.utf8.count])
            let revised = readWindows([changed, earlier], previous: reloaded).rows(live: [])
            XCTAssertEqual(revised.map(\.text), [changedText, earlier.row.text])
            XCTAssertNil(revised.last?.earlierDraftFragment)
        }
    }

    func testDisputedGrowthRejectsRepeatedAnchorsChangedMeaningAndUnprovenInputs() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let unrelatedGrant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let oldInput: Range<Int64> = 178_000..<222_000, grownInput: Range<Int64> = 178_000..<232_000
        let opening = "Keep the folded map."
        let tail = "After careful review the depot KS is not entirely ready to report. We’re…"
        let newer = "After careful review the depot case is not entirely ready report for... We are already working."
        func older(_ tail: String, prefix: String = "Keep the folded map.") throws -> Window {
            try window(595, at: 0, text: prefix + " " + tail,
                excerpts: [12_000..<170_000, oldInput], grant: grant, lengths: [prefix.utf8.count, tail.utf8.count])
        }
        func later(_ text: String, input: Range<Int64> = 178_000..<232_000,
                   grant: ConversationExcerptGrant, proven: Bool = true, start: Int64 = 160_080) throws -> Window {
            try window(596, at: start, text: text, excerpts: [input], grant: grant, lengths: proven ? [text.utf8.count] : [])
        }
        let earlier = try older(tail, prefix: opening)
        let current = try later(newer, input: grownInput, grant: grant)
        let cases: [(Window, Window)] = [
            (try older(tail, prefix: "After careful review the depot called."), current),
            (earlier, try later(newer + " Is not entirely ready.", grant: grant)),
            (earlier, try later(newer.replacingOccurrences(of: "not entirely", with: "very nearly"), grant: grant)),
            (try older(tail.replacingOccurrences(of: "to report", with: "to pay $20")),
             try later(newer.replacingOccurrences(of: "report for", with: "pay $25"), grant: grant)),
            (try older(tail.replacingOccurrences(of: "to report", with: "to approve")),
             try later(newer.replacingOccurrences(of: "report for", with: "reject it"), grant: grant)),
            (try older(tail.replacingOccurrences(of: "to report", with: "to dismantle")), current),
            (earlier, try later(newer.replacingOccurrences(of: "case", with: "folder"), grant: grant)),
            (try older("After careful review the harbour colours looked unusually bright yesterday."),
             try later("After careful review the harbour collars looked unusually bright yesterday beneath the floodlights.", grant: grant)),
            (earlier, try later(newer, grant: unrelatedGrant)),
            (earlier, try later(newer, grant: grant, proven: false)),
            (earlier, try later(newer, input: 178_001..<232_000, grant: grant)),
            (earlier, try later(newer, input: oldInput, grant: grant)),
            (earlier, try later(newer, input: 178_000..<239_000, grant: grant)),
            (earlier, try later(newer, input: 178_000..<245_000, grant: grant)),
            (earlier, try later(newer, grant: grant, start: 160_081))
        ]
        for (old, new) in cases {
            let rows = readWindows([new, old]).rows(live: [])
            XCTAssertEqual(rows.map(\.text), [new.row.text, old.row.text])
            XCTAssertTrue(rows.allSatisfy { $0.earlierDraftFragment == nil })
        }
        let competitor = try window(597, at: 160_080, text: newer,
            excerpts: [grownInput], grant: grant, lengths: [newer.utf8.count])
        let ambiguous = readWindows([competitor, current, earlier]).rows(live: [])
        XCTAssertEqual(ambiguous.count, 3)
        XCTAssertTrue(ambiguous.allSatisfy { $0.earlierDraftFragment == nil })
    }

    func testVerifiedSameInputUsesOneReadingAndDisclosesTheWholeEarlierDraft() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let earlierLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let laterLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: earlierLink.lastInputID)
        let lead = "Wait, wait, wait."
        for (old, current) in [
            ("We met the supervisor by the water.", "We met the supervisor by the wharf after lunch."),
            ("Two and a half million people have left.", "2.5 million people have arrived."),
            ("Do not confirm the proposed meeting today.", "Do confirm the proposed meeting tomorrow.")
        ] {
            let a = try window(611, at: 0, text: lead + " " + old,
                excerpts: [70_000..<124_000, 199_900..<228_060], grant: grant,
                lengths: [lead.utf8.count, old.utf8.count], link: earlierLink)
            // This extended input cannot fit in the earlier recording.
            let b = try window(612, at: 160_080, text: current, excerpts: [199_900..<279_660],
                grant: grant, lengths: [current.utf8.count], link: laterLink)
            let original = readWindows([a])
            let stable = try XCTUnwrap(original.rows(live: []).only?.id)
            for order in [[a, b], [b, a]] {
                let reading = readWindows(order, previous: original)
                let rows = reading.rows(live: [])
                // The projection preserves feed order, including a reversed
                // feed. The earlier draft always belongs to the first file.
                XCTAssertEqual(rows.map(\.text), order.map { $0.row.id == 612 ? current : lead })
                XCTAssertEqual(rows.compactMap { $0.actionItem?.recording?.id }, order.map { $0.row.id })
                let preceding = try XCTUnwrap(rows.first { $0.id == stable })
                XCTAssertEqual(preceding.actionItem?.recording?.id, 611)
                XCTAssertEqual(preceding.earlierDraftReadings, [old])
                XCTAssertEqual(preceding.earlierDraftFragment, old)
                XCTAssertEqual(preceding.originalRecordingWording, a.row.text)
                XCTAssertFalse(preceding.compactEarlierDraft)
                let restored = try XCTUnwrap(readWindows([a], previous: reading).rows(live: []).only)
                XCTAssertEqual(restored.text, a.row.text)
                XCTAssertNil(restored.earlierDraftFragment)
            }
        }
    }

    func testLinkedFourWordOpeningKeepsTheFullDraftAcrossPagingAndRefresh() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let earlierLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let laterLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: earlierLink.lastInputID)
        let lead = "It happened inside."
        let tail = "Switch calls the rainbow."
        let opening = "which caused the rainbow. She had to learn a new discipline."
        let earlier = try window(601, at: 0, text: lead + " " + tail,
            excerpts: [70_000..<124_000, 216_320..<240_000], grant: grant,
            lengths: [lead.utf8.count, tail.utf8.count], link: earlierLink)
        func newer(_ text: String = opening, id: Int64 = 602, link: ConversationExcerptLink?) throws -> Window {
            try window(id, at: 160_080, text: text, excerpts: [216_320..<290_800], grant: grant,
                lengths: [text.utf8.count], link: link)
        }
        let later = try newer(link: laterLink)
        let head = readWindows([later])
        let laterID = try XCTUnwrap(head.rows(live: []).only?.id)
        let paged = readWindows([later, earlier], previous: head)
        let oldID = try XCTUnwrap(paged.rows(live: []).last?.id)
        for reading in [paged, readWindows([later, earlier], previous: paged)] {
            let rows = reading.rows(live: [])
            XCTAssertEqual(rows.map(\.id), [laterID, oldID])
            XCTAssertEqual(rows.map(\.text), [opening, lead])
            XCTAssertEqual(rows.compactMap { $0.actionItem?.recording }, [later.row, earlier.row])
            XCTAssertEqual(rows.last?.earlierDraftReadings, [tail])
            XCTAssertEqual(rows.last?.earlierDraftFragment, tail)
            XCTAssertEqual(rows.last?.originalRecordingWording, earlier.row.text)
        }
        let removed = try XCTUnwrap(readWindows([earlier], previous: paged).rows(live: []).only)
        XCTAssertEqual(removed.id, oldID)
        XCTAssertEqual(removed.text, earlier.row.text)
        XCTAssertNil(removed.earlierDraftFragment)

        let unlinked = try newer(link: nil)
        let unlinkedRows = readWindows([unlinked, earlier], previous: paged).rows(live: [])
        XCTAssertEqual(unlinkedRows.map(\.text), [unlinked.row.text, earlier.row.text])
        XCTAssertNil(unlinkedRows.last?.earlierDraftFragment)
        let duplicate = try newer(id: 603, link: laterLink)
        let ambiguous = readWindows([duplicate, later, earlier], previous: paged).rows(live: [])
        XCTAssertEqual(ambiguous.map(\.text), [duplicate.row.text, later.row.text, earlier.row.text])
        XCTAssertTrue(ambiguous.allSatisfy { $0.earlierDraftFragment == nil })
    }

    func testLinkedFourWordOpeningRejectsProtectedOrAmbiguousChanges() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let earlierLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let laterLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: earlierLink.lastInputID)
        let lead = "It happened inside."
        for (old, new, accepted) in [
            ("Weather altered the signal.", "whether alters the signal. She waited outside.", true),
            ("Weather altered the signal.", "whether alters the signal? She waited outside.", false),
            ("Weather altered the signal.", "whether alters the signal along the way.", false),
            ("Weather altered the signal.", "whether alters the signal. She also heard the signal.", false),
            ("Weather altered the signal.", "whether alters the signal. Yes.", false),
            ("Weather altered the bell.", "whether alters the bell. She waited outside.", false),
            ("Weather altered the signal.", "People heard the signal. She waited outside.", false),
            ("Weather would the signal.", "whether wound the signal. She waited outside.", false),
            ("Weather right the signal.", "whether rights the signal. She waited outside.", false),
            ("Weather leftward the signal.", "whether leftwards the signal. She waited outside.", false),
            ("Weather stops the signal.", "whether steps the signal. She waited outside.", false),
            ("Weather\u{1C}altered the signal.", "whether alters the signal. She waited outside.", false),
            ("Weather north the signal.", "whether norths the signal. She waited outside.", false),
            ("Weather northeast the signal.", "whether northwest the signal. She waited outside.", false),
            ("Weather pound the signal.", "whether pounds the signal. She waited outside.", false),
            ("Weather Sarah the signal.", "whether Sara the signal. She waited outside.", false),
            ("Weather +pole the signal.", "whether poles the signal. She waited outside.", false),
            ("Weather never the signal.", "whether newer the signal. She waited outside.", false),
            ("Weather four the signal.", "whether flour the signal. She waited outside.", false),
            ("Weather altered the signal.", "whether alters the signal.", false),
            ("Weather altered the signal.", "whether alters the signal. She heard the signal?", false),
            ("Marian altered the signal.", "Marion alters the signal. She waited outside.", false),
            ("Weather 4pole the signal.", "whether poles the signal. She waited outside.", false)
        ] {
            let earlier = try window(601, at: 0, text: lead + " " + old,
                excerpts: [70_000..<124_000, 216_320..<240_000], grant: grant,
                lengths: [lead.utf8.count, old.utf8.count], link: earlierLink)
            let later = try window(602, at: 160_080, text: new, excerpts: [216_320..<290_800], grant: grant,
                lengths: [new.utf8.count], link: laterLink)
            let rows = readWindows([later, earlier]).rows(live: [])
            if accepted {
                XCTAssertEqual(rows.map(\.text), [new, lead])
                XCTAssertEqual(rows.last?.earlierDraftReadings, [old])
            } else {
                XCTAssertEqual(rows.map(\.text), [new, earlier.row.text], new)
                XCTAssertNil(rows.last?.earlierDraftFragment, new)
            }
        }
    }

    func testLinkedShortInputWithChangedOpeningKeepsFullDraftAndBothPlaybacks() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let earlierLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let laterLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: earlierLink.lastInputID)
        let lead = "We crossed over."
        let tail = "Indeed, strong winds move a sail."
        let opening = "Indeed, strong wind moves a sand dune near campus. Birds gather."
        func older(_ words: String? = nil, lead otherLead: String? = nil,
                   input: Range<Int64> = 216_000..<240_000) throws -> Window {
            let text = words ?? tail, initial = otherLead ?? lead
            return try window(607, at: 0, text: initial + " " + text,
                excerpts: [70_000..<124_000, input], grant: grant,
                lengths: [initial.utf8.count, text.utf8.count], link: earlierLink)
        }
        func newer(_ words: String? = nil, input: Range<Int64> = 216_000..<264_000,
                   link: ConversationExcerptLink? = nil, otherGrant: ConversationExcerptGrant? = nil,
                   exactText: Bool = true) throws -> Window {
            let text = words ?? opening
            return try window(608, at: 160_080, text: text, excerpts: [input], grant: otherGrant ?? grant,
                lengths: [text.utf8.count - (exactText ? 0 : 1)], link: link)
        }
        let earlier = try older()
        let later = try newer(link: laterLink)
        let page = readWindows([later, earlier])
        let rows = page.rows(live: [])
        XCTAssertEqual(rows.map(\.text), [opening, lead])
        XCTAssertEqual(rows.last?.earlierDraftReadings, [tail])
        XCTAssertEqual(rows.last?.earlierDraftFragment, tail)
        XCTAssertEqual(rows.last?.originalRecordingWording, earlier.row.text)
        XCTAssertEqual(rows.last?.compactEarlierDraft, true)
        for (passage, original) in zip(rows, [later, earlier]) {
            let playback = try XCTUnwrap(passage.actionItem?.recording)
            XCTAssertEqual(playback, original.row)
            XCTAssertEqual(TranscriptAudioRequest(transcription: playback).excerpt?.path, original.row.audioPath)
        }
        XCTAssertEqual(readWindows([earlier], previous: page).rows(live: []).only?.text, earlier.row.text)
        XCTAssertEqual(readWindows([later, try older(lead: tail)]).rows(live: []).map(\.text), [opening, tail])

        let independent = [
            (earlier, try newer()),
            (earlier, try newer(link: .init(lastInputID: UUID(), extendsInputID: UUID()))),
            (earlier, try newer(link: laterLink, otherGrant: .init(lane: NativeMutationFence(), output: nil, feature: nil))),
            (earlier, try newer(link: laterLink, exactText: false)),
            (earlier, try newer(input: 216_001..<264_000, link: laterLink)),
            (earlier, try newer(input: 216_000..<263_999, link: laterLink)),
            (try older(input: 215_999..<240_000), try newer(input: 215_999..<264_001, link: laterLink)),
            (earlier, try newer(opening + " Indeed the wind moves a sand dune.", link: laterLink)),
            (earlier, try newer(opening + " Strong gusts followed.", link: laterLink)),
            (earlier, try newer("Indeed, strong gusts moves a sand dune near campus.", link: laterLink)),
            (earlier, try newer("Indeed strong wind moves a sand dune near campus.", link: laterLink)),
            (earlier, try newer("indeed, strong wind moves a sand dune near campus.", link: laterLink)),
            (earlier, try newer("Indeed, strong Wind moves a sand dune near campus.", link: laterLink)),
            (earlier, try newer("Indeed, strong wind moves a sand dune\tnear campus.", link: laterLink)),
            (earlier, try newer("Indeed, strong wind moves a sand dune near $5.", link: laterLink)),
            (try older("Indeed, the winds move a sail."),
             try newer("Indeed, the wind moves a sand dune near campus.", link: laterLink)),
            (try older("Indeed, tenants draft a long treaty."),
             try newer("Indeed, tenants drain a long trench near campus.", link: laterLink)),
            (try older("Indeed, strong fours move a sail."),
             try newer("Indeed, strong four moves a sand dune near campus.", link: laterLink)),
            (try older("Indeed, strong approves move a sail."),
             try newer("Indeed, strong approve moves a sand dune near campus.", link: laterLink)),
            (try older("Indeed, strong nor move a sail."),
             try newer("Indeed, strong for moves a sand dune near campus.", link: laterLink)),
            (try older("Indeed, strong winds move a paid."),
             try newer("Indeed, strong wind moves a pair near campus.", link: laterLink))
        ]
        for (first, second) in independent {
            let rows = readWindows([second, first], previous: page).rows(live: [])
            XCTAssertEqual(rows.map(\.text), [second.row.text, first.row.text], second.row.text)
            XCTAssertTrue(rows.allSatisfy { $0.earlierDraftFragment == nil }, second.row.text)
            XCTAssertTrue(rows.allSatisfy { !$0.compactEarlierDraft }, second.row.text)
        }
    }

    func testTwoEarlierInputsStayReadableWithAConfirmedShortPrefixRevision() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let earlierLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let laterLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: earlierLink.lastInputID)
        let lead = ["The hall was empty.", "Someone opened a window."]
        let tail = "Notice, the drum is a trap."
        let earlierFragments = lead + [tail]
        let laterFragments = ["Notice, they drum as a tram pulls into town. Birds scatter.", "A bell rings."]
        let earlier = try window(609, at: 1_282_240, text: earlierFragments.joined(separator: " "),
            excerpts: [1_282_240..<1_369_600, 1_389_600..<1_470_000, 1_497_600..<1_516_800],
            grant: grant, lengths: earlierFragments.map { $0.utf8.count }, sampleCount: 240_320, link: earlierLink)
        let later = try window(610, at: 1_442_560, text: laterFragments.joined(separator: " "),
            excerpts: [1_497_600..<1_577_600, 1_577_600..<1_630_000],
            grant: grant, lengths: laterFragments.map { $0.utf8.count }, sampleCount: 240_320, link: laterLink)

        let rows = readWindows([later, earlier]).rows(live: [])
        XCTAssertEqual(rows.map(\.text), [later.row.text, lead.joined(separator: " ")])
        XCTAssertEqual(rows.last?.earlierDraftReadings, [tail])
        XCTAssertEqual(rows.last?.earlierDraftFragment, tail)
        XCTAssertEqual(rows.last?.originalRecordingWording, earlier.row.text)
        XCTAssertEqual(rows.last?.compactEarlierDraft, true)
        XCTAssertEqual(rows.first?.compactEarlierDraft, false)
        for (passage, original) in zip(rows, [later, earlier]) {
            let retained = try XCTUnwrap(passage.actionItem?.recording)
            let request = TranscriptAudioRequest(transcription: retained)
            XCTAssertEqual(retained, original.row)
            XCTAssertTrue(request.requiresVerifiedExcerpt)
            XCTAssertEqual(request.excerpt?.path, original.row.audioPath)
        }
    }

    func testIdenticalSpeakerCanKeepAGrowingDraftAttachedToBothOriginals() throws {
        let lane = NativeMutationFence()
        let link = UUID()
        let short = try reviewedWindow(625, at: 0, fragments: ["She packs"], windows: [192_000..<224_000],
            lane: lane, link: .init(lastInputID: link, extendsInputID: nil))
        let long = try reviewedWindow(626, at: 160_000, fragments: ["She packed the turquoise vase for Tuesday."],
            windows: [192_000..<272_000], lane: lane, link: .init(lastInputID: UUID(), extendsInputID: link))
        let recordings = [long.row, short.row]
        let proofs = try recordings.map {
            try XCTUnwrap(CompanionTranscriptSnapshot.firstPassReferences(for: [$0], nativeStoreID: store).only)
        }
        let named = manuallyNamedPresentation(firstPassText: long.row.text, reference: proofs[0],
            words: long.row.text, identity: long.anchor.identity, samples: long.anchor.samples)
        let items = PreparedTranscriptProjection.make(recordings: recordings, speakers: [named],
            interval: .init(start: source.approximateOrigin, duration: 26), recordingReferences: proofs).items
        let original = ConversationReading()
        let trace = UUID()
        let early = preview(short.row.text, 192_000..<224_000, trace: trace, windowed: true)
        let slot = try XCTUnwrap(original.rows(live: [early]).only?.id)
        let before = readWindows([(short.row, short.anchor)], previous: original)
        for prior in [before, nil] {
            let reader = ConversationReading(feed: .init(items: items),
                anchors: [short.row.id: short.anchor, long.row.id: long.anchor], previous: prior)
            let initial = try XCTUnwrap(reader.rows(live: []).only)
            if prior != nil { XCTAssertEqual(initial.id, slot) }
            XCTAssertEqual(initial.speaker, "Marian")
            let growing = preview("She packed the turquoise vase for Tuesday morning.", 192_000..<304_000,
                trace: trace, windowed: true)
            let extended = try XCTUnwrap(reader.rows(live: [growing]).only)
            XCTAssertTrue(extended.isLive)
            XCTAssertEqual(extended.id, initial.id)
            XCTAssertEqual(extended.text, growing.update.text)
            XCTAssertEqual(extended.actionItem?.recording, long.row)
            XCTAssertEqual(extended.alternatives.only?.passage.actionItem?.recording, short.row)
            let settled = try XCTUnwrap(reader.rows(live: []).only)
            XCTAssertEqual(settled.id, extended.id)
            XCTAssertEqual(settled.actionItem?.turn?.reference, named.turnReferences.first)
            XCTAssertEqual(settled.retainedExcerpt, long.row)
            // A label has evidence only on the saved turn. A new speaker may be in the extension.
            XCTAssertNil(extended.speaker)
        }
    }

    func testIdenticalSpeakerResultOnEitherLinkedDraftKeepsWordsAndBothOriginals() throws {
        let lane = NativeMutationFence()
        let earlierLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let laterLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: earlierLink.lastInputID)
        let lead = "Wait, wait, wait."
        let earlier = try reviewedWindow(621, at: 0, fragments: [lead, "Pack the brass key"],
            windows: [72_000..<128_000, 200_000..<228_000], lane: lane, link: earlierLink)
        let later = try reviewedWindow(622, at: 160_000,
            fragments: ["Pack the brass key before lunch.", "Someone is at the door."],
            windows: [200_000..<280_000, 280_000..<328_000], lane: lane, link: laterLink)
        let windows = [later, earlier]
        let recordings = windows.map(\.row)
        let anchors = Dictionary(uniqueKeysWithValues: windows.map { ($0.row.id, $0.anchor) })
        let references = try windows.map {
            try XCTUnwrap(CompanionTranscriptSnapshot.firstPassReferences(for: [$0.row], nativeStoreID: store).only)
        }
        let before = readWindows(windows.map { ($0.row, $0.anchor) })
        let originalRows = before.rows(live: [])
        let expected = [later.row.text, lead]
        XCTAssertEqual(originalRows.map(\.text), expected)

        let interval = DateInterval(start: source.approximateOrigin, duration: 26)
        for (index, selected) in windows.enumerated() {
            let other = windows[1 - index]
            let speaker = manuallyNamedPresentation(firstPassText: selected.row.text, reference: references[index],
                words: selected.row.text, identity: selected.anchor.identity, samples: selected.anchor.samples)
            let items = PreparedTranscriptProjection.make(recordings: recordings, speakers: [speaker],
                interval: interval, recordingReferences: references).items
            XCTAssertEqual(items.compactMap(\.turn).only?.retainedExcerpt, selected.row)
            let revised = ConversationReading(feed: .init(items: items), anchors: anchors, previous: before)
            let rows = revised.rows(live: [])
            XCTAssertEqual(rows.map(\.text), expected)
            XCTAssertEqual(rows.map(\.id), originalRows.map(\.id))
            XCTAssertEqual(revised.recordingPassageIDs, before.recordingPassageIDs)

            let named = try XCTUnwrap(rows.first { $0.actionItem?.turn != nil })
            XCTAssertEqual(named.speaker, "Marian")
            XCTAssertEqual(named.actionItem?.turn?.reference, speaker.turnReferences.only)
            XCTAssertEqual(named.actionItem?.turn?.resolvedTurn?.firstPassReferences, [references[index]])
            XCTAssertEqual(named.actionItem?.turn?.resolvedTurn?.firstPassSourceIdentity, selected.anchor.identity)
            XCTAssertEqual(rows.first { $0.id != named.id }?.actionItem?.recording, other.row)
            XCTAssertEqual(rows.last?.originalRecordingWording, earlier.row.text)
            for (passage, original) in zip(rows, windows) {
                let playable = try XCTUnwrap(passage.actionItem?.recording ?? passage.retainedExcerpt)
                let request = TranscriptAudioRequest(transcription: playable)
                XCTAssertEqual(playable, original.row)
                XCTAssertEqual(request.id, original.row.id)
                XCTAssertEqual(try XCTUnwrap(request.excerpt).path, original.manifest.relativePath)
                XCTAssertTrue(request.requiresVerifiedExcerpt)
                XCTAssertEqual(request.end.timeIntervalSince(request.start), 15, accuracy: 0.001)
            }

            // A change anywhere in the speaker's wording breaks the tie to
            // the saved decoder fragments, even outside the overlapping text.
            let changed = index == 0 ? selected.row.text.replacingOccurrences(of: "Someone", with: "The courier")
                : selected.row.text.replacingOccurrences(of: lead, with: "Wait, please wait.")
            let differentSpeaker = manuallyNamedPresentation(firstPassText: selected.row.text, reference: references[index],
                words: changed, identity: selected.anchor.identity, samples: selected.anchor.samples)
            let differentItems = PreparedTranscriptProjection.make(recordings: recordings, speakers: [differentSpeaker],
                interval: interval, recordingReferences: references).items
            let different = ConversationReading(feed: .init(items: differentItems), anchors: anchors, previous: before)
            XCTAssertEqual(different.rows(live: []).map(\.text), index == 0 ? [changed, other.row.text] : [other.row.text, changed])

            let unanchored = ConversationReading(feed: .init(items: items), anchors: [other.row.id: other.anchor], previous: before)
            XCTAssertEqual(unanchored.rows(live: []).map(\.text), recordings.map(\.text))
            let unverifiedItems = PreparedTranscriptProjection.make(recordings: recordings, speakers: [speaker], interval: interval).items
            let unverified = ConversationReading(feed: .init(items: unverifiedItems), anchors: anchors, previous: before).rows(live: [])
            XCTAssertEqual(unverified.count, 3)
            XCTAssertNil(unverified.first { $0.actionItem?.turn != nil }?.retainedExcerpt)
            XCTAssertEqual(unverified.compactMap { $0.actionItem?.recording?.id }, recordings.map(\.id))
        }
    }

    func testInputLinkCannotResolveAnAmbiguousOrChangedRecording() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let aLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let bLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: aLink.lastInputID)
        let lead = "Get ready.", short = "The rental property was sold."
        let a = try window(613, at: 0, text: lead + " " + short,
            excerpts: [40_000..<85_000, 190_000..<218_160], grant: grant,
            lengths: [lead.utf8.count, short.utf8.count], link: aLink)
        func longer(_ phrase: String = "The rental property was vacant yesterday.", start: Int64 = 160_080,
                    range: Range<Int64> = 190_000..<269_760, link: ConversationExcerptLink?,
                    lane: ConversationExcerptGrant? = nil, id: Int64 = 614) throws -> Window {
            try window(id, at: start, text: phrase, excerpts: [range], grant: lane ?? grant,
                       lengths: [phrase.utf8.count], link: link)
        }
        let peer = try longer(link: bLink)
        let previous = readWindows([peer, a])
        XCTAssertEqual(previous.rows(live: []).last?.text, lead)
        let unsafe = [
            try longer(link: nil),
            try longer(link: .init(lastInputID: UUID(), extendsInputID: UUID())),
            try longer(start: 160_081, link: bLink),
            try longer(range: 190_001..<269_760, link: bLink),
            try longer(range: 190_000..<270_001, link: bLink),
            try longer(link: bLink, lane: .init(lane: NativeMutationFence(), output: nil, feature: nil)),
            try longer("The rental property was empty. The rental property was listed.", link: bLink),
            try longer("I rang the agency last week.", link: bLink)
        ]
        for b in unsafe {
            let rows = readWindows([b, a], previous: previous).rows(live: [])
            XCTAssertEqual(rows.map(\.text), [b.row.text, a.row.text])
            XCTAssertNil(rows.last?.earlierDraftFragment)
        }
        let other = try longer(link: bLink, id: 615)
        let ambiguous = readWindows([other, peer, a]).rows(live: [])
        XCTAssertEqual(ambiguous.map(\.text), [other.row.text, peer.row.text, a.row.text])
        XCTAssertTrue(ambiguous.allSatisfy { $0.earlierDraftFragment == nil })
    }

    func testSpellingRevisionUsesOnlyTheProvenOpeningLink() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let earlierLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let revisedLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: earlierLink.lastInputID)
        let successorLink = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: revisedLink.lastInputID)
        let lead = "Wait by the door.", tail = "We met the supervisor by the water."
        let opening = "We met the supervisor by the wharf after lunch.", ending = "Keep the original note."
        let earlier = try window(701, at: 0, text: lead + " " + tail,
            excerpts: [70_000..<124_000, 199_900..<228_060], grant: grant,
            lengths: [lead.utf8.count, tail.utf8.count], link: earlierLink)
        func revised(link: ConversationExcerptLink?, grant revisionGrant: ConversationExcerptGrant) throws -> Window {
            try window(702, at: 160_080, text: opening + " " + ending,
                excerpts: [199_900..<279_660, 345_000..<380_000], grant: revisionGrant,
                lengths: [opening.utf8.count, ending.utf8.count], spellingRevision: true, link: link)
        }
        let correction = try revised(link: revisedLink, grant: grant)
        let draftEnding = "Keep the orignal note."
        let draft = try window(704, at: 160_080, text: opening + " " + draftEnding,
            excerpts: [199_900..<279_660, 345_000..<380_000], grant: grant,
            lengths: [opening.utf8.count, draftEnding.utf8.count], link: revisedLink)
        let previous = readWindows([draft, earlier])
        XCTAssertEqual(previous.rows(live: []).map(\.text), [draft.row.text, lead])
        let afterCorrection = readWindows([correction, earlier], previous: previous).rows(live: [])
        XCTAssertEqual(afterCorrection.map(\.text), [correction.row.text, lead])
        XCTAssertEqual(afterCorrection.last?.earlierDraftReadings, [tail])

        let following = ending + " Ask the coordinator."
        let successor = try window(703, at: 320_160, text: following, excerpts: [345_000..<395_000], grant: grant,
            lengths: [following.utf8.count], link: successorLink)
        let joined = readWindows([successor, correction, earlier]).rows(live: [])
        XCTAssertEqual(joined.map(\.text), [following, correction.row.text, lead])
        XCTAssertEqual(joined.map { $0.actionItem?.recording?.id }, [703, 702, 701])
        XCTAssertEqual(joined.last?.earlierDraftReadings, [tail])
        XCTAssertNil(joined.first { $0.actionItem?.recording?.id == 702 }?.earlierDraftFragment)
        for independent in [try revised(link: nil, grant: grant),
                            try revised(link: .init(lastInputID: UUID(), extendsInputID: UUID()), grant: grant),
                            try revised(link: revisedLink, grant: .init(lane: NativeMutationFence(), output: nil, feature: nil))] {
            let separated = readWindows([independent, earlier]).rows(live: [])
            XCTAssertEqual(separated.map(\.text), [independent.row.text, earlier.row.text])
            XCTAssertNil(separated.last?.earlierDraftFragment)
        }
    }

    func testSpellingRevisionPreservesOnlyTheCertifiedEndingOnAnExactSharedInput() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let original = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: nil)
        let opening = "Leave it there.", middle = "We spotted a passing swallow outside the cafe."
        let tail = "We met the supervisor by the water."
        let longer = "We met the supervisor by the wharf after lunch."
        func revision(_ verified: Bool) throws -> Window {
            try window(701, at: 0, text: [opening, middle, tail].joined(separator: " "),
                excerpts: [20_000..<50_000, 70_000..<124_000, 199_900..<228_060], grant: grant,
                lengths: [opening, middle, tail].map { $0.utf8.count }, spellingRevision: true, link: original,
                verifiedEnding: verified)
        }
        for verified in [false, true] {
            for shared in [false, true] {
                let link = ConversationExcerptLink(lastInputID: UUID(), extendsInputID: shared ? original.lastInputID : UUID())
                let other = try window(702, at: 160_080, text: longer, excerpts: [199_900..<279_660],
                                       grant: grant, lengths: [longer.utf8.count], link: link)
                let shorter = try revision(verified)
                let result = readWindows([other, shorter]).rows(live: [])
                XCTAssertEqual(result.map(\.text), [longer, verified && shared ? opening + " " + middle : shorter.row.text])
                XCTAssertEqual(result.map { $0.actionItem?.recording?.id }, [702, 701])
                XCTAssertEqual(result.last?.earlierDraftReadings, verified && shared ? [tail] : [])
            }
        }
    }

    func testEqualDecoderRangesNeedFreshPhysicalProofForASpellingRevision() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let unrelatedGrant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let shared = "Stand by the garden gate.", ending = "Keep the original note."
        let equalInput: Range<Int64> = 180_000..<210_000
        let earlier = try window(705, at: 0, text: shared, excerpts: [equalInput], grant: grant, sampleCount: 240_000)
        func later(revised: Bool, grant: ConversationExcerptGrant) throws -> Window {
            try window(706, at: 160_000, text: shared + " " + ending,
                excerpts: [equalInput, 260_000..<290_000], grant: grant,
                lengths: [shared.utf8.count, ending.utf8.count], sampleCount: 240_000, spellingRevision: revised)
        }
        let ordinary = try later(revised: false, grant: grant)
        XCTAssertEqual(readWindows([ordinary, earlier]).rows(live: []).map(\.text), [ending, shared])
        let revision = try later(revised: true, grant: grant)
        let pending = readWindows([revision, earlier])
        XCTAssertEqual(pending.rows(live: []).map(\.text), [revision.row.text, earlier.row.text])
        let fresh = try proof(XCTUnwrap(pending.overlapCandidates.only))
        XCTAssertEqual(readWindows([revision, earlier], proofs: [fresh]).rows(live: []).map(\.text), [ending, shared])
        let unrelated = try later(revised: true, grant: unrelatedGrant)
        let separate = readWindows([unrelated, earlier], proofs: [fresh])
        XCTAssertTrue(separate.overlapCandidates.isEmpty)
        XCTAssertEqual(separate.rows(live: []).map(\.text), [unrelated.row.text, earlier.row.text])
    }

    func testDifferentGrantsClocksAndUnrelatedInputRangesKeepBothOriginalTexts() throws {
        let lane = NativeMutationFence(), feature = NativeMutationFence()
        let grant = ConversationExcerptGrant(lane: lane, output: nil, feature: feature)
        let short = try window(49, at: 0, text: "Open the door", excerpts: [192_000..<224_000], grant: grant)
        let wider = [192_000..<272_000] as [Range<Int64>]
        let words = "Open the door after the bell."
        let others = [
            try window(50, at: 160_080, text: words, excerpts: wider),
            try window(50, at: 160_080, text: words, excerpts: wider, grant: .init(lane: NativeMutationFence(), output: nil, feature: feature)),
            try window(50, at: 160_080, text: words, excerpts: wider, grant: .init(lane: lane, output: nil, feature: NativeMutationFence())),
            try window(50, at: 160_080, text: words, storeID: UUID(), excerpts: wider, grant: grant),
            try window(50, at: 160_080, text: words, track: .system, excerpts: wider, grant: grant),
            try window(50, at: 160_080, text: words, clockShift: 1, excerpts: wider, grant: grant),
            try window(50, at: 160_080, text: words, continuity: UUID(), excerpts: wider, grant: grant),
            try window(50, at: 160_080, text: words, excerpts: [192_001..<272_000], grant: grant),
            try window(50, at: 160_080, text: words, excerpts: [192_000..<224_000], grant: grant),
            try window(50, at: 160_080, text: words + " Keep the keys.", excerpts: [165_000..<180_000, 304_000..<336_000], grant: grant)
        ]
        for other in others {
            let rows = readWindows([other, short]).rows(live: [])
            XCTAssertEqual(Set(rows.map(\.text)), [short.row.text, other.row.text])
            XCTAssertTrue(rows.allSatisfy { $0.alternatives.isEmpty })
        }
        let macA = try window(51, at: 0, text: short.row.text, track: .system, excerpts: [192_000..<224_000],
                              grant: .init(lane: lane, output: NativeMutationFence(), feature: feature))
        let macB = try window(52, at: 160_080, text: words, track: .system, excerpts: wider,
                              grant: .init(lane: lane, output: NativeMutationFence(), feature: feature))
        XCTAssertEqual(readWindows([macA, macB]).rows(live: []).count, 2)
    }

    func testLongerLiveTailAlreadySavedWordForWordIsShownOnceAndNewWordsRemainVisible() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: NativeMutationFence())
        let texts = ["The café is open.", "Pack the kettle.", "Ring the front bell."]
        let inputs: [Range<Int64>] = [488_160..<559_920, 559_920..<631_920, 631_920..<710_400]
        let liveRange: Range<Int64> = 631_920..<711_840
        let saved = try window(61, at: 481_120, text: texts.joined(separator: " "), excerpts: inputs,
                               grant: grant, lengths: texts.map { $0.utf8.count })
        let reader = readWindows([saved])
        func draft(_ words: String, _ samples: Range<Int64> = 631_920..<711_840,
                   _ permission: ConversationExcerptGrant? = nil, windowed: Bool = true) -> LiveConversationLine {
            preview(words, samples, identity: saved.anchor.identity, windowed: windowed, grant: permission)
        }
        let identical = draft(texts[2], liveRange, grant)
        let finished = try XCTUnwrap(reader.rows(live: [identical]).only)
        XCTAssertEqual(finished.text, saved.row.text)
        XCTAssertEqual(finished.actionItem?.recording, saved.row)
        for independent in [draft(texts[2] + " Twice.", liveRange, grant), draft(texts[0], liveRange, grant),
                            draft(texts[2], 632_080..<711_840, grant), draft(texts[2], 631_920..<740_000, grant),
                            draft(texts[2], liveRange, grant, windowed: false), draft(texts[2]),
                            draft(texts[2], liveRange, .init(lane: NativeMutationFence(), output: nil, feature: nil))] {
            let rows = reader.rows(live: [independent])
            XCTAssertEqual(rows.count, 2)
            XCTAssertTrue(rows.contains { $0.isLive && $0.text == independent.update.text })
        }
        let missingProof = try window(62, at: 481_120, text: saved.row.text, excerpts: inputs, grant: grant)
        XCTAssertEqual(readWindows([missingProof]).rows(live: [identical]).count, 2)
        let disputed = try window(63, at: 481_119, text: saved.row.text, excerpts: inputs, grant: grant, lengths: texts.map { $0.utf8.count })
        XCTAssertEqual(readWindows([saved, disputed]).rows(live: [identical]).count, 3)
    }

    func testSavedExcerptCannotDisplaceUncoveredSpeechOrBorrowAnotherRecordingsRange() throws {
        let row = recordingExcerpt("Mail the papers. Ring the bell.", id: 42)
        let receipt = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: 0..<104_000, recognisedRanges: [0..<24_000, 80_000..<104_000], requiresExactPreviewRange: true))
        let saved = ConversationReading(feed: .init(items: [.recording(row)]), anchors: [row.id: receipt])
        let gap = preview("The door is open.", 32_000..<64_000, windowed: true)
        let initial = preview("Mail the papers", 0..<24_000, windowed: true)
        let extended = preview("Mail the papers on Friday.", 0..<48_000, windowed: true)
        XCTAssertEqual(Set(saved.rows(live: [gap, initial]).map(\.text)), [row.text, gap.update.text])
        XCTAssertEqual(Set(saved.rows(live: [extended]).map(\.text)), [row.text, extended.update.text])
        let single = recordingExcerpt("The train", id: 43)
        let prefix = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: 34_000..<60_000, requiresExactPreviewRange: true))
        let singleSaved = ConversationReading(feed: .init(items: [.recording(single)]), anchors: [single.id: prefix])
        for unrelated in [preview("Another speaker", 39_000..<96_000, windowed: true),
                          preview("Another store", 34_000..<76_000, nativeStore: UUID(), windowed: true),
                          preview("Mac playback", 34_000..<76_000, track: .system, windowed: true),
                          preview("The file ends before these words", 34_000..<256_000, windowed: true),
                          preview("A native streaming utterance", 34_000..<76_000)] {
            XCTAssertEqual(Set(singleSaved.rows(live: [unrelated]).map(\.text)), [single.text, unrelated.update.text])
        }
        let disputed = recordingExcerpt("A separate reading", id: 44)
        let competing = ConversationReading(feed: .init(items: [.recording(single), .recording(disputed)]),
                                           anchors: [single.id: prefix, disputed.id: prefix])
        XCTAssertEqual(competing.rows(live: [preview("Still speaking", 34_000..<76_000, windowed: true)]).count, 3)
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

    func testOverlappingUntimedRecordingsAreReadableUntilVerified() throws {
        let left = try window(1, at: 0, text: "Where is the envelope?")
        let centre = try window(2, at: 160_080, text: "Where is the envelope? The courier has it.")
        let right = try window(3, at: 320_160, text: "THE COURIER has it!")
        let inputs = [right, centre, left]
        let page = readWindows(inputs)
        XCTAssertEqual(page.rows(live: []).map(\.text), inputs.map(\.row.text))
        XCTAssertEqual(page.overlapCandidates.map(\.words.count), [4, 4])
        let slot = try XCTUnwrap(page.recordingPassageIDs[right.row.id])
        let verified = try page.overlapCandidates.map(proof)
        let projected = readWindows(inputs, previous: page, proofs: verified, preferred: slot)
        let rows = projected.rows(live: [])
        XCTAssertEqual(rows.map(\.text), ["The courier has it.", left.row.text])
        XCTAssertEqual(rows.first?.id, slot)
        XCTAssertEqual(rows.first?.item?.recording, centre.row)
        XCTAssertEqual(rows.first?.alternatives.only?.passage.item?.recording, right.row)
        XCTAssertEqual(projected.overlapCandidates(forPassageID: slot), page.overlapCandidates)
        XCTAssertEqual(readWindows([right, centre], previous: projected).rows(live: []).count, 2)
    }

    func testAcousticallyCheckedRegionalEndingKeepsTheContinuationAndBothRecordings() throws {
        let opening = "The painter put the last brush against the tree and mixed two"
        let earlier = try window(82, at: 0, text: "Stop. " + opening + " colors.")
        let later = try window(83, at: 160_080, text: opening + " colours. Add the details now.")
        let initial = readWindows([later, earlier])
        XCTAssertEqual(initial.rows(live: []).map(\.text), [later.row.text, earlier.row.text])
        let candidate = try XCTUnwrap(initial.overlapCandidates.only)
        XCTAssertEqual(candidate.words.last, "colors")
        let certificate = try proof(candidate)
        let joined = readWindows([later, earlier], previous: initial, proofs: [certificate])
        let rows = joined.rows(live: [])
        XCTAssertEqual(rows.map(\.text), ["Add the details now.", earlier.row.text])
        XCTAssertEqual(rows.compactMap(\.actionItem?.recording?.audioPath), [later.row.audioPath, earlier.row.audioPath])
        for ending in ["dollars", "collars", "numbers", "colours. Another"] {
            let changed = try window(83, at: 160_080, text: opening + " " + ending + ". Add the details now.")
            XCTAssertEqual(readWindows([changed, earlier], previous: joined, proofs: [certificate])
                .rows(live: []).first?.text, changed.row.text)
        }
    }

    func testEarlyReadingsKeepBothAmountsEvenWhenNormalisedWordsAgree() throws {
        for (first, second) in [("Set the level at -20.", "Set the level at 20."),
                                ("Send the fee of 20%.", "Send the fee of 20."),
                                ("The result is - 20.", "The result is 20."),
                                ("Please do not approve the order.", "Approve the order.")] {
            for sameRange in [false, true] {
                let range: Range<Int64>? = sameRange ? 170_000..<238_000 : nil
                let a = try window(152, at: 0, text: first, timed: range)
                let b = try window(153, at: 160_080, text: second, timed: range)
                let reading = readWindows([b, a])
                XCTAssertTrue(reading.overlapCandidates.isEmpty, first)
                XCTAssertEqual(reading.rows(live: []).map(\.text), [second, first])
            }
        }
    }

    func testRegionalSpellingCannotHideAChangedSignOrQuestion() throws {
        let opening = "Please check the sample and write down the final value as"
        for (a, b) in [("-20 colors.", "20 colours."), ("20% colors.", "20 colours."),
                       ("20 colors.", "20 colours?"), ("20 colors.", "20 colours. -"),
                       ("red colors", "red colours,"), ("20 colors.", "20 -colours.")] {
            let earlier = try window(82, at: 0, text: opening + " " + a)
            let later = try window(83, at: 160_080, text: opening + " " + b + " Add the details.")
            let page = readWindows([later, earlier])
            XCTAssertTrue(page.overlapCandidates.isEmpty, "\(a) and \(b)")
            XCTAssertEqual(page.rows(live: []).map(\.text), [later.row.text, earlier.row.text])
        }
    }

    func testAlternativeEndingRemainsVisibleAndPlaysItsOwnFile() throws {
        let recognised: Range<Int64> = 182_000..<224_000
        let earlier = try window(7, at: 0, text: "Please copy the transcript more than one.", timed: recognised)
        let later = try window(8, at: 160_080, text: "Please copy the transcript more than once.", timed: recognised)
        let passage = try XCTUnwrap(readWindows([later, earlier]).rows(live: []).only)
        XCTAssertEqual(passage.text, earlier.row.text)
        let alternative = try XCTUnwrap(passage.alternatives.only)
        XCTAssertEqual(alternative.otherEnding, "once.")
        XCTAssertEqual(alternative.passage.text, later.row.text)
        XCTAssertEqual(alternative.passage.item?.recording?.audioPath, later.row.audioPath)
        XCTAssertNotEqual(alternative.passage.item?.recording?.audioPath, passage.item?.recording?.audioPath)
    }

    func testIndependentOrAmbiguousSpeechRemainsInTheConversation() throws {
        let a = "Where is the envelope?", b = "The courier has it."
        let left = try window(1, at: 0, text: a)
        let centre = try window(2, at: 160_080, text: a + " " + b)
        let right = try window(3, at: 320_160, text: b)
        for other in [
            try window(4, at: 320_160, text: b, track: .system),
            try window(4, at: 320_160, text: b, storeID: UUID()),
            try window(4, at: 320_160, text: b, continuity: UUID()),
            try window(4, at: 320_160, text: b, clockShift: 1),
            try window(4, at: 320_161, text: b),
            try window(4, at: 320_160, text: b, pass: 2)
        ] {
            let rows = readWindows([other, centre, left]).rows(live: [])
            XCTAssertEqual(rows.count, 3)
            XCTAssertTrue(rows.contains { $0.item?.recording == other.row && $0.alternatives.isEmpty })
        }
        let repeated = try window(5, at: 160_080, text: a + " " + a + " " + b)
        let rows = readWindows([right, repeated, left]).rows(live: [])
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.contains { $0.item?.recording == left.row && $0.alternatives.isEmpty })
        let sameWords = try window(5, at: 160_080, text: a)
        XCTAssertEqual(readWindows([sameWords, left]).rows(live: []).count, 2)
        let disputed = try window(6, at: 160_080, text: "The other shop opens.")
        XCTAssertEqual(readWindows([disputed, left]).rows(live: []).count, 2)
        let prefix = try window(7, at: 0, text: "Yes, yes, yes, yes.")
        let longer = try window(8, at: 160_080, text: "Yes, yes, yes, yes. Let's go.")
        XCTAssertEqual(readWindows([longer, prefix]).rows(live: []).count, 2)
        let leftWithUniqueWords = try window(9, at: 0, text: "Ring the bell. " + a)
        XCTAssertEqual(readWindows([centre, leftWithUniqueWords]).rows(live: []).count, 2)
    }

    func testIdenticalTimedWordsRequireTheSameOriginalSamples() throws {
        let first = try window(1, at: 0, text: "Yes.", timed: 182_000..<192_000)
        let repeated = try window(2, at: 160_080, text: "Yes.", timed: 195_000..<205_000)
        XCTAssertEqual(readWindows([repeated, first]).rows(live: []).count, 2)
        let same = try window(2, at: 160_080, text: "YES", timed: 182_000..<192_000)
        let single = try XCTUnwrap(readWindows([same, first]).rows(live: []).only)
        XCTAssertEqual(single.alternatives.only?.passage.item?.recording, same.row)
        // A concurrent live line at different samples stays separately readable.
        let live = preview("Yes.", 194_000..<205_000)
        XCTAssertEqual(readWindows([same, first]).rows(live: [live]).count, 2)
    }

    func testSharedFiveSecondTailReadsOnceAndRetainsBothFullRecordings() throws {
        let earlier = try window(72, at: 0,
            text: "The kettle is ready when the lanterns flicker beside the empty garden gate.",
            sampleCount: 240_000)
        let later = try window(73, at: 160_000,
            text: "When the lanterns flicker beside the empty garden gate. Bring the blue blanket.",
            sampleCount: 240_000)
        let page = readWindows([later])
        let laterID = try XCTUnwrap(page.rows(live: []).only?.id)
        let unverified = readWindows([later, earlier], previous: page)
        XCTAssertEqual(unverified.rows(live: []).map(\.text), [later.row.text, earlier.row.text])
        let verified = try unverified.overlapCandidates.map(proof)
        for projection in [readWindows([later, earlier], previous: unverified, proofs: verified),
                           readWindows([later, earlier], proofs: verified)] {
            let rows = projection.rows(live: [])
            XCTAssertEqual(rows.map(\.text), ["Bring the blue blanket.", earlier.row.text])
            let continuation = try XCTUnwrap(rows.first)
            XCTAssertEqual(continuation.actionItem?.recording, later.row)
            XCTAssertEqual(continuation.originalRecordingWording, later.row.text)
            XCTAssertEqual(rows.last?.actionItem?.recording, earlier.row)
        }
        XCTAssertEqual(readWindows([later, earlier], previous: page).rows(live: []).first?.id, laterID)
    }

    func testNewClosingRecordingKeepsBothReadingsAndControlsUntilTheAudioIsVerified() async throws {
        @MainActor final class Page { var arrived = false }
        let page = Page()
        let early = try shortTailDraft(), late = try shortTailSentence()
        let storeID = store, original = early.row, closing = late.row
        let anchors = [original.id: early.anchor, closing.id: late.anchor]
        let gate = AsyncStream.makeStream(of: Void.self)
        let stream = gate.stream
        defer { gate.continuation.finish() }
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            let both = await page.arrived
            return .init(entries: both ? [closing, original] : [original], nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) },
           readConversationSources: { _ in (storeID, anchors) }, verifyConversationOverlap: { _ in
               for await _ in stream { break }
               // A genuine repeat must stay visible throughout the comparison.
               return nil
           })
        _ = NSApplication.shared
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false },
            openEvidence: { _ in XCTFail("No history navigation during comparison") })
        let content = view.padding(16).environment(\.colorScheme, .dark)
        #if DEBUG
        let controller = NSHostingController(rootView: content.environment(\.observesTranscriptControlActions, true))
        #else
        let controller = NSHostingController(rootView: content)
        #endif
        let size = NSSize(width: 980, height: 720)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            model.setActive(false)
            evidence.closeEvidence()
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil
            window.close()
        }
        let surface = ReadingSurface(host: controller.view)
        model.setActive(true)
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("first visible paragraph") {
            model.presentationReady && surface.conversationRows.count == 1
        }
        page.arrived = true
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("separate recording controls") { surface.conversationRows.count == 2 }
        let firstPaint = try surface.words()
        XCTAssertTrue(firstPaint.contains("checking overlap"), firstPaint)
        XCTAssertEqual(firstPaint.components(separatedBy: "million units are due").count - 1, 2, firstPaint)
        #if DEBUG
        for id in [original.id, closing.id] {
            let passage = try XCTUnwrap(model.conversationReading.recordingPassageIDs[id])
            XCTAssertTrue(surface.hasControl("live-play-\(passage)"))
        }
        #endif
        gate.continuation.finish()
        try await surface.wait("independent spoken repeat") {
            guard model.comparingNewEnding(in: model.conversationReading.rows(live: [])) == nil else { return false }
            let rendered = try surface.words()
            return !rendered.contains("checking overlap")
                && rendered.components(separatedBy: "million units are due").count == 3
        }
    }

    func testNewClosingRecordingShowsItsOwnActionsWhileComparingTheSharedWords() async throws {
        let older = try shortTailDraft(), newer = try shortTailSentence()
        let original = older.row, closing = newer.row
        let storeID = store, now = closing.endTime.addingTimeInterval(1)
        let anchors = [original.id: older.anchor, closing.id: newer.anchor]
        for outcome in ["confirmed", "distinct", "deferred", "paused", "hidden", "cold"] {
            let comparison = AsyncStream.makeStream(of: Void.self)
            let releases = comparison.stream
            let model = LiveContextWorkspaceModel(loadAudio: { interval, _, _ in
                .init(entries: interval.end >= closing.endTime || outcome == "cold" ? [closing, original] : [original],
                      nextCursor: nil)
            }, loadScreens: { _ in .init(rows: [], hasMore: false) },
               readConversationSources: { _ in (storeID, anchors) }, verifyConversationOverlap: { candidate in
                   for await _ in releases { break }
                   if outcome == "distinct" { return nil }
                   if outcome == "deferred" { throw CancellationError() }
                   return ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
                        checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
               })
            model.setActive(true)
            defer {
                comparison.continuation.finish()
                model.setActive(false)
            }
            await model.refresh(now: now.addingTimeInterval(-8))
            let earlierID = try XCTUnwrap(model.conversationReading.recordingPassageIDs[original.id])
            model.noteVisibleConversationPassage(earlierID, visible: true)
            await model.refresh(now: now)
            let rows = model.conversationReading.rows(live: [])
            XCTAssertEqual(rows.map(\.text), [closing.text, original.text])
            XCTAssertEqual(rows.map { $0.actionItem?.recording?.id }, [closing.id, original.id])
            if outcome == "cold" {
                XCTAssertNil(model.comparingNewEnding(in: rows))
                continue
            }
            let handle = try XCTUnwrap(model.comparingNewEnding(in: rows), outcome)
            let newerLine = preview("These are brand new words.", 310_000..<338_000, trace: UUID())
            let withLive = model.conversationReading.rows(live: [newerLine])
            XCTAssertEqual(withLive.first?.text, "These are brand new words.")
            XCTAssertNil(model.comparingNewEnding(in: withLive))
            if outcome == "paused" { model.pauseFollowing() }
            if outcome == "hidden" { model.setActive(false) }
            if ["paused", "hidden"].contains(outcome) {
                XCTAssertNil(model.comparingNewEnding(in: rows))
                continue
            }
            XCTAssertEqual(model.comparingNewEnding(in: rows), handle)
            comparison.continuation.finish()
            let end = ContinuousClock.now + .seconds(2)
            while model.comparingNewEnding(in: rows) != nil && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNil(model.comparingNewEnding(in: rows))
            let final = model.conversationReading.rows(live: [])
            if outcome == "confirmed" {
                XCTAssertEqual(final.map(\.text), ["View the summary. We have the project estimate. Two and a half million units are due."])
                XCTAssertEqual(final.first?.originalRecordingWording, original.text)
                XCTAssertEqual(final.first?.alternatives.first?.passage.actionItem?.recording?.id, closing.id)
            } else {
                XCTAssertEqual(final.map(\.text), [closing.text, original.text])
            }
        }
    }

    func testReopeningAShortEndingKeepsBothRecordingsUntilItsCurrentProofReturns() async throws {
        @MainActor final class Requests {
            private(set) var count = 0
            func record() -> Int { count += 1; return count }
        }
        let requests = Requests()
        let earlier = try shortTailDraft(), later = try shortTailSentence()
        let rows = [later.row, earlier.row], storeID = store
        let anchors = [earlier.row.id: earlier.anchor, later.row.id: later.anchor]
        let now = later.row.endTime.addingTimeInterval(1)
        let revalidation = AsyncStream.makeStream(of: Void.self)
        let releases = revalidation.stream
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in .init(entries: rows, nextCursor: nil) },
            loadScreens: { _ in .init(rows: [], hasMore: false) },
            readEntry: { id in rows.first { $0.id == id } },
            readConversationSources: { _ in (storeID, anchors) }, verifyConversationOverlap: { candidate in
                if await requests.record() > 1 {
                    for await _ in releases { break }
                }
                return ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
                    checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
            })
        defer {
            revalidation.continuation.finish()
            model.setActive(false)
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(condition())
        }

        model.setActive(true)
        await model.refresh(now: now)
        let pinned = try XCTUnwrap(model.conversationReading.recordingPassageIDs[earlier.row.id])
        model.noteReadingPosition(pinned)
        model.pauseFollowing()
        model.noteVisibleConversationPassage(pinned, visible: true)
        try await waitUntil { model.conversationReading.rows(live: []).count == 1 }
        XCTAssertEqual(requests.count, 1)
        model.setActive(false)
        model.setActive(true)
        await model.refresh(now: now)
        XCTAssertTrue(model.presentationReady)
        XCTAssertEqual(requests.count, 1, "Reopening the data alone cannot request verification")
        XCTAssertEqual(model.pinnedReadingID, pinned)
        model.noteVisibleConversationPassage(pinned, visible: true)
        try await waitUntil { requests.count == 2 }
        let unverified = model.conversationReading.rows(live: [])
        XCTAssertEqual(unverified.map(\.text), rows.map(\.text))
        XCTAssertEqual(unverified.map { $0.actionItem?.recording?.id }, rows.map { Optional($0.id) })

        revalidation.continuation.finish()
        try await waitUntil { model.conversationReading.rows(live: []).count == 1 }
        let verified = try XCTUnwrap(model.conversationReading.rows(live: []).only)
        XCTAssertEqual(verified.text, "View the summary. We have the project estimate. Two and a half million units are due.")
        XCTAssertEqual(verified.originalRecordingWording, earlier.row.text)
        XCTAssertEqual(verified.actionItem?.recording, earlier.row)
        XCTAssertEqual(verified.alternatives.first?.passage.actionItem?.recording, later.row)
        XCTAssertEqual(verified.id, pinned)
        XCTAssertEqual(model.pinnedReadingID, pinned)
        XCTAssertFalse(model.followingLive)
    }

    func testShortUntimedFirstPassReadsOnceOnlyAfterTheOverlappingAudioIsVerified() throws {
        let earlier = try shortTailDraft()
        let later = try shortTailSentence()
        let originals = [later, earlier]
        XCTAssertTrue(later.anchor.recognisedRanges.isEmpty)
        XCTAssertEqual(later.anchor.sentencePosition, .only)
        XCTAssertEqual(later.row.transcriptionPass, 1)
        XCTAssertEqual(later.row.batchAudioPath, later.row.audioPath)

        let pending = readWindows(originals)
        XCTAssertEqual(pending.rows(live: []).map(\.text), originals.map(\.row.text))
        let candidate = try XCTUnwrap(pending.overlapCandidates.only)
        XCTAssertEqual(candidate.earlierRowID, earlier.row.id)
        XCTAssertEqual(candidate.laterRowID, later.row.id)
        XCTAssertEqual(candidate.samples, 160_320..<240_320)
        XCTAssertEqual(candidate.verificationWindow, 160_320..<240_320)
        XCTAssertEqual(candidate.earlierWords, 7..<13)
        XCTAssertEqual(candidate.laterWords, 0..<9)
        XCTAssertNil(ConversationOverlapProof(candidate: candidate, recognisedSamples: 188_800..<233_600,
            checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
        XCTAssertNil(ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
            checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: 240_320..<250_000))

        let checked = try proof(candidate)
        for previous in [nil, pending] {
            let verified = readWindows(originals, previous: previous, proofs: [checked])
            let reading = try XCTUnwrap(verified.rows(live: []).only)
            XCTAssertEqual(reading.text, "View the summary. We have the project estimate. Two and a half million units are due.")
            XCTAssertEqual(reading.originalRecordingWording, earlier.row.text)
            XCTAssertEqual(reading.actionItem?.recording, earlier.row)
            let alternate = try XCTUnwrap(reading.alternatives.only)
            XCTAssertEqual(alternate.passage.text, later.row.text)
            XCTAssertEqual(alternate.passage.actionItem?.recording, later.row)

            let revoked = readWindows(originals, previous: verified)
            XCTAssertEqual(revoked.rows(live: []).map(\.text), originals.map(\.row.text))
            let replaced = [try shortTailSentence(id: 629, path: later.row.audioPath), earlier]
            let stale = readWindows(replaced, previous: verified, proofs: [checked])
            XCTAssertEqual(stale.rows(live: []).map(\.text), replaced.map(\.row.text))
        }
    }

    func testCheckedEndingOnPageKeepsBothActionsAndDisappearsWithThePageReceipt() throws {
        let first = try shortTailDraft()
        let last = try shortTailSentence()
        let original = readWindows([last, first])
        var verified = last
        let candidate = try XCTUnwrap(original.overlapCandidates.only)
        let permission = NativeMutationFence()
        let identity = CheckedRecordingEnding.Identity(earlier: UUID(), later: UUID())
        let copy = CheckedRecordingEnding(try proof(candidate), identity: identity) { true }
        verified.anchor.checkedEnding = CheckedRecordingEnding(try proof(candidate), identity: identity) {
            (try? permission.withAdmission { true }) == true
        }
        XCTAssertEqual(verified.anchor.checkedEnding, copy)
        XCTAssertNotEqual(copy, CheckedRecordingEnding(try proof(candidate), identity: .init(earlier: UUID(), later: UUID())) { true })
        for previous in [nil, original] {
            let projected = readWindows([verified, first], previous: previous)
            XCTAssertTrue(projected.overlapCandidates.isEmpty)
            let one = try XCTUnwrap(projected.rows(live: []).only)
            XCTAssertEqual(one.text, "View the summary. We have the project estimate. Two and a half million units are due.")
            XCTAssertEqual(one.originalRecordingWording, first.row.text)
            XCTAssertEqual(one.actionItem?.recording, first.row)
            XCTAssertEqual(one.alternatives.only?.passage.actionItem?.recording, last.row)
            let revoked = readWindows([last, first], previous: projected)
            XCTAssertEqual(revoked.rows(live: []).map(\.text), [last.row.text, first.row.text])
            XCTAssertEqual(revoked.overlapCandidates, [candidate])
            let changed = try shortTailDraft(opening: "Here is another summary.")
            let other = readWindows([verified, changed], previous: projected)
            XCTAssertEqual(other.rows(live: []).map(\.text), [last.row.text, changed.row.text])
        }
        let shown = readWindows([verified, first])
        permission.invalidate()
        XCTAssertEqual(shown.rows(live: []).map(\.text), [last.row.text, first.row.text])
        let expired = readWindows([verified, first], previous: shown)
        XCTAssertEqual(expired.rows(live: []).map(\.text), [last.row.text, first.row.text])
    }

    func testCheckedHalfUsesTheExactSpokenPhraseWithoutRewritingEitherSource() throws {
        let earlier = try shortTailDraft(amount: "1.5")
        let later = try shortTailSentence("estimate. One  and a half million units are due.")
        let rows = [later, earlier]
        let original = readWindows(rows)
        let checked = try proof(XCTUnwrap(original.overlapCandidates.only))
        let reading = readWindows(rows, previous: original, proofs: [checked])
        let shown = try XCTUnwrap(reading.rows(live: []).only)
        XCTAssertEqual(shown.text, "View the summary. We have the project estimate. One  and a half million units are due.")
        XCTAssertEqual(shown.originalRecordingWording, earlier.row.text)
        XCTAssertEqual(shown.actionItem?.recording, earlier.row)
        XCTAssertEqual(shown.alternatives.only?.passage.actionItem?.recording, later.row)
        let changed = try shortTailDraft(amount: "2.5")
        let mismatch = readWindows([later, changed], previous: reading, proofs: [checked])
        XCTAssertEqual(mismatch.rows(live: []).map(\.text), [later.row.text, changed.row.text])
    }

    func testRevokedShortEndingGrantRejectsOutstandingAndCachedAcousticProofs() throws {
        for revoked in ["output", "feature", "saved comparison"] {
            let lane = NativeMutationFence()
            let output = NativeMutationFence()
            let feature = NativeMutationFence()
            let savedComparison = NativeMutationFence()
            var grant = ConversationExcerptGrant(lane: lane, output: output, feature: feature)
            grant.savedComparison = savedComparison
            let earlier = try shortTailDraft(grant: grant)
            let later = try shortTailSentence()
            let originals = [later, earlier]
            let pending = readWindows(originals)
            let candidate = try XCTUnwrap(pending.overlapCandidates.only)
            let pendingID = try XCTUnwrap(pending.recordingPassageIDs[earlier.row.id])
            XCTAssertEqual(pending.overlapCandidates(forPassageID: pendingID), [candidate])
            let checked = try proof(candidate)
            let spoken = readWindows(originals, previous: pending, proofs: [checked])
            XCTAssertEqual(spoken.rows(live: []).count, 1)

            switch revoked {
            case "output": output.invalidate()
            case "feature": feature.invalidate()
            default: savedComparison.invalidate()
            }

            // An already visible page and every later projection must restore
            // the two saved texts and their independent recording actions.
            XCTAssertTrue(pending.overlapCandidates.isEmpty, revoked)
            XCTAssertTrue(pending.overlapCandidates(forPassageID: pendingID).isEmpty, revoked)
            for reader in [spoken, readWindows(originals, proofs: [checked]),
                           readWindows(originals, previous: pending, proofs: [checked])] {
                let rows = reader.rows(live: [])
                XCTAssertEqual(rows.map(\.text), originals.map(\.row.text), revoked)
                XCTAssertEqual(rows.map { $0.actionItem?.recording?.id }, originals.map { Optional($0.row.id) }, revoked)
                XCTAssertTrue(reader.overlapCandidates.isEmpty, revoked)
            }
        }
    }

    func testExpiredPageEndingCannotFallBackToAcousticProofAfterGrantRevocation() throws {
        let feature = NativeMutationFence()
        let earlier = try shortTailDraft(grant: .init(lane: NativeMutationFence(), output: nil, feature: feature))
        let last = try shortTailSentence()
        let pending = readWindows([last, earlier])
        let checked = try proof(XCTUnwrap(pending.overlapCandidates.only))
        let receipt = NativeMutationFence()
        var verified = last
        verified.anchor.checkedEnding = CheckedRecordingEnding(checked, identity: .init(earlier: UUID(), later: UUID())) {
            (try? receipt.withAdmission { true }) == true
        }
        let shown = readWindows([verified, earlier], previous: pending, proofs: [checked])
        XCTAssertEqual(shown.rows(live: []).count, 1)

        receipt.invalidate()
        feature.invalidate()
        let expired = readWindows([verified, earlier], previous: shown, proofs: [checked])
        for reader in [shown, expired] {
            XCTAssertEqual(reader.rows(live: []).map(\.text), [last.row.text, earlier.row.text])
            XCTAssertTrue(reader.overlapCandidates.isEmpty)
        }
    }

    func testReplacementSavedEndingGrantNeedsItsOwnAcousticProof() throws {
        let lane = NativeMutationFence()
        let feature = NativeMutationFence()
        let retired = NativeMutationFence()
        var grant = ConversationExcerptGrant(lane: lane, output: nil, feature: feature)
        grant.savedComparison = retired
        let earlier = try shortTailDraft(grant: grant)
        let later = try shortTailSentence()
        let pending = readWindows([later, earlier])
        let oldCandidate = try XCTUnwrap(pending.overlapCandidates.only)
        let oldProof = try proof(oldCandidate)
        retired.invalidate()

        grant.savedComparison = NativeMutationFence()
        let replacement = try shortTailDraft(grant: grant)
        XCTAssertEqual(replacement.anchor, earlier.anchor, "Ordinary excerpt matching retains its original equality")
        let reread = readWindows([later, replacement], previous: pending, proofs: [oldProof])
        let current = try XCTUnwrap(reread.overlapCandidates.only)
        XCTAssertNotEqual(current, oldCandidate)
        XCTAssertEqual(reread.rows(live: []).map(\.text), [later.row.text, earlier.row.text])
        let confirmed = readWindows([later, replacement], previous: reread, proofs: [try proof(current)])
        XCTAssertEqual(confirmed.rows(live: []).count, 1)
    }

    func testRevokedEndingKeepsInheritedParagraphIDsAcrossTheReaderAndRefresh() throws {
        for expiresPageReceipt in [true, false] {
            let feature = NativeMutationFence()
            let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: feature)
            let earlier = try shortTailDraft(grant: grant)
            let later = try shortTailSentence()
            let unrelated = try window(630, at: 400_000, text: "Keep this separate recording visible.",
                                       timed: 420_000..<440_000, sampleCount: 240_000)
            let originals = [unrelated, later, earlier]
            let precursor = ConversationReading()
            let earlierTrace = UUID(), unrelatedTrace = UUID()
            let live = precursor.rows(live: [
                preview(unrelated.row.text, 420_000..<440_000, trace: unrelatedTrace, identity: unrelated.anchor.identity),
                preview("We have the project estimate.", 111_600..<176_000, trace: earlierTrace,
                        identity: earlier.anchor.identity, windowed: true, grant: grant)
            ])
            let pinned = try XCTUnwrap(live.first { $0.traceID == earlierTrace }?.id)
            let unrelatedID = try XCTUnwrap(live.first { $0.traceID == unrelatedTrace }?.id)
            let pending = readWindows(originals, previous: precursor, preferred: pinned)
            let candidate = try XCTUnwrap(pending.overlapCandidates.only)
            let checked = try proof(candidate)
            XCTAssertEqual(pending.recordingPassageIDs[earlier.row.id], pinned)
            XCTAssertEqual(pending.recordingPassageIDs[unrelated.row.id], unrelatedID)

            let receipt = NativeMutationFence()
            var withReceipt = later
            withReceipt.anchor.checkedEnding = CheckedRecordingEnding(checked, identity: .init(earlier: UUID(), later: UUID())) {
                (try? receipt.withAdmission { true }) == true
            }
            let shown = expiresPageReceipt
                ? readWindows([unrelated, withReceipt, earlier], previous: pending, preferred: pinned)
                : readWindows(originals, previous: pending, proofs: [checked], preferred: pinned)
            XCTAssertEqual(shown.rows(live: []).map(\.id), [unrelatedID, pinned])
            XCTAssertEqual(shown.recordingPassageIDs[later.row.id], pinned)
            XCTAssertEqual(shown.savedCount, 2)

            if expiresPageReceipt { receipt.invalidate() } else { feature.invalidate() }

            let split = shown.rows(live: [])
            let restoredClosingID = try XCTUnwrap(split.first { $0.actionItem?.recording?.id == later.row.id }?.id)
            XCTAssertNotEqual(restoredClosingID, pinned)
            XCTAssertEqual(split.map(\.id), [unrelatedID, restoredClosingID, pinned])
            XCTAssertEqual(split.map(\.text), originals.map(\.row.text))
            XCTAssertEqual(shown.savedCount, 3)
            XCTAssertEqual(shown.lastSavedID, pinned)
            XCTAssertEqual(shown.recordingPassageIDs[earlier.row.id], pinned)
            XCTAssertEqual(shown.recordingPassageIDs[later.row.id], restoredClosingID)
            XCTAssertEqual(shown.recordingPassageIDs[unrelated.row.id], unrelatedID)
            let candidates = expiresPageReceipt ? [candidate] : []
            XCTAssertEqual(shown.overlapCandidates(forPassageID: pinned), candidates)
            XCTAssertEqual(shown.overlapCandidates(forPassageID: restoredClosingID), candidates)
            XCTAssertTrue(shown.overlapCandidates(forPassageID: unrelatedID).isEmpty)

            let refreshed = readWindows(originals, previous: shown, preferred: pinned)
            XCTAssertEqual(refreshed.rows(live: []).map(\.id), [unrelatedID, restoredClosingID, pinned])
        }
    }

    func testRefreshingOneExpiredEndingKeepsTheOtherTracksCurrentReceipt() async throws {
        actor Reads {
            private var count = 0
            func next() -> Int { count += 1; return count }
        }
        let microphone = try shortTailDraft()
        let microphoneClosing = try shortTailSentence()
        let output = NativeMutationFence()
        let system = try shortTailDraft(grant: .init(lane: NativeMutationFence(), output: output, feature: nil),
                                        id: 630, track: .system)
        let systemClosing = try shortTailSentence(id: 631, track: .system)
        let originals = [microphoneClosing, systemClosing, microphone, system]
        let pending = readWindows(originals)
        let micProof = try proof(XCTUnwrap(pending.overlapCandidates.first { $0.source == .microphone }))
        let systemProof = try proof(XCTUnwrap(pending.overlapCandidates.first { $0.source == .system }))
        let micReceipt = NativeMutationFence(), systemReceipt = NativeMutationFence()
        var microphoneAnchor = microphoneClosing.anchor, systemAnchor = systemClosing.anchor
        microphoneAnchor.checkedEnding = CheckedRecordingEnding(micProof, identity: .init(earlier: UUID(), later: UUID())) {
            (try? micReceipt.withAdmission { true }) == true
        }
        systemAnchor.checkedEnding = CheckedRecordingEnding(systemProof, identity: .init(earlier: UUID(), later: UUID())) {
            (try? systemReceipt.withAdmission { true }) == true
        }
        let anchors = [microphone.row.id: microphone.anchor, microphoneClosing.row.id: microphoneAnchor,
                       system.row.id: system.anchor, systemClosing.row.id: systemAnchor]
        let rows = originals.map(\.row)
        let reads = Reads()
        let started = expectation(description: "next audio page read is held")
        let release = AsyncStream<Void>.makeStream()
        let storeID = store
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            if await reads.next() > 1 {
                started.fulfill()
                for await _ in release.stream { break }
            }
            return .init(entries: rows, nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readConversationSources: { _ in (storeID, anchors) })
        model.setActive(true)
        defer {
            release.continuation.finish()
            model.setActive(false)
        }
        let now = microphoneClosing.row.endTime.addingTimeInterval(1)
        await model.refresh(now: now)
        XCTAssertEqual(model.conversationReading.savedCount, 2)

        micReceipt.invalidate()
        let refresh = Task { await model.refresh(now: now) }
        await fulfillment(of: [started], timeout: 3)
        let duringRead = model.conversationReading.rows(live: [])
        XCTAssertEqual(duringRead.filter { $0.source == .microphone }.map(\.text), [microphoneClosing.row.text, microphone.row.text])
        let folded = try XCTUnwrap(duringRead.filter { $0.source == .system }.only)
        XCTAssertEqual(folded.actionItem?.recording?.id, system.row.id)
        XCTAssertEqual(folded.alternatives.only?.passage.actionItem?.recording?.id, systemClosing.row.id)
        XCTAssertEqual(model.conversationReading.savedCount, 3)

        release.continuation.finish()
        await refresh.value
        model.setActive(false)
        XCTAssertEqual(model.conversationReading.savedCount, 4)
    }

    func testShortUntimedFirstPassKeepsBothRowsWhenTheReadingOrCaptureEvidenceDiffers() throws {
        let earlier = try shortTailDraft()
        let later = try shortTailSentence()
        let cases: [(String, Window, Window)] = [
            ("changed quantity", earlier, try shortTailSentence("estimate. Two and a quarter million units are due.")),
            ("signed amount", try shortTailDraft(amount: "-2.5"), later),
            ("extra words", earlier, try shortTailSentence("estimate. Two and a half million units are due tomorrow.")),
            ("repeated phrase", try shortTailDraft(opening: "Estimate. 2.5 million units are due."), later),
            ("different generation", earlier, try shortTailSentence(generation: UUID())),
            ("overlap shifted one sample", earlier, try shortTailSentence(start: 160_321)),
            ("ungranted decoder evidence", try shortTailDraft(proven: false), later),
            ("no decoder evidence for the first word", try shortTailDraft(middleEnd: 160_320), later)
        ]
        for (label, draft, sentence) in cases {
            let originals = [sentence, draft]
            let reader = readWindows(originals)
            XCTAssertTrue(reader.overlapCandidates.isEmpty, label)
            XCTAssertEqual(reader.rows(live: []).map(\.text), originals.map(\.row.text), label)
        }
    }

    private func shortTailDraft(opening: String = "View the summary.", amount: String = "2.5",
                                proven: Bool = true, middleEnd: Int64 = 176_000,
                                grant: ConversationExcerptGrant? = nil, id: Int64 = 627,
                                track: AudioSource = .microphone) throws -> Window {
        let fragments = [opening, "We have the project estimate.", "\(amount) million units are due."]
        let permission = proven ? grant ?? ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil) : nil
        return try window(id, at: 0, text: fragments.joined(separator: " "), track: track,
            excerpts: [37_120..<111_600, 111_600..<middleEnd, 188_800..<233_600],
            grant: permission, lengths: fragments.map { $0.utf8.count }, sampleCount: 240_320)
    }

    private func shortTailSentence(_ text: String = "estimate. Two and a half million units are due.",
                                   id: Int64 = 628, start: Int64 = 160_320, path: String? = nil,
                                   generation: UUID? = nil, track: AudioSource = .microphone) throws -> Window {
        try window(id, at: start, text: text, track: track, sampleCount: 118_615, path: path, generation: generation)
    }

    func testCorrectedLiveExcerptUsesItsDecoderWindowForAdjacentAudioComparison() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: NativeMutationFence())
        let earlier = try window(74, at: 0, text: "Please keep the original wording here.", sampleCount: 240_000)
        let later = try window(75, at: 160_000, text: "The original wording here. Bring the blue umbrella.",
            excerpts: [180_000..<225_000], grant: grant, sampleCount: 240_000, spellingRevision: true)
        try checkSpellingOverlap(earlier: earlier, later: later)

        let outside = try window(75, at: 160_000, text: later.row.text,
            excerpts: [250_000..<310_000], grant: grant, sampleCount: 240_000, spellingRevision: true)
        let separate = readWindows([outside, earlier])
        XCTAssertTrue(separate.overlapCandidates.isEmpty)
        XCTAssertEqual(separate.rows(live: []).map(\.text), [outside.row.text, earlier.row.text])
    }

    func testRestoredSpellingExcerptRequiresFreshPhysicalProofWithNoSentenceTiming() throws {
        let earlier = try window(76, at: 0, text: "Please keep the original wording here.", sampleCount: 240_000)
        let later = try window(77, at: 160_000, text: "The original wording here. Bring the blue umbrella.",
            sampleCount: 240_000, spellingRevision: true)
        XCTAssertTrue(later.anchor.recognisedRanges.isEmpty)
        XCTAssertEqual(later.anchor.sentencePosition, .unknown)
        try checkSpellingOverlap(earlier: earlier, later: later)
    }

    private func checkSpellingOverlap(earlier: Window, later: Window) throws {
        let input = [later, earlier]
        let unverified = readWindows(input)
        XCTAssertEqual(unverified.rows(live: []).map(\.text), input.map(\.row.text))
        let candidate = try XCTUnwrap(unverified.overlapCandidates.only)
        XCTAssertEqual(candidate.earlierRowID, earlier.row.id)
        XCTAssertEqual(candidate.laterRowID, later.row.id)
        XCTAssertEqual(candidate.samples, 160_000..<240_000)
        let verified = readWindows(input, previous: unverified, proofs: [try proof(candidate)])
        XCTAssertEqual(verified.rows(live: []).map(\.text), ["Bring the blue umbrella.", earlier.row.text])
        XCTAssertEqual(verified.rows(live: []).first?.actionItem?.recording, later.row)
        XCTAssertEqual(verified.rows(live: []).first?.originalRecordingWording, later.row.text)
    }

    func testReplacementRowsNeedTheirOwnOverlapProofEvenWhenTheirFilesAndWordsAreUnchanged() throws {
        let earlier = try window(101, at: 0, text: "Take the blue umbrella by the garden gate.", sampleCount: 240_000)
        let later = try window(102, at: 160_000, text: "By the garden gate. Watch for the puddles.", sampleCount: 240_000)
        let firstPass = readWindows([later, earlier])
        let oldProof = try proof(XCTUnwrap(firstPass.overlapCandidates.only))
        let shown = readWindows([later, earlier], previous: firstPass, proofs: [oldProof])
        XCTAssertEqual(shown.rows(live: []).map(\.text), ["Watch for the puddles.", earlier.row.text])

        for (earlierPass, laterPass) in [(2, 2), (3, 3), (1, 2), (2, 1), (2, 3), (3, 2)] {
            let revisedEarlier = earlierPass == 1 ? earlier : try window(103, at: 0, text: earlier.row.text,
                pass: earlierPass, sampleCount: 240_000, path: earlier.row.audioPath)
            let revisedLater = laterPass == 1 ? later : try window(104, at: 160_000, text: later.row.text,
                pass: laterPass, sampleCount: 240_000, path: later.row.audioPath)
            let revisions = [revisedLater, revisedEarlier]
            let awaitingProof = readWindows(revisions, previous: shown, proofs: [oldProof])
            XCTAssertEqual(awaitingProof.rows(live: []).map(\.text), revisions.map(\.row.text))
            let candidate = try XCTUnwrap(awaitingProof.overlapCandidates.only, "Passes \(earlierPass) and \(laterPass)")
            XCTAssertEqual(candidate.earlierRowID, revisedEarlier.row.id)
            XCTAssertEqual(candidate.laterRowID, revisedLater.row.id)
            XCTAssertNotEqual(candidate, oldProof.candidate)

            let currentProof = try proof(candidate)
            let rows = readWindows(revisions, previous: awaitingProof, proofs: [oldProof, currentProof]).rows(live: [])
            XCTAssertEqual(rows.map(\.text), ["Watch for the puddles.", revisedEarlier.row.text])
            XCTAssertEqual(rows.compactMap { $0.actionItem?.recording }, revisions.map(\.row))
            XCTAssertEqual(rows.first?.originalRecordingWording, revisedLater.row.text)
        }
    }

    func testRevisedRecordingTimingOnlyGroupsIdenticalWordsAtTheSameSamples() throws {
        let shared: Range<Int64> = 180_000..<195_000
        let phrase = "Please collect the papers."
        let earlier = try window(105, at: 0, text: phrase, pass: 2, timed: shared, sampleCount: 240_000)
        let same = try window(106, at: 160_000, text: phrase, pass: 3, timed: shared, sampleCount: 240_000)
        let projected = readWindows([same, earlier])
        XCTAssertTrue(projected.overlapCandidates.isEmpty)
        let primary = try XCTUnwrap(projected.rows(live: []).only)
        XCTAssertEqual(primary.actionItem?.recording, earlier.row)
        XCTAssertEqual(primary.alternatives.only?.passage.actionItem?.recording, same.row)

        for later in [
            try window(107, at: 160_000, text: phrase, pass: 3, timed: 195_000..<210_000, sampleCount: 240_000),
            try window(107, at: 160_000, text: "Please collect the keys.", pass: 3, timed: shared, sampleCount: 240_000),
            try window(107, at: 160_000, text: "Please collect the keys.", pass: 1, timed: shared, sampleCount: 240_000)
        ] {
            let unmerged = readWindows([later, earlier])
            XCTAssertTrue(unmerged.overlapCandidates.isEmpty)
            XCTAssertEqual(unmerged.rows(live: []).map(\.text), [later.row.text, phrase])
            XCTAssertTrue(unmerged.rows(live: []).allSatisfy { $0.alternatives.isEmpty })
        }
    }

    func testIneligibleSavedRowsCannotSupplyOverlapEvidenceOrFoldEvenWithEqualTiming() throws {
        let shared: Range<Int64> = 180_000..<195_000
        let phrase = "Please collect the papers."
        let earlier = try window(108, at: 0, text: phrase, timed: shared, sampleCount: 240_000)
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: NativeMutationFence())
        for later in [
            try window(109, at: 160_000, text: phrase, pass: 4, timed: shared, sampleCount: 240_000),
            try window(109, at: 160_000, text: phrase, timed: shared, sampleCount: 240_000, audioVariant: "enhanced"),
            try window(109, at: 160_000, text: phrase, timed: shared, sampleCount: 240_000, sessionID: "authored-session"),
            try window(109, at: 160_000, text: phrase, timed: shared, sampleCount: 240_000, path: "audio/../invalid.m4a"),
            try window(109, at: 160_000, text: phrase, pass: 2, excerpts: [shared], grant: grant, sampleCount: 240_000)
        ] {
            let unmerged = readWindows([later, earlier])
            XCTAssertTrue(unmerged.overlapCandidates.isEmpty)
            XCTAssertEqual(unmerged.rows(live: []).compactMap { $0.actionItem?.recording }, [later.row, earlier.row])
            XCTAssertTrue(unmerged.rows(live: []).allSatisfy { $0.alternatives.isEmpty })
        }
    }

    func testMultipleSentenceRowsRequireOneOriginalPathAndUnambiguousTiming() throws {
        let phrase = "Please collect the papers."
        let shared: Range<Int64> = 180_000..<195_000
        let olderPath = "audio/authored-original-a.m4a", newerPath = "audio/authored-original-b.m4a"
        let first = try window(111, at: 0, text: "Send a copy tomorrow.", pass: 2, timed: 20_000..<80_000,
                               sampleCount: 240_000, path: olderPath)
        let tail = try window(110, at: 0, text: phrase, pass: 2, timed: shared, sampleCount: 240_000, path: olderPath)
        let head = try window(113, at: 160_000, text: phrase, pass: 3, timed: shared, sampleCount: 240_000, path: newerPath)
        let last = try window(112, at: 160_000, text: "Keep the receipt.", pass: 3, timed: 260_000..<280_000,
                              sampleCount: 240_000, path: newerPath)
        let allRows = [last, head, tail, first]
        let projection = readWindows(allRows)
        let rows = projection.rows(live: [])
        XCTAssertEqual(rows.compactMap { $0.actionItem?.recording }, [last.row, tail.row, first.row])
        let alternative = try XCTUnwrap(rows.first { $0.actionItem?.recording == tail.row }?.alternatives.only)
        XCTAssertEqual(alternative.passage.actionItem?.recording, head.row)
        XCTAssertEqual(projection.recordingPassageIDs[tail.row.id], projection.recordingPassageIDs[head.row.id])

        for otherTail in [
            try window(114, at: 0, text: "Another candidate.", pass: 2, timed: shared, sampleCount: 240_000, path: olderPath),
            try window(114, at: 0, text: "Another candidate.", pass: 2, timed: 175_000..<182_000,
                       sampleCount: 240_000, path: olderPath),
            try window(114, at: 0, text: "Different pass.", pass: 3, timed: 90_000..<130_000,
                       sampleCount: 240_000, path: olderPath),
            try window(114, at: 0, text: "Different clock.", clockShift: 1, pass: 2, timed: 90_000..<130_000,
                       sampleCount: 240_000, path: olderPath),
            try window(114, at: 0, text: "Different path.", pass: 2, timed: 90_000..<130_000, sampleCount: 240_000),
            try window(114, at: 0, text: "Missing sentence timing.", pass: 2, sampleCount: 240_000, path: olderPath)
        ] {
            let unmerged = readWindows(allRows + [otherTail])
            XCTAssertTrue(unmerged.overlapCandidates.isEmpty)
            XCTAssertEqual(unmerged.rows(live: []).count, 5)
            XCTAssertTrue(unmerged.rows(live: []).allSatisfy { $0.alternatives.isEmpty })
        }
    }

    func testFindsBothSharedSentencesEvenWhenNeitherIsAtBothRecordingEdges() throws {
        let firstText = "Please sign right here."
        let secondText = "Take your copy home."
        let first: Range<Int64> = 168_000..<190_000
        let second: Range<Int64> = 192_000..<218_000
        let older = "audio/authored-older.m4a", newer = "audio/authored-newer.m4a"
        let earlierFirst = try window(115, at: 0, text: firstText, pass: 2, timed: first, sampleCount: 240_000, path: older)
        let earlierSecond = try window(116, at: 0, text: secondText, pass: 2, timed: second, sampleCount: 240_000, path: older)
        let laterFirst = try window(117, at: 160_000, text: firstText, pass: 3, timed: first, sampleCount: 240_000, path: newer)
        let laterSecond = try window(118, at: 160_000, text: secondText, pass: 3, timed: second, sampleCount: 240_000, path: newer)
        let projection = readWindows([laterSecond, earlierSecond, laterFirst, earlierFirst])
        let rows = projection.rows(live: [])
        XCTAssertTrue(projection.overlapCandidates.isEmpty)
        XCTAssertEqual(rows.compactMap { $0.actionItem?.recording }, [earlierSecond.row, earlierFirst.row])
        XCTAssertEqual(rows.compactMap { $0.alternatives.only?.passage.actionItem?.recording }, [laterSecond.row, laterFirst.row])

        let uncertain = try window(119, at: 160_000, text: secondText, pass: 3, timed: 168_000..<218_000,
                                   sampleCount: 240_000, path: newer)
        let split = readWindows([uncertain, earlierSecond, earlierFirst])
        XCTAssertTrue(split.overlapCandidates.isEmpty)
        XCTAssertEqual(split.rows(live: []).count, 3, "A sentence overlapping both opposing rows lacks a unique counterpart")
    }

    func testRestoredSentenceEnvelopesNeedFreshProofAndRejectDisjointOrRepeatedSpeech() throws {
        let firstText = "Please sign right here."
        let secondText = "Take your copy home."
        let first: Range<Int64> = 168_000..<190_000
        let second: Range<Int64> = 192_000..<218_000
        let older = "audio/authored-older.m4a", newer = "audio/authored-newer.m4a"
        let earlierFirst = try window(120, at: 0, text: firstText, pass: 2, sampleCount: 240_000, path: older, savedEnvelope: first)
        let earlierSecond = try window(121, at: 0, text: secondText, pass: 2, sampleCount: 240_000, path: older, savedEnvelope: second)
        let laterFirst = try window(122, at: 160_000, text: firstText, pass: 3, sampleCount: 240_000, path: newer, savedEnvelope: first)
        let laterSecond = try window(123, at: 160_000, text: secondText, pass: 3, sampleCount: 240_000, path: newer, savedEnvelope: second)
        let originals = [laterSecond, earlierSecond, laterFirst, earlierFirst]
        let unverified = readWindows(originals)
        XCTAssertEqual(unverified.rows(live: []).count, originals.count)
        XCTAssertEqual(unverified.overlapCandidates.map(\.laterRowID), [laterFirst.row.id, laterSecond.row.id])
        let verified = readWindows(originals, previous: unverified, proofs: try unverified.overlapCandidates.map(proof))
        let rows = verified.rows(live: [])
        XCTAssertEqual(rows.compactMap { $0.actionItem?.recording }, [earlierSecond.row, earlierFirst.row])
        XCTAssertEqual(rows.compactMap { $0.alternatives.only?.passage.actionItem?.recording }, [laterSecond.row, laterFirst.row])
        let shorterPage = [laterFirst, earlierFirst]
        let single = readWindows(shorterPage)
        let singleProof = try proof(XCTUnwrap(single.overlapCandidates.only))
        let singleRow = try XCTUnwrap(readWindows(shorterPage, previous: single, proofs: [singleProof]).rows(live: []).only)
        XCTAssertEqual(singleRow.actionItem?.recording, earlierFirst.row)
        XCTAssertEqual(singleRow.alternatives.only?.passage.actionItem?.recording, laterFirst.row)

        let repeatedElsewhere = try window(124, at: 160_000, text: firstText, pass: 3, sampleCount: 240_000, path: newer,
                                           savedEnvelope: 220_000..<237_000)
        for separate in [[repeatedElsewhere, earlierFirst], [repeatedElsewhere, laterFirst, earlierFirst]] {
            let unchanged = readWindows(separate)
            XCTAssertEqual(unchanged.rows(live: []).count, separate.count)
            XCTAssertTrue(unchanged.overlapCandidates.isEmpty)
        }
    }

    func testSplitPassageCanStillJoinTheMiddleOfASentenceOnlyAfterProof() throws {
        let old = "audio/authored-older.m4a", new = "audio/authored-newer.m4a"
        let first = try window(131, at: 0, text: "It will rain tonight.", pass: 2,
                               timed: 31_000..<75_000, sampleCount: 240_000, path: old,
                               sentencePosition: .first(followingStart: 150_000))
        let tail = try window(132, at: 0, text: "Leave the bag beside the garden gate", pass: 2,
                              timed: 150_000..<205_000, sampleCount: 240_000, path: old,
                              sentencePosition: .last(precedingEnd: 75_000))
        let head = try window(133, at: 160_000, text: "Beside the garden gate before we leave.", pass: 3,
                              timed: 170_000..<212_000, sampleCount: 240_000, path: new,
                              sentencePosition: .first(followingStart: 250_000))
        let last = try window(134, at: 160_000, text: "Turn off the light.", pass: 3,
                              timed: 250_000..<300_000, sampleCount: 240_000, path: new,
                              sentencePosition: .last(precedingEnd: 212_000))
        let originals = [last, head, tail, first]
        let page = readWindows(originals)
        XCTAssertEqual(page.rows(live: []).map(\.text), originals.map(\.row.text))
        let candidate = try XCTUnwrap(page.overlapCandidates.only)
        XCTAssertEqual(candidate.words, ["beside", "the", "garden", "gate"])
        let revised = readWindows(originals, previous: page, proofs: [try proof(candidate)]).rows(live: [])
        XCTAssertEqual(revised.map(\.text), [last.row.text, "before we leave.", tail.row.text, first.row.text])
        XCTAssertEqual(revised.compactMap { $0.actionItem?.recording }, originals.map(\.row))
        XCTAssertEqual(readWindows([head, tail], previous: page).overlapCandidates, [candidate])
    }

    func testTimedThirdPassAndLinkedLiveExcerptJoinOnlyAfterCurrentAudioProof() throws {
        let old = "audio/authored-older.m4a", new = "audio/authored-newer.m4a"
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let link = UUID()
        let opening = "It will rain tonight."
        let phrase = "beside the garden gate"
        let laterParts = ["Beside the garden gate before we leave.", "Turn off the light."]
        let draft = try window(136, at: 0, text: opening + " " + phrase,
                               excerpts: [31_000..<75_000, 176_000..<211_000], grant: grant,
                               lengths: [opening.utf8.count, phrase.utf8.count], sampleCount: 240_000, path: old,
                               link: .init(lastInputID: link, extendsInputID: nil))
        let later = try window(137, at: 160_000, text: laterParts.joined(separator: " "),
                               excerpts: [176_000..<248_000, 250_000..<300_000], grant: grant,
                               lengths: laterParts.map { $0.utf8.count }, sampleCount: 240_000, path: new,
                               link: .init(lastInputID: UUID(), extendsInputID: link))
        let live = readWindows([later, draft])
        XCTAssertEqual(live.rows(live: []).map(\.text), [later.row.text, opening])
        let laterID = try XCTUnwrap(live.rows(live: []).first?.id)
        let first = try window(138, at: 0, text: opening, pass: 3, timed: 31_000..<75_000,
                               sampleCount: 240_000, path: old, sentencePosition: .first(followingStart: 150_000))
        let tail = try window(139, at: 0, text: "Leave the bag " + phrase, pass: 3, timed: 150_000..<215_000,
                              sampleCount: 240_000, path: old, sentencePosition: .last(precedingEnd: 75_000))
        let full = [later, tail, first]
        let unverified = readWindows(full, previous: live)
        XCTAssertEqual(unverified.rows(live: []).map(\.text), full.map(\.row.text))
        let candidate = try XCTUnwrap(unverified.overlapCandidates.only)
        XCTAssertEqual(candidate.earlierRowID, tail.row.id)
        XCTAssertEqual(candidate.laterRowID, later.row.id)
        XCTAssertEqual(candidate.samples, 160_000..<240_000)
        XCTAssertEqual(candidate.verificationWindow, 176_000..<215_000)
        XCTAssertEqual(candidate.earlierExclusive, 0..<176_000)
        XCTAssertEqual(candidate.laterExclusive, 215_000..<400_000)
        XCTAssertEqual(candidate.words, ["beside", "the", "garden", "gate"])
        let checked = try proof(candidate)
        for page in [full, [later, tail]] {
            let verified = readWindows(page, previous: unverified, proofs: [checked])
            let passages = verified.rows(live: [])
            XCTAssertEqual(passages.map(\.text), ["before we leave. Turn off the light."] + page.dropFirst().map(\.row.text))
            XCTAssertEqual(passages.compactMap { $0.actionItem?.recording }, page.map(\.row))
            let continuation = try XCTUnwrap(passages.first)
            XCTAssertEqual(continuation.id, laterID)
            XCTAssertEqual(continuation.startedAt, later.row.startTime)
            XCTAssertEqual(continuation.originalRecordingWording, later.row.text)
        }
    }

    func testTimedThirdPassAndLiveExcerptKeepWordsWithAmbiguousEvidence() throws {
        let old = "audio/authored-older.m4a", new = "audio/authored-newer.m4a"
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let tail = try window(140, at: 0, text: "Leave the bag beside the garden gate", pass: 3,
                              timed: 188_000..<225_000, sampleCount: 240_000, path: old,
                              sentencePosition: .last(precedingEnd: 75_000))
        let parts = ["Beside the garden gate before we leave.", "Turn off the light."]
        let text = parts.joined(separator: " ")
        let lengths = parts.map { $0.utf8.count }
        let inputs: [Range<Int64>] = [176_000..<248_000, 250_000..<300_000]
        let later = try window(141, at: 160_000, text: text, excerpts: inputs, grant: grant, lengths: lengths,
                              sampleCount: 240_000, path: new)
        let valid = readWindows([later, tail])
        let checked = try proof(XCTUnwrap(valid.overlapCandidates.only))
        let hiddenSibling = try window(tail.row.id, at: 0, text: tail.row.text, pass: 3,
                                      timed: tail.anchor.samples, sampleCount: 240_000, path: old,
                                      sentencePosition: .last(precedingEnd: 182_000))
        let interior = try window(tail.row.id, at: 0, text: tail.row.text, pass: 3,
                                  timed: tail.anchor.samples, sampleCount: 240_000, path: old,
                                  sentencePosition: .interior)
        let restored = try window(tail.row.id, at: 0, text: tail.row.text, pass: 3, sampleCount: 240_000, path: old,
                                  savedEnvelope: 187_984..<225_016)
        let outside = try window(later.row.id, at: 160_000, text: text, excerpts: [250_000..<300_000, 301_000..<350_000],
                                grant: grant, lengths: lengths, sampleCount: 240_000, path: new)
        let noGrant = try window(later.row.id, at: 160_000, text: text, excerpts: inputs, lengths: lengths,
                                sampleCount: 240_000, path: new)
        let brokenOffsets = try window(later.row.id, at: 160_000, text: text, excerpts: inputs, grant: grant,
                                      lengths: [lengths[0] - 1, lengths[1] + 1], sampleCount: 240_000, path: new)
        let otherTrack = try window(later.row.id, at: 160_000, text: text, track: .system, excerpts: inputs, grant: grant,
                                   lengths: lengths, sampleCount: 240_000, path: new)
        let repeated = parts[0] + " Beside the garden gate after lunch."
        let repeatLater = try window(later.row.id, at: 160_000, text: repeated, excerpts: inputs, grant: grant,
                                    lengths: [lengths[0], repeated.utf8.count - lengths[0] - 1],
                                    sampleCount: 240_000, path: new)
        let crossesInputs = try window(later.row.id, at: 160_000, text: text, excerpts: inputs, grant: grant,
                                      lengths: ["Beside the".utf8.count, text.utf8.count - "Beside the".utf8.count - 1],
                                      sampleCount: 240_000, path: new)

        for page in [[later, hiddenSibling], [later, interior], [later, restored], [outside, tail], [noGrant, tail],
                     [brokenOffsets, tail], [otherTrack, tail], [repeatLater, tail], [crossesInputs, tail]] {
            let projected = readWindows(page, previous: valid, proofs: [checked])
            XCTAssertTrue(projected.overlapCandidates.isEmpty)
            XCTAssertEqual(projected.rows(live: []).map(\.text), page.map(\.row.text))
        }
    }

    func testTimedThirdPassAndLiveExcerptCannotUseWholeOverlapProofForDifferentReadSpans() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        func earlier(_ samples: Range<Int64>) throws -> Window {
            try window(142, at: 0, text: "Leave the red folder", pass: 3, timed: samples,
                       sampleCount: 240_000, path: "audio/authored-older.m4a", sentencePosition: .last(precedingEnd: 75_000))
        }
        func later(_ samples: Range<Int64>) throws -> Window {
            try window(143, at: 160_000, text: "Red folder before the meeting.", excerpts: [samples], grant: grant,
                       sampleCount: 240_000, path: "audio/authored-newer.m4a")
        }
        let overlap: Range<Int64> = 160_000..<240_000
        let aligned = try readWindows([later(overlap), earlier(overlap)])
        let checked = try proof(XCTUnwrap(aligned.overlapCandidates.only))
        XCTAssertEqual(checked.recognisedSamples, overlap)

        // The old phrase at 190k..<200k is outside the later input. A distinct
        // repeat at 231k..<247k straddles the cut from shared to exclusive audio.
        let different = [try later(212_000..<250_000), try earlier(170_000..<220_000)]
        let projected = readWindows(different, previous: aligned, proofs: [checked])
        let candidate = try XCTUnwrap(projected.overlapCandidates.only)
        XCTAssertEqual(candidate.verificationWindow, 212_000..<220_000)
        let only = try window(142, at: 0, text: "Leave the red folder", pass: 3, timed: 170_000..<220_000,
            sampleCount: 240_000, path: "audio/authored-older.m4a", sentencePosition: .only)
        let single = readWindows([different[0], only], previous: aligned, proofs: [checked])
        XCTAssertEqual(single.overlapCandidates.only?.verificationWindow, 212_000..<220_000)
        XCTAssertEqual(single.rows(live: []).count, 2)
        XCTAssertNotEqual(candidate, checked.candidate)
        XCTAssertNil(ConversationOverlapProof(candidate: candidate, recognisedSamples: overlap,
            checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
        XCTAssertNil(ConversationOverlapProof(candidate: candidate, recognisedSamples: 212_000..<219_999,
            checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
        XCTAssertEqual(projected.rows(live: []).map(\.text), different.map(\.row.text))

        let tooShort = [try later(212_001..<250_000), try earlier(170_000..<220_000)]
        let rejected = readWindows(tooShort, previous: projected, proofs: [checked])
        XCTAssertTrue(rejected.overlapCandidates.isEmpty)
        XCTAssertEqual(rejected.rows(live: []).map(\.text), tooShort.map(\.row.text))
    }

    func testOmittingAnInteriorSentencesSiblingCannotMakeItARecordingBoundary() throws {
        let old = "audio/authored-older.m4a", new = "audio/authored-newer.m4a"
        let first = try window(131, at: 0, text: "It will rain tonight.", pass: 2,
                               timed: 31_000..<75_000, sampleCount: 240_000, path: old,
                               sentencePosition: .first(followingStart: 150_000))
        let interior = try window(132, at: 0, text: "Leave the bag beside the garden gate", pass: 2,
                                  timed: 150_000..<205_000, sampleCount: 240_000, path: old, sentencePosition: .interior)
        let sibling = try window(135, at: 0, text: "Bring a warm coat.", pass: 2,
                                 timed: 218_000..<230_000, sampleCount: 240_000, path: old,
                                 sentencePosition: .last(precedingEnd: 205_000))
        let head = try window(133, at: 160_000, text: "Beside the garden gate before we leave.", pass: 3,
                              timed: 170_000..<212_000, sampleCount: 240_000, path: new,
                              sentencePosition: .first(followingStart: 250_000))
        let last = try window(134, at: 160_000, text: "Turn off the light.", pass: 3,
                              timed: 250_000..<300_000, sampleCount: 240_000, path: new,
                              sentencePosition: .last(precedingEnd: 212_000))
        let allRows = [last, sibling, head, interior, first]
        let complete = readWindows(allRows)
        XCTAssertTrue(complete.overlapCandidates.isEmpty)
        XCTAssertEqual(complete.rows(live: []).map(\.text), allRows.map(\.row.text))

        let previouslyAssumedTail = try window(interior.row.id, at: 0, text: interior.row.text, pass: 2,
                                               timed: interior.anchor.samples, sampleCount: 240_000, path: old,
                                               sentencePosition: .last(precedingEnd: 75_000))
        let previous = readWindows([head, previouslyAssumedTail])
        let retained = try proof(XCTUnwrap(previous.overlapCandidates.only))
        let restoredInterior = try window(interior.row.id, at: 0, text: interior.row.text, pass: 2, sampleCount: 240_000,
                                          path: old, savedEnvelope: 149_984..<205_016)
        let restoredHead = try window(head.row.id, at: 160_000, text: head.row.text, pass: 3, sampleCount: 240_000,
                                      path: new, savedEnvelope: 169_984..<212_016)
        for page in [[last, head, interior, first], [head, interior],
                     [last, restoredHead, restoredInterior, first], [restoredHead, restoredInterior]] {
            let projected = readWindows(page, previous: previous, proofs: [retained])
            XCTAssertTrue(projected.overlapCandidates.isEmpty)
            XCTAssertEqual(projected.rows(live: []).map(\.text), page.map(\.row.text))
        }
    }

    func testBoundaryOverlapCannotTrimWhenAHiddenSiblingAlsoOverlapsInEitherDirection() throws {
        let old = "audio/authored-older.m4a", new = "audio/authored-newer.m4a"
        let previousSibling = try window(149, at: 0, text: "It will rain tonight.", pass: 2,
                                         timed: 162_000..<180_000, sampleCount: 240_000, path: old,
                                         sentencePosition: .first(followingStart: 190_000))
        let nextSibling = try window(152, at: 160_000, text: "Turn off the light.", pass: 3,
                                     timed: 215_000..<230_000, sampleCount: 240_000, path: new,
                                     sentencePosition: .last(precedingEnd: 212_000))
        func tail(_ start: Int64, precedingEnd: Int64) throws -> Window {
            try window(150, at: 0, text: "Leave the bag beside the garden gate", pass: 2,
                       timed: start..<235_000, sampleCount: 240_000, path: old,
                       sentencePosition: .last(precedingEnd: precedingEnd))
        }
        func head(followingStart: Int64) throws -> Window {
            try window(151, at: 160_000, text: "Beside the garden gate before we leave.", pass: 3,
                       timed: 170_000..<212_000, sampleCount: 240_000, path: new,
                       sentencePosition: .first(followingStart: followingStart))
        }
        let clearTail = try tail(150_000, precedingEnd: 75_000)
        let clearHead = try head(followingStart: 235_000)
        let ambiguousTail = try tail(190_000, precedingEnd: 180_000)
        let ambiguousHead = try head(followingStart: 215_000)

        let cases: [(reference: [Window], full: [Window], filtered: [Window])] = [
            ([clearHead, clearTail], [nextSibling, ambiguousHead, clearTail], [ambiguousHead, clearTail]),
            ([try tail(190_000, precedingEnd: 170_000), clearHead], [ambiguousTail, clearHead, previousSibling],
             [ambiguousTail, clearHead])
        ]
        for entry in cases {
            let reference = readWindows(entry.reference)
            let retained = try proof(XCTUnwrap(reference.overlapCandidates.only))
            for page in [entry.full, entry.filtered] {
                let readable = readWindows(page, previous: reference, proofs: [retained])
                XCTAssertTrue(readable.overlapCandidates.isEmpty)
                XCTAssertEqual(readable.rows(live: []).map(\.text), page.map(\.row.text))
            }
        }
    }

    func testTimestampRoundingAloneCannotBlockOrEstablishAnOverlap() throws {
        let old = "audio/authored-older.m4a", new = "audio/authored-newer.m4a"
        let first = try window(141, at: 0, text: "Please put it there.", pass: 2,
                               sampleCount: 240_000, path: old, savedEnvelope: 15_984..<32_016)
        let second = try window(142, at: 0, text: "Everything is in order.", pass: 2,
                                sampleCount: 240_000, path: old, savedEnvelope: 31_984..<48_016)
        let phrase = "Bring your blue folder."
        let older = try window(143, at: 0, text: phrase, pass: 2,
                               sampleCount: 240_000, path: old, savedEnvelope: 175_984..<192_016)
        let newer = try window(144, at: 160_000, text: phrase, pass: 3,
                               sampleCount: 240_000, path: new, savedEnvelope: 175_984..<192_016)
        let repeated = try window(145, at: 160_000, text: phrase, pass: 3,
                                  sampleCount: 240_000, path: new, savedEnvelope: 191_984..<208_016)
        let page = readWindows([newer, older, second, first])
        XCTAssertEqual(page.overlapCandidates.map(\.laterRowID), [144])
        XCTAssertEqual(page.rows(live: []).count, 4)
        XCTAssertTrue(readWindows([repeated, older]).overlapCandidates.isEmpty)
    }

    func testRevisedSentencePunctuationNegativesAndAmountsStaySeparateWhenMeaningDiffers() throws {
        let shared: Range<Int64> = 175_000..<224_000
        for (older, newer) in [("We should file the form?", "We should file the form."),
                               ("Please apply a 20% discount.", "Please apply a 20 discount."),
                               ("The balance equals -20 euros.", "The balance equals 20 euros."),
                               ("Do not send the invoice.", "Do send the invoice.")] {
            let earlier = try window(125, at: 0, text: older, pass: 2, timed: shared, sampleCount: 240_000)
            let later = try window(126, at: 160_000, text: newer, pass: 3, timed: shared, sampleCount: 240_000)
            let projection = readWindows([later, earlier])
            XCTAssertEqual(projection.rows(live: []).map(\.text), [newer, older])
            XCTAssertTrue(projection.overlapCandidates.isEmpty)
        }
    }

    func testRevisedSharedPrefixCannotRemoveAConflictingReadingAfterANegation() throws {
        let earlier = try window(127, at: 0, text: "Please do not send the invoice.", pass: 2, sampleCount: 240_000)
        let later = try window(128, at: 160_000, text: "Send the invoice. Keep the receipt.", pass: 3, sampleCount: 240_000)
        let projection = readWindows([later, earlier])
        XCTAssertEqual(projection.rows(live: []).map(\.text), [later.row.text, earlier.row.text])
        XCTAssertTrue(projection.overlapCandidates.isEmpty)
    }

    func testSuccessiveOverlapsLeaveAllThreeOriginalsReachable() throws {
        let earlier = try window(80, at: 0,
            text: "The kettle is ready when the lanterns flicker beside the empty garden gate.", sampleCount: 240_000)
        let middle = try window(81, at: 160_000,
            text: "When the lanterns flicker beside the empty garden gate. Bring the blue blanket before we move the silver boxes into the shed.",
            sampleCount: 240_000)
        let later = try window(82, at: 320_000,
            text: "Before we move the silver boxes into the shed. Turn off the heater.", sampleCount: 240_000)
        let inputs = [later, middle, earlier]
        let raw = readWindows(inputs)
        let rows = readWindows(inputs, previous: raw, proofs: try raw.overlapCandidates.map(proof)).rows(live: [])
        XCTAssertEqual(rows.map(\.text), ["Turn off the heater.",
                                         "Bring the blue blanket before we move the silver boxes into the shed.", earlier.row.text])
        XCTAssertEqual(rows.compactMap { $0.actionItem?.recording }, [later.row, middle.row, earlier.row])
    }

    func testMatchingLongPhrasesOutsideTheSharedSamplesOrOnDifferentTracksStayReadable() throws {
        let phrase = "when the lanterns flicker beside the empty garden gate."
        let earlyText = "Bring a scarf " + phrase
        let lateText = "When the lanterns flicker beside the empty garden gate. Bring the blue blanket."
        let earlier = try window(74, at: 0, text: earlyText, timed: 20_000..<150_000, sampleCount: 240_000)
        let spokenAgain = try window(75, at: 160_000, text: lateText, timed: 253_000..<350_000,
                                     sampleCount: 240_000)
        let untimed = try window(74, at: 0, text: earlyText, sampleCount: 240_000)
        let ambiguous = try window(79, at: 0, text: "Another observation from the older recording.",
                                   sampleCount: 240_000)
        let matching = try window(78, at: 160_000, text: lateText, sampleCount: 240_000)
        let repeated = try window(85, at: 0, text: earlyText + " Remember " + phrase, sampleCount: 240_000)
        let system = try window(76, at: 160_000, text: lateText, track: .system, sampleCount: 240_000)
        let discontinuous = try window(77, at: 160_000, text: lateText, continuity: UUID(), sampleCount: 240_000)
        for pair in [[spokenAgain, earlier], [system, untimed], [discontinuous, untimed], [matching, repeated],
                     [matching, ambiguous, untimed]] {
            let rows = readWindows(pair).rows(live: [])
            XCTAssertEqual(Set(rows.map(\.text)), Set(pair.map(\.row.text)))
            XCTAssertEqual(Set(rows.compactMap { $0.actionItem?.recording?.id }), Set(pair.map(\.row.id)))
            XCTAssertTrue(rows.allSatisfy { $0.alternatives.isEmpty })
        }
    }

    func testTwoWordEdgeDisagreementStaysReadable() throws {
        let earlier = try window(83, at: 0, text: "They called back. All right.", sampleCount: 240_000)
        let later = try window(84, at: 160_000, text: "All night. Leave the door open.", sampleCount: 240_000)
        let rows = readWindows([later, earlier]).rows(live: [])
        XCTAssertEqual(rows.map(\.text), [later.row.text, earlier.row.text])
        XCTAssertTrue(rows.allSatisfy { $0.alternatives.isEmpty })
    }

    func testBroadDecoderRangesAndFileClocksStillRequireExternalEvidence() throws {
        let beginning = "The kettle is ready when the lanterns flicker beside the empty garden gate."
        let ending = "When the lanterns flicker beside the empty garden gate. Bring the blue blanket."
        for (a, b) in [(nil, nil), (15_000..<230_000, 165_000..<350_000)] as [(Range<Int64>?, Range<Int64>?)] {
            let earlier = try window(87, at: 0, text: beginning, timed: a, sampleCount: 240_000)
            let later = try window(88, at: 160_000, text: ending, timed: b, sampleCount: 240_000)
            let reader = readWindows([later, earlier])
            XCTAssertEqual(reader.rows(live: []).map(\.text), [ending, beginning])
            let candidate = try XCTUnwrap(reader.overlapCandidates.only)
            XCTAssertNil(ConversationOverlapProof(candidate: candidate, recognisedSamples: 45_000..<52_000,
                checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
            XCTAssertNil(ConversationOverlapProof(candidate: candidate, recognisedSamples: 170_000..<180_000,
                checkedEarlierExclusive: 0..<50_000, checkedLaterExclusive: candidate.laterExclusive))
            let witness = try proof(candidate)
            let changed = try window(88, at: 160_000, text: ending + " Close the door.", timed: b, sampleCount: 240_000)
            XCTAssertEqual(readWindows([changed, earlier], previous: reader, proofs: [witness]).rows(live: []).map(\.text),
                           [changed.row.text, beginning])
        }
    }

    func testConflictingAndOmittedWordsRemainReadableEvenWithTheSameInputSamples() throws {
        let samples: Range<Int64> = 175_000..<224_000
        let earlier = try window(89, at: 0, text: "Meet on the fifth floor beside the empty garden gate.",
                                 timed: samples, sampleCount: 240_000)
        let equivalent = try window(90, at: 160_000, text: "Meet on the 5th floor beside the empty garden gate.",
                                    timed: samples, sampleCount: 240_000)
        XCTAssertEqual(readWindows([equivalent, earlier]).rows(live: []).only?.alternatives.only?.passage.text, equivalent.row.text)
        for text in ["Meet on the fourth floor beside the empty garden gate.",
                     "Meet on the fifth floor beside the garden gate.",
                     "Do not meet on the fifth floor beside the empty garden gate."] {
            let later = try window(90, at: 160_000, text: text, timed: samples, sampleCount: 240_000)
            XCTAssertEqual(readWindows([later, earlier]).rows(live: []).map(\.text), [text, earlier.row.text])
        }
    }

    private typealias Window = (row: AudioTranscription, anchor: ConversationAudioAnchor)

    private func window(_ id: Int64, at start: Int64, text: String, track: AudioSource = .microphone,
                        storeID: UUID? = nil, continuity: UUID? = nil, clockShift: TimeInterval = 0,
                        pass: Int = 1, timed: Range<Int64>? = nil, excerpts: [Range<Int64>]? = nil,
                        grant: ConversationExcerptGrant? = nil, lengths: [Int] = [], sampleCount: Int64 = 240_080,
                        path: String? = nil, audioVariant: String = "raw", sessionID: String? = nil,
                        savedEnvelope: Range<Int64>? = nil,
                        sentencePosition: ConversationAudioAnchor.SentencePosition? = nil,
                        spellingRevision: Bool = false, link: ConversationExcerptLink? = nil,
                        verifiedEnding: Bool = false,
                        generation: UUID? = nil) throws -> Window {
        let clip = LiveAudioSampleIdentity(recordingGeneration: generation ?? source.recordingGeneration, continuityID: continuity ?? source.continuityID,
            startSample: start, sampleCount: sampleCount, sampleRate: source.sampleRate,
            approximateOrigin: source.approximateOrigin.addingTimeInterval(clockShift))
        let recorded = timed ?? start..<(start + clip.sampleCount)
        let filed = savedEnvelope ?? recorded
        let at = clip.approximateOrigin.addingTimeInterval(Double(filed.lowerBound) / Double(clip.sampleRate))
        let end = clip.approximateOrigin.addingTimeInterval(Double(filed.upperBound) / Double(clip.sampleRate))
        let originalPath = path ?? "audio/authored-window-\(id).m4a"
        let status = spellingRevision ? "needs_review" : excerpts == nil ? "transcribed" : "pending"
        let flags = spellingRevision ? AudioPreparationMetadata.spellingRevision : excerpts == nil ? nil : AudioPreparationMetadata.windowedExcerpt
        let position = sentencePosition ?? (savedEnvelope == nil && excerpts == nil && !spellingRevision ? .only : .unknown)
        let row = AudioTranscription(id: id, sessionID: sessionID, text: text, startTime: at, endTime: end, source: track,
                                     confidence: nil, createdAt: at, audioPath: originalPath,
                                     batchAudioPath: spellingRevision || excerpts == nil ? originalPath : nil,
                                     transcriptStatus: status, audioVariant: audioVariant,
                                     qualityFlags: flags, transcriptionPass: spellingRevision ? 3 : pass)
        let range = (excerpts?.first?.lowerBound ?? recorded.lowerBound)..<(excerpts?.last?.upperBound ?? recorded.upperBound)
        let anchor = try XCTUnwrap(ConversationAudioAnchor(storeID: storeID ?? store, source: track, identity: clip,
            samples: range, recognisedRanges: excerpts ?? timed.map { [$0] } ?? [], requiresExactPreviewRange: excerpts != nil,
            excerptGrant: grant, recognisedUTF8Lengths: lengths, savedSentenceEnvelope: savedEnvelope,
            sentencePosition: position, excerptLink: link, permitsSpellingRevisionEndingLink: verifiedEnding))
        return (row, anchor)
    }

    private func readWindows(_ windows: [Window], previous: ConversationReading? = nil,
                             proofs: [ConversationOverlapProof] = [], preferred: String? = nil) -> ConversationReading {
        ConversationReading(feed: .init(items: windows.map { .recording($0.row) }),
            anchors: Dictionary(uniqueKeysWithValues: windows.map { ($0.row.id, $0.anchor) }), previous: previous,
            overlapProofs: proofs, preferredPassageID: preferred)
    }

    private func proof(_ candidate: ConversationOverlapCandidate) throws -> ConversationOverlapProof {
        try XCTUnwrap(.init(candidate: candidate, recognisedSamples: candidate.verificationWindow ?? candidate.samples,
                           checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
    }

    func testLocalQualityAndManualSpeakerRevisionKeepOneHistoryPassage() throws {
        let input = recording(5, "Go to the pier.")
        let local = recording(6, "Go to the pier, please.", pass: 3)
        let receipt = try anchor(16_000..<32_000)
        let pending = ConversationReading(feed: .init(items: [.recording(input)]), anchors: [input.id: receipt])
        let reference = try CompanionTranscriptSnapshot.reference(for: input, nativeStoreID: store)
        let speaker = manuallyNamedPresentation(firstPassText: input.text, reference: reference, words: "Go to the pier")
        let items = PreparedTranscriptProjection.make(recordings: [local], speakers: [speaker],
            interval: .init(start: source.approximateOrigin, duration: 16)).items
        let revised = ConversationReading(feed: .init(items: items), anchors: [local.id: receipt], previous: pending).rows(live: [])
        XCTAssertEqual(revised.count, 1)
        XCTAssertEqual(revised.first?.text, local.text)
        XCTAssertEqual(revised.first?.speaker, "Marian")
        XCTAssertEqual(revised.first?.item?.recording?.id, local.id)
        XCTAssertEqual(revised.first?.id, pending.rows(live: []).first?.id)

        let spelling = try window(7, at: 0, text: "Go to the pier, please.", excerpts: [16_000..<32_000],
            sampleCount: 240_000, spellingRevision: true)
        let spellingItems = PreparedTranscriptProjection.make(recordings: [spelling.row], speakers: [speaker],
            interval: .init(start: source.approximateOrigin, duration: 16)).items
        let independent = ConversationReading(feed: .init(items: spellingItems), anchors: [spelling.row.id: spelling.anchor]).rows(live: [])
        XCTAssertEqual(independent.count, 2, "Sharing a decoder window does not make a partial correction a timed speaker turn")
        XCTAssertEqual(independent.first(where: { $0.item?.recording != nil })?.actionItem?.recording, spelling.row)
    }

    func testLongerLivePreviewDoesNotReplaceManuallyEditedWordingInTheSameSlot() throws {
        let native = recording(637, "Pick up the blue folder.")
        let range: Range<Int64> = 16_000..<32_000
        let receipt = try anchor(range)
        let reference = try CompanionTranscriptSnapshot.reference(for: native, nativeStoreID: store)
        let trace = UUID()
        let first = ConversationReading()
        let start = preview(native.text, range, trace: trace)
        let slot = try XCTUnwrap(first.rows(live: [start]).only?.id)
        let prior = ConversationReading(feed: .init(items: [.recording(native)]), anchors: [native.id: receipt], previous: first)
        let speaker = manuallyNamedPresentation(firstPassText: native.text, reference: reference,
            words: "Pick up the green folder.", wordingRevision: UUID())
        let items = PreparedTranscriptProjection.make(recordings: [], speakers: [speaker],
            interval: .init(start: source.approximateOrigin, duration: 16)).items
        let saved = ConversationReading(feed: .init(items: items), previous: prior)
        let extensionLine = preview("Pick up the blue folder before lunch.", 16_000..<60_000, trace: trace)
        let rows = saved.rows(live: [extensionLine])
        XCTAssertEqual(rows.first { $0.id == slot }?.text, speaker.enhancement.enhancedText)
        XCTAssertEqual(rows.first { $0.id == slot }?.actionItem?.turn?.reference, speaker.turnReferences.first)
        XCTAssertEqual(rows.first { $0.isLive }?.text, extensionLine.update.text)
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertEqual(saved.rows(live: []).only?.id, slot)
    }

    func testExactSpeakerQualityAndRepairKeepVerifiedLocalWordsUntilManuallyEdited() throws {
        let samples: Range<Int64> = 16_000..<32_000
        let input = try window(631, at: 0, text: "Pick up the blue folder.", timed: samples, sampleCount: 240_000)
        let reference = try XCTUnwrap(CompanionTranscriptSnapshot.firstPassReferences(for: [input.row], nativeStoreID: store).only)
        let path = try XCTUnwrap(input.row.audioPath)
        let interval = DateInterval(start: source.approximateOrigin, duration: 16)
        let before = readWindows([input])
        let slot = try XCTUnwrap(before.rows(live: []).only?.id)
        let stages: [(pass: Int, speaker: CompanionJobRequest.ProcessingStage)] = [(2, .quality), (3, .repair), (3, .quality)]
        for (pass, stage) in stages {
            let local = try window(Int64(631 + pass), at: 0, text: "Pick up the green folder.",
                pass: pass, timed: samples, sampleCount: 240_000, path: path)
            let named = manuallyNamedPresentation(firstPassText: input.row.text, reference: reference,
                words: "Pick up the grey folder.", stage: stage)
            let items = PreparedTranscriptProjection.make(recordings: [local.row], speakers: [named], interval: interval).items
            let turn = try XCTUnwrap(items.compactMap(\.turn).only?.resolvedTurn)
            XCTAssertEqual(turn.speakerStatus, .manualName)
            XCTAssertEqual(turn.sourceIdentity.startSample, samples.lowerBound)
            XCTAssertEqual(turn.sourceIdentity.sampleCount, Int64(samples.count))
            XCTAssertTrue(named.wordingRevisions.isEmpty)

            let reader = ConversationReading(feed: .init(items: items), anchors: [local.row.id: local.anchor], previous: before)
            let passage = try XCTUnwrap(reader.rows(live: []).only)
            XCTAssertEqual(passage.id, slot)
            XCTAssertEqual(passage.text, local.row.text, "Native pass \(pass), speaker stage \(stage)")
            XCTAssertEqual(passage.speaker, "Marian")
            XCTAssertEqual(passage.actionItem?.recording, local.row)

            let edit = UUID()
            let manual = manuallyNamedPresentation(firstPassText: input.row.text, reference: reference,
                words: "Pick up the signed green folder.", stage: stage,
                nameRevision: try XCTUnwrap(turn.reference.correctionRevision), wordingRevision: edit)
            let revisedItems = PreparedTranscriptProjection.make(recordings: [local.row], speakers: [manual], interval: interval).items
            let revised = ConversationReading(feed: .init(items: revisedItems), anchors: [local.row.id: local.anchor], previous: reader)
            let edited = try XCTUnwrap(revised.rows(live: []).only)
            XCTAssertEqual(edited.id, slot)
            XCTAssertEqual(edited.text, manual.enhancement.enhancedText, "Native pass \(pass), speaker stage \(stage)")
            XCTAssertEqual(edited.speaker, "Marian")
            XCTAssertEqual(edited.actionItem?.turn?.presentation.wordingRevisions[0], edit)
            XCTAssertEqual(edited.actionItem?.turn?.resolvedTurn?.reference, manual.turnReferences.only)
            XCTAssertEqual(edited.retainedExcerpt, local.row)
            XCTAssertEqual(revised.recordingPassageIDs[local.row.id], slot)

            let otherClock = try window(local.row.id, at: 0, text: local.row.text, clockShift: 1,
                pass: pass, timed: samples, sampleCount: 240_000, path: path)
            let independentItems = PreparedTranscriptProjection.make(recordings: [otherClock.row], speakers: [manual], interval: interval).items
            let independent = ConversationReading(feed: .init(items: independentItems), anchors: [otherClock.row.id: otherClock.anchor]).rows(live: [])
            XCTAssertEqual(independent.count, 2)
            XCTAssertEqual(independent.first { $0.actionItem?.recording != nil }?.text, otherClock.row.text)
            XCTAssertNil(independent.first { $0.actionItem?.recording != nil }?.speaker)
            XCTAssertEqual(independent.first { $0.actionItem?.turn != nil }?.text, manual.enhancement.enhancedText)
        }
    }

    func testReviewedExcerptSpeakerTurnKeepsEarlierPassageAndVerifiedWholeAudio() throws {
        let original = reviewedExcerpt("Leave the brass key by the gate.")
        let reference = try CompanionTranscriptSnapshot.recordingReference(for: original, nativeStoreID: store)
        let speaker = manuallyNamedPresentation(firstPassText: original.text, reference: reference, words: original.text)
        let fallbackInput: Range<Int64> = 12_000..<36_000
        let receipt = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: fallbackInput, requiresExactPreviewRange: true))
        let before = ConversationReading(feed: .init(items: [.recording(original)]), anchors: [original.id: receipt])
        let earlierID = try XCTUnwrap(before.rows(live: []).only?.id)
        let interval = DateInterval(start: source.approximateOrigin, duration: 16)
        let items = PreparedTranscriptProjection.make(recordings: [original], speakers: [speaker],
            interval: interval, recordingReferences: [reference]).items
        let reader = ConversationReading(feed: .init(items: items), anchors: [original.id: receipt], previous: before)
        let replay = preview(original.text, fallbackInput, windowed: true)
        let passage = try XCTUnwrap(reader.rows(live: [replay]).only)
        XCTAssertEqual(passage.id, earlierID)
        XCTAssertEqual(reader.recordingPassageIDs[original.id], earlierID)
        XCTAssertEqual(passage.text, original.text)
        XCTAssertEqual(passage.speaker, "Marian")
        XCTAssertEqual(passage.actionItem?.turn?.reference, speaker.turnReferences.first)
        let request = TranscriptAudioRequest(transcription: try XCTUnwrap(passage.retainedExcerpt))
        XCTAssertTrue(request.requiresVerifiedExcerpt)
        XCTAssertEqual(request.excerpt, WindowedExcerptAudioSelection(original))
        XCTAssertEqual(request.id, original.id)

        // The saved turn starts later than its fallback input. An in-flight
        // prefix of that exact input must not reappear when the turn arrives.
        let prefix = preview("Leave the brass", 12_000..<22_000, windowed: true)
        let updated = try XCTUnwrap(reader.rows(live: [prefix]).only)
        XCTAssertEqual(updated.id, earlierID)
        XCTAssertEqual(updated.text, original.text)
        let independent = preview("Still speaking", 12_001..<22_000, windowed: true)
        XCTAssertEqual(reader.rows(live: [independent]).count, 2)
        let native = preview("Other speech", 12_000..<22_000, windowed: false)
        XCTAssertEqual(reader.rows(live: [native]).count, 2)

        let adjacent = preview("The side door is unlocked.", 33_000..<55_000, windowed: true)
        let rows = reader.rows(live: [adjacent])
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.contains { $0.isLive && $0.text == adjacent.update.text && $0.actionItem == nil })
        XCTAssertEqual(rows.first(where: { !$0.isLive })?.retainedExcerpt, original)

        let savedAdjacent = try window(46, at: 24_000, text: adjacent.update.text, excerpts: [33_000..<55_000])
        let overlapping = PreparedTranscriptProjection.make(recordings: [original, savedAdjacent.row], speakers: [speaker],
            interval: interval, recordingReferences: [reference]).items
        let overlappingRows = ConversationReading(feed: .init(items: overlapping),
            anchors: [original.id: receipt, savedAdjacent.row.id: savedAdjacent.anchor], previous: reader).rows(live: [])
        XCTAssertEqual(overlappingRows.count, 2)
        XCTAssertEqual(overlappingRows.first(where: { $0.actionItem?.recording != nil })?.actionItem?.recording, savedAdjacent.row)
        XCTAssertEqual(overlappingRows.first(where: { $0.actionItem?.turn != nil })?.id, earlierID)
    }

    func testReviewedExcerptStaysSeparateWithMissingOrChangedSpeakerProof() throws {
        let original = reviewedExcerpt("Leave the brass key by the gate.")
        let changed = reviewedExcerpt("Leave the bronze key by the gate.")
        let originalProof = try CompanionTranscriptSnapshot.recordingReference(for: original, nativeStoreID: store)
        let changedProof = try CompanionTranscriptSnapshot.recordingReference(for: changed, nativeStoreID: store)
        let speaker = manuallyNamedPresentation(firstPassText: original.text, reference: originalProof, words: original.text)
        let receipt = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
            samples: 12_000..<36_000, requiresExactPreviewRange: true))
        let interval = DateInterval(start: source.approximateOrigin, duration: 16)
        for (row, proofs) in [(original, []), (changed, [changedProof])] {
            let before = ConversationReading(feed: .init(items: [.recording(row)]), anchors: [row.id: receipt])
            let items = PreparedTranscriptProjection.make(recordings: [row], speakers: [speaker],
                interval: interval, recordingReferences: proofs).items
            let rows = ConversationReading(feed: .init(items: items), anchors: [row.id: receipt], previous: before).rows(live: [])
            XCTAssertEqual(rows.count, 2)
            XCTAssertEqual(rows.first(where: { $0.actionItem?.recording != nil })?.actionItem?.recording, row)
            XCTAssertNil(rows.first(where: { $0.actionItem?.turn != nil })?.retainedExcerpt)
        }

        let sameTurnBounds = try anchor(16_000..<32_000)
        let changedItems = PreparedTranscriptProjection.make(recordings: [changed], speakers: [speaker],
            interval: interval, recordingReferences: [changedProof]).items
        let exactTiming = ConversationReading(feed: .init(items: changedItems), anchors: [changed.id: sameTurnBounds]).rows(live: [])
        XCTAssertEqual(exactTiming.count, 2, "Even identical timing cannot conceal a changed first-pass row")
        XCTAssertNil(exactTiming.first(where: { $0.actionItem?.turn != nil })?.retainedExcerpt)
    }

    private func reviewedExcerpt(_ words: String) -> AudioTranscription {
        .init(id: 45, sessionID: nil, text: words, startTime: source.approximateOrigin,
            endTime: source.approximateOrigin.addingTimeInterval(15), source: .microphone, confidence: nil,
            createdAt: source.approximateOrigin, audioPath: "audio/authored-reviewed-excerpt.m4a",
            transcriptStatus: "needs_review", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt, transcriptionPass: 1)
    }

    private func reviewedWindow(_ id: Int64, at start: Int64, fragments: [String], windows: [Range<Int64>],
                                lane: NativeMutationFence, link: ConversationExcerptLink) throws
        -> (row: AudioTranscription, anchor: ConversationAudioAnchor, manifest: AudioMediaManifest) {
        let identity = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
            startSample: start, sampleCount: source.sampleCount, sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin)
        let path = "audio/authored-linked-window-\(id).m4a"
        let digest = fixtureDigest(path)
        let mapping = AudioBatchSourceRange(source: identity, batchStartSample: 0)
        let batch = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: path, encodedSHA256: digest,
            frameCount: identity.sampleCount, source: .microphone, sampleRate: identity.sampleRate, channels: 1,
            ranges: [mapping], mappingIncomplete: false))
        let draft = try XCTUnwrap(WindowedRecordingExcerpt(storeID: store, recording: batch, text: fragments.joined(separator: " "),
            expiresAt: .distantFuture, lane: lane, output: nil, sourceWindows: windows,
            sourceUTF8Lengths: fragments.map { $0.utf8.count }, excerptLink: link))
        let manifest = AudioMediaManifest(nativeStoreID: store, relativePath: path, sha256: digest,
            frameCount: identity.sampleCount, sampleRate: identity.sampleRate, sourceRanges: [mapping])
        XCTAssertTrue(draft.matchesRegisteredMedia(manifest))
        let at = identity.approximateOrigin.addingTimeInterval(Double(start) / Double(identity.sampleRate))
        let end = at.addingTimeInterval(Double(manifest.frameCount) / Double(manifest.sampleRate))
        let row = AudioTranscription(id: id, sessionID: nil, text: draft.text, startTime: at, endTime: end,
            source: manifest.source, confidence: nil, createdAt: at, audioPath: manifest.relativePath,
            transcriptStatus: "needs_review", qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        let first = try XCTUnwrap(draft.sourceWindows.first)
        let last = try XCTUnwrap(draft.sourceWindows.last)
        let anchor = try XCTUnwrap(ConversationAudioAnchor(storeID: manifest.nativeStoreID, source: manifest.source,
            identity: mapping.source, samples: first.lowerBound..<last.upperBound, recognisedRanges: draft.sourceWindows,
            requiresExactPreviewRange: true, excerptGrant: draft.conversationGrant, recognisedUTF8Lengths: draft.sourceUTF8Lengths,
            excerptLink: draft.excerptLink))
        return (row, anchor, manifest)
    }

    private func manuallyNamedPresentation(firstPassText: String, reference: V23TranscriptReference,
                                           words: String, identity: LiveAudioSampleIdentity? = nil,
                                           samples: Range<Int64> = 16_000..<32_000,
                                           stage: CompanionJobRequest.ProcessingStage = .quality,
                                           nameRevision: UUID = UUID(), wordingRevision: UUID? = nil) -> CompanionSpeakerPresentation {
        let identity = identity ?? source
        let job = String(repeating: "a", count: 64), digest = String(repeating: "b", count: 64)
        let speakerID = job + ":cluster:0"
        let start = Double(samples.lowerBound - identity.startSample) / Double(identity.sampleRate)
        let end = Double(samples.upperBound - identity.startSample) / Double(identity.sampleRate)
        let turn = CompanionSpeakerTurn(start: start, end: end, text: words, speakerID: speakerID,
            speakerLabel: "Speaker 1", speakerStatus: .unknown)
        let correction = CompanionSpeakerCorrection(nativeStoreID: store, speakerID: speakerID, sourceIdentity: identity,
            revision: nameRevision, displayName: "Marian", personID: nil, updatedAt: identity.approximateOrigin)
        let wordingSnapshot = wordingRevision.map { fixtureDigest($0.uuidString) }
        return .init(jobID: job, nativeStoreID: store, firstPassText: firstPassText,
            enhancement: .init(sourceIdentity: identity, firstPassSHA256: fixtureDigest(firstPassText), enhancedText: words,
                turns: [turn], automaticNamesCalibrated: false, modelFingerprint: digest),
            corrections: [correction], firstPassReferences: [reference], turnReferences: [
                .init(nativeStoreID: store, jobID: job, resultSHA256: digest, turnIndex: 0,
                      correctionRevision: correction.revision, wordingSnapshot: wordingSnapshot)],
            processingStage: stage, wordingRevisions: wordingRevision.map { [0: $0] } ?? [:],
            wordingSnapshot: wordingSnapshot, supportsTurnEdits: wordingRevision != nil)
    }

    private func fixtureDigest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func anchor(_ samples: Range<Int64>, ranges: [Range<Int64>]? = nil) throws -> ConversationAudioAnchor {
        try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: source,
                                              samples: samples, recognisedRanges: ranges))
    }
    private func preview(_ text: String, _ samples: Range<Int64>, track: AudioSource = .microphone,
                         trace: UUID = UUID(), nativeStore: UUID? = nil, identity: LiveAudioSampleIdentity? = nil,
                         windowed: Bool = false, grant: ConversationExcerptGrant? = nil) -> LiveConversationLine {
        .init(source: track, update: .init(source: identity ?? source, startSample: samples.lowerBound, endSample: samples.upperBound,
            text: text, tokens: [], isFinal: false, previewTraceID: trace, excerptGrant: grant), storeID: nativeStore ?? store, isWindowedPreview: windowed)
    }
    private func recording(_ id: Int64, _ text: String, pass: Int = 1, path: String = "audio/fixture.m4a") -> AudioTranscription {
        .init(id: id, sessionID: nil, text: text, startTime: source.approximateOrigin,
              endTime: source.approximateOrigin.addingTimeInterval(15), source: .microphone, confidence: nil,
              createdAt: source.approximateOrigin, audioPath: path, batchAudioPath: path,
              transcriptionPass: pass)
    }

    private func recordingExcerpt(_ text: String, id: Int64) -> AudioTranscription {
        .init(id: id, sessionID: nil, text: text, startTime: source.approximateOrigin,
              endTime: source.approximateOrigin.addingTimeInterval(15), source: .microphone, confidence: nil,
              createdAt: source.approximateOrigin, audioPath: "audio/authored-excerpt.m4a",
              transcriptStatus: "pending", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
    }
}

private extension Collection {
    var only: Element? { count == 1 ? first : nil }
}
