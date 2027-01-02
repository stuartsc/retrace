import CoreMedia
import Foundation
import Speech
@testable import Processing
import XCTest
import Shared
@testable import App

final class NativeFirstPassCoverageTests: XCTestCase {
    func testFinalTextAndSilenceNeverInventCoverage() throws {
        let source = identity(), batch = try proof(source)
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(update(source, text: "Twelve dollars", final: true)))
        XCTAssertNil(ledger.result(for: batch), "Final text is not a coverage barrier")
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 8_000))
        XCTAssertNil(ledger.result(for: batch), "A partial acknowledgement cannot cover silence after it")
        XCTAssertNil(ledger.lateResult(for: batch))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        XCTAssertEqual(ledger.result(for: batch)?.text, "Twelve dollars")
        XCTAssertEqual(ledger.lateResult(for: batch)?.recognisedRanges, [0..<16_000])
        let other = identity()
        XCTAssertNil(ledger.result(for: try proof(other)))
        ledger.reset()
        XCTAssertNil(ledger.result(for: batch))
    }

    func testRevisedDraftReplacesTextBeforeFinalizationAndCannotRewriteSettledWords() throws {
        let source = identity(), batch = try proof(source)
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(update(source, text: "Twenty dollars")))
        try ledger.receive(.update(update(source, text: "Twelve dollars", final: true)))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        XCTAssertEqual(ledger.result(for: batch)?.text, "Twelve dollars")
        XCTAssertThrowsError(try ledger.receive(.update(update(source, text: "Wrong amount"))))
        XCTAssertNil(ledger.result(for: batch))
    }

    func testStandaloneCuesDoNotCountAsRecognisedSpeechOrEraseANeighbour() throws {
        let source = identity(), batch = try proof(source)
        var ledger = NativeFirstPassCoverage()
        func record(_ text: String, _ range: Range<Int64>, final: Bool = false) throws {
            try ledger.receive(.update(.init(source: source, startSample: range.lowerBound,
                endSample: range.upperBound, text: text, tokens: [], isFinal: final)))
        }
        try record("Keep", 0..<2_000)
        try record("these words", 2_000..<4_000, final: true)
        try record("(applause)", 1_700..<2_400, final: true)
        try record("…", 0..<2_000)
        try record("[blank_audio]", 2_000..<4_000, final: true)
        try record("Withdraw this draft", 5_000..<6_000)
        try record("(silence)", 5_000..<6_000, final: true)
        try record("Withdraw this too", 6_000..<7_000)
        try record("", 6_000..<7_000)
        try record("[music]", 8_000..<10_000, final: true)
        try record("[music] go go", 12_000..<15_000, final: true)
        XCTAssertNil(ledger.result(for: batch))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        let result = try XCTUnwrap(ledger.result(for: batch))
        XCTAssertEqual(result.text, "Keep these words [music] go go")
        XCTAssertEqual(result.recognisedRanges, [0..<2_000, 2_000..<4_000])
        XCTAssertEqual(result.nativeUpdateRanges, [12_000..<15_000])
        XCTAssertNil(ledger.lateResult(for: batch), "An exact plain span cannot make untimed mixed speech safe")
        XCTAssertThrowsError(try record("[music]", 0..<2_000, final: true),
                             "A changed result after acknowledged coverage still invalidates the ledger")
        XCTAssertNil(ledger.result(for: batch))
    }

    func testMissingLabelTimingDoesNotProveThatAWholeUpdateIsSpeech() throws {
        let source = identity()
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(.init(source: source, startSample: 0, endSample: 16_000,
            text: "(music) go", tokens: [
                .init(text: "go", startSample: 8_000, endSample: 16_000, hasStartBoundary: true, hasEndBoundary: true)
            ], isFinal: true)))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        let result = try XCTUnwrap(ledger.result(for: proof(source)))
        XCTAssertEqual(result.text, "(music) go")
        XCTAssertTrue(result.recognisedRanges.isEmpty)
        XCTAssertEqual(result.nativeUpdateRanges, [0..<16_000])
        let cut = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
            startSample: 0, sampleCount: 8_000, sampleRate: 16_000, approximateOrigin: source.approximateOrigin)
        XCTAssertNil(ledger.result(for: try proof(cut)))
    }

    func testTooManyTimedRunsStillRetainTheCompleteMixedResult() throws {
        let source = identity()
        var ledger = NativeFirstPassCoverage()
        var runs = [VoiceTimedToken(text: "[music] ", startSample: 0, endSample: 3_100, hasStartBoundary: true, hasEndBoundary: true)]
        for i in 0..<129 {
            let start = 3_100 + 100 * Int64(i)
            runs.append(.init(text: "go ", startSample: start, endSample: start + 100, hasStartBoundary: true, hasEndBoundary: true))
        }
        let text = runs.map(\.text).joined()
        try ledger.receive(.update(.init(source: source, startSample: 0, endSample: 16_000,
            text: text, tokens: runs, isFinal: true)))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        let result = try XCTUnwrap(ledger.result(for: proof(source)))
        XCTAssertEqual(result.text, text.trimmingCharacters(in: .whitespaces))
        XCTAssertTrue(result.recognisedRanges.isEmpty)
        XCTAssertEqual(result.nativeUpdateRanges, [0..<16_000])
        XCTAssertNil(ledger.lateResult(for: try proof(source)))
    }

    private func streamed(_ text: [(String, Range<Int64>?)], on source: LiveAudioSampleIdentity) throws -> VoiceRecognitionUpdate {
        var runs = NativeSpeechRuns(start: 0, end: 16_000)
        for (field, range) in text {
            runs.append(field, start: range?.lowerBound, end: range?.upperBound)
        }
        let update = VoiceRecognitionUpdate(source: source, startSample: 0, endSample: 16_000,
            text: text.map { $0.0 }.joined(), tokens: runs.tokens, isFinal: true)
        guard #available(macOS 26, *) else { return update }
        // Exercise Apple's attributed string representation on recorder Macs.
        func time(_ range: Range<Int64>) -> CMTimeRange {
            CMTimeRange(start: CMTime(value: range.lowerBound, timescale: 16_000),
                        end: CMTime(value: range.upperBound, timescale: 16_000))
        }
        var transcript = AttributedString()
        for (field, samples) in text {
            var piece = AttributedString(field)
            if let samples { piece.audioTimeRange = time(samples) }
            transcript.append(piece)
        }
        let native = try NativeStreamingSpeechService.convertTranscript(transcript, range: time(0..<16_000),
                                                                       source: source, isFinal: true)
        XCTAssertEqual(native.tokens, update.tokens)
        return native
    }

    private func secondHalf(_ value: VoiceRecognitionUpdate) throws -> NativeFirstPassText? {
        let source = value.source
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(value))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        return ledger.result(for: try proof(.init(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, startSample: 8_000, sampleCount: 8_000, sampleRate: 16_000,
            approximateOrigin: source.approximateOrigin)))
    }

    func testStandaloneNativeSpacesSurviveBatchAndSessionHandoff() throws {
        let value = try streamed([(" ", nil), ("Café", 0..<8_000), ("\u{00a0} ", nil),
                                  ("again", 8_000..<12_000), ("\n", nil), ("again", 12_000..<16_000),
                                  ("  ", nil)], on: identity())
        XCTAssertTrue(value.tokens.map(\.text).joined().utf16.elementsEqual(value.text.utf16))
        XCTAssertEqual(value.tokens.map(\.startSample), [0, 8_000, 12_000])
        let saved = try XCTUnwrap(secondHalf(value))
        XCTAssertEqual(saved.text.split(whereSeparator: \.isWhitespace), ["again", "again"])
        XCTAssertEqual(saved.recognisedRanges, [8_000..<12_000, 12_000..<16_000])
        let rollover = try XCTUnwrap(RollingLiveSpeechRecognizer.suffix(value, from: 8_000))
        XCTAssertEqual(rollover.text.split(whereSeparator: \.isWhitespace), ["again", "again"])
        XCTAssertEqual(rollover.startSample, 8_000)
    }

    func testNativeAttributeBoundaryCannotTurnDisapproveIntoApprove() throws {
        let value = try streamed([("dis", 0..<8_000), ("approve", 8_000..<16_000)], on: identity())
        XCTAssertNil(try secondHalf(value), "A split word cannot supply a standalone tail")
        XCTAssertThrowsError(try RollingLiveSpeechRecognizer.suffix(value, from: 8_000))
        var matcher = VoicePhraseMatcher(rules: [
            KeywordRule(phrase: "approve", name: "Remember", meaning: "Mark approval", enabled: true)
        ])
        XCTAssertTrue(try matcher.receive(value).isEmpty)
    }

    func testWhitespaceHandlingDoesNotGiveUntimedSpeechAWordBoundary() throws {
        let value = try streamed([("Do", 0..<4_000), (" not ", nil), ("approve", 8_000..<16_000)], on: identity())
        XCTAssertNil(try secondHalf(value))
        XCTAssertThrowsError(try RollingLiveSpeechRecognizer.suffix(value, from: 8_000))
        XCTAssertEqual(value.tokens.map(\.text).joined(), "Do not approve")
    }

    func testNativeRunRetainsCuesContractionsAndExactUTF16Offsets() throws {
        let value = try streamed([("[music]", 0..<8_000), ("  ", nil), ("we", 8_000..<9_000),
            ("’", 9_000..<9_500), ("ll", 9_500..<11_000), (" ", 11_000..<12_000),
            ("resume\u{301}.", 12_000..<16_000)], on: identity())
        XCTAssertTrue(value.tokens.map(\.text).joined().utf16.elementsEqual(value.text.utf16))
        let saved = try XCTUnwrap(secondHalf(value))
        XCTAssertEqual(saved.text, "we’ll resume\u{301}.")
        XCTAssertEqual(saved.recognisedRanges, [8_000..<11_000, 12_000..<16_000])
    }

    func testUncertainNativeWordPiecesCannotSupplyExactEdges() throws {
        for prefix in [nil, 2_000..<9_000, 12_000..<16_000] as [Range<Int64>?] {
            let value = try streamed([("dis", prefix), ("approve", 8_000..<12_000)], on: identity())
            XCTAssertEqual(value.tokens.map(\.text), ["disapprove"])
            XCTAssertFalse(try XCTUnwrap(value.tokens.first).hasStartBoundary)
            XCTAssertFalse(try XCTUnwrap(value.tokens.first).hasEndBoundary)
            XCTAssertNil(try secondHalf(value))
            XCTAssertThrowsError(try RollingLiveSpeechRecognizer.suffix(value, from: 8_000))
        }
    }

    func testHandoffRefusesSplitSoundLabelsAndOutOfOrderTiming() throws {
        let cue = try streamed([("[background", 0..<8_000), (" ", nil), ("noise]", 8_000..<12_000),
                                (" now", 12_000..<16_000)], on: identity())
        XCTAssertThrowsError(try RollingLiveSpeechRecognizer.suffix(cue, from: 8_000))
        let after = try XCTUnwrap(RollingLiveSpeechRecognizer.suffix(cue, from: 12_000))
        XCTAssertEqual(after.text, " now")
        let unordered = try streamed([("approve", 10_000..<16_000), (" ", nil),
                                     ("later", 8_000..<11_000)], on: identity())
        XCTAssertThrowsError(try RollingLiveSpeechRecognizer.suffix(unordered, from: 8_000))
        XCTAssertNil(try secondHalf(unordered))
    }

    func testStandaloneSpacesDoNotRequireValidSampleTimes() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires Apple Speech attributes") }
        var text = AttributedString(" ")
        text.audioTimeRange = .invalid
        let result = try NativeStreamingSpeechService.convertTranscript(text,
            range: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)),
            source: identity(), isFinal: false)
        XCTAssertTrue(result.tokens.isEmpty)
    }

    func testMissedNativeBoundaryDistinguishesCoverageHolesFromUnknownWordEdges() throws {
        let source = identity()
        let batch = try proof(source)
        let half = try proof(.init(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, startSample: 8_000, sampleCount: 8_000,
            sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin))
        var coverage = NativeFirstPassCoverage()
        try coverage.receive(.update(update(source, text: "Please confirm", final: true)))
        XCTAssertNil(coverage.unavailableReason(for: half))
        try coverage.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        XCTAssertEqual(coverage.unavailableReason(for: half), .unsliceable)
        XCTAssertNil(coverage.unavailableReason(for: batch))
        XCTAssertEqual(coverage.result(for: batch)?.text, "Please confirm")
        XCTAssertNil(coverage.result(for: half))
        try coverage.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000 * 62))
        XCTAssertEqual(coverage.unavailableReason(for: batch), .intervalGap)
        XCTAssertNil(coverage.result(for: batch))
    }

    func testSealedStartOnlyVetoesIrreconcilableSpeechWhileTheTailIsOpen() throws {
        let source = identity()
        let following = try proof(.init(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, startSample: 8_000, sampleCount: 16_000,
            sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin))
        let split = try streamed([("Please ", 0..<8_000), ("confirm", 8_000..<16_000)], on: source)
        let midWord = try streamed([("Please ", 0..<9_000), ("confirm", 9_000..<16_000)], on: source)
        for (event, blocks) in [(update(source, text: "Please confirm", final: true), true),
                                (midWord, true), (split, false), (update(source, text: "[music]", final: true), false)] {
            var ledger = NativeFirstPassCoverage()
            try ledger.receive(.update(event))
            XCTAssertNil(ledger.unavailableReason(for: following), "No ordered finalisation yet")
            try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
                continuityID: source.continuityID, throughSample: 12_000))
            XCTAssertNil(ledger.unavailableReason(for: following), "The crossing update is still open")
            try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
                continuityID: source.continuityID, throughSample: 16_000))
            XCTAssertEqual(ledger.unavailableReason(for: following), blocks ? .unsliceable : nil)
            XCTAssertNil(ledger.result(for: following), "The ending has not been acknowledged")
            try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
                continuityID: source.continuityID, throughSample: 24_000))
            XCTAssertEqual(ledger.result(for: following) == nil, blocks)
        }
    }

    func testCrossingBatchEdgesRequireCompleteExactTokens() throws {
        let source = identity()
        let request = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, startSample: 8_000, sampleCount: 8_000,
            sampleRate: 16_000, approximateOrigin: source.approximateOrigin)
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(update(source, text: "First Second")))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        XCTAssertNil(ledger.result(for: try proof(request)))
        ledger.reset()
        try ledger.receive(.update(.init(source: source, startSample: 0, endSample: 16_000,
            text: "First Second", tokens: [
                .init(text: "First ", startSample: 0, endSample: 8_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "Second", startSample: 8_000, endSample: 16_000, hasStartBoundary: true, hasEndBoundary: true)
            ], isFinal: true)))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        XCTAssertEqual(ledger.result(for: try proof(request))?.text, "Second")
        XCTAssertEqual(ledger.result(for: try proof(request))?.recognisedRanges, [8_000..<16_000])
    }

    func testTimedSliceWithOnlyACueDoesNotBecomeASavedWord() throws {
        let source = identity()
        func batch(_ start: Int64, _ count: Int64) throws -> NativeFirstPassBatch {
            try proof(.init(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
                startSample: start, sampleCount: count, sampleRate: 16_000, approximateOrigin: source.approximateOrigin))
        }
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(.init(source: source, startSample: 0, endSample: 16_000,
            text: "[music] go go", tokens: [
                .init(text: "[mu", startSample: 0, endSample: 4_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "sic] ", startSample: 4_000, endSample: 8_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "go ", startSample: 8_000, endSample: 12_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "go", startSample: 12_000, endSample: 16_000, hasStartBoundary: true, hasEndBoundary: true)
            ], isFinal: true)))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        let cue = try XCTUnwrap(ledger.result(for: batch(0, 8_000)))
        XCTAssertEqual(cue.text, "")
        XCTAssertTrue(cue.recognisedRanges.isEmpty)
        for part in [0, 4_000] {
            let half = try XCTUnwrap(ledger.result(for: batch(Int64(part), 4_000)))
            XCTAssertEqual(half.text, "", "A timed run can be only half of a sound label")
            XCTAssertTrue(half.recognisedRanges.isEmpty)
        }
        let tail = try XCTUnwrap(ledger.result(for: batch(4_000, 8_000)))
        XCTAssertEqual(tail.text, "go")
        XCTAssertEqual(tail.recognisedRanges, [8_000..<12_000])
        let mixed = try XCTUnwrap(ledger.result(for: batch(0, 12_000)))
        XCTAssertEqual(mixed.text, "[music] go")
        XCTAssertEqual(mixed.recognisedRanges, [8_000..<12_000])
        XCTAssertTrue(mixed.nativeUpdateRanges.isEmpty, "A subset cannot retire the entire live update")
        let whole = try XCTUnwrap(ledger.result(for: batch(0, 16_000)))
        XCTAssertEqual(whole.text, "[music] go go")
        XCTAssertEqual(whole.recognisedRanges, [8_000..<12_000, 12_000..<16_000])
        XCTAssertEqual(whole.nativeUpdateRanges, [0..<16_000])
        let words = try XCTUnwrap(ledger.result(for: batch(8_000, 8_000)))
        XCTAssertEqual(words.text, "go go")
        XCTAssertEqual(words.recognisedRanges, [8_000..<12_000, 12_000..<16_000])
        XCTAssertNil(ledger.result(for: try batch(10_000, 6_000)), "A cut word still needs a fresh read")
    }

    func testSpokenBracketedTermsRemainIntactBesideASplitCue() throws {
        let source = identity()
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(.init(source: source, startSample: 0, endSample: 16_000,
            text: "Café [NSW] (water running) again", tokens: [
                .init(text: "Café [NSW] ", startSample: 0, endSample: 4_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "(water ", startSample: 4_000, endSample: 8_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "running) ", startSample: 8_000, endSample: 12_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "again", startSample: 12_000, endSample: 16_000, hasStartBoundary: true, hasEndBoundary: true)
            ], isFinal: true)))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        let first = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
            startSample: 0, sampleCount: 8_000, sampleRate: 16_000, approximateOrigin: source.approximateOrigin)
        let result = try XCTUnwrap(ledger.result(for: proof(first)))
        XCTAssertEqual(result.text, "Café [NSW]")
        XCTAssertEqual(result.recognisedRanges, [0..<4_000])
    }

    func testWordSharingATimedRunWithALabelKeepsItsEnclosingAudio() throws {
        let source = identity()
        var ledger = NativeFirstPassCoverage()
        try ledger.receive(.update(.init(source: source, startSample: 0, endSample: 16_000,
            text: "[music] go [music] (silence) now", tokens: [
                .init(text: "[mu", startSample: 0, endSample: 4_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "sic] go ", startSample: 4_000, endSample: 8_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "[music] (silence) ", startSample: 8_000, endSample: 12_000, hasStartBoundary: true, hasEndBoundary: true),
                .init(text: "now", startSample: 12_000, endSample: 16_000, hasStartBoundary: true, hasEndBoundary: true)
            ], isFinal: true)))
        try ledger.receive(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: 16_000))
        func cut(_ start: Int64) throws -> NativeFirstPassText {
            let slice = LiveAudioSampleIdentity(recordingGeneration: source.recordingGeneration,
                continuityID: source.continuityID, startSample: start, sampleCount: 4_000,
                sampleRate: 16_000, approximateOrigin: source.approximateOrigin)
            return try XCTUnwrap(ledger.result(for: proof(slice)))
        }
        let spoken = try cut(4_000)
        XCTAssertEqual(spoken.text, "go")
        XCTAssertEqual(spoken.recognisedRanges, [4_000..<8_000])
        XCTAssertTrue(try cut(8_000).text.isEmpty)
        XCTAssertTrue(try cut(8_000).recognisedRanges.isEmpty)
        let whole = try XCTUnwrap(ledger.result(for: proof(source)))
        XCTAssertEqual(whole.recognisedRanges, [4_000..<8_000, 12_000..<16_000])
        XCTAssertEqual(whole.nativeUpdateRanges, [0..<16_000])
    }

    func testProofRetainsTrackAndRejectsUnmappedOrPartialCoverage() throws {
        let source = identity()
        let system = NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/test.m4a",
            encodedSHA256: String(repeating: "a", count: 64), frameCount: 16_000, source: .system,
            sampleRate: 16_000, channels: 1, ranges: [.init(source: source, batchStartSample: 0)], mappingIncomplete: false)
        XCTAssertEqual(system?.source, .system)
        XCTAssertNil(NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/test.m4a",
            encodedSHA256: String(repeating: "a", count: 64), frameCount: 16_000, source: .system,
            sampleRate: 16_000, channels: 1, ranges: [], mappingIncomplete: true))
        XCTAssertNil(NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/test.m4a",
            encodedSHA256: String(repeating: "a", count: 64), frameCount: 16_001, source: .microphone,
            sampleRate: 16_000, channels: 1, ranges: [.init(source: source, batchStartSample: 0)], mappingIncomplete: false))
    }

    func testContinuousInputUsesOnlyOrderedAcknowledgementAndPauseRevokesReuse() async throws {
        let recognizer = FirstPassFixtureRecognizer()
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { recognizer })
        await owner.setNativeFirstPassEnabled(true)
        await owner.setEnabled(true); await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        let source = identity()
        owner.input.offer(.init(timestamp: source.approximateOrigin, audioData: Data(repeating: 1, count: 32_000),
            duration: 1, source: .microphone, sampleIdentity: source))
        try await wait { await owner.snapshot().spans.count == 1 }
        let batch = try proof(source)
        let request = Task { try await owner.firstPass(for: batch) }
        try await wait { await recognizer.requested }
        let before = await recognizer.running
        XCTAssertTrue(before, "The microphone input stream must stay open during finalization")
        await recognizer.acknowledge()
        let result = try await request.value
        XCTAssertEqual(result?.text, "Native first pass")
        await owner.setRecording(false)
        let after = try await owner.firstPass(for: batch)
        XCTAssertNil(after)
        let running = await recognizer.running
        XCTAssertFalse(running, "Pause must join the native owner")
        await owner.close()
    }

    func testNoAcknowledgementFallsBackAndSourceStopRetiresThenRestarts() async throws {
        let recognizer = FirstPassFixtureRecognizer()
        let owner = LiveTranscriptionController(sourceIdleTimeout: .milliseconds(30), changed: {}, makeRecognizer: { recognizer })
        await owner.setNativeFirstPassEnabled(true)
        await owner.setEnabled(true); await owner.setRecording(true)
        try await wait { await owner.snapshot().state == .listening }
        let source = identity()
        let packet = CapturedAudio(timestamp: source.approximateOrigin, audioData: Data(repeating: 1, count: 32_000),
            duration: 1, source: .microphone, sampleIdentity: source)
        owner.input.offer(packet)
        try await wait { await owner.snapshot().spans.count == 1 }
        let start = ContinuousClock.now
        let result = try await owner.firstPass(for: try proof(source))
        XCTAssertNil(result, "Request completion cannot stand in for consumed result acknowledgement")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        await owner.checkConditions()
        let stopped = await owner.snapshot(), running = await recognizer.running
        XCTAssertEqual(stopped.state, .waitingForMicrophone)
        XCTAssertFalse(running)
        await owner.checkConditions()
        let starts = await recognizer.starts
        XCTAssertEqual(starts, 1, "No model restart loop while the microphone is disabled")
        owner.input.offer(packet)
        await owner.checkConditions()
        try await wait { await recognizer.starts == 2 }
        await owner.close()
    }

    private func identity() -> LiveAudioSampleIdentity {
        .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0, sampleCount: 16_000,
            sampleRate: 16_000, approximateOrigin: Date())
    }
    private func proof(_ source: LiveAudioSampleIdentity) throws -> NativeFirstPassBatch {
        try XCTUnwrap(.init(rawBatchID: 1, relativePath: "audio/test.m4a", encodedSHA256: String(repeating: "a", count: 64),
            frameCount: source.sampleCount, source: .microphone, sampleRate: 16_000, channels: 1,
            ranges: [.init(source: source, batchStartSample: 0)], mappingIncomplete: false))
    }
    private func update(_ source: LiveAudioSampleIdentity, text: String, final: Bool = false) -> VoiceRecognitionUpdate {
        .init(source: source, startSample: 0, endSample: 16_000, text: text, tokens: [], isFinal: final)
    }
    private func wait(_ check: () async -> Bool) async throws {
        for _ in 0..<200 { if await check() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Native fixture did not settle")
    }
}

private actor FirstPassFixtureRecognizer: VoiceRecognitionProtocol {
    var running = false
    var requested = false
    var starts = 0
    private var receipt: (@Sendable (VoiceRecognitionEvent) async throws -> Void)?
    private var source: LiveAudioSampleIdentity?
    func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) { requested = true }
    func acknowledge() async {
        guard let source else { return }
        try? await receipt?(.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: source.startSample + source.sampleCount))
    }
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        starts += 1; running = true; receipt = receive
        defer { running = false; receipt = nil; source = nil }
        try await receive(.ready)
        for await audio in input {
            try Task.checkCancellation()
            guard let source = audio.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            self.source = source
            try await receive(.update(.init(source: source, startSample: source.startSample,
                endSample: source.startSample + source.sampleCount, text: "Native first pass", tokens: [], isFinal: false)))
        }
    }
}
