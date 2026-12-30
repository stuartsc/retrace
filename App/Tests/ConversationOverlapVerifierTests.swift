import Database
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App

final class ConversationOverlapVerifierTests: XCTestCase {
    func testRevisedRawRecordingsRequireTheCurrentRowAndUnchangedWords() throws {
        let candidate = try makeCandidate(["silver", "lantern"])
        let time = candidate.earlierFile.approximateOrigin
        let aac = "audio/batch_1800000000000_microphone_A3_11111111.m4a"
        func checked(_ pass: Int, id: Int64 = 1, text: String = "silver lantern",
                     variant: String = "raw", batch: String? = nil, status: String = "transcribed",
                     excerpt: Bool = false, session: String? = nil, path: String? = nil) -> String? {
            let path = path ?? aac
            let row = AudioTranscription(id: id, sessionID: session, text: text, startTime: time,
                endTime: time + 15, source: .microphone, confidence: nil, createdAt: time,
                audioPath: path, batchAudioPath: excerpt ? nil : (batch ?? path), transcriptStatus: status,
                audioVariant: variant, qualityFlags: excerpt ? AudioPreparationMetadata.windowedExcerpt : nil,
                transcriptionPass: pass)
            return ConversationOverlapVerifier.recordingPath(row, candidate: candidate, earlier: true)
        }
        XCTAssertEqual(checked(1), aac)
        XCTAssertEqual(checked(2), aac)
        XCTAssertEqual(checked(3, status: "needs_review"), aac)
        XCTAssertEqual(checked(1, status: "pending", excerpt: true), aac)
        let recovery = "audio/2027/01/15/batch_1800000000000_microphone_12345678-1234-1234-1234-123456789abc_recovery.wav"
        XCTAssertEqual(checked(2, path: recovery), recovery)
        XCTAssertNil(checked(2, path: "audio/batch_1800000000000_microphone_A3_11111111.wav"))
        XCTAssertNil(checked(1, id: 2))
        XCTAssertNil(checked(2, id: 3))
        XCTAssertNil(checked(2, text: "silver lanterns"))
        XCTAssertNil(checked(2, batch: "audio/different.m4a"))
        XCTAssertNil(checked(3, status: "pending", excerpt: true))
        XCTAssertNil(checked(3, variant: "enhanced"))
        XCTAssertNil(checked(2, session: "authored"))
        XCTAssertNil(checked(4))
    }

    func testPositiveVerdictRebindsOnlyToTheSameAcousticEvidence() throws {
        let original = try makeCandidate(["silver", "lantern"])
        let replacement = try makeCandidate(original.words, replacing: original, rowIDs: (71, 72))
        let fence = NativeMutationFence()
        let proof = try XCTUnwrap(ConversationOverlapProof(candidate: original, recognisedSamples: original.samples,
            checkedEarlierExclusive: original.earlierExclusive, checkedLaterExclusive: original.laterExclusive))
        let verdict = ConversationOverlapVerifier.Verdict(candidate: original, evidence: evidence(original),
            proof: proof, fence: fence)
        let current = evidence(replacement, pass: 2)
        let reused = try verdict.reuse(for: replacement, evidence: current, fence: fence)?.proof
        XCTAssertEqual(reused?.candidate, replacement)
        XCTAssertEqual(reused?.recognisedSamples, proof.recognisedSamples)
        XCTAssertEqual(reused?.checkedEarlierExclusive, proof.checkedEarlierExclusive)
        XCTAssertEqual(reused?.checkedLaterExclusive, proof.checkedLaterExclusive)

        XCTAssertNil(try verdict.reuse(for: replacement, evidence: evidence(replacement, language: "es"), fence: fence))
        XCTAssertNil(try verdict.reuse(for: replacement, evidence: evidence(replacement, language: nil), fence: fence))
        XCTAssertNil(try verdict.reuse(for: replacement, evidence: evidence(replacement, alternateFile: true), fence: fence))
        XCTAssertNil(try verdict.reuse(for: replacement, evidence: evidence(replacement, alternateArchive: true), fence: fence))
        XCTAssertNil(try verdict.reuse(for: replacement, evidence: evidence(replacement, alternatePrivacyClock: true), fence: fence))
        XCTAssertNil(try verdict.reuse(for: replacement, evidence: evidence(replacement, startOffset: 0.125), fence: fence))
        XCTAssertNil(try verdict.reuse(for: replacement, evidence: current, fence: NativeMutationFence()))

        let changedSource = try makeCandidate(original.words, replacing: original, source: .system)
        let changedClock = try makeCandidate(original.words, replacing: original, originOffset: 0.125)
        let changedSamples = try makeCandidate(original.words, replacing: original, sampleOffset: 16)
        let changedWords = try makeCandidate(["silver", "lamp"], replacing: original)
        for changed in [changedSource, changedClock, changedSamples, changedWords] {
            XCTAssertNil(try verdict.reuse(for: changed, evidence: evidence(changed), fence: fence))
        }
        let changedText = try makeCandidate(original.words, replacing: original, earlierText: "silver lantern.")
        XCTAssertNil(try verdict.reuse(for: changedText, evidence: evidence(changedText, earlierText: "silver lantern."), fence: fence))

        let automatic = evidence(original, language: nil)
        let automaticVerdict = ConversationOverlapVerifier.Verdict(candidate: original, evidence: automatic,
            proof: proof, fence: fence)
        XCTAssertEqual(try automaticVerdict.reuse(for: original, evidence: automatic, fence: fence)?.proof, proof)
        XCTAssertNil(try automaticVerdict.reuse(for: replacement, evidence: evidence(replacement, pass: 2, language: nil),
            fence: fence))

        fence.invalidate()
        XCTAssertThrowsError(try verdict.reuse(for: replacement, evidence: current, fence: fence)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testPositiveVerdictDoesNotMoveToAnotherOccurrenceInTheSameText() throws {
        let text = "silver lantern beside another silver lantern"
        let original = try makeCandidate(["silver", "lantern"], earlierText: text)
        let changedIndices = try makeCandidate(original.words, replacing: original, earlierText: text, earlierIndex: 4)
        let fence = NativeMutationFence()
        let proof = try XCTUnwrap(ConversationOverlapProof(candidate: original, recognisedSamples: original.samples,
            checkedEarlierExclusive: original.earlierExclusive, checkedLaterExclusive: original.laterExclusive))
        let current = evidence(original, earlierText: text)
        let verdict = ConversationOverlapVerifier.Verdict(candidate: original, evidence: current, proof: proof, fence: fence)
        XCTAssertNil(try verdict.reuse(for: changedIndices, evidence: current, fence: fence))
    }

    func testNegativeVerdictDoesNotSurviveReplacementOrRevision() throws {
        let original = try makeCandidate(["silver", "lantern"])
        let fence = NativeMutationFence()
        let current = evidence(original)
        let verdict = ConversationOverlapVerifier.Verdict(candidate: original, evidence: current, proof: nil, fence: fence)
        let negative = try verdict.reuse(for: original, evidence: current, fence: fence)
        XCTAssertNotNil(negative)
        XCTAssertNil(negative?.proof)
        let replacement = try makeCandidate(original.words, replacing: original, rowIDs: (71, 72))
        XCTAssertNil(try verdict.reuse(for: replacement, evidence: evidence(replacement, pass: 2), fence: fence))
        XCTAssertNil(try verdict.reuse(for: original, evidence: evidence(original, status: "needs_review"), fence: fence))
    }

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

    func testLongSharedSentenceAllowsOneInternalArticleButNoSecondOccurrence() {
        let target = words("blue lanterns mark the trail past our old bridge at sunset")
        let observed = words("blue lanterns mark a trail past our old bridge at sunset")
        XCTAssertTrue(ConversationOverlapVerifier.corroborates(target, in: observed))
        XCTAssertTrue(ConversationOverlapVerifier.repeats(target, in: observed))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(target, in: observed + observed))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(target, in: target + observed))
        for term in ["no", "our", "their", "zero", "two", "not", "205", "18th"] {
            var changed = observed
            changed[3] = term
            XCTAssertFalse(ConversationOverlapVerifier.corroborates(target, in: changed), term)
        }
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(target, in: words("blue lanterns mark a trail past your old bridge at sunset")))
    }

    func testDistinctiveNumericAnchorRequiresTheSameValue() {
        let target = words("we have 22 lanterns to set aside")
        XCTAssertTrue(ConversationOverlapVerifier.corroborates(target, in: words("we have 22 lanterns for set aside")))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(target, in: words("we have 24 lanterns to set aside")))
        let ordinal = words("bring 5th timber lantern towards orchard gate")
        XCTAssertTrue(ConversationOverlapVerifier.corroborates(ordinal, in: words("bring fifth timber lantern towards orchard gate")))
        XCTAssertFalse(ConversationOverlapVerifier.corroborates(ordinal, in: words("bring fourth timber lantern towards orchard gate")))
    }

    func testLanguageRequiresBothSavedRowsToAgreeOnAWhisperCode() {
        func row(_ language: String?) -> AudioTranscription {
            let time = Date(timeIntervalSince1970: 1_800_000_000)
            return .init(id: 1, sessionID: nil, text: "silver lantern", startTime: time, endTime: time + 15,
                source: .microphone, confidence: nil, createdAt: time, detectedLanguage: language)
        }
        XCTAssertEqual(ConversationOverlapVerifier.trustedLanguage(earlier: row("en"), later: row("EN")), "en")
        XCTAssertNil(ConversationOverlapVerifier.trustedLanguage(earlier: row("en"), later: row("es")))
        XCTAssertNil(ConversationOverlapVerifier.trustedLanguage(earlier: row("en"), later: row(nil)))
        XCTAssertNil(ConversationOverlapVerifier.trustedLanguage(earlier: row("auto"), later: row("auto")))
        XCTAssertNil(ConversationOverlapVerifier.trustedLanguage(earlier: row("silver lantern"), later: row("silver lantern")))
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
        let laterShared = pcmB.subdata(in: 0..<160_000)
        let fallbackInputs = [inputs[0], laterShared, inputs[1], inputs[2]]
        let fallback = RecognitionFixture(expected: fallbackInputs,
            text: ["silver lamp", "silver lantern", "along the road", "near a stone wall"])
        let supported = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate, earlierAAC: aacA, laterAAC: aacB) { pcm in
            try await fallback.recognise(pcm)
        }
        XCTAssertEqual(supported?.candidate, candidate)
        let fallbackWithRepeat = RecognitionFixture(expected: fallbackInputs,
            text: ["silver lamp", "silver lantern", "along the road", "another silver lantern"])
        let separate = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate, earlierAAC: aacA, laterAAC: aacB) { pcm in
            try await fallbackWithRepeat.recognise(pcm)
        }
        XCTAssertNil(separate)
        let ambiguous = RecognitionFixture(expected: [inputs[0]], text: ["silver lantern silver lantern"])
        let twoInTheOverlap = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate, earlierAAC: aacA, laterAAC: aacB) { pcm in
            try await ambiguous.recognise(pcm)
        }
        XCTAssertNil(twoInTheOverlap)
        let lead = "bright lanterns mark the trail down past an old bridge in two"
        let phrase = lead + " colors"
        let variant = lead + " colours"
        let regional = try makeCandidate(words(phrase), laterFinalSpelling: "colours")
        for shared in [phrase, variant, variant.replacingOccurrences(of: "the trail", with: "a trail")] {
            let confirmed = RecognitionFixture(expected: inputs, text: [shared, "other words", "moving on"])
            let regionalProof = try await ConversationOverlapVerifier.verifyRecordedAudio(regional, earlierAAC: aacA, laterAAC: aacB) {
                try await confirmed.recognise($0)
            }
            XCTAssertEqual(regionalProof?.candidate, regional)
        }
        for conflict in [lead + " dollars", lead, phrase + " not", variant.replacingOccurrences(of: "two", with: "ten")] {
            let both = RecognitionFixture(expected: [inputs[0], laterShared], text: [conflict, conflict])
            let mismatch = try await ConversationOverlapVerifier.verifyRecordedAudio(regional, earlierAAC: aacA, laterAAC: aacB) {
                try await both.recognise($0)
            }
            XCTAssertNil(mismatch)
        }
        let genuineRepeat = RecognitionFixture(expected: inputs, text: [phrase, "other words", variant])
        let duplicate = try await ConversationOverlapVerifier.verifyRecordedAudio(regional, earlierAAC: aacA, laterAAC: aacB) {
            try await genuineRepeat.recognise($0)
        }
        XCTAssertNil(duplicate)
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

    private func makeCandidate(_ words: [String], replacing prior: ConversationOverlapCandidate? = nil,
                               rowIDs: (Int64, Int64) = (1, 2), source: AudioSource = .microphone,
                               originOffset: Double = 0, sampleOffset: Int64 = 0,
                               earlierText: String? = nil, earlierIndex: Int = 0,
                               laterFinalSpelling: String? = nil) throws -> ConversationOverlapCandidate {
        let generation = prior?.earlierFile.recordingGeneration ?? UUID()
        let continuity = prior?.earlierFile.continuityID ?? UUID()
        let origin = Date(timeIntervalSince1970: 1_800_000_000 + originOffset)
        let a = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: sampleOffset,
            sampleCount: 240_085, sampleRate: 16_000, approximateOrigin: origin)
        let b = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: 160_085 + sampleOffset,
            sampleCount: 240_086, sampleRate: 16_000, approximateOrigin: origin)
        let text = words.joined(separator: " ")
        let laterText = laterFinalSpelling.map { (Array(words.dropLast()) + [$0]).joined(separator: " ") } ?? text
        return try XCTUnwrap(.init(storeID: prior?.storeID ?? UUID(), source: source, earlierRowID: rowIDs.0, laterRowID: rowIDs.1,
            earlierFile: a, laterFile: b, earlierTextSHA256: ConversationOverlapCandidate.textSHA256(earlierText ?? text),
            laterTextSHA256: ConversationOverlapCandidate.textSHA256(laterText), samples: b.startSample..<(a.startSample + a.sampleCount),
            words: words, earlierWords: earlierIndex..<(earlierIndex + words.count), laterWords: 0..<words.count,
            laterFinalSpelling: laterFinalSpelling))
    }

    private func evidence(_ candidate: ConversationOverlapCandidate, pass: Int = 1,
                          language: String? = "en", status: String = "transcribed", alternateFile: Bool = false,
                          alternateArchive: Bool = false, alternatePrivacyClock: Bool = false,
                          startOffset: Double = 0, earlierText: String? = nil) -> ConversationOverlapVerifier.Evidence {
        func make(earlier: Bool) -> (AudioTranscription, AudioMediaManifest) {
            let file = earlier ? candidate.earlierFile : candidate.laterFile
            let id = earlier ? candidate.earlierRowID : candidate.laterRowID
            let prefix = earlier && alternateArchive ? "other-original" : "batch"
            let start = file.approximateOrigin.addingTimeInterval(Double(file.startSample) / Double(file.sampleRate) + startOffset)
            let path = "audio/\(prefix)_\(earlier ? "earlier" : "later").m4a"
            let hash = String(repeating: earlier ? (alternateFile ? "b" : "a") : "c", count: 64)
            let sharedText = candidate.words.joined(separator: " ")
            let row = AudioTranscription(id: id, sessionID: nil, text: earlier ? (earlierText ?? sharedText) : sharedText,
                startTime: start, endTime: start.addingTimeInterval(Double(file.sampleCount) / Double(file.sampleRate)),
                source: candidate.source, confidence: 0.9, createdAt: start + 20,
                audioPath: path, batchAudioPath: path, transcriptStatus: status, detectedLanguage: language,
                transcriptionPass: pass)
            let privacyClock = earlier && alternatePrivacyClock ? AudioPrivacySampleMap(boot: UUID(),
                packets: [.init(frame: 0, count: file.sampleCount, nanos: 0, uncertainty: 0)]) : nil
            let manifest = AudioMediaManifest(
                id: MarkerAudioMediaService.manifestID(storeID: candidate.storeID, path: path, hash: hash),
                nativeStoreID: candidate.storeID, source: candidate.source, relativePath: path, sha256: hash,
                frameCount: file.sampleCount, sourceRanges: [.init(source: file, batchStartSample: 0)],
                privacySampleMap: privacyClock)
            return (row, manifest)
        }
        let earlier = make(earlier: true), later = make(earlier: false)
        return .init(earlier: earlier.0, later: later.0, earlierMedia: earlier.1, laterMedia: later.1)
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
            guard expected.indices.contains(next) else {
                XCTFail("The verifier decoded an unneeded interval")
                throw TranscriptionError.transcriptionFailed
            }
            XCTAssertEqual(pcm.count, expected[next].count)
            XCTAssertTrue(pcm == expected[next], "Recognition must receive the exact priming-adjusted split only")
            return .init(text: text[next], hasConfidentSpeech: true)
        }
    }
}
