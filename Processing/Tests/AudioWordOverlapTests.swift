import Foundation
import Shared
import XCTest
@testable import Processing

final class AudioWordOverlapTests: XCTestCase {
    func testOnePreviousWordCannotEraseDeliberateRepetition() {
        let generation = UUID(), clock = UUID()
        func span(_ start: Int64, _ continuity: UUID) -> LiveAudioSampleIdentity {
            .init(recordingGeneration: generation, continuityID: continuity, startSample: start, sampleCount: 240000,
                  sampleRate: 16000, approximateOrigin: Date(timeIntervalSince1970: 0))
        }
        func word(_ token: String, _ start: Double) -> TranscriptionWord { .init(word: token, start: start, end: start+0.15) }
        let previous = AudioWordOverlap(identity: span(0, clock), words: [word("Yes.", 10.22), word("approve", 10.58)])
        let current = [word("yes", 0.02), word("yes", 0.22), word("approve", 0.58), word("it", 6.1)]
        let pcm = Data(repeating: 0, count: 480000)
        let saved = previous.removingPreviouslySaved(current, identity: span(160000, clock), pcm: pcm)
        XCTAssertEqual(saved.map(\.word), ["yes", "it"])
        XCTAssertEqual(saved.first?.start, 0.02)
        for next in [span(160000, UUID()), span(160001, clock), span(0, clock)] {
            XCTAssertEqual(previous.removingPreviouslySaved(current, identity: next, pcm: pcm).count, current.count)
        }
    }

    func testChoosesQuietestWordGapAndKeepsContinuousSpeech() {
        let samples = (0..<80000).map { index -> Int16 in (39200..<39840).contains(index) ? 0 : 1000 }
        let pcm = samples.withUnsafeBytes { Data($0) }
        XCTAssertEqual(AudioWordOverlap.midpointPause(pcm, rate: 16000, prior: [], offset: 10, incoming: []) ?? -1,
                       2.47, accuracy: 0.02)
        let continuous = TranscriptionWord(word: "continuous", start: 0, end: 5)
        XCTAssertNil(AudioWordOverlap.midpointPause(pcm, rate: 16000, prior: [], offset: 10, incoming: [continuous]))
    }
}
