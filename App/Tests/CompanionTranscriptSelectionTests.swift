import Foundation
import Shared
import XCTest
@testable import App

final class CompanionTranscriptSelectionTests: XCTestCase {
    private let scope = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
        startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: Date())
    private let before = "we will carry the pale folder to the office tomorrow"
    private let after = "we will carry the blue folder to the office tomorrow"

    private func input(_ words: String, trimmed: Bool = false) -> CompanionSpeakerRequest {
        let original = LiveAudioSampleIdentity(recordingGeneration: scope.recordingGeneration,
            continuityID: scope.continuityID, startSample: 0, sampleCount: scope.sampleCount + 1,
            sampleRate: scope.sampleRate, approximateOrigin: scope.approximateOrigin)
        return .init(sourceIdentity: scope, firstPassText: words, media: [], firstPassReferences: [],
                     firstPassSourceIdentity: trimmed ? original : scope)
    }

    private func result(_ text: String, score: Double? = 0.96, override: String? = nil,
                        overlap: Bool = false) -> CompanionSpeakerEnrichment {
        let visible = override ?? text
        let words = visible.split(separator: " ").enumerated().map { index, word in
            CompanionTimedWord(start: Double(index) / 2, end: Double(index) / 2 + 0.4,
                               text: String(word), asrProbability: score)
        }
        let turn = CompanionSpeakerTurn(start: 0, end: 10, text: visible, speakerID: "fixture",
            speakerLabel: "Speaker 1", speakerStatus: overlap ? .overlap : .unknown, words: words)
        return .init(sourceIdentity: scope, firstPassSHA256: String(repeating: "0", count: 64),
                     enhancedText: text, turns: [turn], automaticNamesCalibrated: false,
                     modelFingerprint: String(repeating: "a", count: 64))
    }

    func testSupportedCorrectionAndItsBoundaries() {
        let original = input(before)
        XCTAssertTrue(CompanionTranscriptSelection.admits(result(after), for: original))
        XCTAssertTrue(CompanionTranscriptSelection.admits(result(before + ".", score: nil), for: original))
        XCTAssertFalse(CompanionTranscriptSelection.admits(result(after, score: 0.3), for: original))
        XCTAssertFalse(CompanionTranscriptSelection.admits(result(after, score: nil), for: original))
        XCTAssertFalse(CompanionTranscriptSelection.admits(result(after, overlap: true), for: original))
        XCTAssertFalse(CompanionTranscriptSelection.admits(result(after), for: input(before, trimmed: true)))
        XCTAssertFalse(CompanionTranscriptSelection.admits(result(before), for: input(before, trimmed: true)),
                       "Matching the original words does not prove they came from this subwindow")
        XCTAssertFalse(CompanionTranscriptSelection.admits(result(before, override: after), for: original))
    }

    func testRepairMayNotUndoProtectedWordsInAnEarlierAcceptedReading() {
        let saved = input("")
        let quality = result("Please do not approve the transfer")
        let repair = result("Please do approve the transfer")
        XCTAssertTrue(CompanionTranscriptSelection.admits(quality, for: saved))
        XCTAssertFalse(CompanionTranscriptSelection.admits(repair, for: saved, after: quality))
        XCTAssertFalse(CompanionTranscriptSelection.admits(result("Please send it to us"),
            for: input("Please send it to US")))
        XCTAssertFalse(CompanionTranscriptSelection.admits(result("..."), for: saved))
    }
}
