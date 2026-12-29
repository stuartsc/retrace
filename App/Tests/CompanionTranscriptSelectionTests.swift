import Foundation
import Processing
import Shared
import XCTest
@testable import App

final class CompanionTranscriptSelectionTests: XCTestCase {
    private let scope = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
        startSample: 0, sampleCount: 240_000, sampleRate: 16_000,
        approximateOrigin: Date(timeIntervalSince1970: 1_800_000_000))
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

    private let savedPrefix = "However, the team was very interested in his work."
    private let reply = ["Next", "league", "matches."]

    private func recoveredTail(prefix: String? = nil, suffix: [String]? = nil,
                               prefixScore: Double? = 0.9, nearStart: Double = 8,
                               alternate: [CompanionTimedWord]? = nil,
                               status: CompanionSpeakerTurn.Status = .unknown,
                               track: AudioSource = .microphone) -> CompanionSpeakerEnrichment {
        let prefix = prefix ?? savedPrefix
        let suffix = suffix ?? reply
        let earlierWords = prefix.split(separator: " ").enumerated().map { index, word in
            let offset = 1 + Double(index) * 0.25
            return CompanionTimedWord(start: offset, end: offset + 0.2, text: String(word),
                                      asrProbability: prefixScore)
        }
        let near = suffix.enumerated().map { index, word in
            let offset = nearStart + Double(index) * 0.25
            return CompanionTimedWord(start: offset, end: offset + 0.2, text: word,
                                      asrProbability: index == 1 ? 0.58 : 0.95)
        }
        let cluster = String(repeating: "d", count: 64)
        func turn(_ words: [CompanionTimedWord], status: CompanionSpeakerTurn.Status) -> CompanionSpeakerTurn {
            .init(start: words[0].start, end: words[words.count - 1].end, text: words.map(\.text).joined(separator: " "),
                  speakerID: "\(cluster):state:\(status == .overlap ? "overlap" : "unknown")",
                  speakerLabel: status == .overlap ? "Overlapping voices" : "Unknown speaker",
                  speakerStatus: status, words: words)
        }
        var result = CompanionSpeakerEnrichment(sourceIdentity: scope,
            firstPassSHA256: CompanionWire.digest(Data(savedPrefix.utf8)),
            enhancedText: prefix + " " + suffix.joined(separator: " "),
            turns: [turn(earlierWords, status: .unknown), turn(near, status: status)],
            automaticNamesCalibrated: false, modelFingerprint: String(repeating: "a", count: 64), source: track)
        result.qualityEvidenceSHA256 = cluster
        result.reviewReasons = [.disagreement]
        result.tailRecovery = .init(version: 1, prefixWordCount: earlierWords.count, start: 7.75, end: 9.25,
            alternate: alternate ?? near.map {
                CompanionTimedWord(start: $0.start + 0.04, end: $0.end + 0.04, text: $0.text,
                                   asrProbability: 0.85)
            })
        return result
    }

    func testDualCropEvidenceCanExtendTheLiteralSavedPrefix() {
        let withEvidence = recoveredTail()
        let source = input(savedPrefix)
        XCTAssertTrue(CompanionTranscriptSelection.admits(withEvidence, for: source))
        var legacy = withEvidence
        legacy.tailRecovery = nil
        XCTAssertFalse(CompanionTranscriptSelection.admits(legacy, for: source))
        XCTAssertTrue(CompanionTranscriptSelection.admits(withEvidence, for: source, after: result(savedPrefix)))
        XCTAssertFalse(CompanionTranscriptSelection.admits(withEvidence, for: source,
            after: result("However, the team was quite interested in his work.")))
        XCTAssertFalse(TranscriptRevisionQuality.admitsCompanionTail(saved: savedPrefix, candidate: withEvidence.enhancedText,
            words: withEvidence.turns.flatMap { $0.words ?? [] }, prefixWordCount: .min))
    }

    func testTailEvidenceCannotRewriteEarlierWordsOrIntroduceProtectedWording() {
        let source = input(savedPrefix)
        for proposal in [
            recoveredTail(prefix: "However, the team was very interested in his book."),
            recoveredTail(prefix: "However the team was very interested in his work."),
            recoveredTail(suffix: ["Next", "Riverside", "matches."]),
            recoveredTail(suffix: ["Next", "no", "matches."]),
            recoveredTail(suffix: ["Next", "seven", "matches."]),
            recoveredTail(suffix: ["Next", "ID_42", "matches."]),
            recoveredTail(suffix: ["Next", "league", "league", "matches."]),
            recoveredTail(suffix: ["his", "work.", "seemed", "complete."]),
            recoveredTail(suffix: ["Next", "league", "matches."], status: .overlap),
            recoveredTail(prefixScore: nil),
            recoveredTail(track: .system)
        ] {
            XCTAssertFalse(CompanionTranscriptSelection.admits(proposal, for: source))
        }
        let withEvidence = recoveredTail()
        XCTAssertFalse(CompanionTranscriptSelection.admits(withEvidence, for: input(savedPrefix, trimmed: true)))
        for doubt in CompanionReviewReason.allCases where doubt != .disagreement {
            var uncertain = withEvidence
            uncertain.reviewReasons = [doubt]
            XCTAssertFalse(CompanionTranscriptSelection.admits(uncertain, for: source))
        }
        var repair = withEvidence
        repair.repairDisposition = .accepted
        XCTAssertFalse(CompanionTranscriptSelection.admits(repair, for: source))
    }

    func testTailWireMatchesWorkerWhenCaseFoldingAddsCombiningMarks() throws {
        // Folding U+0130 adds a combining dot. Python splits on that mark,
        // even when the regex boundary falls inside one Swift Character.
        let value = recoveredTail(prefix: "İpek was here today.")
        let proof = try XCTUnwrap(value.tailRecovery)
        XCTAssertEqual(try CompanionWire.tailRecoveryWords(proof, in: value).count, 7)
        let repeated = recoveredTail(prefix: "They were here İstanbul.", suffix: ["İstanbul", "seems", "lovely."])
        let repeatedProof = try XCTUnwrap(repeated.tailRecovery)
        XCTAssertThrowsError(try CompanionWire.tailRecoveryWords(repeatedProof, in: repeated))
    }

    func testTailWireChecksItsStageAndSecondTimedReading() throws {
        struct Envelope: Encodable {
            let version = 1
            let kind = CompanionJobRequest.Kind.speaker
            let jobID: String
            let sourceStoreID: UUID
            let speakerEnrichment: CompanionSpeakerEnrichment
        }
        let store = UUID()
        let id = String(repeating: "a", count: 64)
        let request = CompanionJobRequest(sourceStoreID: store, observedAt: Date(), speaker: input(savedPrefix))
        func validate(_ value: CompanionSpeakerEnrichment, request: CompanionJobRequest) throws {
            let envelope = Envelope(jobID: id, sourceStoreID: store, speakerEnrichment: value)
            let result = try CompanionWire.decode(CompanionResult.self, data: CompanionWire.encode(envelope), limit: 16_384)
            XCTAssertEqual(result.speakerEnrichment, value)
            try CompanionWire.validate(result, request: request, id: id)
        }
        let valid = recoveredTail()
        try validate(valid, request: request)
        var legacy = valid
        legacy.tailRecovery = nil
        try validate(legacy, request: request)
        var withoutDigest = valid
        withoutDigest.qualityEvidenceSHA256 = nil
        XCTAssertThrowsError(try validate(withoutDigest, request: request))
        var repair = request
        repair.processingStage = .repair
        XCTAssertThrowsError(try validate(valid, request: repair))

        let good = try XCTUnwrap(valid.tailRecovery)
        for proof in [
            CompanionTailRecovery(version: 2, prefixWordCount: good.prefixWordCount, start: good.start,
                                  end: good.end, alternate: good.alternate),
            CompanionTailRecovery(version: 1, prefixWordCount: good.prefixWordCount - 1, start: good.start,
                                  end: good.end, alternate: good.alternate),
            CompanionTailRecovery(version: 1, prefixWordCount: good.prefixWordCount, start: good.start,
                                  end: good.start + 1, alternate: good.alternate)
        ] {
            var invalid = valid
            invalid.tailRecovery = proof
            XCTAssertThrowsError(try validate(invalid, request: request))
        }
        let wide = good.alternate[1]
        for word in [
            CompanionTimedWord(start: wide.start, end: wide.end, text: "league", asrProbability: nil),
            CompanionTimedWord(start: wide.start, end: wide.end, text: "league", asrProbability: 0.60),
            CompanionTimedWord(start: wide.start, end: wide.end, text: "League", asrProbability: 0.9),
            CompanionTimedWord(start: 8.46, end: 8.48, text: wide.text, asrProbability: 0.9)
        ] {
            var alternate = good.alternate
            alternate[1] = word
            let invalid = recoveredTail(alternate: alternate)
            XCTAssertThrowsError(try validate(invalid, request: request))
            XCTAssertFalse(CompanionTranscriptSelection.admits(invalid, for: input(savedPrefix)))
        }
    }
}
