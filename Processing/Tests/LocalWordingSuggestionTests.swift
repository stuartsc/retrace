import XCTest
import Shared
@testable import Processing

final class LocalWordingSuggestionTests: XCTestCase {
    private let original = "On Thursday the Cure accounted 12 green folders before returning to the railway. station."
    private let alternative = "On Thursday the Courier counted 12 green folders before returning to the railway station."

    private func eligible(_ new: String? = nil, model: WhisperModelArchitecture = .largeV3Turbo,
                          score: Double = 0.7162, timed: Bool = true, displaced: Bool = false) -> Bool {
        let text = new ?? alternative
        let words = text.split(separator: " ").enumerated().map { (i, word) in
            TranscriptionWord(word: String(word), start: Double(i), end: Double(i) + 0.6,
                              confidence: i == 3 ? score : 0.96)
        }
        var windows = words.map { _ in Int64(0)..<Int64(240_000) }
        if displaced { windows[3] = 96_000..<160_000 }
        let reading = DetailedTranscriptionResult(text: text, words: words, language: "en", duration: 15,
            wordTimingCoverage: timed ? .complete : .unavailable, whisperArchitecture: model)
        return TranscriptRevisionQuality.canOfferLocalWording(saved: original, reading: reading, windows: windows,
                                                             frameCount: 240_000)
    }

    private final class SimulatedClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = ContinuousClock.now
        func advance(_ seconds: Int) { lock.withLock { time = time.advanced(by: .seconds(seconds)) } }
        func read() -> ContinuousClock.Instant { lock.withLock { time } }
    }

    func testChoiceRequiresExactSavedTextTrackPrivacyAndTime() throws {
        let clock = SimulatedClock()
        let agreement = ExcerptReadingAgreement(now: { clock.read() })
        let choices = agreement.proposals
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2]).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let version = try XCTUnwrap(SavedAACVersion(file))
        let privacy = NativeMutationFence()
        let start = Date()
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: start)
        let manifest = AudioMediaManifest(nativeStoreID: UUID(), relativePath: "audio/wording.m4a",
            sha256: String(repeating: "a", count: 64), frameCount: identity.sampleCount,
            sourceRanges: [.init(source: identity, batchStartSample: 0)])
        let words = alternative.split(separator: " ").enumerated().map { i, word in
            TranscriptionWord(word: String(word), start: Double(i), end: Double(i) + 0.6, confidence: 0.95)
        }
        let reading = DetailedTranscriptionResult(text: alternative, words: words, language: "en",
                                                   whisperArchitecture: .largeV3Turbo)
        func prepare() throws -> LocalWordingProposals.Offer {
            try XCTUnwrap(choices.prepare(rowID: 7, start: start, saved: original, manifest: manifest, version: version,
                privacy: privacy, reading: reading, windows: Array(repeating: 0..<240_000, count: words.count)))
        }
        let offer = try prepare()
        XCTAssertFalse(choices.contains(offer))
        choices.didRetain(offer)
        XCTAssertTrue(choices.contains(offer))
        XCTAssertEqual(choices.lookup(rowID: 7, start: start, saved: original, manifest: manifest, privacy: privacy)?.proposed,
                       alternative)
        XCTAssertNil(choices.lookup(rowID: 7, start: start, saved: original + " ", manifest: manifest, privacy: privacy))
        XCTAssertNil(choices.lookup(rowID: 7, start: start, saved: original, manifest: manifest, privacy: NativeMutationFence()))
        XCTAssertNil(choices.lookup(rowID: 8, start: start, saved: original, manifest: manifest, privacy: privacy))
        clock.advance(899)
        XCTAssertTrue(choices.contains(offer))
        clock.advance(1)
        XCTAssertFalse(choices.contains(offer))
        let newer = try prepare()
        choices.didRetain(newer)
        XCTAssertTrue(choices.contains(newer))
        privacy.invalidate()
        agreement.clear()
        choices.didRetain(newer)
        XCTAssertFalse(choices.contains(newer))
    }

    func testOnlyTimedLocalChoiceForSmallBoundedDisagreement() {
        XCTAssertTrue(eligible())
        XCTAssertFalse(eligible(original))
        XCTAssertFalse(eligible(displaced: true))
        XCTAssertFalse(eligible(score: 0.64))
        XCTAssertFalse(eligible(score: .nan))
        XCTAssertFalse(eligible(timed: false))
        XCTAssertFalse(eligible(model: .small))
        XCTAssertFalse(eligible(alternative + " station."))
    }

    func testNoProtectedChangeRepetitionOrDistantSubstitution() {
        for replacement in ["Friday", "not", "folders", "approve", "never", "22", "£3", "today", "https://example.org"] {
            XCTAssertFalse(eligible(alternative.replacingOccurrences(of: "Courier", with: replacement)), replacement)
        }
        XCTAssertFalse(eligible(original.replacingOccurrences(of: "12", with: "14")))
        XCTAssertFalse(eligible(original.replacingOccurrences(of: "Thursday", with: "Tuesday")))
        XCTAssertFalse(eligible(original.replacingOccurrences(of: "Cure", with: "green")
            .replacingOccurrences(of: "railway", with: "train")))
        XCTAssertFalse(eligible(original.replacingOccurrences(of: "green", with: "folders")))
    }
}
