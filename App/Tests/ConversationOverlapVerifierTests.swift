import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App

final class ConversationOverlapVerifierTests: XCTestCase {
    func testShortPassageNeedsOneExactOccurrence() {
        XCTAssertTrue(ConversationOverlapVerifier.corroborates(["silver", "lantern"], in: ["a", "silver", "lantern", "glowed"]))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(["silver", "lantern"], in: ["silver", "lamp"]))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(["silver", "lantern"], in: ["silver", "lantern", "silver", "lantern"]))
    }

    func testLongPassageNeedsBothOrderedAgreementAndDistinctiveContiguousWords() {
        let target = words("garden lanterns mark the trail beside tall cedars")
        XCTAssertTrue(ConversationOverlapVerifier.corroborates(target, in: words("garden lanterns mark the trail beside old cedars")))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(target, in: words("garden lanterns mark wide trails beside tall cedars")))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(target, in: words("garden lanterns mark the trail beside tall cedars garden lanterns mark the trail beside tall cedars")))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(words("the and with there here which about then"),
            in: words("the and with there here which about then")))
        let seven = words("bring timber lanterns towards the orchard gate")
        XCTAssertTrue(ConversationOverlapVerifier.corroborates(seven, in: words("bring timber lanterns towards an orchard gate")))
        XCTAssertTrue(ConversationOverlapVerifier.repeats(target, in: words("lanterns mark the trail")))
        XCTAssertFalse(ConversationOverlapVerifier.repeats(target, in: words("then walk home")))
    }

    func testNativeAACChecksDisjointPaddedIntervalsAndVetoesAnExclusiveRepeat() async throws {
        let target = words("silver lantern")
        let candidate = try makeCandidate(target)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = AudioSegmentWriter(storageRoot: root)
        let earlier = tone(330, count: 160_085) + tone(600, count: 80_000)
        let later = tone(600, count: 80_000) + tone(1_100, count: 160_086)
        let savedEarlier = try await writer.writeFullBatch(audioData: earlier, timestamp: Date(timeIntervalSince1970: 1_800_000_000), source: .microphone)
        let savedLater = try await writer.writeFullBatch(audioData: later, timestamp: Date(timeIntervalSince1970: 1_800_000_010), source: .microphone)
        let aacA = try Data(contentsOf: root.appendingPathComponent(savedEarlier.filePath))
        let aacB = try Data(contentsOf: root.appendingPathComponent(savedLater.filePath))
        let pcmA = try ExactAudioDecoder.decode(aac: aacA, expectedFrames: 240_085)
        let pcmB = try ExactAudioDecoder.decode(aac: aacB, expectedFrames: 240_086)
        let inputs = [pcmA.subdata(in: 320_170..<480_170), pcmA.subdata(in: 0..<320_170), pcmB.subdata(in: 160_000..<480_172)]
        let clean = RecognitionFixture(expected: inputs, text: ["silver lantern", "along the road", "near a stone wall"])
        let proof = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate, earlierAAC: aacA, laterAAC: aacB) { pcm in
            try await clean.recognise(pcm)
        }
        XCTAssertEqual(proof?.recognisedSamples, 160_085..<240_085)
        XCTAssertEqual(proof?.checkedEarlierExclusive, 0..<160_085)
        XCTAssertEqual(proof?.checkedLaterExclusive, 240_085..<400_171)
        let repeated = RecognitionFixture(expected: inputs, text: ["silver lantern", "along the road", "another silver lantern"])
        let refused = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate, earlierAAC: aacA, laterAAC: aacB) { pcm in
            try await repeated.recognise(pcm)
        }
        XCTAssertNil(refused)
        XCTAssertThrowsError(try ExactAudioDecoder.decodeRegisteredAAC(aacA, expectedFrames: 240_084))
    }

    func testSharedAudioCannotBeEstablishedBySilenceOrAClick() {
        XCTAssertFalse(ConversationOverlapVerifier.hasVoiceEnergy(Data(repeating: 0, count: 160_000)))
        var impulse = Data(repeating: 0, count: 160_000)
        impulse[1_001] = 0x7e
        XCTAssertFalse(ConversationOverlapVerifier.hasVoiceEnergy(impulse))
        XCTAssertTrue(ConversationOverlapVerifier.hasVoiceEnergy(tone(500, count: 4_800)))
    }

    func testSingleThreadOverlapAdmitsOpportunisticallyAndYieldsToLiveSpeech() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let overlap = try await governor.tryAcquire(.conversationOverlap)
        let permit = try XCTUnwrap(overlap)
        XCTAssertEqual(permit.threadCount, 1)
        let concurrent = try await governor.tryAcquire(.freshTranscription)
        XCTAssertNil(concurrent)
        let live = try await governor.tryAcquire(.livePreview)
        XCTAssertNil(live, "Live speech must wait for native inference to drain")
        XCTAssertTrue(permit.cancellation.isCancelled)
        await governor.release(permit)
        let deferred = try await governor.tryAcquire(.conversationOverlap)
        XCTAssertNil(deferred, "Do not reassess historical audio during a live utterance")
        let preview = try await governor.tryAcquire(.livePreview)
        await governor.release(try XCTUnwrap(preview))
        await governor.close()
    }

    private func words(_ text: String) -> [String] { ConversationOverlapCandidate.normalisedWords(text) }

    private func makeCandidate(_ words: [String]) throws -> ConversationOverlapCandidate {
        let generation = UUID(), continuity = UUID(), origin = Date(timeIntervalSince1970: 1_800_000_000)
        let a = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: 0,
            sampleCount: 240_085, sampleRate: 16_000, approximateOrigin: origin)
        let b = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: 160_085,
            sampleCount: 240_086, sampleRate: 16_000, approximateOrigin: origin)
        let digest = ConversationOverlapCandidate.textSHA256(words.joined(separator: " "))
        return try XCTUnwrap(.init(storeID: UUID(), source: .microphone, earlierRowID: 1, laterRowID: 2,
            earlierFile: a, laterFile: b, earlierTextSHA256: digest, laterTextSHA256: digest,
            samples: 160_085..<240_085, words: words, earlierWords: 0..<words.count, laterWords: 0..<words.count))
    }

    private func tone(_ frequency: Double, count: Int) -> Data {
        let scale = 2 * Double.pi * frequency / 16_000
        return (0..<count).map { Int16(8_000 * sin(Double($0) * scale)) }.withUnsafeBytes { Data($0) }
    }

    private actor RecognitionFixture {
        private let expected: [Data]
        private let text: [String]
        private var index = 0

        init(expected: [Data], text: [String]) { self.expected = expected; self.text = text }

        func recognise(_ pcm: Data) throws -> ConversationSegmentRecognition {
            let next = index
            index += 1
            XCTAssertEqual(pcm.count, expected[next].count)
            XCTAssertTrue(pcm == expected[next], "Recognition must receive the exact priming-adjusted split only")
            return .init(text: text[next], hasConfidentSpeech: true)
        }
    }
}
