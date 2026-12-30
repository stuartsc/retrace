import Foundation
import Shared
import XCTest
@testable import Processing

final class CheckedContextWordsTests: XCTestCase {
    private let frameCount: Int64 = 248_000

    func testUniquePhraseSurvivesMissingTimingOutsideThePhrase() {
        let saved = "gentle morning breeze"
        let full = "yesterday a gentle morning breeze arrived softly"
        let partial = reading(full, positions: [0, 2, 3, 4, 6], coverage: .partial)
        XCTAssertEqual(runs(saved, windows: fragment(2..<5), reading: partial), [0..<3])

        let missingInside = reading(full, positions: [0, 2, 4, 5, 6], coverage: .partial)
        XCTAssertTrue(runs(saved, windows: fragment(2..<5), reading: missingInside).isEmpty)
    }

    func testRepeatedTextAndAmbiguousPartialTimingCannotBeDisambiguatedByAWindow() {
        let saved = "gentle morning breeze"
        let repeated = "Gentle morning breeze. then gentle morning breeze"
        XCTAssertTrue(runs(saved, windows: fragment(4..<7), reading: reading(repeated)).isEmpty)

        // The second "green" can carry the only label. Its time fits, but
        // the untimed first "green" makes that label's placement ambiguous.
        let full = "green green morning breeze"
        let partial = reading(full, positions: [1, 2, 3], coverage: .partial)
        XCTAssertTrue(runs("green morning breeze", windows: fragment(1..<4), reading: partial).isEmpty)
    }

    func testRequiresExactSpellingOfEveryFieldAndProtectsNumbersAndNegations() {
        let full = "gentle morning breeze cannot brush garden fences 14 catches quiet fallen leaves [noise] precise colour appears NASA"
        let reading = reading(full)
        let all = fragment(0..<17)
        XCTAssertEqual(runs(full, windows: all, reading: reading), [0..<3, 4..<7, 8..<12, 13..<17])

        let differentCase = full.replacingOccurrences(of: "NASA", with: "Nasa")
        XCTAssertEqual(runs(differentCase, windows: all, reading: reading), [0..<3, 4..<7, 8..<12, 13..<16])
        XCTAssertTrue(runs("gentle morning breeze.", windows: all, reading: reading).isEmpty)
    }

    func testKeepsWholePhrasesInsideTheirOwnFragments() {
        let saved = "gentle morning breeze rustles falling leaves"
        let reading = reading(saved)
        XCTAssertEqual(CheckedContextWords.runs(saved: saved,
            windows: [fragment(0..<3), fragment(0..<3), fragment(0..<3), fragment(3..<6), fragment(3..<6), fragment(3..<6)],
            reading: reading, frameCount: frameCount), [0..<3, 3..<6])

        XCTAssertTrue(CheckedContextWords.runs(saved: saved,
            windows: [fragment(0..<2), fragment(0..<2), fragment(2..<4), fragment(2..<4), fragment(4..<6), fragment(4..<6)],
            reading: reading, frameCount: frameCount).isEmpty)

        XCTAssertTrue(CheckedContextWords.runs(saved: saved,
            windows: [fragment(0..<4), fragment(0..<4), fragment(0..<4), fragment(3..<6), fragment(3..<6), fragment(3..<6)],
            reading: reading, frameCount: frameCount).isEmpty)
    }

    func testRejectsInvalidTimingWeakConfidenceAndUnprovenReadings() {
        let saved = "gentle morning breeze"
        let expected = fragment(0..<3)
        let valid = reading(saved)
        XCTAssertEqual(runs(saved, windows: expected, reading: valid), [0..<3])
        XCTAssertTrue(runs(saved, windows: 0..<8_500, reading: valid).isEmpty)

        for invalid in [reading(saved, positions: [1, 0, 2]), reading(saved, positions: [0, 1, 1]),
                        reading(saved, confidence: { $0 == 1 ? 0.84 : 0.99 }),
                        reading(saved, confidence: { _ in nil }),
                        reading(saved, language: "fr"), reading(saved, architecture: .small),
                        reading(saved, coverage: .unavailable)] {
            XCTAssertTrue(runs(saved, windows: expected, reading: invalid).isEmpty)
        }

        XCTAssertTrue(CheckedContextWords.runs(saved: saved, windows: Array(repeating: expected, count: 3),
            reading: valid, frameCount: frameCount + 1).isEmpty)
        XCTAssertTrue(runs("gentle gentle breeze", windows: expected, reading: reading("gentle gentle breeze")).isEmpty)
    }

    func testCapsEachRangeAndNumberOfRanges() {
        let long = "gentle morning breeze rustles falling leaves beneath ancient willow branches along quiet silver streams"
        XCTAssertEqual(runs(long, windows: fragment(0..<14), reading: reading(long)), [0..<12])

        let anchors = ["gentle", "morning", "breeze", "rustles", "falling", "leaves", "willow", "branches", "silver"]
        let saved = anchors.map { "light \($0) green" }.joined(separator: " ")
        let windows = anchors.indices.flatMap { index in
            Array(repeating: fragment((index * 3)..<((index + 1) * 3)), count: 3)
        }
        let expected = (0..<8).map { ($0 * 3)..<(($0 + 1) * 3) }
        XCTAssertEqual(CheckedContextWords.runs(saved: saved, windows: windows,
            reading: reading(saved), frameCount: frameCount), expected)
    }

    private func runs(_ saved: String, windows: Range<Int64>, reading: DetailedTranscriptionResult) -> [Range<Int>] {
        CheckedContextWords.runs(saved: saved, windows: Array(repeating: windows, count: saved.split(separator: " ").count),
                                 reading: reading, frameCount: frameCount)
    }

    private func fragment(_ fields: Range<Int>) -> Range<Int64> {
        Int64(fields.lowerBound * 3_200)..<Int64(fields.upperBound * 3_200)
    }

    private func reading(_ text: String, positions: [Int]? = nil, coverage: TranscriptionWordTimingCoverage = .complete,
                         confidence: (Int) -> Double? = { _ in 0.95 }, language: String = "en",
                         architecture: WhisperModelArchitecture = .largeV3Turbo) -> DetailedTranscriptionResult {
        let words = text.split(separator: " ")
        let indices = positions ?? Array(words.indices)
        let timed: [TranscriptionWord] = indices.map { index in
            let start = Double(index * 3_200 + 800) / 16_000
            let end = Double(index * 3_200 + 2_400) / 16_000
            return TranscriptionWord(word: String(words[index]), start: start, end: end, confidence: confidence(index))
        }
        return DetailedTranscriptionResult(text: text, words: timed, language: language,
            duration: Double(frameCount) / 16_000, wordTimingCoverage: coverage, whisperArchitecture: architecture)
    }
}
