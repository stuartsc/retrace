import Database
import Foundation
@testable import Processing
import Shared
@testable import Storage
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
        let mixed = try makeCandidate(original.words, replacing: original, verificationWindow: original.samples)
        XCTAssertNil(try verdict.reuse(for: mixed, evidence: evidence(mixed), fence: fence),
                     "An ordinary five-second verdict never checked both unsplit recordings")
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

    func testHeldPageReadIsCancelledAndJoinedForDictationPrivacyAndClose() async throws {
        let candidate = try shortReading().bindingEndingGrant(.init(lane: NativeMutationFence(), output: nil, feature: nil))
        enum Transition: CaseIterable { case dictation, privacy, close }
        for transition in Transition.allCases {
            let verifier = ConversationOverlapVerifier()
            let fence = NativeMutationFence()
            let identity = CheckedRecordingEnding.Identity(earlier: UUID(), later: UUID())
            let (held, opened) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
            let cancelled = expectation(description: "page read cancelled")
            let (events, event) = AsyncStream<String>.makeStream()
            let page = Task {
                try await verifier.withRequest(candidate, fence: fence, page: identity) {
                    // Hold the read after cancellation, just like synchronous file IO.
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { opened.yield($0) }
                    } onCancel: {
                        cancelled.fulfill()
                    }
                    event.yield("exited")
                    return nil
                }
            }
            var reads = held.makeAsyncIterator()
            let next = await reads.next()
            let read = try XCTUnwrap(next)
            do {
                _ = try await verifier.withRequest(candidate, fence: fence, page: nil) {
                    XCTFail("A separate decoder must not start during a page check")
                    return nil
                }
                XCTFail("Background verification must not join a different request")
            } catch ConversationOverlapVerificationError.deferred {}
            let completion = Task {
                switch transition {
                case .dictation: await verifier.yieldToDictation()
                case .privacy: await verifier.invalidate()
                case .close: await verifier.invalidate(close: true)
                }
                event.yield("joined")
                event.finish()
            }
            await fulfillment(of: [cancelled], timeout: 3)
            read.resume()
            await completion.value
            do {
                _ = try await page.value
                XCTFail("Cancelled page published a result")
            } catch is CancellationError {}
            var order: [String] = []
            for await value in events { order.append(value) }
            XCTAssertEqual(order, ["exited", "joined"])
            do {
                _ = try await verifier.withRequest(candidate, fence: fence, page: identity) { nil }
                XCTAssertNotEqual(transition, .close)
            } catch is CancellationError {
                XCTAssertEqual(transition, .close)
            }
        }
    }

    func testEndingRecheckAndFreshDecodeShareOneCancellableDeadline() async throws {
        let origin = ContinuousClock.now
        let elapsed = ConversationOverlapVerifier.StartDelay(now: origin - .seconds(1))
        XCTAssertEqual(elapsed.deadline, origin - .milliseconds(920))
        try await elapsed.wait()
        try await elapsed.wait()

        // A known ending can revalidate, but a subsequent cache miss must still
        // honour cancellation before taking a decoder permit.
        let future = ConversationOverlapVerifier.StartDelay(now: origin + .seconds(2))
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let recheck = Task {
            defer { signal.finish() }
            try await future.wait(unlessRecheckingVerifiedEnding: true)
            signal.yield()
            try await future.wait()
        }
        for await _ in ready { break }
        recheck.cancel()
        do {
            try await recheck.value
            XCTFail("Cancelled request entered the decoder")
        } catch is CancellationError {}
        let alreadyCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await elapsed.wait(unlessRecheckingVerifiedEnding: true)
        }
        do {
            try await alreadyCancelled.value
            XCTFail("Cancelled request entered the cache")
        } catch is CancellationError {}
    }

    func testAcousticVerdictsCannotBeReusedAfterReplacingTheShortEndingGrant() throws {
        let reading = try shortReading()
        let fence = NativeMutationFence()
        let retired = NativeMutationFence()
        var grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: NativeMutationFence())
        grant.savedComparison = retired
        let candidate = reading.bindingEndingGrant(grant)
        let original = evidence(candidate, language: "en")
        let proof = try XCTUnwrap(ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
            checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
        let accepted = ConversationOverlapVerifier.Verdict(candidate: candidate, evidence: original, proof: proof, fence: fence)
        let rejected = ConversationOverlapVerifier.Verdict(candidate: candidate, evidence: original, proof: nil, fence: fence)
        XCTAssertEqual(try accepted.reuse(for: candidate, evidence: original, fence: fence)?.proof, proof)
        XCTAssertNotNil(try rejected.reuse(for: candidate, evidence: original, fence: fence))

        retired.invalidate()
        grant.savedComparison = NativeMutationFence()
        let replacement = reading.bindingEndingGrant(grant)
        for verdict in [accepted, rejected] {
            XCTAssertNil(try verdict.reuse(for: candidate, evidence: original, fence: fence))
            XCTAssertNil(try verdict.reuse(for: replacement, evidence: original, fence: fence))
        }
        XCTAssertFalse(accepted.matchesVerifiedShortReading(candidate, fence: fence))
    }

    func testShortAcousticRequestChecksItsGrantBeforeStartAndRejectsRevokedCompletion() async throws {
        let feature = NativeMutationFence()
        let candidate = try shortReading().bindingEndingGrant(.init(lane: NativeMutationFence(), output: nil, feature: feature))
        let proof = try XCTUnwrap(ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
            checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
        let verifier = ConversationOverlapVerifier()
        let privacy = NativeMutationFence()
        let entered = expectation(description: "acoustic work started")
        let release = AsyncStream<Void>.makeStream()
        let held = Task {
            try await verifier.withRequest(candidate, fence: privacy, page: nil) {
                entered.fulfill()
                for await _ in release.stream { break }
                return proof
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        feature.invalidate()
        release.continuation.finish()
        do {
            _ = try await held.value
            XCTFail("An old grant returned a completed acoustic proof")
        } catch is CancellationError {}
        do {
            _ = try await verifier.withRequest(candidate, fence: privacy, page: nil) {
                XCTFail("Revoked acoustic work started")
                return nil
            }
            XCTFail("A new acoustic request used the revoked grant")
        } catch is CancellationError {}
    }

    func testOnlyTheSameVerifiedShortReadingCanStartRevalidationImmediately() throws {
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        let candidate = try shortReading().bindingEndingGrant(grant)
        let fence = NativeMutationFence()
        let proof = try XCTUnwrap(ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
            checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
        let original = evidence(candidate)
        let verdict = ConversationOverlapVerifier.Verdict(candidate: candidate, evidence: original, proof: proof, fence: fence)
        XCTAssertTrue(verdict.matchesVerifiedShortReading(candidate, fence: fence))
        XCTAssertFalse(verdict.matchesVerifiedShortReading(candidate, fence: NativeMutationFence()))

        let replacement = try shortReading(replacing: candidate, rowIDs: (1, 3)).bindingEndingGrant(grant)
        XCTAssertFalse(verdict.matchesVerifiedShortReading(replacement, fence: fence))
        let rejected = ConversationOverlapVerifier.Verdict(candidate: candidate, evidence: original, proof: nil, fence: fence)
        XCTAssertFalse(rejected.matchesVerifiedShortReading(candidate, fence: fence))
        let ordinary = try makeCandidate(["silver", "lantern"])
        let ordinaryProof = try XCTUnwrap(ConversationOverlapProof(candidate: ordinary, recognisedSamples: ordinary.samples,
            checkedEarlierExclusive: ordinary.earlierExclusive, checkedLaterExclusive: ordinary.laterExclusive))
        let ordinaryVerdict = ConversationOverlapVerifier.Verdict(candidate: ordinary, evidence: evidence(ordinary),
            proof: ordinaryProof, fence: fence)
        XCTAssertFalse(ordinaryVerdict.matchesVerifiedShortReading(ordinary, fence: fence))

        XCTAssertNil(try verdict.reuse(for: candidate, evidence: evidence(candidate, alternateFile: true), fence: fence))
        fence.invalidate()
        XCTAssertThrowsError(try verdict.reuse(for: candidate, evidence: original, fence: fence))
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

    private func shortReading(savedPrefix: String? = nil, replacing prior: ConversationOverlapCandidate? = nil,
                              rowIDs: (Int64, Int64) = (1, 2)) throws -> ConversationOverlapCandidate {
        let base = try makeCandidate(["silver", "lantern"], replacing: prior, rowIDs: rowIDs)
        let spoken = "estimate. Two and a half million units are due."
        let original = "estimate. 2.5 million units are due."
        let file = base.laterFile
        let shorter = LiveAudioSampleIdentity(recordingGeneration: file.recordingGeneration,
            continuityID: file.continuityID, startSample: file.startSample, sampleCount: 118_615,
            sampleRate: file.sampleRate, approximateOrigin: file.approximateOrigin)
        return try XCTUnwrap(.init(storeID: base.storeID, source: base.source, earlierRowID: base.earlierRowID, laterRowID: base.laterRowID,
            earlierFile: base.earlierFile, laterFile: shorter,
            earlierTextSHA256: ConversationOverlapCandidate.textSHA256(savedPrefix ?? ("Check the " + original)),
            laterTextSHA256: ConversationOverlapCandidate.textSHA256(spoken), samples: base.samples,
            words: words(original), earlierWords: 2..<8, laterWords: 0..<9, verificationWindow: base.samples,
            shortSuffix: (original.split(separator: " "), spoken.split(separator: " "))))
    }

    func testShortRecordingProofRechecksLiteralValuesFromTheSavedRow() throws {
        let aac = "audio/batch_1800000000000_microphone_A3_11111111.m4a"
        func checked(_ value: String) throws -> String? {
            let text = "Check the estimate. " + value + " million units are due."
            // Simulate a caller that hashed the correct row but presented unsigned fields.
            let candidate = try shortReading(savedPrefix: text)
            let date = candidate.earlierFile.approximateOrigin
            let row = AudioTranscription(id: 1, sessionID: nil, text: text, startTime: date, endTime: date + 15,
                source: .microphone, confidence: nil, createdAt: date, audioPath: aac, batchAudioPath: nil,
                transcriptStatus: "pending", audioVariant: "raw", qualityFlags: AudioPreparationMetadata.windowedExcerpt,
                transcriptionPass: 1)
            return ConversationOverlapVerifier.recordingPath(row, candidate: candidate, earlier: true)
        }
        XCTAssertEqual(try checked("2.5"), aac)
        XCTAssertNil(try checked("-2.5"))
        XCTAssertNil(try checked("- 2.5"))
        XCTAssertNil(try checked("(2.5)"))
    }

    func testIdenticalEndingAudioRequiresTheWholeVoicedSuffixAndDigitalSilence() throws {
        let candidate = try shortReading()
        let before = tone(330, count: 160_085)
        let ending = tone(600, count: 16_000)
        let shared = ending + Data(count: 64_000 * 2)
        let silentTail = Data(count: 38_615 * 2)
        let later = shared + silentTail
        func matches(_ earlier: Data, _ later: Data) throws -> Bool {
            try ConversationOverlapVerifier.verifyIdenticalEndingAudio(candidate,
                earlierAAC: RecordingPCM.encode(earlier), laterAAC: RecordingPCM.encode(later))
        }
        XCTAssertTrue(try matches(before + shared, later))
        XCTAssertFalse(try matches(shared + before, later), "The shared interval must be at the end of the earlier audio")
        let silentShared = Data(count: shared.count)
        XCTAssertFalse(try matches(before + silentShared, silentShared + silentTail))
        for byte in [0, shared.count - 1] {
            var mismatch = later
            mismatch[byte] ^= 1
            XCTAssertFalse(try matches(before + shared, mismatch), "Every byte of the shared interval must agree")
        }
        for byte in [shared.count, later.count - 1] {
            var faint = later
            faint[byte] = 1
            XCTAssertFalse(try matches(before + shared, faint), "One nonzero byte rules out a silent tail")
        }
        let repeated = shared + ending + Data(count: silentTail.count - ending.count)
        XCTAssertFalse(try matches(before + shared, repeated))
    }

    func testIdenticalEndingAudioRequiresShortReadingAndExactMonoFrameCounts() throws {
        let candidate = try shortReading()
        let shared = tone(600, count: 80_000)
        let before = tone(330, count: 160_085) + shared
        let later = shared + Data(count: 38_615 * 2)
        let earlierWAV = try RecordingPCM.encode(before)
        let laterWAV = try RecordingPCM.encode(later)
        XCTAssertFalse(try ConversationOverlapVerifier.verifyIdenticalEndingAudio(makeCandidate(["silver", "lantern"]),
            earlierAAC: earlierWAV, laterAAC: laterWAV))
        XCTAssertThrowsError(try ConversationOverlapVerifier.verifyIdenticalEndingAudio(candidate,
            earlierAAC: RecordingPCM.encode(Data(before.dropLast(2))), laterAAC: laterWAV)) { error in
            XCTAssertEqual(error as? ExactAudioDecodeError, .frameCountMismatch)
        }
        XCTAssertThrowsError(try ConversationOverlapVerifier.verifyIdenticalEndingAudio(candidate,
            earlierAAC: earlierWAV, laterAAC: RecordingPCM.encode(later + Data(count: 2)))) { error in
            XCTAssertEqual(error as? ExactAudioDecodeError, .frameCountMismatch)
        }
        var stereo = laterWAV
        stereo[22] = 2 // WAVE fmt channel count.
        XCTAssertThrowsError(try ConversationOverlapVerifier.verifyIdenticalEndingAudio(candidate,
            earlierAAC: earlierWAV, laterAAC: stereo)) { error in
            XCTAssertEqual(error as? ExactAudioDecodeError, .unsupportedFormat)
        }
    }

    func testIdenticalEndingAudioHonoursTaskCancellation() async throws {
        let candidate = try shortReading()
        let shared = tone(600, count: 80_000)
        let earlierWAV = try RecordingPCM.encode(tone(330, count: 160_085) + shared)
        let laterWAV = try RecordingPCM.encode(shared + Data(count: 38_615 * 2))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ConversationOverlapVerifier.verifyIdenticalEndingAudio(candidate,
                earlierAAC: earlierWAV, laterAAC: laterWAV)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled audio check must not return a verdict")
        } catch is CancellationError {
        }
    }

    func testShortReadingRequiresAllTheWordsAndChecksTheEntireAdditionalAudio() async throws {
        let candidate = try shortReading()
        let spoken = "estimate. Two and a half million units are due."
        let prefix = "Check the " + spoken
        let shared = tone(600, count: 80_000)
        let before = tone(330, count: 160_085) + shared
        let later = shared + Data(count: 38_615 * 2)
        func timed(_ start: Double) -> [TranscriptionWord] {
            spoken.split(separator: " ").enumerated().map { i, word in
                let t = start + 0.3 * Double(i)
                return .init(word: String(word), start: t, end: t + 0.24, confidence: 0.93)
            }
        }
        let full = [TranscriptionWord(word: "Check", start: 7, end: 7.4, confidence: 0.98),
                    TranscriptionWord(word: "the", start: 7.5, end: 7.8, confidence: 0.94)] + timed(10.6)
        func check(_ second: Data, _ readings: [String], earlier: [TranscriptionWord],
                   tail: [TranscriptionWord]) async throws -> Bool {
            let fixture = RecognitionFixture(expected: [second.prefix(160_000), before, second], text: readings,
                                             locations: [[], earlier, tail])
            let proof = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate,
                earlierAAC: RecordingPCM.encode(before), laterAAC: RecordingPCM.encode(second)) {
                    try await fixture.recognise($0)
                }
            return proof != nil
        }
        let text = [spoken, prefix, spoken]
        let valid = try await check(later, text, earlier: full, tail: [])
        XCTAssertTrue(valid)
        var faint = later
        faint[faint.count - 2] = 1
        let unplaced = try await check(faint, text, earlier: full, tail: [])
        XCTAssertFalse(unplaced)
        var altered = later
        altered[3] ^= 1
        let unmatched = try await check(altered, text, earlier: full, tail: [])
        XCTAssertFalse(unmatched)
        let spokenAgain = try await check(later, [spoken, prefix, spoken + " " + spoken], earlier: full, tail: [])
        XCTAssertFalse(spokenAgain)
        let untimed = try await check(later, text, earlier: [], tail: [])
        XCTAssertFalse(untimed)
        let wrong = try await check(later, [spoken.replacingOccurrences(of: "Two", with: "Three"), prefix, spoken],
                                    earlier: full, tail: [])
        XCTAssertFalse(wrong)
        let crossesBoundary = try await check(later, text, earlier: full, tail: timed(3.0))
        XCTAssertFalse(crossesBoundary)
        let audible = shared + tone(400, count: 38_615)
        let agreed = try await check(later, text, earlier: full, tail: timed(0.6))
        XCTAssertTrue(agreed)
        // Even a confident decode can miss a new or repeated word after the
        // shared audio. A missing word cannot be evidence of silence.
        let missed = try await check(audible, text, earlier: full, tail: timed(0.6))
        XCTAssertFalse(missed)
        let faintAgain = try await check(faint, text, earlier: full, tail: timed(0.6))
        XCTAssertFalse(faintAgain)
        let repeated = try await check(later, [spoken, spoken + " " + spoken, spoken],
                                       earlier: timed(7.6) + timed(10.6), tail: timed(0.6))
        XCTAssertFalse(repeated)
    }

    func testNativeAACShortReadingNeedsTheSameSpokenEndingAcrossBothRecordings() async throws {
        let candidate = try shortReading()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = AudioSegmentWriter(storageRoot: root)
        let shared = tone(600, count: 70_000) + Data(repeating: 0, count: 2 * 10_000)
        let a = try await writer.writeFullBatch(audioData: tone(330, count: 160_085) + shared,
            timestamp: candidate.earlierFile.approximateOrigin, source: .microphone)
        let b = try await writer.writeFullBatch(audioData: shared + Data(repeating: 0, count: 2 * 38_615),
            timestamp: candidate.earlierFile.approximateOrigin + 10, source: .microphone)
        let bytesA = try Data(contentsOf: root.appendingPathComponent(a.filePath))
        let bytesB = try Data(contentsOf: root.appendingPathComponent(b.filePath))
        let pcmA = try ExactAudioDecoder.decodeRecording(bytesA, expectedFrames: candidate.earlierFile.sampleCount)
        let pcmB = try ExactAudioDecoder.decodeRecording(bytesB, expectedFrames: candidate.laterFile.sampleCount)
        XCTAssertTrue(pcmB.dropFirst(160_000).allSatisfy { $0 == 0 })
        let expected = [Data(pcmB.prefix(160_000)), pcmA, pcmB]
        let phrase = "estimate. Two and a half million units are due."
        func locations(_ start: Double) -> [TranscriptionWord] {
            phrase.split(separator: " ").enumerated().map { i, label in
                let t = start + 0.3 * Double(i)
                return .init(word: String(label), start: t, end: t + 0.2, confidence: 0.91)
            }
        }
        for (start, shouldFold) in [(0.6, true), (1.6, false), (4.5, false)] {
            let fixture = RecognitionFixture(expected: expected, text: [phrase, phrase, phrase],
                                             locations: [[], locations(10.6), locations(start)])
            let result = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate,
                earlierAAC: bytesA, laterAAC: bytesB) { try await fixture.recognise($0) }
            XCTAssertEqual(result != nil, shouldFold)
        }
        let extra = try await writer.writeFullBatch(audioData: shared + tone(400, count: 38_615),
            timestamp: candidate.earlierFile.approximateOrigin + 20, source: .microphone)
        let bytesC = try Data(contentsOf: root.appendingPathComponent(extra.filePath))
        let pcmC = try ExactAudioDecoder.decodeRecording(bytesC, expectedFrames: candidate.laterFile.sampleCount)
        let fixture = RecognitionFixture(expected: [Data(pcmC.prefix(160_000)), pcmA, pcmC],
            text: [phrase, phrase, phrase], locations: [[], locations(10.6), locations(0.6)])
        let missed = try await ConversationOverlapVerifier.verifyRecordedAudio(candidate,
            earlierAAC: bytesA, laterAAC: bytesC) { try await fixture.recognise($0) }
        XCTAssertNil(missed)
    }

    func testSavedPageRechecksAACWithBothOriginalPCMInputs() async throws {
        let candidate = try shortReading()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeID = candidate.storeID
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        let writer = AudioSegmentWriter(storageRoot: root)
        let earlierIdentity = candidate.earlierFile, laterIdentity = candidate.laterFile
        let sharedPCM = tone(600, count: 70_000) + Data(count: 2 * 10_000)
        let earlierPCM = tone(330, count: 160_085) + sharedPCM
        let laterPCM = sharedPCM + Data(count: 2 * 38_615)

        func save(_ original: Data, identity: LiveAudioSampleIdentity, batchID: Int64) async throws
            -> (manifest: AudioMediaManifest, witness: NativeFirstPassBatch, bytes: Data, decoded: Data) {
            let start = identity.approximateOrigin + Double(identity.startSample) / 16_000
            let end = start + Double(identity.sampleCount) / 16_000
            let file = try await writer.writeFullBatch(audioData: original, timestamp: start, source: .microphone)
            let receipt = PersistedAudioBatchReceipt(rawBatchID: batchID, relativePath: file.filePath,
                fileURL: root.appendingPathComponent(file.filePath), fileSize: file.fileSize, frameCount: identity.sampleCount,
                sampleRate: 16_000, channels: 1, source: .microphone, startTimestamp: start, endTimestamp: end,
                sourceRanges: [.init(source: identity, batchStartSample: 0)])
            let manifest = try await media.register(receipt)
            let bytes = try await media.verifiedBytes(for: manifest, recordMetrics: false)
            let decoded = try ExactAudioDecoder.decodeRegisteredAAC(bytes, expectedFrames: identity.sampleCount)
            let witness = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: batchID, relativePath: manifest.relativePath,
                encodedSHA256: manifest.sha256, frameCount: manifest.frameCount, source: manifest.source,
                sampleRate: manifest.sampleRate, channels: 1, ranges: manifest.sourceRanges, mappingIncomplete: false))
            return (manifest, witness, bytes, decoded)
        }

        let earlier = try await save(earlierPCM, identity: earlierIdentity, batchID: candidate.earlierRowID)
        let later = try await save(laterPCM, identity: laterIdentity, batchID: 3)
        let sharedByteCount = sharedPCM.count
        XCTAssertEqual(earlierPCM.suffix(sharedByteCount), laterPCM.prefix(sharedByteCount))
        XCTAssertNotEqual(earlier.decoded.suffix(sharedByteCount), later.decoded.prefix(sharedByteCount))
        XCTAssertFalse(try ConversationOverlapVerifier.verifyIdenticalEndingAudio(candidate,
            earlierAAC: earlier.bytes, laterAAC: later.bytes))

        let opening = "Check the estimate."
        let ending = "2.5 million units are due."
        let laterText = "estimate. Two and a half million units are due."
        let earlierText = opening + " " + ending
        let origin = earlierIdentity.approximateOrigin
        let earlierEnd = origin + Double(earlierIdentity.sampleCount) / 16_000
        let laterStart = origin + Double(laterIdentity.startSample) / 16_000
        let laterEnd = laterStart + Double(laterIdentity.sampleCount) / 16_000
        let before = AudioTranscription(id: candidate.earlierRowID, sessionID: nil, text: earlierText,
            startTime: origin, endTime: earlierEnd, source: .microphone, confidence: nil, createdAt: earlierEnd,
            audioPath: earlier.manifest.relativePath, transcriptStatus: "needs_review",
            qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
        let after = AudioTranscription(id: candidate.laterRowID, sessionID: nil, text: laterText,
            startTime: laterStart, endTime: laterEnd, source: .microphone, confidence: nil, createdAt: laterEnd,
            audioPath: later.manifest.relativePath, batchAudioPath: later.manifest.relativePath,
            transcriptStatus: "transcribed", detectedLanguage: "en")
        let fence = NativeMutationFence()
        let authority = NativeMutationFence()
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: fence, feature: NativeMutationFence())
        let earlierSamples = 0..<candidate.samples.upperBound
        let laterSamples = laterIdentity.startSample..<(laterIdentity.startSample + laterIdentity.sampleCount)
        let anchors = [
            before.id: try XCTUnwrap(ConversationAudioAnchor(storeID: storeID, source: .microphone, identity: earlierIdentity,
                samples: earlierSamples, recognisedRanges: [0..<168_000, 168_000..<earlierSamples.upperBound],
                requiresExactPreviewRange: true, excerptGrant: grant, recognisedUTF8Lengths: [opening.utf8.count, ending.utf8.count])),
            after.id: try XCTUnwrap(ConversationAudioAnchor(storeID: storeID, source: .microphone, identity: laterIdentity,
                samples: laterSamples, recognisedRanges: [], sentencePosition: .only))
        ]
        let spokenEnding = laterText.split(separator: " ").enumerated().map { index, word in
            let start = 10.6 + Double(index) * 0.3
            return TranscriptionWord(word: String(word), start: start, end: start + 0.2, confidence: 0.95)
        }
        let openingWords = [TranscriptionWord(word: "Check", start: 7, end: 7.4, confidence: 0.98),
                            TranscriptionWord(word: "the", start: 7.5, end: 7.8, confidence: 0.94)]
        let earlierRead = DetailedTranscriptionResult(text: "Check the " + laterText, words: openingWords + spokenEnding,
            language: "en", duration: Double(earlierIdentity.sampleCount) / 16_000, wordTimingCoverage: .complete,
            whisperArchitecture: .small, hasUnpromptedSmallSpeech: true)
        let laterRead = DetailedTranscriptionResult(text: laterText, words: [], language: "en",
            duration: Double(laterIdentity.sampleCount) / 16_000, wordTimingCoverage: .unavailable,
            whisperArchitecture: .small, hasUnpromptedSmallSpeech: true)
        let agreement = ExcerptReadingAgreement()
        func rememberEarlierRead() {
            let receipt = UntranscribedBatch.VerifiedMedia(rowID: earlier.witness.rawBatchID, manifest: earlier.manifest,
                privacyFence: fence, isCurrent: { true })
            agreement.endings.remember(earlierRead, pcm: earlier.decoded, rowID: before.id, saved: before.text,
                media: receipt, authority: authority, excerptGrant: grant)
        }
        func rememberLaterRead() {
            let receipt = UntranscribedBatch.VerifiedMedia(rowID: later.witness.rawBatchID, manifest: later.manifest,
                privacyFence: fence, isCurrent: { true })
            agreement.endings.remember(laterRead, pcm: later.decoded, rowID: after.id, saved: after.text,
                media: receipt, authority: nil)
        }

        let verifier = ConversationOverlapVerifier()
        func checkedPage() async -> ConversationOverlapCandidate? {
            let result = await verifier.checkingSavedEndings(rows: [before, after], anchors: anchors,
                agreement: agreement, fence: fence, evidence: { proposed in
                    guard ConversationOverlapVerifier.recordingPath(before, candidate: proposed, earlier: true) == earlier.manifest.relativePath,
                          ConversationOverlapVerifier.recordingPath(after, candidate: proposed, earlier: false) == later.manifest.relativePath
                    else { return nil }
                    return .init(earlier: before, later: after, earlierMedia: earlier.manifest, laterMedia: later.manifest)
                }, bytes: { try await media.verifiedBytes(for: $0, recordMetrics: false) })
            return result[after.id]?.checkedEnding?.candidate
        }

        rememberEarlierRead()
        rememberLaterRead()
        let withoutOriginals = await checkedPage()
        XCTAssertNil(withoutOriginals)
        agreement.endings.rememberOriginal(earlier.witness, manifest: earlier.manifest, pcm: earlierPCM, fence: fence)
        rememberEarlierRead()
        let withOneOriginal = await checkedPage()
        XCTAssertNil(withOneOriginal)
        agreement.endings.rememberOriginal(later.witness, manifest: later.manifest, pcm: laterPCM, fence: fence)
        rememberLaterRead()
        let withBothOriginals = await checkedPage()
        XCTAssertEqual(withBothOriginals, candidate)

        let earlierURL = root.appendingPathComponent(earlier.manifest.relativePath)
        try later.bytes.write(to: earlierURL, options: .atomic)
        let swapped = await checkedPage()
        XCTAssertNil(swapped, "An earlier successful comparison cannot authorise swapped recordings")
        try earlier.bytes.write(to: earlierURL, options: .atomic)

        let laterURL = root.appendingPathComponent(later.manifest.relativePath)
        var mutated = later.bytes
        mutated[mutated.count - 1] ^= 1
        try mutated.write(to: laterURL, options: .atomic)
        let changed = await checkedPage()
        XCTAssertNil(changed, "An earlier successful comparison cannot authorise changed recording bytes")
        try later.bytes.write(to: laterURL, options: .atomic)
        let restored = await checkedPage()
        XCTAssertEqual(restored, candidate)
        try await markers.close()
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
        // The two readers share 2 s, even though the recordings overlap by 5 s.
        // The recognition witness has to be located inside that intersection.
        let window: Range<Int64> = 176_085..<208_085
        let mixed = try makeCandidate(target, replacing: candidate, verificationWindow: window)
        XCTAssertNil(ConversationOverlapProof(candidate: mixed, recognisedSamples: mixed.samples,
            checkedEarlierExclusive: mixed.earlierExclusive, checkedLaterExclusive: mixed.laterExclusive))
        let overlapping = pcmA.subdata(in: 352_170..<416_170)
        let inputB = pcmB.subdata(in: 32_000..<96_000)
        let mixedInputs = [overlapping, pcmA, pcmB]
        func timed(_ text: String, offset: Double, score: Double = 0.92) -> [TranscriptionWord] {
            text.split(separator: " ").enumerated().map { i, label in
                let at = offset + 0.2 * Double(i)
                return .init(word: String(label), start: at, end: at + 0.16,
                             confidence: label == "lantern" ? score : 0.95)
            }
        }
        let full = ["silver lantern", "he saw a silver lantern", "silver lantern by the gate"]
        let locations = [timed(full[0], offset: 0.28), timed(full[1], offset: 10.70), timed(full[2], offset: 1.30)]
        let exact = RecognitionFixture(expected: mixedInputs, text: full, locations: locations)
        let located = try await ConversationOverlapVerifier.verifyRecordedAudio(mixed, earlierAAC: aacA, laterAAC: aacB) {
            try await exact.recognise($0)
        }
        XCTAssertEqual(located?.recognisedSamples, window)
        XCTAssertEqual(located?.checkedEarlierExclusive, 0..<176_085)
        XCTAssertEqual(located?.checkedLaterExclusive, 208_085..<400_171)
        for invalid in [
            timed(full[2], offset: 6.2),  // only the occurrence after the overlap survived
            timed(full[2], offset: 1.30, score: 0.09),  // unrelated words were confident
            timed(full[2], offset: 2.30),  // same crop, different occurrence
            []                            // no locations, no evidence
        ] {
            let ambiguous = RecognitionFixture(expected: mixedInputs, text: full,
                locations: [locations[0], locations[1], invalid])
            let unavailable = try await ConversationOverlapVerifier.verifyRecordedAudio(mixed, earlierAAC: aacA, laterAAC: aacB) {
                try await ambiguous.recognise($0)
            }
            XCTAssertNil(unavailable, "Each complete reading must independently locate the same confident words")
        }
        let misplaced = RecognitionFixture(expected: [overlapping, inputB], text: ["other words", "other words"])
        let cannotLocate = try await ConversationOverlapVerifier.verifyRecordedAudio(mixed, earlierAAC: aacA, laterAAC: aacB) {
            try await misplaced.recognise($0)
        }
        XCTAssertNil(cannotLocate)
        for hypothesis in ["silver lantern silver lantern by the gate", "by the gate", ""] {
            let repeated = RecognitionFixture(expected: mixedInputs,
                text: ["silver lantern", "he saw a silver lantern", hypothesis], locations: locations)
            let denied = try await ConversationOverlapVerifier.verifyRecordedAudio(mixed, earlierAAC: aacA, laterAAC: aacB) {
                try await repeated.recognise($0)
            }
            XCTAssertNil(denied, "Repetition across an old crop, or an uncertain whole reading, must keep both rows")
        }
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
                               laterFinalSpelling: String? = nil, verificationWindow: Range<Int64>? = nil) throws -> ConversationOverlapCandidate {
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
            laterFinalSpelling: laterFinalSpelling, verificationWindow: verificationWindow))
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

        private let locations: [[TranscriptionWord]]

        init(expected: [Data], text: [String], locations: [[TranscriptionWord]] = []) {
            self.expected = expected
            self.text = text
            self.locations = locations
        }

        func recognise(_ pcm: Data) throws -> ConversationSegmentRecognition {
            let next = index
            index += 1
            guard expected.indices.contains(next) else {
                XCTFail("The verifier decoded an unneeded interval")
                throw TranscriptionError.transcriptionFailed
            }
            XCTAssertEqual(pcm.count, expected[next].count)
            XCTAssertTrue(pcm == expected[next], "Recognition must receive the exact priming-adjusted split only")
            return .init(text: text[next], hasConfidentSpeech: true,
                         words: locations.indices.contains(next) ? locations[next] : [])
        }
    }
}
