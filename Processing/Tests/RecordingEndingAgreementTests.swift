import Database
import Foundation
import Shared
import XCTest
@testable import Processing

final class RecordingEndingAgreementTests: XCTestCase {
    func testAACNeedsBothRegisteredOriginalsAndBothReviewedDecodes() throws {
        for fault in ["none", "wrongSample", "speechAfterOverlap", "oneOriginal", "wrongPrivacy",
                      "rawRow", "truncated", "manifest", "expired", "restart", "flat"] {
            let fixture = try Fixture(aac: true)
            var shared = Data(repeating: 4, count: 160_000)
            if fault != "flat" {
                for index in stride(from: 1, to: 8_000, by: 4) { shared[index] = 0 }
            }
            let full = Data(count: 320_000) + shared
            var tail = shared + Data(count: 32_000)
            if fault == "wrongSample" { tail[4_000] ^= 1 }
            if fault == "speechAfterOverlap" { tail[191_999] = 1 }
            if fault == "truncated" { tail.removeLast() }
            for input in [fixture.earlierMedia, fixture.laterMedia] {
                let later = input.rowID == fixture.laterMedia.rowID
                if later && fault == "oneOriginal" { continue }
                var media = input.manifest
                if later && fault == "manifest" {
                    media = AudioMediaManifest(nativeStoreID: media.nativeStoreID, source: media.source,
                        relativePath: media.relativePath, sha256: media.sha256, frameCount: media.frameCount,
                        sourceRanges: media.sourceRanges)
                }
                let proof = try XCTUnwrap(NativeFirstPassBatch(
                    rawBatchID: later && fault == "rawRow" ? fixture.later.id : input.rowID,
                    relativePath: media.relativePath, encodedSHA256: media.sha256, frameCount: media.frameCount,
                    source: media.source, sampleRate: media.sampleRate, channels: 1,
                    ranges: media.sourceRanges, mappingIncomplete: false))
                fixture.agreement.rememberOriginal(proof, manifest: media, pcm: later ? tail : full,
                    fence: later && fault == "wrongPrivacy" ? NativeMutationFence() : fixture.privacy)
            }
            if fault == "expired" { fixture.clock.advance(seconds: 901) }
            if fault == "restart" { fixture.agreement.clear() }
            let decodedEarlier = Data(repeating: 4, count: 480_000)
            let decodedLater = Data(repeating: 5, count: 160_000) + Data(count: 32_000)
            fixture.rememberEarlier()
            fixture.rememberLater(override: decodedLater)
            if fault != "none" {
                XCTAssertTrue(fixture.pairs().isEmpty, fault)
                continue
            }
            let pair = try fixture.onlyPair()
            XCTAssertTrue(pair.matchesDecodes(decodedEarlier, decodedLater))
            XCTAssertFalse(pair.matchesDecodes(full, decodedLater))
            XCTAssertFalse(pair.matchesDecodes(decodedEarlier, tail))
            fixture.privacy.invalidate()
            XCTAssertFalse(pair.matchesDecodes(decodedEarlier, decodedLater))
        }
    }

    func testTimedFullReadingCorroboratesDifferentDecimalSpellingInTheSavedEnding() throws {
        let fixture = try Fixture()
        fixture.rememberEarlier()
        fixture.rememberLater()

        let pair = try fixture.onlyPair()
        XCTAssertEqual(pair.earlierMedia, fixture.earlierMedia.manifest)
        XCTAssertEqual(pair.laterMedia, fixture.laterMedia.manifest)
        XCTAssertEqual(pair.candidate.earlierRowID, fixture.earlier.id)
        XCTAssertEqual(pair.candidate.laterRowID, fixture.later.id)
        XCTAssertEqual(pair.candidate.source, .microphone)
        XCTAssertEqual(pair.candidate.verificationWindow, 160_000..<240_000)
        XCTAssertEqual(pair.candidate.earlierWords, 4..<10)
        XCTAssertEqual(pair.candidate.laterWords, 0..<9)
        XCTAssertEqual(pair.candidate.words, ["crowd", "2.5", "million", "people", "have", "died"])
        XCTAssertTrue(pair.candidate.matchesShortReading(fixture.earlier.text, earlier: true))
        XCTAssertTrue(pair.candidate.matchesShortReading(fixture.later.text, earlier: false))
        XCTAssertTrue(pair.isCurrent())
    }

    func testEarlierReadingNeedsCompleteMatchingTimingsWhollyInsideTheSharedEnding() throws {
        let cases: [(String, (TranscriptionWord) -> TranscriptionWord)] = [
            ("The opening word straddles the boundary", {
                .init(word: $0.word, start: 9.95, end: 10.2, confidence: $0.confidence)
            }),
            ("An interval overlaps the preceding word", {
                .init(word: $0.word, start: 8.35, end: 10.4, confidence: $0.confidence)
            }),
            ("The fitted word differs from the complete reading", {
                .init(word: "cloud.", start: $0.start, end: $0.end, confidence: $0.confidence)
            })
        ]
        for (reason, modify) in cases {
            let fixture = try Fixture()
            fixture.rememberEarlier(Fixture.earlierRead { $0.word == "crowd." ? modify($0) : $0 })
            fixture.rememberLater()
            XCTAssertTrue(fixture.pairs().isEmpty, reason)
        }

        let fixture = try Fixture()
        fixture.rememberEarlier(Fixture.earlierRead(coverage: .partial))
        fixture.rememberLater()
        XCTAssertTrue(fixture.pairs().isEmpty)
    }

    func testEarlierEndingNeedsConfidenceForEveryWord() throws {
        let unreliableScores: [Double?] = [nil, 0.74, .nan]
        for confidence in unreliableScores {
            let fixture = try Fixture()
            fixture.rememberEarlier(Fixture.earlierRead {
                guard $0.word == "half" else { return $0 }
                return .init(word: $0.word, start: $0.start, end: $0.end, confidence: confidence)
            })
            fixture.rememberLater()
            XCTAssertTrue(fixture.pairs().isEmpty, "A word inside the shared ending lacks reliable confidence")
        }
    }

    func testEarlierIndependentReadingMustMatchAndLocateTheEndingUnambiguously() throws {
        for earlierReading in [
            "We expect a big crowd. Three and a half million people have died.",
            "We expect a big crowd. Two and a half million people have lived.",
            "We people a big crowd. Two and a half million people have died."
        ] {
            let fixture = try Fixture()
            fixture.rememberEarlier(Fixture.earlierRead(text: earlierReading))
            fixture.rememberLater()
            XCTAssertTrue(fixture.pairs().isEmpty, earlierReading)
        }
    }

    func testSharedOffsetsAreInsufficientWhenTheRecordingOriginChanges() throws {
        let fixture = try Fixture(laterOriginOffset: 1)
        fixture.rememberEarlier()
        fixture.rememberLater()
        XCTAssertTrue(fixture.pairs().isEmpty)
    }

    func testEqualBoundariesOnIndependentTracksOrContinuitiesEachFindTheirOwnPair() throws {
        for (source, continuity) in [(AudioSource.system, nil as UUID?), (.microphone, UUID())] {
            let first = try Fixture()
            let second = try Fixture(sharing: first, source: source, continuityID: continuity)
            first.rememberEarlier()
            first.rememberLater()
            second.rememberEarlier()
            second.rememberLater()

            let anchors = first.anchors.merging(second.anchors) { first, _ in first }
            let pairs = first.pairs(rows: [first.later, second.earlier, second.later, first.earlier], anchors: anchors)
            XCTAssertEqual(pairs.map(\.candidate.earlierRowID), [first.earlier.id, second.earlier.id])
            XCTAssertEqual(pairs.map(\.candidate.laterRowID), [first.later.id, second.later.id])
            XCTAssertEqual(pairs.map(\.candidate.source), [.microphone, source])
            XCTAssertTrue(first.pairs(rows: [first.later, second.earlier], anchors: anchors).isEmpty)
        }
    }

    func testDuplicateEarlierOrLaterReceiptsOnTheSameClockAreAmbiguous() throws {
        let first = try Fixture()
        let second = try Fixture(sharing: first)
        first.rememberEarlier()
        first.rememberLater()
        second.rememberEarlier()
        second.rememberLater()

        let anchors = first.anchors.merging(second.anchors) { first, _ in first }
        XCTAssertTrue(first.pairs(rows: [first.later, first.earlier, second.earlier], anchors: anchors).isEmpty)
        XCTAssertTrue(first.pairs(rows: [first.later, second.later, first.earlier], anchors: anchors).isEmpty)
    }

    func testMismatchedSharedAudioOrAnyNewSoundNeedsTheOrdinaryComparison() throws {
        for offset in [0, 159_999, 160_000, 191_999] {
            let fixture = try Fixture()
            fixture.rememberEarlier()
            var pcm = Data(repeating: 4, count: 160_000) + Data(count: 32_000)
            pcm[offset] = 1
            fixture.rememberLater(override: pcm)
            XCTAssertTrue(fixture.pairs().isEmpty)
        }
    }

    func testUnavailableOrSilentOlderResultCannotCorroborateTheLaterWords() throws {
        let fixture = try Fixture()
        fixture.rememberLater()
        XCTAssertTrue(fixture.pairs().isEmpty, "The earlier recording has no retained recognition result")

        fixture.rememberEarlier(.init(text: Fixture.earlierReading, words: [], language: "en", duration: 15,
            wordTimingCoverage: .unavailable, whisperArchitecture: .small, hasUnpromptedSmallSpeech: true))
        XCTAssertTrue(fixture.pairs().isEmpty, "Whole-file wording alone does not locate the ending")

        fixture.rememberEarlier(.init(text: "", words: [], language: "en", duration: 15,
            wordTimingCoverage: .unavailable, whisperArchitecture: .small, hasUnpromptedSmallSpeech: false))
        XCTAssertTrue(fixture.pairs().isEmpty, "A blank read cannot corroborate saved words")
    }

    func testFirstExpiringReceiptInvalidatesAnExistingPairAndPreventsRediscovery() throws {
        let fixture = try Fixture()
        fixture.rememberEarlier()
        fixture.clock.advance(seconds: 30)
        fixture.rememberLater()
        let pair = try fixture.onlyPair()

        fixture.clock.advance(seconds: 869)
        XCTAssertTrue(pair.isCurrent())
        XCTAssertEqual(fixture.pairs().count, 1)

        fixture.clock.advance(seconds: 1)
        XCTAssertFalse(pair.isCurrent())
        XCTAssertTrue(fixture.pairs().isEmpty)
    }

    func testChangedSavedWordsCannotReuseEitherReceipt() throws {
        let fixture = try Fixture()
        fixture.rememberEarlier()
        fixture.rememberLater()
        _ = try fixture.onlyPair()

        let editedEarlier = Fixture.row(id: fixture.earlier.id, text: "We expect a big crowd. 3.5 million people have died.",
            media: fixture.earlierMedia.manifest, isExcerpt: true)
        XCTAssertTrue(fixture.pairs(rows: [fixture.later, editedEarlier]).isEmpty)

        let editedLater = Fixture.row(id: fixture.later.id, text: "crowd. Two and a half million people have lived.",
            media: fixture.laterMedia.manifest, isExcerpt: false)
        XCTAssertTrue(fixture.pairs(rows: [editedLater, fixture.earlier]).isEmpty)
    }

    func testEarlierExcerptMustKeepTheExactGrant() throws {
        let fixture = try Fixture()
        fixture.rememberEarlier()
        fixture.rememberLater()
        _ = try fixture.onlyPair()

        let replacement = ConversationExcerptGrant(lane: NativeMutationFence(), output: fixture.privacy,
                                                   feature: fixture.excerptFeature)
        for grant in [nil, replacement] {
            var anchors = fixture.anchors
            anchors[fixture.earlier.id] = try Fixture.excerptAnchor(media: fixture.earlierMedia.manifest, grant: grant)
            XCTAssertTrue(fixture.pairs(anchors: anchors).isEmpty)
        }
    }

    func testRevokingAnyGrantInvalidatesAnExistingPairAndPreventsRediscovery() throws {
        let grants: [KeyPath<Fixture, NativeMutationFence>] = [\.reviewAuthority, \.privacy, \.excerptLane, \.excerptFeature]
        for grant in grants {
            let fixture = try Fixture()
            fixture.rememberEarlier()
            fixture.rememberLater()
            let pair = try fixture.onlyPair()

            fixture[keyPath: grant].invalidate()
            XCTAssertFalse(pair.isCurrent())
            XCTAssertTrue(fixture.pairs().isEmpty)
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var now = ContinuousClock.now

        func read() -> ContinuousClock.Instant { lock.withLock { now } }

        func advance(seconds: Int) {
            lock.withLock { now = now.advanced(by: .seconds(seconds)) }
        }
    }

    private struct Fixture {
        static let earlierReading = "We expect a big crowd. Two and a half million people have died."
        static let laterReading = "crowd. Two and a half million people have died."
        static let savedOpening = "We expect a big crowd."
        static let savedEnding = "2.5 million people have died."

        let clock: Clock
        let agreement: RecordingEndingAgreement
        let privacy: NativeMutationFence
        let reviewAuthority = NativeMutationFence()
        let excerptLane = NativeMutationFence()
        let excerptFeature = NativeMutationFence()
        let excerptGrant: ConversationExcerptGrant
        let earlierMedia: UntranscribedBatch.VerifiedMedia
        let laterMedia: UntranscribedBatch.VerifiedMedia
        let earlier: AudioTranscription
        let later: AudioTranscription
        let anchors: [Int64: ConversationAudioAnchor]

        init(laterOriginOffset: TimeInterval = 0, sharing other: Fixture? = nil,
             source: AudioSource = .microphone, continuityID: UUID? = nil, aac: Bool = false) throws {
            let clock = other?.clock ?? Clock()
            self.clock = clock
            agreement = other?.agreement ?? RecordingEndingAgreement(now: { clock.read() })
            privacy = other?.privacy ?? NativeMutationFence()
            let origin = Date(timeIntervalSince1970: 1_800_000_000)
            let otherManifest = other?.earlierMedia.manifest
            let otherIdentity = otherManifest?.sourceRanges.first?.source
            let store = otherManifest?.nativeStoreID ?? UUID()
            let generation = otherIdentity?.recordingGeneration ?? UUID()
            let continuity = continuityID ?? otherIdentity?.continuityID ?? UUID()
            let rowOffset: Int64 = other == nil ? 0 : 10
            let first = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: origin)
            let second = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                startSample: 160_000, sampleCount: 96_000, sampleRate: 16_000,
                approximateOrigin: origin.addingTimeInterval(laterOriginOffset))
            func path(_ name: String) -> String {
                if aac { return "audio/\(name)-\(rowOffset).m4a" }
                return "audio/2026/12/31/batch_123_\(source.rawValue)_\(UUID().uuidString.lowercased())_recovery.wav"
            }
            let firstManifest = AudioMediaManifest(nativeStoreID: store, source: source,
                relativePath: path("first"), sha256: String(repeating: "a", count: 64), frameCount: first.sampleCount,
                sourceRanges: [.init(source: first, batchStartSample: 0)])
            let secondManifest = AudioMediaManifest(nativeStoreID: store, source: source,
                relativePath: path("closing"), sha256: String(repeating: "b", count: 64), frameCount: second.sampleCount,
                sourceRanges: [.init(source: second, batchStartSample: 0)])
            earlierMedia = .init(rowID: 11 + rowOffset, manifest: firstManifest, privacyFence: privacy, isCurrent: { true })
            laterMedia = .init(rowID: 12 + rowOffset, manifest: secondManifest, privacyFence: privacy, isCurrent: { true })

            earlier = Self.row(id: 11 + rowOffset, text: Self.savedOpening + " " + Self.savedEnding,
                media: firstManifest, isExcerpt: true)
            later = Self.row(id: 13 + rowOffset, text: Self.laterReading, media: secondManifest, isExcerpt: false)
            excerptGrant = ConversationExcerptGrant(lane: excerptLane, output: privacy, feature: excerptFeature)
            anchors = [
                earlier.id: try Self.excerptAnchor(media: firstManifest, grant: excerptGrant),
                later.id: try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: source, identity: second,
                    samples: 160_000..<256_000, recognisedRanges: [], sentencePosition: .only))
            ]
        }

        static func excerptAnchor(media: AudioMediaManifest, grant: ConversationExcerptGrant?) throws -> ConversationAudioAnchor {
            try XCTUnwrap(ConversationAudioAnchor(storeID: media.nativeStoreID, source: media.source,
                identity: media.sourceRanges[0].source, samples: 0..<240_000,
                recognisedRanges: [0..<168_000, 168_000..<240_000], requiresExactPreviewRange: true,
                excerptGrant: grant, recognisedUTF8Lengths: [savedOpening.utf8.count, savedEnding.utf8.count]))
        }

        static func row(id: Int64, text: String, media: AudioMediaManifest, isExcerpt: Bool) -> AudioTranscription {
            let identity = media.sourceRanges[0].source
            let start = identity.approximateOrigin.addingTimeInterval(Double(identity.startSample) / 16_000)
            let end = start.addingTimeInterval(Double(identity.sampleCount) / 16_000)
            return AudioTranscription(id: id, sessionID: nil, text: text, startTime: start, endTime: end,
                source: media.source, confidence: nil, createdAt: end, audioPath: media.relativePath,
                batchAudioPath: isExcerpt ? nil : media.relativePath,
                transcriptStatus: isExcerpt ? "needs_review" : "transcribed", detectedLanguage: isExcerpt ? nil : "en",
                qualityFlags: isExcerpt ? AudioPreparationMetadata.reviewedWindowedExcerpt : nil)
        }

        static func earlierRead(text: String = Fixture.earlierReading, coverage: TranscriptionWordTimingCoverage = .complete,
                                modifyWord: (TranscriptionWord) -> TranscriptionWord = { $0 }) -> DetailedTranscriptionResult {
            let words = text.split(separator: " ").enumerated().map { index, word in
                let start = index < 4 ? 7 + Double(index) * 0.5 : 10.25 + Double(index - 4) * 0.5
                return modifyWord(.init(word: String(word), start: start, end: start + 0.25, confidence: 0.96))
            }
            return .init(text: text, words: words, language: "en", duration: 15, wordTimingCoverage: coverage,
                         whisperArchitecture: .small, hasUnpromptedSmallSpeech: true)
        }

        func rememberEarlier(_ read: DetailedTranscriptionResult = Fixture.earlierRead()) {
            agreement.remember(read, pcm: Data(repeating: 4, count: 480_000), rowID: earlier.id,
                               saved: earlier.text, media: earlierMedia,
                               authority: reviewAuthority, excerptGrant: excerptGrant)
        }

        func rememberLater(override: Data? = nil) {
            let read = DetailedTranscriptionResult(text: Self.laterReading, words: [], language: "en", duration: 6,
                wordTimingCoverage: .unavailable, whisperArchitecture: .small, hasUnpromptedSmallSpeech: true)
            let laterPCM = override ?? (Data(repeating: 4, count: 160_000) + Data(count: 32_000))
            agreement.remember(read, pcm: laterPCM, rowID: later.id, saved: later.text, media: laterMedia, authority: nil)
        }

        func pairs(rows: [AudioTranscription]? = nil, anchors: [Int64: ConversationAudioAnchor]? = nil)
            -> [RecordingEndingAgreement.Pair] {
            agreement.pairs(rows: rows ?? [later, earlier], anchors: anchors ?? self.anchors, fence: privacy)
        }

        func onlyPair(file: StaticString = #filePath, line: UInt = #line) throws -> RecordingEndingAgreement.Pair {
            let pairs = pairs()
            XCTAssertEqual(pairs.count, 1, file: file, line: line)
            return try XCTUnwrap(pairs.first, file: file, line: line)
        }
    }
}
