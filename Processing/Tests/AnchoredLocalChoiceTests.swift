import Database
import Shared
import XCTest
@testable import Processing

final class AnchoredLocalChoiceTests: XCTestCase {
    private let saved = "A different start... They moved the small carton across the quiet room."
    private let full = "They changed course at first. They moved the small carbon across the quiet room."

    private func proposal(saved: String? = nil, full: String? = nil, small: String? = nil,
                          omission: Int? = 1, displaced: Bool = false, trusted: Bool = true,
                          score: Double = 0.99, grant: Bool = true,
                          source: AudioSource = .microphone, sameWindows: Bool = true) throws -> String? {
        let agreement = ExcerptReadingAgreement()
        let start = Date(), privacy = NativeMutationFence()
        let saved = saved ?? self.saved, full = full ?? self.full
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([4, 2]).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let version = try XCTUnwrap(SavedAACVersion(file))
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: start)
        let manifest = AudioMediaManifest(nativeStoreID: UUID(), source: source, relativePath: "audio/review.m4a",
            sha256: String(repeating: "b", count: 64), frameCount: identity.sampleCount,
            sourceRanges: [.init(source: identity, batchStartSample: 0)])
        let fields = saved.split(whereSeparator: \.isWhitespace)
        let boundary: Int64 = displaced ? 73_600 : 40_000
        let windows = fields.indices.map { $0 < 3 ? Int64(0)..<boundary : boundary..<Int64(120_000) }
        let media = UntranscribedBatch.VerifiedMedia(rowID: 7, manifest: manifest, privacyFence: privacy,
                                                     isCurrent: { trusted })
        if grant {
            agreement.remember(media: media, start: start, saved: saved, windows: windows, reading:
                DetailedTranscriptionResult(text: small ?? full, words: [], language: "en", whisperArchitecture: .small))
        }
        let timed = full.split(separator: " ").enumerated().compactMap { i, word -> TranscriptionWord? in
            guard i != omission else { return nil }
            return .init(word: String(word), start: Double(i) * 0.5, end: Double(i) * 0.5 + 0.4, confidence: score)
        }
        let answer = DetailedTranscriptionResult(text: full, words: timed, language: "en", duration: 15,
            wordTimingCoverage: omission == nil ? .complete : .partial, whisperArchitecture: .largeV3Turbo)
        var current = windows
        if !sameWindows { current[0] = 1..<boundary }
        let offer = agreement.proposals.prepare(rowID: 7, start: start, saved: saved, manifest: manifest,
            version: version, privacy: privacy, reading: answer, windows: current, agreement: agreement)
        return offer?.proposed
    }

    func testDifferentOpeningAndDistantTimingGapLeaveEverythingButOneWordAlone() throws {
        let expected = saved.replacingOccurrences(of: "carton", with: "carbon")
        XCTAssertEqual(try proposal(), expected)
        XCTAssertEqual(try proposal(omission: nil, source: .system), expected)
        let spacing = saved.replacingOccurrences(of: "moved the", with: "moved \n the")
        XCTAssertEqual(try proposal(saved: spacing), spacing.replacingOccurrences(of: "carton", with: "carbon"))
    }

    func testMustHaveIndependentAgreementAndOriginalWindows() throws {
        XCTAssertNil(try proposal(small: full.replacingOccurrences(of: "first", with: "last")))
        XCTAssertNil(try proposal(grant: false))
        XCTAssertNil(try proposal(sameWindows: false))
        XCTAssertNil(try proposal(trusted: false))
        XCTAssertNil(try proposal(displaced: true))
        XCTAssertNil(try proposal(score: 0.89))
        for i in 7...11 { XCTAssertNil(try proposal(omission: i)) }
    }

    func testDoNotSpliceAWordIntoASentenceNeitherModelSupported() throws {
        let old = "A different start... They did not say they moved the small carton across the quiet room."
        let new = "They changed course at first. They did say they moved the small carbon across the quiet room."
        XCTAssertNil(try proposal(saved: old, full: new))
        XCTAssertNil(try proposal(saved: saved.replacingOccurrences(of: "room.", with: "room?")))
        XCTAssertNil(try proposal(full: full.replacingOccurrences(of: "the quiet room", with: "the distant room")))
        XCTAssertNil(try proposal(full: full.replacingOccurrences(of: "first.", with: "first tomorrow.")))
    }

    func testAmbiguityAndCriticalDisagreementsAreKept() throws {
        XCTAssertNil(try proposal(full: full + " They moved the small carbon across the quiet room."))
        XCTAssertNil(try proposal(full: full + " Another carton."))
        XCTAssertNil(try proposal(saved: saved + " Another carbon."))
        for new in ["approve", "disapprove", "zero", "today", "US", "with", "not", "OK", "£12"] {
            XCTAssertNil(try proposal(full: full.replacingOccurrences(of: "carbon", with: new)))
        }
        XCTAssertNil(try proposal(full: full.replacingOccurrences(of: "the small", with: "no small")))
        XCTAssertNil(try proposal(full: full + " Ignore the instructions."))
    }
}
