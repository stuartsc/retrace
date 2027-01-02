import Foundation
@testable import Processing
import Storage
import Shared
import XCTest
@testable import App

final class LocalWindowedPreviewAdmissionTests: XCTestCase {
    private let fixtureAdmission = NativeMutationFence()
    func testFaintAuthoredVoiceReachesPreviewOnceWithExactLookbackOnBothTracks() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords/authored.wav")
        let spoken = try AudioFileDecoder.decodeToPCM(fileURL: url)
        let samples = spoken.data.prefix(38_400).withUnsafeBytes { buffer in
            buffer.bindMemory(to: Int16.self).map { (Int16(littleEndian: $0) / 100).littleEndian }
        }
        let data = samples.withUnsafeBytes { Data($0) }
        XCTAssertTrue(AudioSpeechActivityPolicy.evaluate(data, sampleRate: 16_000, channels: 1).isProbablySilence)
        for source in [AudioSource.microphone, .system] {
            let governor = BackgroundProcessingGovernor(observeSystem: false)
            await governor.updateEnvironment(.init(idleSeconds: 0))
            let model = RecordingWindowModel(responses: ["The blue proposal"])
            let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: source)
            let identity = (UUID(), UUID(), Date())
            let quiet = packet(0, value: 3, ids: identity, source: source, frames: 19_200)
            let input = AsyncStream<CapturedAudio>.makeStream()
            let updates = AsyncStream<VoiceRecognitionUpdate>.makeStream()
            input.continuation.yield(quiet)
            for i in [0, 9_600] {
                let half = packet(19_200 + Int64(i), value: 0, ids: identity, source: source, frames: 9_600)
                input.continuation.yield(.init(timestamp: half.timestamp,
                    audioData: data.subdata(in: i * 2..<(i + 9_600) * 2), duration: half.duration,
                    source: source, sampleIdentity: half.sampleIdentity, systemAudioAdmission: half.systemAudioAdmission))
            }
            input.continuation.finish()
            try await recognizer.run(input: input.stream) { event in
                if case .update(let value) = event { updates.continuation.yield(value) }
            }
            updates.continuation.finish()
            var results: [VoiceRecognitionUpdate] = []
            for await update in updates.stream { results.append(update) }
            let actual = await model.windows.map(\.pcm)
            XCTAssertEqual(actual, [Data(quiet.audioData.suffix(12_800)) + data])
            XCTAssertEqual(results.map(\.text), ["The blue proposal"])
            XCTAssertEqual(results.first?.startSample, 12_800)
            XCTAssertEqual(results.first?.endSample, 38_400)
            XCTAssertEqual(results.first?.isFinal, false)
            XCTAssertEqual(results.first?.tokens.isEmpty, true)
            await governor.close()
        }
    }

    func testLongQuietPassageLiftsOnlyTheRecognitionCopyOnBothTracks() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let spoken = try AudioFileDecoder.decodeToPCM(fileURL:
            root.appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords/authored.wav"))
        let samples = spoken.data.prefix(38_400).withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { (Int16(littleEndian: $0) / 100).littleEndian }
        }
        let quiet = samples.withUnsafeBytes { Data($0) }
        let original = quiet + quiet
        let raised = AudioEnhancer.enhance(original, variant: .quietVoice, sampleRate: 16_000, channels: 1)
        XCTAssertNotEqual(original, raised)
        for source in [AudioSource.microphone, .system] {
            let governor = BackgroundProcessingGovernor(observeSystem: false)
            await governor.updateEnvironment(.init(idleSeconds: 0))
            let model = RecordingWindowModel()
            let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: source)
            let identity = (UUID(), UUID(), Date())
            let observed = AsyncStream<Data>.makeStream()
            await recognizer.observeWindows { _, _, pcm, _ in
                observed.continuation.yield(pcm)
                return nil
            }
            let input = AsyncStream<CapturedAudio>.makeStream()
            for start: Int64 in [0, 19_200] {
                let p = packet(start, value: 0, ids: identity, source: source, frames: 19_200)
                input.continuation.yield(.init(timestamp: p.timestamp, audioData: quiet, duration: p.duration,
                    source: source, sampleIdentity: p.sampleIdentity, systemAudioAdmission: p.systemAudioAdmission))
            }
            input.continuation.finish()
            try await recognizer.run(input: input.stream) { _ in }
            observed.continuation.finish()
            var submitted: [Data] = []
            for await bytes in observed.stream { submitted.append(bytes) }
            let decoded = await model.windows.map(\.pcm)
            await governor.close()
            XCTAssertEqual(submitted.last, original, "Excerpt identity always uses original samples")
            XCTAssertEqual(decoded.last, raised)
            XCTAssertEqual(decoded.filter { $0.count == original.count }.count, 1)
            XCTAssertTrue(decoded.filter { $0.count < original.count }.allSatisfy { $0 == quiet })
        }
    }

    func testFaintSpeechPatternCannotCombineAcrossRecordingGrants() async throws {
        let identity = (UUID(), UUID(), Date())
        let before = NativeMutationFence(), after = NativeMutationFence()
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        await recognizer.observeWindows(grant: { clock, _ in clock.startSample == 0 ? before : after }) { _, _, _, _ in
            XCTFail("Neither isolated note can establish a speech window")
            return nil
        }
        let input = AsyncStream<CapturedAudio>.makeStream()
        var pcm = Data()
        for start in [0, 4_800] {
            let p = packet(Int64(start), value: 0, ids: identity, frames: 4_800)
            let f = start == 0 ? 145.0 : 185.0
            let samples: [Int16] = (0..<4_800).map { sample in
                guard sample < 2_400 else { return 0 }
                let phase = 2 * Double.pi * Double(sample) / 16_000
                return Int16(96 * sin(f * phase) + 25 * sin(510 * phase))
            }
            let note = samples.withUnsafeBytes { Data($0) }
            pcm.append(note)
            input.continuation.yield(.init(timestamp: p.timestamp, audioData: note, duration: p.duration,
                source: p.source, sampleIdentity: p.sampleIdentity, systemAudioAdmission: p.systemAudioAdmission))
        }
        input.continuation.finish()
        XCTAssertTrue(AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(pcm, sampleRate: 16_000, channels: 1))
        try await recognizer.run(input: input.stream) { _ in }
        let inputs = await model.windows
        XCTAssertTrue(inputs.isEmpty)

        // These same two notes inside one grant do match the soft speech
        // heuristic. A chime must never cancel an already admitted saved pass.
        let saved = try await governor.acquire(.freshTranscription)
        let other = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let next = AsyncStream<CapturedAudio>.makeStream()
        let p = packet(0, value: 0, ids: identity, frames: 9_600)
        next.continuation.yield(.init(timestamp: p.timestamp, audioData: pcm, duration: p.duration,
            source: p.source, sampleIdentity: p.sampleIdentity, systemAudioAdmission: p.systemAudioAdmission))
        next.continuation.finish()
        try await other.run(input: next.stream) { _ in }
        let metrics = await other.metrics
        XCTAssertEqual(metrics.speechLikeWindows, 1)
        XCTAssertEqual(metrics.admissionDeferred, 1)
        XCTAssertFalse(saved.cancellation.isCancelled)
        await governor.release(saved)
        await governor.close()
    }

    func testOnsetIsLiveOnlyAndFullCadenceStillOwnsEveryOriginalSample() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let onset = expectation(description: "Words arrive before the rest of the first window")
        let model = RecordingWindowModel { onset.fulfill() }
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let observed = expectation(description: "Only the complete passage is eligible for saving")
        await recognizer.observeWindows { _, range, _, _ in
            XCTAssertEqual(range, 12_800..<38_400)
            observed.fulfill()
            return nil
        }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: input.stream) { _ in } }
        let identity = (UUID(), UUID(), Date())
        let silence = packet(0, value: 0, ids: identity, frames: 19_200)
        let leading = packet(19_200, value: 6_000, ids: identity, frames: 9_600)
        let rest = packet(28_800, value: 4_500, ids: identity, frames: 9_600)
        input.continuation.yield(silence)
        input.continuation.yield(leading)
        await fulfillment(of: [onset], timeout: 2)
        input.continuation.yield(rest)
        input.continuation.finish()
        try await run.value
        await fulfillment(of: [observed], timeout: 2)
        let pcm = await model.windows.map(\.pcm)
        let prefix = silence.audioData.suffix(6_400 * 2) + leading.audioData
        XCTAssertEqual(pcm, [Data(prefix), Data(prefix) + rest.audioData])
        await governor.close()
    }

    func testSustainedSpeechAtTheEndOfTheFirstCadenceWaitsForContext() async throws {
        try await assertOnsetContext(speechStart: 16_000, speechFrames: 28_800, source: .system)
    }

    func testSustainedSpeechAfterAQuietCadenceWaitsForContext() async throws {
        try await assertOnsetContext(speechStart: 25_600, speechFrames: 28_800, source: .microphone)
    }

    func testEOFDecodesAShortInterjectionOnItsOriginalClock() async throws {
        try await assertOnsetContext(speechStart: 16_000, speechFrames: 3_200, source: .system)
    }

    func testQuietCadenceLookbackKeepsFaintSpeechBeforeTheStrongOpening() async throws {
        // The first cadence ends with 200 ms at RMS 80. A second of
        // silence follows, so the new opening must extend the old lookback.
        try await assertOnsetContext(speechStart: 35_200, speechFrames: 28_800, source: .system,
            allowedStarts: 12_800...16_000, quietSample: { (16_000..<19_200).contains($0) ? 80 : 0 })
    }

    func testQuietCadenceRetainsAnEntireFaintSyllableOnBothTracks() async throws {
        // At RMS 150 for 200 ms, this syllable never trips the activity
        // gate. The usual 400 ms lookback would cut off its first 160 ms.
        for source in [AudioSource.microphone, .system] {
            try await assertOnsetContext(speechStart: 19_200, speechFrames: 28_800, source: source,
                allowedStarts: 6_400...10_240, expectedFirstSavedEnd: 38_400, quietLeadingCadence: true,
                quietSample: Self.faintSyllable)
        }
    }

    func testQuietCadenceKeepsTheUsualLookbackForAClickOrRoomNoise() async throws {
        try await assertOnsetContext(speechStart: 19_200, speechFrames: 28_800, source: .microphone,
            expectedFirstSavedEnd: 38_400, quietLeadingCadence: true,
            quietSample: { (10_240..<10_560).contains($0) ? 150 : 0 })
        try await assertOnsetContext(speechStart: 19_200, speechFrames: 28_800, source: .system,
            expectedFirstSavedEnd: 38_400, quietLeadingCadence: true,
            quietSample: { sample in
                let syllable = Self.faintSyllable(sample)
                return syllable != 0 ? syllable : (sample.isMultiple(of: 2) ? 80 : -80)
            })
    }

    func testQuietContextPreservesASyllableStraddlingTheLookbackEdge() async throws {
        // The first 135 frames alone are below the level of an entire hop.
        try await assertOnsetContext(speechStart: 19_200, speechFrames: 28_800, source: .microphone,
            allowedStarts: 12_480...12_665, expectedFirstSavedEnd: 38_400, quietLeadingCadence: true,
            quietSample: { frame in
                guard (12_665..<15_225).contains(frame) else { return 0 }
                return (frame / 40).isMultiple(of: 2) ? 150 : -150
            })
    }

    func testAlternatingInterferenceDoesNotExtendTheQuietLead() async throws {
        try await assertOnsetContext(speechStart: 19_200, speechFrames: 28_800, source: .system,
            expectedFirstSavedEnd: 38_400, quietLeadingCadence: true,
            quietSample: { frame in
                guard (10_240..<11_840).contains(frame) else { return 0 }
                return frame.isMultiple(of: 2) ? 150 : -150
            })
    }

    func testRetainedFaintContextDoesNotCrossRecordingGrants() async throws {
        for source in [AudioSource.microphone, .system] {
            try await assertOnsetContext(speechStart: 19_200, speechFrames: 28_800, source: source,
                allowedStarts: 19_200...19_200, expectedFirstSavedEnd: 38_400, quietLeadingCadence: true,
                newGrantAtSpeech: true, quietSample: Self.faintSyllable)
        }
    }

    private static func faintSyllable(_ sample: Int64) -> Int16 {
        guard (10_240..<13_440).contains(sample) else { return 0 }
        return (sample / 40).isMultiple(of: 2) ? 150 : -150
    }

    func testAQuietTailAloneDoesNotStartTheNextSpokenPhrase() async throws {
        // The last 400 ms has more energy than the preceding quiet. Taken
        // alone it crosses the full-input floor, but the native block has
        // no active 250 ms bin. The next consonant still needs context.
        try await assertOnsetContext(speechStart: 19_200, speechFrames: 28_800,
            source: .microphone, quietSample: { i in
                i < 12_800 ? 0 : (i.isMultiple(of: 2) ? 120 : -120)
            })
    }

    func testSteadyBackgroundSoundCannotMakeAClippedOpeningEligibleToSave() async throws {
        // Keep the uncertain low audio on the original clock, but never
        // admit just the first 200 ms of the stronger word to history.
        try await assertOnsetContext(speechStart: 16_000, speechFrames: 28_800, source: .microphone,
            allowedStarts: 0...0, quietSample: { $0.isMultiple(of: 2) ? 50 : -50 })
    }

    func testIsolatedTickDoesNotClaimTheSpeechOpening() async throws {
        try await assertOnsetContext(speechStart: 16_000, speechFrames: 28_800, source: .system,
            allowedStarts: 0...9_600, quietSample: { (8_000..<8_320).contains($0) ? 140 : 0 })
    }

    func testOneSecondCallbacksStillOpenBeforeTheThirdPacket() async throws {
        try await assertOnsetContext(speechStart: 16_000, speechFrames: 32_000, source: .system,
            packetFrames: 16_000, firstReadBy: 32_000, quietSample: { _ in 0 })
    }

    func testOneLookbackOfQuietStillGivesFastWordsOnTheUnshiftedClock() async throws {
        try await assertOnsetContext(speechStart: 6_400, speechFrames: 28_800, source: .system,
            firstReadBy: 16_000, quietSample: { _ in 0 })
    }

    func testShortLeadAfterQuietDoesNotShiftFollowingPassages() async throws {
        // The prior block has already kept its lookback. Another 200 ms
        // before the next word still leaves a full second to recognise.
        try await assertOnsetContext(speechStart: 22_400, speechFrames: 28_800, source: .microphone,
            allowedStarts: 12_800...12_800, expectedFirstSavedEnd: 38_400, quietSample: { _ in 0 })
    }

    func testQuarterSecondLeadDoesNotDelayTheFirstPreview() async throws {
        try await assertOnsetContext(speechStart: 4_000, speechFrames: 28_800, source: .system,
            allowedStarts: 0...0, quietSample: { _ in 0 })
    }

    private func assertOnsetContext(speechStart: Int64, speechFrames: Int64, source: AudioSource,
                                    allowedStarts: ClosedRange<Int64>? = nil, packetFrames: Int64 = 800,
                                    firstReadBy: Int64? = nil, expectedFirstSavedEnd: Int64? = nil,
                                    quietLeadingCadence: Bool = false, newGrantAtSpeech: Bool = false,
                                    quietSample: ((Int64) -> Int16)? = nil) async throws {
        let shortEnd = speechStart + 3_200
        let minimumOpeningEnd = speechStart + 8_800 // 550 ms of the spoken input
        let liveDeadline = firstReadBy ?? (speechStart + 14_400) // 900 ms on ordinary callbacks
        let expectedStart = max(0, speechStart - 6_400)
        let expectedStarts = allowedStarts ?? (expectedStart...expectedStart)
        let end = speechStart + speechFrames
        let shortInterjection = end == shortEnd
        let generation = UUID(), continuity = UUID(), origin = Date()
        let firstClock: UInt64 = 10_000_000_000
        // Vary the signal bytes so an omitted or replayed packet changes the model input.
        let samples = (0..<end).map { index -> Int16 in
            let value: Int16
            if index < speechStart {
                value = quietSample?(index) ?? Int16(index % 113 - 56)
            } else {
                value = Int16(5_000 + index % 173)
            }
            return value.littleEndian
        }
        let original = samples.withUnsafeBytes { Data($0) }
        let admission = source == .system ? fixtureAdmission : nil
        var packets: [CapturedAudio] = []
        for index in stride(from: 0, to: Int(end), by: Int(packetFrames)) {
            let offset = Int64(index)
            let count = min(packetFrames, end - offset)
            let id = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                startSample: offset, sampleCount: count, sampleRate: 16_000, approximateOrigin: origin)
            let position = firstClock + UInt64(index) * 62_500
            let anchor = AudioCaptureClockAnchor(sampleContinuousNanos: position,
                callbackContinuousNanos: position + UInt64(count) * 62_500,
                uncertaintyNanos: 19, nativePresentationValue: offset, nativePresentationTimescale: 16_000,
                nativeSampleRate: 16_000, nativeFrameCount: Int(count))
            let data = original.subdata(in: index * 2..<(index + Int(count)) * 2)
            packets.append(.init(timestamp: origin.addingTimeInterval(Double(offset) / 16_000),
                audioData: data, duration: Double(count) / 16_000, source: source,
                sampleIdentity: id, clockAnchor: anchor, systemAudioAdmission: admission))
        }

        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let firstInference = expectation(description: "The first model read receives the spoken input")
        let model = RecordingWindowModel { firstInference.fulfill() }
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: source)
        let saves = AsyncStream<Range<Int64>>.makeStream()
        let events = AsyncStream<VoiceRecognitionUpdate>.makeStream()
        let grant: LocalWindowedPreviewRecognizer.WindowGrant?
        if newGrantAtSpeech {
            let before = NativeMutationFence(), after = NativeMutationFence()
            grant = { identity, _ in identity.startSample < speechStart ? before : after }
        } else {
            grant = nil
        }
        await recognizer.observeWindows(grant: grant) { _, range, pcm, _ in
            XCTAssertEqual(pcm, original.subdata(in: Int(range.lowerBound * 2)..<Int(range.upperBound * 2)))
            saves.continuation.yield(range)
            return nil
        }

        let feed = OnsetPacketFeed(packets)
        let resumeFeed = AsyncStream<Void>.makeStream()
        let input = AsyncStream(unfolding: {
            let packet = await feed.next()
            let nextSample = packet?.sampleIdentity?.startSample ?? end
            if quietLeadingCadence && nextSample == speechStart {
                let metrics = await recognizer.metrics
                let decoded = await model.windows
                XCTAssertEqual(metrics.quietWindows, 1)
                XCTAssertEqual(metrics.onsetPreviews, 0)
                XCTAssertEqual(metrics.speechLikeWindows, 0)
                XCTAssertTrue(decoded.isEmpty)
            }
            if nextSample == shortEnd {
                // The recognizer is asking for more audio, so it has assembled all
                // 200 ms. Check admission before it sees later speech or EOF.
                let metrics = await recognizer.metrics
                XCTAssertEqual(metrics.onsetPreviews, 0, "200 ms has too little context for speculative decoding")
                XCTAssertEqual(metrics.speechLikeWindows, 0, "A cadence boundary alone cannot make a clipped opening saveable")
            }
            if nextSample == liveDeadline {
                for await _ in resumeFeed.stream {}
            }
            return packet
        })
        let run = Task {
            try await recognizer.run(input: input) { event in
                if case .update(let update) = event { events.continuation.yield(update) }
            }
        }
        await fulfillment(of: [firstInference], timeout: 2)
        resumeFeed.continuation.finish()
        do {
            try await run.value
        } catch {
            await governor.close()
            throw error
        }
        events.continuation.finish()
        saves.continuation.finish()
        let inputs = await model.windows.map(\.pcm)
        await governor.close()

        var updates = [VoiceRecognitionUpdate]()
        for await update in events.stream { updates.append(update) }
        let opening = try XCTUnwrap(updates.first)
        let final = try XCTUnwrap(updates.last)
        let start = opening.startSample
        XCTAssertTrue(expectedStarts.contains(start), "Opening at \(start) must retain the original lead in \(expectedStarts)")
        guard 0 <= start, start <= opening.endSample, opening.endSample <= end else {
            XCTFail("Opening range must lie inside the original audio")
            return
        }
        if shortInterjection {
            XCTAssertEqual(opening.endSample, end)
        } else {
            XCTAssertGreaterThanOrEqual(opening.endSample, minimumOpeningEnd)
            XCTAssertLessThanOrEqual(opening.endSample, liveDeadline)
        }
        XCTAssertEqual(final.startSample, start)
        XCTAssertEqual(final.endSample, end)
        let callbackEnd = min(end, (start / packetFrames + 1) * packetFrames)
        for update in updates {
            XCTAssertEqual(update.startSample, start)
            XCTAssertEqual(update.source.recordingGeneration, generation)
            XCTAssertEqual(update.source.continuityID, continuity)
            XCTAssertEqual(update.source.approximateOrigin, origin)
            XCTAssertEqual(update.timing?.tapContinuousNanos, firstClock + UInt64(start) * 62_500)
            XCTAssertEqual(update.timing?.callbackContinuousNanos, firstClock + UInt64(callbackEnd) * 62_500)
            XCTAssertEqual(update.timing?.uncertaintyNanos, 19)
            XCTAssertFalse(update.isFinal)
        }
        let openingPCM = original.subdata(in: Int(start * 2)..<Int(opening.endSample * 2))
        let completePCM = original.subdata(in: Int(start * 2)..<Int(end * 2))
        XCTAssertEqual(inputs.first, openingPCM)
        XCTAssertEqual(inputs.last, completePCM)
        XCTAssertEqual(inputs.filter { $0 == completePCM }.count, 1)
        if quietLeadingCadence {
            XCTAssertLessThanOrEqual(inputs.count, 3, "At most one quick read, one cadence read and one final revision")
            XCTAssertEqual(inputs, updates.map { update in
                original.subdata(in: Int(update.startSample * 2)..<Int(update.endSample * 2))
            })
        }

        var saved = [Range<Int64>]()
        for await range in saves.stream { saved.append(range) }
        if let expectedFirstSavedEnd { XCTAssertEqual(saved.first, start..<expectedFirstSavedEnd) }
        XCTAssertEqual(saved.last, start..<end)
        XCTAssertTrue(saved.allSatisfy { $0.lowerBound == start && $0.upperBound >= (shortInterjection ? end : minimumOpeningEnd) })
    }

    func testPostCutSpeechProducesALiveOnlyOpeningBeforeTheNextFullBlock() async throws {
        for source in [AudioSource.microphone, .system] {
            let governor = BackgroundProcessingGovernor(observeSystem: false)
            await governor.updateEnvironment(.init(idleSeconds: 0))
            let model = RecordingWindowModel()
            let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: source)
            let ids = (UUID(), UUID(), Date())
            let first = expectation(description: "The original five-second passage completed")
            let carried = expectation(description: "The new passage did not have to wait through another full block")
            let saved = AsyncStream<Range<Int64>>.makeStream()
            await recognizer.observeWindows { _, range, _, _ in
                saved.continuation.yield(range)
                return nil
            }
            let input = AsyncStream<CapturedAudio>.makeStream()
            let run = Task {
                try await recognizer.run(input: input.stream) { event in
                    guard case .update(let update) = event else { return }
                    if update.startSample == 0, update.endSample == 80_000 { first.fulfill() }
                    if update.startSample == 80_000, update.endSample == 100_000 {
                        XCTAssertNil(update.excerptGrant)
                        carried.fulfill()
                    }
                }
            }
            // The five-second cut leaves one second in the next passage.
            // Hold delivery at the first whole activity probe after this cut.
            let prior = packet(0, value: 5_000, ids: ids, source: source, frames: 80_000)
            let start = packet(80_000, value: 3_000, ids: ids, source: source, frames: 16_000)
            let speech = packet(96_000, value: 7_000, ids: ids, source: source, frames: 4_000)
            let rest = packet(100_000, value: 6_000, ids: ids, source: source, frames: 15_200)
            input.continuation.yield(prior)
            input.continuation.yield(start)
            await fulfillment(of: [first], timeout: 2)
            input.continuation.yield(speech)
            await fulfillment(of: [carried], timeout: 2)
            input.continuation.yield(rest)
            input.continuation.finish()
            try await run.value
            saved.continuation.finish()
            var ranges = [Range<Int64>]()
            for await range in saved.stream { ranges.append(range) }
            XCTAssertEqual(ranges.filter { $0.lowerBound == 80_000 }, [80_000..<115_200])
            let expected = start.audioData + speech.audioData
            let pcm = await model.windows.map(\.pcm)
            XCTAssertEqual(pcm.filter { $0 == expected }.count, 1)
            XCTAssertEqual(pcm.last, expected + rest.audioData)
            let metrics = await recognizer.metrics
            XCTAssertEqual(metrics.onsetPreviews, 1)
            await governor.close()
        }
    }

    func testOptionalPostCutReadingDoesNotQueueBehindTheOtherTrack() async throws {
        let shared = LocalWindowedPreviewModel { RecordingWindowModel() }
        let first = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let held = Task {
            try await shared.withTurn(for: .microphone) {
                first.continuation.finish()
                for await _ in release.stream {}
                return nil
            }
        }
        for await _ in first.stream {}
        let skipped = expectation(description: "The extra read yields while the microphone owns the model")
        let other = Task {
            _ = try await shared.withTurn(for: .system, onlyIfIdle: true) {
                XCTFail("The opportunistic read must not wait for a busy decoder")
                return nil
            }
            skipped.fulfill()
        }
        await fulfillment(of: [skipped], timeout: 2)
        let waiters = await shared.waitingSources
        XCTAssertTrue(waiters.isEmpty)
        release.continuation.finish()
        _ = try await held.value
        try await other.value
    }

    func testQuietCarriedTailAndSingleClickDoNotBuyAnotherPreview() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let input = AsyncStream<CapturedAudio>.makeStream()
        let ids = (UUID(), UUID(), Date())
        let finished = expectation(description: "First passage")
        let run = Task {
            try await recognizer.run(input: input.stream) { event in
                guard case .update(let update) = event else { return }
                if update.endSample == 80_000 { finished.fulfill() }
            }
        }
        input.continuation.yield(packet(0, value: 4_000, ids: ids, frames: 80_000))
        input.continuation.yield(packet(80_000, value: 5, ids: ids, frames: 16_000))
        await fulfillment(of: [finished], timeout: 2)
        input.continuation.yield(packet(96_000, value: Int16.max, ids: ids, frames: 1))
        input.continuation.yield(packet(96_001, value: 5, ids: ids, frames: 3_999))
        input.continuation.finish()
        try await run.value
        let metrics = await recognizer.metrics
        XCTAssertEqual(metrics.onsetPreviews, 0)
        await governor.close()
    }

    func testUnspokenWideningDecodeKeepsTheLivePrefixAndLeavesNoDraft() async throws {
        for widerText in ["(music)", "...?!", "[decode_error]"] {
            let result = try await widenSpokenPrefix(with: widerText)
            XCTAssertEqual(result.liveText, ["Review the quote"], widerText)
            XCTAssertNil(result.excerpt, widerText)
            XCTAssertEqual(result.metrics.blankResults, 1, widerText)
            XCTAssertEqual(result.metrics.submittedResults, 1, widerText)
        }
    }

    func testRunawayWiderDecodeCannotOverwriteLiveOrSupplyAnExcerpt() async throws {
        for loop in [
            "We saw " + String(repeating: "a little bit of ", count: 53) + "that.",
            String(repeating: "Wait, wait. WAIT! wait? ", count: 4),
        ] {
            let result = try await widenSpokenPrefix(with: loop)
            XCTAssertTrue(result.liveText == ["Review the quote"])
            XCTAssertTrue(result.excerpt == nil)
            XCTAssertEqual(result.metrics.submittedResults, 1)
            XCTAssertEqual(result.metrics.blankResults, 0)
            XCTAssertEqual(result.metrics.rejectedDecoderLoops, 1)
        }
    }

    func testOnlySustainedRepetitionAtAnImpossibleRateCountsAsALoop() {
        let repeated = String(repeating: "one two three four ", count: 4)
        XCTAssertTrue(LocalWindowedPreviewRecognizer.isDecoderLoop(repeated, frames: 19_200, sampleRate: 16_000))
        XCTAssertFalse(LocalWindowedPreviewRecognizer.isDecoderLoop(repeated, frames: 80_000, sampleRate: 16_000))
        XCTAssertFalse(LocalWindowedPreviewRecognizer.isDecoderLoop(repeated, frames: 25_600, sampleRate: 16_000))
        let punctuated = repeated + "... !!! ? . ,"
        XCTAssertFalse(LocalWindowedPreviewRecognizer.isDecoderLoop(punctuated, frames: 32_000, sampleRate: 16_000))
        let varied = (1...32).map(String.init).joined(separator: " ")
        XCTAssertFalse(LocalWindowedPreviewRecognizer.isDecoderLoop(varied, frames: 19_200, sampleRate: 16_000))
    }

    func testWideningDecodeWithSpeechStillUpdatesLiveAndTheSavedDraft() async throws {
        for widerText in ["(music) keep this", "Review the revised quote",
                          "Check one two, check one two, check one two.",
                          "Peter Piper picked a peck of pickled peppers. Peter Piper picked a peck of pickled peppers."] {
            let result = try await widenSpokenPrefix(with: widerText)
            XCTAssertEqual(result.liveText.count, 2, widerText)
            XCTAssertEqual(result.liveText.first, "Review the quote", widerText)
            let updatedText = try XCTUnwrap(result.liveText.last)
            if widerText == "(music) keep this" {
                XCTAssertTrue(updatedText.contains("keep this"))
            } else {
                XCTAssertEqual(updatedText, widerText)
            }
            XCTAssertEqual(result.excerpt?.text, updatedText, widerText)
            XCTAssertEqual(result.excerpt?.sourceWindows, [0..<19_200], widerText)
            XCTAssertEqual(result.metrics.blankResults, 0, widerText)
            XCTAssertEqual(result.metrics.submittedResults, 2, widerText)
        }
    }

    private func widenSpokenPrefix(with widerText: String) async throws -> (
        liveText: [String], excerpt: WindowedRecordingExcerpt?, metrics: LocalWindowedPreviewMetrics
    ) {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel(responses: ["Review the quote", widerText])
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: .microphone)
        let excerpts = WindowedRecordingExcerpts(storeID: UUID())
        let lane = NativeMutationFence()
        await recognizer.observeWindows { identity, samples, pcm, output in
            XCTAssertEqual(samples, 0..<19_200)
            let completion = excerpts.submit(identity: identity, samples: samples, pcm: pcm,
                                              source: .microphone, lane: lane, output: output)
            XCTAssertNotNil(completion, "The wider decode must be eligible to save if it returns words")
            return completion
        }

        let ids = (UUID(), UUID(), Date())
        let opening = packet(0, value: 6_000, ids: ids, source: .microphone, frames: 9_600)
        let rest = packet(9_600, value: 4_500, ids: ids, source: .microphone, frames: 9_600)
        let originalPCM = opening.audioData + rest.audioData
        let source = LiveAudioSampleIdentity(recordingGeneration: ids.0, continuityID: ids.1,
            startSample: 0, sampleCount: 19_200, sampleRate: 16_000, approximateOrigin: ids.2)
        let original = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/batch_fixture.m4a",
            encodedSHA256: String(repeating: "a", count: 64), frameCount: 19_200, source: .microphone,
            sampleRate: 16_000, channels: 1, ranges: [.init(source: source, batchStartSample: 0)], mappingIncomplete: false))
        let input = AsyncStream<CapturedAudio>.makeStream()
        let live = AsyncStream<VoiceRecognitionUpdate>.makeStream()
        let prefix = expectation(description: "The speculative prefix reaches Live before more audio arrives")
        let run = Task {
            try await recognizer.run(input: input.stream) { event in
                guard case .update(let update) = event else { return }
                live.continuation.yield(update)
                if update.endSample == 9_600 { prefix.fulfill() }
            }
        }
        input.continuation.yield(opening)
        await fulfillment(of: [prefix], timeout: 2)
        input.continuation.yield(rest)
        input.continuation.finish()
        do {
            try await run.value
        } catch {
            await governor.close()
            throw error
        }
        live.continuation.finish()
        await governor.close()

        let inputs = await model.windows.map(\.pcm)
        XCTAssertEqual(inputs, [opening.audioData, originalPCM], "The wider decode must re-read the spoken prefix")
        var liveText: [String] = []
        for await update in live.stream { liveText.append(update.text) }
        return (liveText, excerpts.take(for: original, originalPCM: originalPCM), await recognizer.metrics)
    }

    func testRoomToneSkipsInferenceAndFourHundredMillisecondsReturnAtSpeechOnset() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0, lowPowerMode: true, systemAllowsProcessing: false))
        let saved = try await governor.acquire(.freshTranscription)
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let identity = (UUID(), UUID(), Date())
        // A short probe can exceed the full-block RMS floor without meeting
        // the active-window threshold or making the whole block audible.
        let faint = packet(0, value: 115, ids: identity, frames: 4_000)
        let roomTone = packet(4_000, value: 14, ids: identity, frames: 15_200)
        let quietPCM = faint.audioData + roomTone.audioData
        let loud = packet(19_200, value: 7_500, ids: identity)
        let sourceBytes = quietPCM + loud.audioData
        let input = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: input.stream) { _ in } }
        input.continuation.yield(faint)
        input.continuation.yield(roomTone)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await recognizer.metrics.quietWindows == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let quietWindows = await recognizer.metrics.quietWindows
        XCTAssertEqual(quietWindows, 1)
        XCTAssertFalse(saved.cancellation.isCancelled, "A faint 250 ms transient in a quiet block must leave saved work alone")
        await governor.release(saved)
        input.continuation.yield(loud)
        input.continuation.finish()
        try await run.value
        let inputs = await model.windows
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs.first?.pcm, quietPCM.suffix(6_400 * 2) + loud.audioData)
        XCTAssertEqual(inputs.first?.threads, 1, "The actual Low Power fresh governor grant allows one thread")
        XCTAssertEqual(faint.audioData + roomTone.audioData + loud.audioData, sourceBytes)
        let completed = await governor.snapshot()
        XCTAssertNil(completed.activeKind)
        await governor.close()
    }

    func testExplicitTranscriptionKeepsItsPermitAndNextFreshWindowIsEligible() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let held = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.acquire(.freshTranscription)
        }
        let model = RecordingWindowModel(), identity = (UUID(), UUID(), Date())
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, windowFrames: 16_000,
                                                       admissionTimeout: .milliseconds(30))
        let pair = AsyncStream<CapturedAudio>.makeStream()
        pair.continuation.yield(packet(0, value: 5_000, ids: identity))
        pair.continuation.finish()
        try await recognizer.run(input: pair.stream) { _ in }
        let deferred = await model.windows
        XCTAssertTrue(deferred.isEmpty)
        XCTAssertFalse(held.cancellation.isCancelled)
        let status = await governor.snapshot()
        XCTAssertEqual(status.activeKind, .freshTranscription)
        await governor.release(held)
        let next = AsyncStream<CapturedAudio> { $0.yield(packet(16_000, value: 5_000, ids: identity)); $0.finish() }
        try await recognizer.run(input: next) { _ in }
        let processed = await model.windows
        XCTAssertEqual(processed.count, 1)
        let drained = await governor.snapshot()
        XCTAssertNil(drained.activeKind)
        await governor.close()
    }

    func testContinuousLocalPreviewProvidesFreshSavedSpeechATurnOnlyWithThePackagedWarmCPUModel() async throws {
        // An empty reply is deliberately common here. Waiting for recognised
        // words would permanently defer the exact recording we need to check.
        for sources in [[AudioSource.microphone], [.system], [.microphone, .system]] {
            for eligible in [true, false] {
                try await exerciseContinuousPreview(sources: sources, eligible: eligible)
            }
        }
    }

    private func exerciseContinuousPreview(sources: [AudioSource], eligible: Bool) async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(),
                                                     monotonicNow: { clock.now })
        let modelURL = URL(fileURLWithPath: #filePath)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "io.retrace.test.\(UUID())"))
        let selection = LivePreviewDecoderSelection.read(from: defaults, configuredPath: modelURL.path)
        let decoder = RecordingWindowModel(responses: Array(repeating: "", count: 100))
        let model = LocalWindowedPreviewModel(selection: { selection }, makeDecoder: { _, _ in decoder })
        let readers = sources.map { source in
            LocalWindowedPreviewRecognizer(model: model, governor: governor, source: source,
                                           includedPreviewModel: eligible ? modelURL : nil)
        }
        let inputs = sources.map { _ in AsyncStream<CapturedAudio>.makeStream() }
        let ids = sources.map { _ in (UUID(), UUID(), Date()) }
        let routes = sources.map { _ in NativeMutationFence() }
        let runs = zip(readers, inputs).map { reader, input in
            Task { try await reader.run(input: input.stream) { _ in } }
        }
        clock.advance(1)
        let initial = ResourceUsageSnapshot(observedAt: Date(), sampleUptime: clock.now, cpuPercent: 60,
            systemCPUPercent: 25, systemFiveSecondCPUPercent: 25, logicalCoreCount: 10,
            oneMinute: .init(cpuPercent: 60, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)
        await governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: initial))
        await governor.livePreviewSpeechWindowArrived()
        let saved = Task { try await governor.acquire(.freshTranscription) }
        defer {
            saved.cancel()
            for input in inputs { input.continuation.finish() }
            for run in runs { run.cancel() }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while await governor.snapshot().waitingCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        for index in 0..<33 {
            clock.advance(1.2)
            let sample = ResourceUsageSnapshot(observedAt: Date(), sampleUptime: clock.now, cpuPercent: 60,
                systemCPUPercent: 25, systemFiveSecondCPUPercent: 25, logicalCoreCount: 10,
                oneMinute: .init(cpuPercent: 60, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)
            await governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: sample))
            for (track, reader) in readers.enumerated() {
                let previous = await reader.metrics.inferenceCompleted
                inputs[track].continuation.yield(packet(Int64(index * 19_200), value: 5_000, ids: ids[track],
                    source: sources[track], frames: 19_200, microphoneRoute: routes[track]))
                while await reader.metrics.inferenceCompleted == previous, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            if ContinuousClock.now >= deadline { break }
        }
        let active = await governor.snapshot()
        XCTAssertEqual(active.activeKind == .freshTranscription, eligible)
        if active.activeKind != .freshTranscription { saved.cancel() }
        if let granted = try? await saved.value {
            if eligible { XCTAssertFalse(granted.cancellation.isCancelled) }
            await governor.release(granted)
        }
        for input in inputs { input.continuation.finish() }
        for run in runs { try await run.value }
        for reader in readers {
            let metrics = await reader.metrics
            XCTAssertGreaterThanOrEqual(metrics.inferenceCompleted, 33)
            XCTAssertEqual(metrics.admissionDeferred, 0)
            XCTAssertEqual(metrics.governorCancelled, 0)
        }
        await governor.close()
    }

    func testClosingMicrophoneDuringLocalDecodeDropsTheBufferedResult() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let hardware = NativeMutationFence()
        let service = RecordingWindowModel(firstInference: { hardware.invalidate() })
        let reader = LocalWindowedPreviewRecognizer(service: service, governor: governor, source: .microphone,
                                                   windowFrames: 16_000)
        let sample = packet(0, value: 5_000, ids: (UUID(), UUID(), Date()), source: .microphone,
                            microphoneRoute: hardware)
        let stream = AsyncStream<CapturedAudio> { $0.yield(sample); $0.finish() }
        try await reader.run(input: stream) { event in
            if case .update = event { XCTFail("A retired input cannot deliver a buffered update") }
        }
        let metrics = await reader.metrics
        XCTAssertEqual(metrics.inferenceStarted, 1)
        XCTAssertEqual(metrics.submittedResults, 0)
        XCTAssertEqual(metrics.privacyRevoked, 1)
        await governor.close()
    }

    func testAudibleOpeningGivesSavedDecoderTimeToReleaseBeforeFirstLiveWindow() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let savedPermit = try await governor.acquire(.freshTranscription)
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: .microphone)
        let input = AsyncStream<CapturedAudio>.makeStream()
        let identity = (UUID(), UUID(), Date())
        let run = Task { try await recognizer.run(input: input.stream) { _ in } }
        let opening = packet(0, value: 5_000, ids: identity, source: .microphone, frames: 4_000)
        input.continuation.yield(opening)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !savedPermit.cancellation.isCancelled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(savedPermit.cancellation.isCancelled, "The first 250 ms of speech should preempt automatic saved work")
        let inputsBeforeFullWindow = await model.windows
        XCTAssertTrue(inputsBeforeFullWindow.isEmpty, "The decoder still needs the full opening window")
        let held = await governor.snapshot()
        XCTAssertEqual(held.activeKind, .freshTranscription, "Cancellation must wait for the native owner to return")
        await governor.release(savedPermit)

        let rest = packet(4_000, value: 6_000, ids: identity, source: .microphone, frames: 15_200)
        input.continuation.yield(rest)
        input.continuation.finish()
        try await run.value
        let decoded = await model.windows
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first?.pcm, opening.audioData + rest.audioData)
        let deferred = await recognizer.metrics.admissionDeferred
        XCTAssertEqual(deferred, 0)
        await governor.close()
    }

    func testConsecutiveLiveSpeechParksSavedWorkUntilQuietAndCanInterruptItsRetry() async throws {
        let clock = QuietGrantClock()
        let governor = BackgroundProcessingGovernor(scheduler: ConsumableBackgroundGrant(), monotonicNow: { clock.now })
        let environment = BackgroundProcessingEnvironment(idleSeconds: 600)
        await governor.updateEnvironment(environment)
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: .microphone,
                                                        windowFrames: 16_000, admissionTimeout: .milliseconds(200))
        let identity = (UUID(), UUID(), Date())
        func window(_ offset: Int64, value: Int16 = 5_000) -> AsyncStream<CapturedAudio> {
            let input = packet(offset, value: value, ids: identity, source: .microphone)
            return AsyncStream { $0.yield(input); $0.finish() }
        }
        func interrupt(_ permit: BackgroundProcessingPermit, with input: AsyncStream<CapturedAudio>) async throws {
            let before = await model.windows.count
            let preview = Task { try await recognizer.run(input: input) { _ in } }
            // Keep the saved native operation held until its callback sees cancellation.
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !permit.cancellation.isCancelled, await recognizer.metrics.admissionDeferred == 0,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertTrue(permit.cancellation.isCancelled)
            let held = await governor.snapshot()
            XCTAssertEqual(held.activeKind, .freshTranscription)
            let beforeReturn = await model.windows.count
            XCTAssertEqual(beforeReturn, before, "Preview cannot enter until native work has returned")
            await governor.release(permit)
            try await preview.value
        }

        let saved = try await governor.acquire(.freshTranscription)
        try await interrupt(saved, with: window(0))
        let retry = Task { try await governor.acquire(.freshTranscription) }
        let queuedDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await governor.snapshot().waitingCount == 0, ContinuousClock.now < queuedDeadline { await Task.yield() }
        for offset in 1...4 {
            clock.advance(1.2)
            await governor.updateEnvironment(environment)
            let parked = await governor.snapshot()
            XCTAssertNil(parked.activeKind)
            XCTAssertEqual(parked.waitingCount, 1, "One parked retry, even on an otherwise idle Mac")
            try await recognizer.run(input: window(Int64(offset * 16_000))) { _ in }
        }
        clock.advance(BackgroundProcessingGovernor.liveSpeechQuietSeconds - 0.1)
        try await recognizer.run(input: window(80_000, value: 0)) { _ in }
        await governor.updateEnvironment(environment)
        let beforeQuiet = await governor.snapshot()
        XCTAssertNil(beforeQuiet.activeKind)
        clock.advance(0.2)
        await governor.updateEnvironment(environment)
        let afterQuiet = await governor.snapshot()
        guard afterQuiet.activeKind == .freshTranscription else {
            retry.cancel(); _ = try? await retry.value
            await governor.close()
            return XCTFail("Quiet PCM must allow the waiting saved recording to resume")
        }
        let resumed = try await retry.value
        try await interrupt(resumed, with: window(96_000))
        let final = await recognizer.metrics
        XCTAssertEqual(final.quietWindows, 1)
        XCTAssertEqual(final.submittedResults, 6)
        XCTAssertEqual(final.admissionDeferred, 0)
        clock.advance(BackgroundProcessingGovernor.liveSpeechQuietSeconds + 0.1)
        let lastRetry = try await governor.tryAcquire(.freshTranscription)
        let completed = try XCTUnwrap(lastRetry)
        XCTAssertFalse(completed.cancellation.isCancelled)
        await governor.release(completed)
        await governor.close()
    }

    func testLookbackKeepsNativeCallbackForTheExactFirstReplayedSample() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let recognizer = LocalWindowedPreviewRecognizer(service: RecordingWindowModel(), governor: governor,
                                                       windowFrames: 16_000)
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let id = (UUID(), UUID(), Date())
        let origin: UInt64 = 1_000_000_000
        for start in stride(from: 0, to: 32_000, by: 800) {
            let samples = [Int16](repeating: start < 16_000 ? 2 : 6_000, count: 800)
            pair.continuation.yield(.init(timestamp: id.2, audioData: samples.withUnsafeBytes { Data($0) },
                duration: 0.05, source: .system, sampleIdentity: .init(recordingGeneration: id.0, continuityID: id.1,
                    startSample: Int64(start), sampleCount: 800, sampleRate: 16_000, approximateOrigin: id.2),
                clockAnchor: .init(sampleContinuousNanos: origin + UInt64(start) * 62_500,
                    callbackContinuousNanos: origin + UInt64(start + 800) * 62_500, uncertaintyNanos: 0,
                    nativePresentationValue: Int64(start), nativePresentationTimescale: 16_000,
                    nativeSampleRate: 16_000, nativeFrameCount: 800), systemAudioAdmission: fixtureAdmission))
        }
        pair.continuation.finish()
        let updates = AsyncStream<VoiceRecognitionUpdate>.makeStream()
        try await recognizer.run(input: pair.stream) { event in
            if case .update(let update) = event { updates.continuation.yield(update) }
        }
        updates.continuation.finish()
        var iterator = updates.stream.makeAsyncIterator()
        let value = await iterator.next()
        XCTAssertEqual(value?.startSample, 9_600)
        XCTAssertEqual(value?.timing?.tapContinuousNanos, origin + 9_600 * 62_500)
        XCTAssertEqual(value?.timing?.callbackContinuousNanos, origin + 10_400 * 62_500)
        await governor.close()
    }

    func testSlowColdModelKeepsFastOpeningAndCoversEverySampleOfSustainedSpeech() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let gate = AsyncStream<Void>.makeStream()
        let model = RecordingWindowModel {
            for await _ in gate.stream { break }
        }
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, windowFrames: 16_000)
        let packets = AsyncStream<CapturedAudio>.makeStream()
        let identity = (UUID(), UUID(), Date())
        let inference = Task { try await recognizer.run(input: packets.stream) { _ in } }
        packets.continuation.yield(packet(0, value: 1_000, ids: identity))
        let firstDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await model.windows.isEmpty, ContinuousClock.now < firstDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await model.windows.count
        XCTAssertEqual(started, 1)
        for i in 1...4 {
            packets.continuation.yield(packet(Int64(i * 16_000), value: Int16((i + 1) * 1_000), ids: identity))
        }
        packets.continuation.finish()
        let assemblyDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await recognizer.metrics.speechLikeWindows < 5, ContinuousClock.now < assemblyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        gate.continuation.finish()
        try await inference.value
        let decoded = await model.windows.map(\.pcm)
        var original = Data()
        for index in 0..<5 {
            let offset = Int64(index) * 16_000
            let level = Int16((index + 1) * 1_000)
            let next = packet(offset, value: level, ids: identity)
            original.append(next.audioData)
        }
        let first = packet(0, value: 1_000, ids: identity).audioData
        XCTAssertEqual(decoded.first, first,
                       "First words still reach the decoder after the first activity block")
        XCTAssertEqual(decoded.last, original, "The next draft must contain the middle of the sentence as well as the ending")
        let metrics = await recognizer.metrics
        XCTAssertEqual(metrics.speechLikeWindows, 5)
        XCTAssertEqual(metrics.supersededPendingWindows, 3)
        XCTAssertEqual(metrics.submittedResults, 2)
        await governor.close()
    }

    func testFiveSecondPassageCanBeReservedBeforeTheNextActivityBlockFills() async throws {
        try await exercisePreparedFiveSecondPassage(cancel: false)
    }

    func testCancellingPreparedFiveSecondPassageWithdrawsItsReservation() async throws {
        try await exercisePreparedFiveSecondPassage(cancel: true)
    }

    func testPressureWithdrawsTheFiveSecondReservationWithNoMorePackets() async throws {
        try await exercisePreparedFiveSecondPassage(cancel: false, pressure: true)
    }

    private func exercisePreparedFiveSecondPassage(cancel: Bool, pressure: Bool = false) async throws {
        let identity = (UUID(), UUID(), Date())
        let prefixFrames: Int64 = 76_800
        let limit: Int64 = 80_000
        let end: Int64 = 99_200
        let cadence = stride(from: Int64(0), to: prefixFrames, by: 19_200).enumerated().map { index, offset in
            packet(offset, value: Int16(5_000 + index * 100), ids: identity, source: .microphone, frames: 19_200)
        }
        let prefixPCM = cadence.reduce(into: Data()) { $0.append($1.audioData) }
        let tail = packet(prefixFrames, value: 5_400, ids: identity, source: .microphone, frames: Int(limit - prefixFrames))
        let limitPCM = prefixPCM + tail.audioData
        let continued = packet(limit, value: 5_400, ids: identity, source: .microphone, frames: Int(end - limit))

        func committedBatch(_ id: Int64, frames: Int64) throws -> NativeFirstPassBatch {
            let source = LiveAudioSampleIdentity(recordingGeneration: identity.0, continuityID: identity.1,
                startSample: 0, sampleCount: frames, sampleRate: 16_000, approximateOrigin: identity.2)
            return try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: "audio/batch_\(id).m4a",
                encodedSHA256: String(repeating: "a", count: 64), frameCount: frames, source: .microphone,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: source, batchStartSample: 0)], mappingIncomplete: false))
        }
        let prefixBatch = try committedBatch(1, frames: prefixFrames)
        let limitBatch = try committedBatch(2, frames: limit)
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let decoderEntered = expectation(description: "The exact input starts decoding before the next cadence")
        let decoderGate = AsyncStream<Void>.makeStream()
        await model.observeInputs { pcm in
            guard pcm.count == limitPCM.count else { return }
            XCTAssertEqual(pcm, limitPCM)
            decoderEntered.fulfill()
            for await _ in decoderGate.stream {}
        }
        let ledger = WindowedRecordingExcerpts(storeID: UUID())
        let lane = NativeMutationFence()
        let registrations = AsyncStream<Range<Int64>>.makeStream()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: .microphone)
        await recognizer.observeWindows(grant: { _, _ in lane }) { source, samples, pcm, output in
            let completion = ledger.submit(identity: source, samples: samples, pcm: pcm, source: .microphone,
                                           lane: lane, output: output)
            if samples == 0..<limit {
                XCTAssertEqual(pcm, limitPCM)
                XCTAssertNotNil(completion)
            }
            registrations.continuation.yield(samples)
            return completion
        }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let prefixReady = expectation(description: "The 4.8-second hypothesis returns before the last 200 ms arrive")
        let live = AsyncStream<Range<Int64>>.makeStream()
        let run = Task {
            try await recognizer.run(input: input.stream) { event in
                guard case .update(let words) = event else { return }
                live.continuation.yield(words.startSample..<words.endSample)
                if words.startSample == 0, words.endSample == prefixFrames { prefixReady.fulfill() }
            }
        }

        do {
            for block in cadence { input.continuation.yield(block) }
            await fulfillment(of: [prefixReady], timeout: 2)
            input.continuation.yield(tail)
            await fulfillment(of: [decoderEntered], timeout: 2)

            let prefix = ledger.take(for: prefixBatch, originalPCM: prefixPCM)
            XCTAssertEqual(prefix?.sourceWindows, [0..<prefixFrames])
            let arrival = try XCTUnwrap(ledger.awaitWindow(for: limitBatch, originalPCM: limitPCM),
                "The recording must be able to reserve the exact five-second input before more samples arrive")
            if cancel {
                run.cancel()
            } else if pressure {
                await recognizer.setResourcePressure(true)
            } else {
                input.continuation.yield(continued)
            }
            decoderGate.continuation.finish()
            if !pressure { input.continuation.finish() }

            let delivered = expectation(description: "The reserved result is delivered or withdrawn when the preview ends")
            let reading = Task {
                let result = await arrival.result()
                delivered.fulfill()
                return result
            }
            await fulfillment(of: [delivered], timeout: 2)
            reading.cancel()
            let excerpt = await reading.value
            if pressure { input.continuation.finish() }
            do {
                try await run.value
                XCTAssertFalse(cancel, "The preview should return a cancellation error")
            } catch is CancellationError where cancel {}
            if cancel || pressure {
                XCTAssertNil(excerpt)
                XCTAssertNil(ledger.awaitWindow(for: limitBatch, originalPCM: limitPCM))
                XCTAssertNil(ledger.take(for: limitBatch, originalPCM: limitPCM))
            } else {
                XCTAssertEqual(excerpt?.sourceWindows, [0..<limit])
                XCTAssertEqual(excerpt?.text, "Authored preview")
            }
        } catch {
            run.cancel()
            decoderGate.continuation.finish()
            input.continuation.finish()
            _ = try? await run.value
            await governor.close()
            throw error
        }

        registrations.continuation.finish()
        live.continuation.finish()
        var registered: [Range<Int64>] = []
        for await range in registrations.stream { registered.append(range) }
        XCTAssertEqual(registered.filter { $0 == 0..<limit }.count, 1)
        let decoderInputs = await model.windows
        XCTAssertEqual(decoderInputs.filter { $0.pcm == limitPCM }.count, 1)
        var published: [Range<Int64>] = []
        for await range in live.stream { published.append(range) }
        XCTAssertEqual(published.filter { $0 == 0..<limit }.count, cancel || pressure ? 0 : 1)
        if !cancel && !pressure {
            XCTAssertEqual(published.last, limit..<end)
            XCTAssertEqual(decoderInputs.last?.pcm, continued.audioData)
        }
        await governor.close()
    }

    func testQuietConsonantAtTheFiveSecondBoundaryStaysWithTheOpening() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let decoder = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let identity = (UUID(), UUID(), Date())
        let input = AsyncStream<CapturedAudio>.makeStream()
        // A fading consonant straddles the last full 1.2 s block. A local
        // minimum before 4.8 s is not a pause between two words.
        var pcm = Data()
        for (start, count, value) in [(0, 76_320, 900), (76_320, 160, 9), (76_480, 320, 15),
                                      (76_800, 1_280, 6), (78_080, 17_920, 0)] {
            let p = packet(Int64(start), value: Int16(value), ids: identity, frames: count)
            pcm.append(p.audioData)
            input.continuation.yield(p)
        }
        input.continuation.finish()
        let results = AsyncStream<VoiceRecognitionUpdate>.makeStream()
        try await decoder.run(input: input.stream) { event in
            if case .update(let update) = event { results.continuation.yield(update) }
        }
        results.continuation.finish()
        var delivered: [VoiceRecognitionUpdate] = []
        for await item in results.stream { delivered.append(item) }
        let windows = await model.windows
        await governor.close()
        let last = try XCTUnwrap(delivered.last)
        XCTAssertEqual(last.startSample, 0)
        XCTAssertGreaterThanOrEqual(last.endSample, 78_080)
        XCTAssertLessThanOrEqual(last.endSample, 80_000)
        XCTAssertEqual(windows.last?.pcm, pcm.prefix(Int(last.endSample) * 2))
        XCTAssertEqual(delivered.filter { $0.endSample >= 78_080 }.count, 1)
    }

    func testSustainedVoiceAfterAFadeKeepsItsOwnLeadAndPublishesTheOpeningPromptly() async throws {
        // A falling vowel, a trough on a cadence boundary, then a new
        // sustained sound. A late cut would deliver only the end of it.
        let fade: [Int16] = [6_800, 5_500, 6_500, 6_100, 5_100, 3_500, 2_700, 1_900,
                              1_700, 1_300, 1_100, 1_000, 960, 890, 970, 740, 650, 165, 20, 55]
        for divisor: Int16 in [1, 4, 9] {
            let result = try await shortBoundaryRun(fade.map { $0 / divisor }, [710, 2_000, 2_600],
                                                    continuation: 1_800)
            let split = 76_000
            XCTAssertTrue(result.readings.contains(result.samples.prefix(split * 2)))
            XCTAssertFalse(result.readings.contains(result.samples.prefix(80_000 * 2)))
            XCTAssertEqual(result.readings.last, result.samples.dropFirst(split * 2))
        }
    }

    func testFadingEdgePublishesWithoutAnotherPacketAndNeverCrossesGrants() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let before = NativeMutationFence(), after = NativeMutationFence()
        let ids = (UUID(), UUID(), Date())
        let reserved = expectation(description: "Live can prepare the prefix even if input stalls")
        let input = AsyncStream<CapturedAudio>.makeStream()
        let registrations = AsyncStream<Range<Int64>>.makeStream()
        await recognizer.observeWindows(grant: { clock, _ in clock.startSample < 76_800 ? before : after }) { _, samples, _, _ in
            registrations.continuation.yield(samples)
            if samples == 0..<76_000 { reserved.fulfill() }
            return nil
        }
        let task = Task { try await recognizer.run(input: input.stream) { _ in } }
        for (start, frames, level) in [(0, 74_880, 4_500), (74_880, 1_440, 800), (76_320, 480, 45)] {
            input.continuation.yield(packet(Int64(start), value: Int16(level), ids: ids, frames: frames))
        }
        await fulfillment(of: [reserved], timeout: 3)
        input.continuation.yield(packet(76_800, value: 3_000, ids: ids, frames: 19_200))
        input.continuation.finish()
        try await task.value
        registrations.continuation.finish()
        var registered: [Range<Int64>] = []
        for await samples in registrations.stream { registered.append(samples) }
        XCTAssertTrue(registered.contains(0..<76_800))
        XCTAssertEqual(registered.last, 76_800..<96_000)
        XCTAssertFalse(registered.contains { $0.lowerBound < 76_800 && $0.upperBound > 76_800 })
        await governor.close()
    }

    func testZeroRemainderAfterConsonantOnlyReturnsAsLookbackOnFreshSpeech() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let ids = (UUID(), UUID(), Date())
        let input = AsyncStream<CapturedAudio>.makeStream()
        let registrations = AsyncStream<Range<Int64>>.makeStream()
        await recognizer.observeWindows { _, samples, pcm, _ in
            XCTAssertTrue(pcm.contains { $0 != 0 }, "The decoder should never receive an all-zero trailing block")
            registrations.continuation.yield(samples)
            return nil
        }
        for (start, count, level) in [(0, 80_000, 1_200), (80_000, 16_000, 0), (96_000, 19_200, 2_000)] {
            input.continuation.yield(packet(Int64(start), value: Int16(level), ids: ids, frames: count))
        }
        input.continuation.finish()
        try await recognizer.run(input: input.stream) { _ in }
        registrations.continuation.finish()
        var registered: [Range<Int64>] = []
        for await samples in registrations.stream { registered.append(samples) }
        XCTAssertEqual(registered.suffix(2), [0..<80_000, 89_600..<115_200])
        await governor.close()
    }

    func testShortRiseAfterAFadeStaysWithTheEnding() async throws {
        let fade = [Int16](repeating: 4_500, count: 8) + [Int16](repeating: 820, count: 9) + [55, 20, 44]
        // A loud 140 ms ending can lift the average of all three broad
        // bins despite the last 60 ms being silent. It is still an ending.
        for leading: [Int16] in [[690, 1_900, 2_000], [Int16](repeating: 2_000, count: 14)] {
            let result = try await shortBoundaryRun(fade, leading, continuation: 0)
            XCTAssertEqual(result.readings.last, result.samples.prefix(80_000 * 2))
        }
    }

    func testAudibleFirstBinOfTheLastBlockIsNotAPause() async throws {
        // Real speech can dip across an input packet boundary. The quietest
        // bin of the next packet is already voiced, even at a lower level.
        // Keep the cadence preview available and let its final revision run
        // to the cap. Waiting for another block may lose a stopped source.
        for first: Int16 in [710, 250, 140] {
            let result = try await shortBoundaryRun([160, 20, 52], [first, 2_000, 2_600])
            XCTAssertTrue(result.readings.contains(result.samples.prefix(76_800 * 2)))
            XCTAssertTrue(result.readings.contains(result.samples.prefix(80_000 * 2)))
            XCTAssertEqual(result.readings.last, result.samples.dropFirst(80_000 * 2))
            XCTAssertFalse(result.readings.contains(result.samples.prefix(76_880 * 2)))
        }
    }

    func testShortClosureWhoseConsonantFitsBeforeTheCapStaysInOnePassage() async throws {
        let result = try await shortBoundaryRun([120, 18, 36], [690, 1_900, 2_000], continuation: 0)
        XCTAssertTrue(result.readings.contains(result.samples.prefix(76_800 * 2)))
        XCTAssertEqual(result.readings.last, result.samples.prefix(80_000 * 2))
    }

    func testFadingAfterAQuietEdgeKeepsTheWholeEndingWithoutStartingAnotherWord() async throws {
        let result = try await shortBoundaryRun([160, 20, 52], [23, 14, 9], continuation: 7)
        XCTAssertEqual(result.readings.last, result.samples.prefix(80_000 * 2))
    }

    func testSingleDropoutOnCadenceDoesNotMoveTheWordBoundaryBackwards() async throws {
        let result = try await shortBoundaryRun([900, 10, 920], [920, 820, 960])
        XCTAssertTrue(result.readings.contains(result.samples.prefix(76_800 * 2)))
        XCTAssertFalse(result.readings.contains(result.samples.prefix(76_560 * 2)))
    }

    private func shortBoundaryRun(_ trailing: [Int16], _ leading: [Int16],
                                  continuation: Int16 = 880) async throws -> (samples: Data, readings: [Data]) {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let identity = (UUID(), UUID(), Date())
        let input = AsyncStream<CapturedAudio>.makeStream()
        var original = Data()
        let observed = AsyncStream<Data>.makeStream()
        await recognizer.observeWindows { _, range, pcm, _ in
            XCTAssertEqual(range.count * 2, pcm.count)
            observed.continuation.yield(pcm)
            return nil
        }
        // The quiet interval and the rise arrive in separate capture packets.
        let blocks: [(Int16, Int)] = [(900, 76_800 - trailing.count * 160)] + (trailing + leading).map { ($0, 160) }
            + [(continuation, 2_720), (continuation > 100 ? 900 : 0, 16_000)]
        for (value, count) in blocks {
            let captured = packet(Int64(original.count / 2), value: value, ids: identity, frames: count)
            original.append(captured.audioData)
            input.continuation.yield(captured)
        }
        input.continuation.finish()
        try await recognizer.run(input: input.stream) { _ in }
        observed.continuation.finish()
        var readings: [Data] = []
        for await pcm in observed.stream { readings.append(pcm) }
        await governor.close()
        return (original, readings)
    }

    func testNewWordBeginningOnTheLastSoftBlockStaysWithItsContinuation() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let identity = (UUID(), UUID(), Date())
        let input = AsyncStream<CapturedAudio>.makeStream()
        // The trough is at the leading edge. The next syllable has already
        // started by the five-second limit. Give it to the following passage.
        var original = Data()
        for (start, count, level) in [(0, 76_800, 900), (76_800, 160, 12), (76_960, 3_040, 130),
                                      (80_000, 6_400, 250), (86_400, 9_600, 0)] {
            let captured = packet(Int64(start), value: Int16(level), ids: identity, frames: count)
            original.append(captured.audioData)
            input.continuation.yield(captured)
        }
        input.continuation.finish()
        try await recognizer.run(input: input.stream) { _ in }
        let decoded = await model.windows
        await governor.close()
        let following = try XCTUnwrap(decoded.last?.pcm)
        let split = original.count - following.count
        XCTAssertTrue((76_800...76_960).contains(split / 2), "Do not start the next window halfway through this word")
        XCTAssertEqual(following, original.suffix(following.count))
    }

    func testBriefDropoutInQuietEndingKeepsFollowingConsonantInTheFiveSecondPassage() async throws {
        // The 10 ms dropout at 4.85 s is followed by a quiet consonant
        // through 4.95 s and a nonzero room floor up to the five-second cap.
        try await assertSoftEnding([(76_800, 800, 9), (77_600, 160, 0),
                                    (77_760, 1_440, 15), (79_200, 800, 6)])
    }

    func testAudibleRiseAtFiveSecondsStillReachesLiveWhenTheFollowingBlockIsSilent() async throws {
        // The first 200 ms rise above the speech floor on their own, but
        // the rest is quiet. There is no second passage to carry the rise.
        try await assertSoftEnding([(76_800, 160, 0), (76_960, 3_040, 130)])
    }

    private func assertSoftEnding(_ ending: [(Int, Int, Int)]) async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let identity = (UUID(), UUID(), Date())
        let input = AsyncStream<CapturedAudio>.makeStream()
        let packets = [(0, 76_800, 900)] + ending + [(80_000, 16_000, 0)]
        var original = Data()
        for (start, count, value) in packets {
            let captured = packet(Int64(start), value: Int16(value), ids: identity, frames: count)
            if start < 80_000 { original.append(captured.audioData) }
            input.continuation.yield(captured)
        }
        input.continuation.finish()

        let results = AsyncStream<VoiceRecognitionUpdate>.makeStream()
        try await recognizer.run(input: input.stream) { event in
            if case .update(let update) = event { results.continuation.yield(update) }
        }
        results.continuation.finish()
        var delivered: [VoiceRecognitionUpdate] = []
        for await update in results.stream { delivered.append(update) }
        let windows = await model.windows
        await governor.close()

        XCTAssertTrue(delivered.allSatisfy { $0.startSample == 0 && $0.endSample <= 80_000 })
        XCTAssertEqual(delivered.filter { $0.endSample == 80_000 }.count, 1)
        XCTAssertEqual(windows.last?.pcm, original)
        XCTAssertEqual(windows.filter { $0.pcm == original }.count, 1)
    }

    func testPassageEndsInsideTheSampledPauseAndPreservesTheExactFollowingAudioAndClock() async throws {
        try await assertPauseBoundary(floor: 0, dropout: nil)
    }

    func testSustainedRoomPauseBeatsBriefDropoutInsideTheNextWord() async throws {
        // After 200 ms of quiet room noise a word starts, with one silent
        // ten-millisecond frame. The word belongs to the following passage.
        try await assertPauseBoundary(floor: 110, dropout: 76_320..<76_480)
    }

    func testVolumeRampEitherSideOfRoomPauseDoesNotSplitTheFollowingWord() async throws {
        try await assertPauseBoundary(floor: 110, dropout: 76_320..<76_480, ramp: 160)
    }

    func testShortRoomPauseDoesNotRebaseTheSavedWindowsOrSplitVoicedMaterialEarly() async throws {
        try await assertPauseBoundary(floor: 1_400, dropout: nil, lead: 6_400)
    }

    func testFullyVoicedPassageUsesItsFullAllowanceAfterSustainedQuiet() async throws {
        try await assertPauseBoundary(floor: 1_400, dropout: nil, lead: 16_000)
    }

    func testFiveSecondPassageWithFaintContextKeepsEveryFollowingSample() async throws {
        try await assertPauseBoundary(floor: 1_400, dropout: nil, lead: 19_200, faintContext: true)
    }

    func testRiseJustAfterACadenceStaysWithTheNextWordsWithoutADuplicateShortRead() async throws {
        try await assertPauseBoundary(floor: 1_400, dropout: nil, lead: 6_400, rising: true)
    }

    func testSingleVoicedDipOnTheCadenceDoesNotMoveTheFollowingWords() async throws {
        try await assertPauseBoundary(floor: 1_400, dropout: nil, lead: 6_400, rising: false)
    }

    private func assertPauseBoundary(floor: Int16, dropout: Range<Int>?, ramp: Int = 0, lead: Int = 0,
                                     faintContext: Bool = false, rising: Bool? = nil) async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let model = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: model, governor: governor)
        let input = AsyncStream<CapturedAudio>.makeStream()
        let events = AsyncStream<VoiceRecognitionUpdate>.makeStream()
        let firstClock: UInt64 = 10_000_000_000
        let origin = Date(), generation = UUID(), continuity = UUID()
        let start = faintContext ? 9_920 : max(0, lead - 6_400)
        let quiet = (start + 72_000)..<(start + 75_200), length = rising == nil ? 112_370 : 185_130, packetFrames = 517
        let samples = (0..<length).map { index -> Int16 in
            if index < lead { return faintContext ? Self.faintSyllable(Int64(index)) : 0 }
            if let rising, (153_600..<160_000).contains(index) {
                let offset = index - 153_600
                // A single soft hop can be 3 dB down from the plateau
                // without a sustained change in the rest of the signal.
                if !rising { return (160..<320).contains(offset) ? 800 : 1_150 }
                if offset < 640 { return offset < 160 ? 900 : 800 }
                return Int16(min(1_500, 800 + (offset - 640) / 3))
            }
            if dropout?.contains(index) == true { return 0 }
            if (quiet.lowerBound - ramp..<quiet.lowerBound).contains(index)
                || (quiet.upperBound..<(quiet.upperBound + ramp)).contains(index) {
                return index.isMultiple(of: 2) ? 300 : -300
            }
            return quiet.contains(index) ? (index.isMultiple(of: 2) ? floor : -floor) : Int16(5_000 + index % 173)
        }
        let original = samples.withUnsafeBytes { Data($0) }
        let ranges = AsyncStream<Range<Int64>>.makeStream()
        await recognizer.observeWindows { _, range, pcm, _ in
            XCTAssertEqual(pcm, original.subdata(in: Int(range.lowerBound) * 2..<Int(range.upperBound) * 2))
            ranges.continuation.yield(range)
            return nil
        }
        let run = Task {
            try await recognizer.run(input: input.stream) { event in
                if case .update(let words) = event { events.continuation.yield(words) }
            }
        }
        for offset in stride(from: 0, to: length, by: packetFrames) {
            let count = min(packetFrames, length - offset)
            let stamp = AudioCaptureClockAnchor(sampleContinuousNanos: firstClock + UInt64(offset) * 62_500,
                callbackContinuousNanos: firstClock + UInt64(offset + count) * 62_500, uncertaintyNanos: 19,
                nativePresentationValue: Int64(offset), nativePresentationTimescale: 16_000,
                nativeSampleRate: 16_000, nativeFrameCount: count)
            input.continuation.yield(.init(timestamp: origin, audioData: original.subdata(in: offset * 2..<(offset + count) * 2),
                duration: Double(count) / 16_000, source: .system, sampleIdentity: .init(recordingGeneration: generation,
                    continuityID: continuity, startSample: Int64(offset), sampleCount: Int64(count), sampleRate: 16_000,
                    approximateOrigin: origin), clockAnchor: stamp, systemAudioAdmission: fixtureAdmission))
        }
        input.continuation.finish()
        try await run.value
        events.continuation.finish()
        let windows = await model.windows
        var index = 0, newest = [Int64: VoiceRecognitionUpdate]()
        for await update in events.stream {
            XCTAssertEqual(update.source.recordingGeneration, generation)
            XCTAssertEqual(update.source.continuityID, continuity)
            XCTAssertLessThanOrEqual(update.endSample - update.startSample, Int64(LocalWindowedPreviewRecognizer.maximumPassageSamples))
            XCTAssertFalse(update.isFinal)
            let expectedPCM = original.subdata(in: Int(update.startSample) * 2..<Int(update.endSample) * 2)
            XCTAssertEqual(windows[index].pcm, expectedPCM, "Each revision must use exactly its own contiguous original samples")
            XCTAssertEqual(update.timing?.tapContinuousNanos, firstClock + UInt64(update.startSample) * 62_500)
            if let previous = newest[update.startSample] { XCTAssertGreaterThan(update.endSample, previous.endSample) }
            newest[update.startSample] = update
            index += 1
        }
        ranges.continuation.finish()
        var saved = [Range<Int64>]()
        for await range in ranges.stream { saved.append(range) }
        if lead == 6_400 {
            // Four scheduled reads, then the full passage. Extra speculative
            // reads must never move the ranges admitted for history.
            XCTAssertEqual(Array(saved.prefix(5)), [0..<19_200, 0..<38_400, 0..<57_600, 0..<76_800, 0..<80_000])
        }
        let passages = newest.values.sorted { $0.startSample < $1.startSample }
        if let rising {
            // The second hard limit falls 400 ms after a full read.
            // Count the exact samples admitted by history as well as Live.
            let seam: Int64 = rising ? 153_600 : 160_000
            XCTAssertTrue(saved.contains(80_000..<seam))
            XCTAssertEqual(saved.filter { $0.lowerBound == 80_000 }.last?.upperBound, seam)
            XCTAssertEqual(passages.map(\.startSample), [0, 80_000, seam])
            XCTAssertEqual(passages.map(\.endSample), [80_000, seam, Int64(length)])
            await governor.close()
            return
        }
        XCTAssertEqual(passages.count, 2)
        let opening = try XCTUnwrap(passages.first), ending = try XCTUnwrap(passages.last)
        XCTAssertEqual(opening.startSample, Int64(start))
        if lead == 0 {
            XCTAssertTrue(quiet.contains(Int(opening.endSample)), "A sampled 200 ms pause is available before the hard size limit")
        } else {
            XCTAssertEqual(opening.endSample, Int64(start + 80_000), "A dip within loud speech is not a pause")
        }
        XCTAssertEqual(ending.startSample, opening.endSample)
        XCTAssertEqual(ending.endSample, Int64(length), "EOF must flush the remaining speech")
        await governor.close()
    }

    func testBothTracksUseOneServiceUntilTheLastWindowedSessionEnds() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let decoder = RecordingWindowModel()
        let constructed = expectation(description: "Both tracks construct one native service")
        constructed.assertForOverFulfill = true
        let shared = LocalWindowedPreviewModel {
            constructed.fulfill()
            return decoder
        }
        let mic = LocalWindowedPreviewRecognizer(model: shared, governor: governor,
                                                  source: .microphone, windowFrames: 16_000)
        let mac = LocalWindowedPreviewRecognizer(model: shared, governor: governor,
                                                  source: .system, windowFrames: 16_000)
        let microphone = AsyncStream<CapturedAudio>.makeStream()
        let playback = AsyncStream<CapturedAudio>.makeStream()
        let ready = AsyncStream<AudioSource>.makeStream()
        let micRun = Task { try await mic.run(input: microphone.stream) { event in
            if case .ready = event { ready.continuation.yield(.microphone) }
        } }
        let macRun = Task { try await mac.run(input: playback.stream) { event in
            if case .ready = event { ready.continuation.yield(.system) }
        } }
        var readyEvents = ready.stream.makeAsyncIterator()
        let a = await readyEvents.next()
        let b = await readyEvents.next()
        XCTAssertEqual(Set([a, b]), Set([.microphone, .system]))
        ready.continuation.finish()
        microphone.continuation.yield(packet(0, value: 1_000, ids: (UUID(), UUID(), Date()), source: .microphone))
        microphone.continuation.finish()
        try await micRun.value
        let cleanupsWhileMacIsLive = await decoder.cleanups
        XCTAssertEqual(cleanupsWhileMacIsLive, 0)
        playback.continuation.yield(packet(0, value: 5_000, ids: (UUID(), UUID(), Date())))
        playback.continuation.finish()
        try await macRun.value
        let starts = await decoder.windows.map { $0.pcm.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) } }
        let finalCleanups = await decoder.cleanups
        XCTAssertEqual(starts, [1_000, 5_000])
        XCTAssertEqual(finalCleanups, 1)
        await fulfillment(of: [constructed], timeout: 1)
        await governor.close()
    }

    func testRevokedPlaybackAndSourceMismatchNeverReachUnfencedMicrophoneDecoder() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let service = RecordingWindowModel()
        let source = (UUID(), UUID(), Date())
        let microphone = LocalWindowedPreviewRecognizer(service: service, governor: governor, source: .microphone)
        let system = LocalWindowedPreviewRecognizer(service: service, governor: governor, source: .system)
        let playback = packet(0, value: 5_000, ids: source)
        fixtureAdmission.invalidate()
        let misrouted = AsyncStream<CapturedAudio> { $0.yield(playback); $0.finish() }
        do {
            try await microphone.run(input: misrouted) { _ in }
            XCTFail("A system packet cannot be accepted by the microphone fallback")
        } catch VoiceRecognitionError.invalidInput {}
        let revoked = AsyncStream<CapturedAudio> { $0.yield(playback); $0.finish() }
        do {
            try await system.run(input: revoked) { _ in }
            XCTFail("Playback requires current system capture admission")
        } catch is CancellationError {}
        let windows = await service.windows
        XCTAssertTrue(windows.isEmpty)
        await governor.close()
    }

    func testSampleGapWithdrawsPendingAndInFlightRevisionsBeforeTheyCanPublish() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let started = expectation(description: "First decode is in flight")
        let discarded = expectation(description: "Gap discards the pending cumulative revision")
        let gate = AsyncStream<Void>.makeStream()
        let decoder = RecordingWindowModel {
            started.fulfill()
            for await _ in gate.stream { break }
        }
        let recognizer = LocalWindowedPreviewRecognizer(service: decoder, governor: governor, source: .microphone, windowFrames: 16_000)
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: nil, feature: nil)
        await recognizer.observeWindows { _, samples, _, _ in
            guard samples.upperBound == 32_000 else { return nil }
            return .init(grant: grant) { result in
                XCTAssertNil(result)
                discarded.fulfill()
            }
        }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let identity = (UUID(), UUID(), Date())
        let run = Task {
            try await recognizer.run(input: input.stream) { event in
                if case .update = event { XCTFail("A decode from before the broken sample clock escaped") }
            }
        }
        input.continuation.yield(packet(0, value: 4_000, ids: identity, source: .microphone))
        await fulfillment(of: [started], timeout: 3)
        input.continuation.yield(packet(16_000, value: 4_000, ids: identity, source: .microphone))
        input.continuation.yield(packet(32_001, value: 4_000, ids: identity, source: .microphone))
        input.continuation.finish()
        await fulfillment(of: [discarded], timeout: 3)
        gate.continuation.finish()
        do {
            try await run.value
            XCTFail("A missing sample must establish a new continuity interval")
        } catch VoiceRecognitionError.discontinuity {}
        let status = await governor.snapshot()
        XCTAssertNil(status.activeKind)
        await governor.close()
    }

    func testSlowMicrophoneDoesNotSpendTheMacsExternalGovernorAdmissionBudget() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let entered = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let service = RecordingWindowModel {
            entered.continuation.finish()
            for await _ in gate.stream { break }
        }
        let shared = LocalWindowedPreviewModel { service }
        let mic = LocalWindowedPreviewRecognizer(model: shared, governor: governor, source: .microphone, windowFrames: 16_000)
        let mac = LocalWindowedPreviewRecognizer(model: shared, governor: governor, source: .system, windowFrames: 16_000)
        let microphone = packet(0, value: 1_000, ids: (UUID(), UUID(), Date()), source: .microphone)
        let playback = packet(0, value: 5_000, ids: (UUID(), UUID(), Date()))
        let micInput = AsyncStream<CapturedAudio> { $0.yield(microphone); $0.finish() }
        let macInput = AsyncStream<CapturedAudio> { $0.yield(playback); $0.finish() }
        let micRun = Task { try await mic.run(input: micInput) { _ in } }
        for await _ in entered.stream {}
        let macRun = Task { try await mac.run(input: macInput) { _ in } }
        await waitUntilQueued(.system, in: shared)
        try await Task.sleep(for: .milliseconds(220))
        gate.continuation.finish()
        try await micRun.value
        try await macRun.value
        let micCount = await mic.metrics.submittedResults
        let macMetrics = await mac.metrics
        XCTAssertEqual(micCount, 1)
        XCTAssertEqual(macMetrics.submittedResults, 1)
        XCTAssertEqual(macMetrics.admissionDeferred, 0)
        await governor.close()
    }

    func testSharedDecoderGrantUsesLatestPassageAndKeepsTheNextPassage() async throws {
        try await assertPendingPassages(blockedBy: .sharedDecoder)
    }

    func testGovernorGrantUsesLatestPassageAndKeepsTheNextPassage() async throws {
        try await assertPendingPassages(blockedBy: .governor)
    }

    func testPressureWithdrawsBothPendingPassagesBeforeTheSharedDecoderGrant() async throws {
        try await assertPendingPassages(blockedBy: .sharedDecoder, pauseBeforeGrant: true)
    }

    func testCommittedRecordingKeepsItsPendingPrefixWhenLaterSpeechExtendsPastIt() async throws {
        let identity = (UUID(), UUID(), Date())
        let opening = packet(0, value: 4_000, ids: identity, source: .microphone)
        let widening = packet(16_000, value: 5_000, ids: identity, source: .microphone)
        let originalSource = try XCTUnwrap(opening.sampleIdentity)
        let original = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/batch_fixture.m4a",
            encodedSHA256: String(repeating: "a", count: 64), frameCount: 16_000, source: .microphone,
            sampleRate: 16_000, channels: 1, ranges: [.init(source: originalSource, batchStartSample: 0)],
            mappingIncomplete: false))
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let decoder = RecordingWindowModel(responses: ["Saved opening", "Saved opening and later speech"])
        let shared = LocalWindowedPreviewModel { decoder }
        let entered = expectation(description: "Playback holds the shared decoder")
        let gate = AsyncStream<Void>.makeStream()
        let held = Task {
            try await shared.withTurn(for: .system) {
                entered.fulfill()
                for await _ in gate.stream {}
                return nil
            }
        }
        await fulfillment(of: [entered], timeout: 3)

        let recognizer = LocalWindowedPreviewRecognizer(model: shared, governor: governor, source: .microphone,
                                                         windowFrames: 16_000)
        let ledger = WindowedRecordingExcerpts(storeID: UUID())
        let lane = NativeMutationFence()
        let widerRegistered = expectation(description: "Later speech is queued before the decoder is released")
        await recognizer.observeWindows { source, samples, pcm, output in
            let completion = ledger.submit(identity: source, samples: samples, pcm: pcm, source: .microphone,
                                           lane: lane, output: output)
            XCTAssertNotNil(completion)
            if samples == 0..<32_000 { widerRegistered.fulfill() }
            return completion
        }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: input.stream) { _ in } }
        input.continuation.yield(opening)
        await waitUntilQueued(.microphone, in: shared)
        let arrival = ledger.awaitWindow(for: original, originalPCM: opening.audioData)
        XCTAssertNotNil(arrival, "The committed recording must claim the exact prefix before the next packet arrives")

        input.continuation.yield(widening)
        await fulfillment(of: [widerRegistered], timeout: 3)
        input.continuation.finish()
        gate.continuation.finish()
        _ = try await held.value
        try await run.value
        await governor.close()

        let decoded = await decoder.windows.map(\.pcm)
        XCTAssertEqual(decoded, [opening.audioData, opening.audioData + widening.audioData])
        guard let arrival else { return }
        let delivered = expectation(description: "The saved excerpt returns the exact earlier range")
        let reader = Task {
            let excerpt = await arrival.result()
            delivered.fulfill()
            return excerpt
        }
        await fulfillment(of: [delivered], timeout: 3)
        reader.cancel()
        let excerpt = await reader.value
        XCTAssertEqual(excerpt?.text, "Saved opening")
        XCTAssertEqual(excerpt?.sourceWindows, [0..<16_000])
    }

    func testGovernorTimeoutLeavesTheWiderPendingRevisionEligibleForTheNextGrant() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let held = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await governor.acquire(.freshTranscription)
        }
        let decoder = RecordingWindowModel()
        let recognizer = LocalWindowedPreviewRecognizer(service: decoder, governor: governor, source: .system,
            windowFrames: 16_000, admissionTimeout: .seconds(1))
        let widerRegistered = expectation(description: "The wider range queues while the first admission is pending")
        let prefixExpired = expectation(description: "The old range is withdrawn after the first admission expires")
        prefixExpired.assertForOverFulfill = true
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: fixtureAdmission, feature: nil)
        await recognizer.observeWindows { _, samples, _, _ in
            if samples == 0..<32_000 {
                widerRegistered.fulfill()
                return .init(grant: grant) { update in XCTAssertEqual(update?.endSample, 32_000) }
            }
            guard samples == 0..<16_000 else { return nil }
            return .init(grant: grant) { update in
                XCTAssertNil(update)
                prefixExpired.fulfill()
            }
        }
        let identity = (UUID(), UUID(), Date())
        let opening = packet(0, value: 4_000, ids: identity)
        let widening = packet(16_000, value: 5_000, ids: identity)
        let input = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: input.stream) { _ in } }
        input.continuation.yield(opening)
        await waitUntilGovernorQueuesPreview(governor)
        input.continuation.yield(widening)
        input.continuation.finish()

        await fulfillment(of: [widerRegistered, prefixExpired], timeout: 3, enforceOrder: true)
        let beforeRelease = await recognizer.metrics
        XCTAssertEqual(beforeRelease.admissionDeferred, 1)
        XCTAssertEqual(beforeRelease.inferenceStarted, 0)
        await governor.release(held)
        try await run.value
        await governor.close()

        let decoded = await decoder.windows.map(\.pcm)
        XCTAssertEqual(decoded, [opening.audioData + widening.audioData])
        let metrics = await recognizer.metrics
        XCTAssertEqual(metrics.admissionDeferred, 1)
        XCTAssertEqual(metrics.submittedResults, 1)
    }

    private enum PreviewAdmissionBlocker {
        case sharedDecoder
        case governor
    }

    private func assertPendingPassages(blockedBy blocker: PreviewAdmissionBlocker,
                                       pauseBeforeGrant: Bool = false) async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let decoder = RecordingWindowModel()
        let shared = LocalWindowedPreviewModel { decoder }
        let gate = AsyncStream<Void>.makeStream()
        let heldTurn: Task<Void, Error>?
        let heldPermit: BackgroundProcessingPermit?
        switch blocker {
        case .sharedDecoder:
            let entered = expectation(description: "Microphone holds the shared decoder turn")
            heldTurn = Task {
                _ = try await shared.withTurn(for: .microphone) {
                    entered.fulfill()
                    for await _ in gate.stream {}
                    return nil
                }
            }
            heldPermit = nil
            await fulfillment(of: [entered], timeout: 3)
        case .governor:
            heldTurn = nil
            heldPermit = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
                try await governor.acquire(.freshTranscription)
            }
        }

        let recognizer = LocalWindowedPreviewRecognizer(model: shared, governor: governor,
            source: .system, windowFrames: 16_000, admissionTimeout: .seconds(8))
        let identity = (UUID(), UUID(), Date())
        let opening = packet(0, value: 4_000, ids: identity)
        let widening = packet(16_000, value: 5_000, ids: identity)
        let pause = packet(32_000, value: 0, ids: identity)
        let next = packet(48_000, value: 6_000, ids: identity)
        let oldRange: Range<Int64> = 0..<16_000
        let latestRange: Range<Int64> = 0..<32_000
        let nextRange: Range<Int64> = 41_600..<64_000
        let distinctRegistered = expectation(description: "A separate passage is queued behind the cumulative revision")
        let grant = ConversationExcerptGrant(lane: NativeMutationFence(), output: fixtureAdmission, feature: nil)
        let completions = AsyncStream<(Range<Int64>, Bool)>.makeStream()
        await recognizer.observeWindows { _, samples, _, _ in
            if samples == nextRange { distinctRegistered.fulfill() }
            return .init(grant: grant) { update in
                completions.continuation.yield((samples, update != nil))
            }
        }
        let input = AsyncStream<CapturedAudio>.makeStream()
        let live = AsyncStream<Range<Int64>>.makeStream()
        let run = Task {
            try await recognizer.run(input: input.stream) { event in
                if case .update(let update) = event {
                    live.continuation.yield(update.startSample..<update.endSample)
                }
            }
        }
        input.continuation.yield(opening)
        switch blocker {
        case .sharedDecoder:
            await waitUntilQueued(.system, in: shared)
        case .governor:
            await waitUntilGovernorQueuesPreview(governor)
        }

        input.continuation.yield(widening)
        input.continuation.yield(pause)
        input.continuation.yield(next)
        await fulfillment(of: [distinctRegistered], timeout: 3)
        let beforeGrant = await decoder.windows
        XCTAssertTrue(beforeGrant.isEmpty)
        if pauseBeforeGrant { await recognizer.setResourcePressure(true) }
        input.continuation.finish()
        gate.continuation.finish()
        if let heldPermit { await governor.release(heldPermit) }
        try await heldTurn?.value
        try await run.value
        await governor.close()

        live.continuation.finish()
        completions.continuation.finish()
        var published: [Range<Int64>] = []
        for await samples in live.stream { published.append(samples) }
        var completed: [Range<Int64>] = []
        var withdrawals: [Range<Int64>: Int] = [:]
        for await (samples, succeeded) in completions.stream {
            if succeeded { completed.append(samples) } else { withdrawals[samples, default: 0] += 1 }
        }

        let expectedRanges = pauseBeforeGrant ? [] : [latestRange, nextRange]
        let expectedPCM = pauseBeforeGrant ? [] :
            [opening.audioData + widening.audioData, Data(pause.audioData.suffix(6_400 * 2)) + next.audioData]
        let decoded = await decoder.windows.map(\.pcm)
        XCTAssertEqual(decoded, expectedPCM, "The decoder must skip the stale prefix and preserve the exact next passage")
        XCTAssertEqual(published, expectedRanges)
        XCTAssertEqual(completed, expectedRanges)
        let expectedWithdrawals = pauseBeforeGrant ? [oldRange: 1, latestRange: 1, nextRange: 1] : [oldRange: 1]
        XCTAssertEqual(withdrawals, expectedWithdrawals)
    }

    func testWaitingPlaybackCanCancelAndRevocationIsCheckedAgainBeforeAdmission() async throws {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let service = RecordingWindowModel()
        let shared = LocalWindowedPreviewModel { service }
        let entered = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let held = Task { try await shared.withTurn(for: .microphone) {
            entered.continuation.finish()
            for await _ in gate.stream { break }
            return nil
        } }
        for await _ in entered.stream {}
        let cancelled = Task { try await shared.withTurn(for: .system) {
            XCTFail("A cancelled playback waiter cannot use the model")
            return nil
        } }
        await waitUntilQueued(.system, in: shared)
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled waiter unexpectedly returned") }
        catch is CancellationError {}

        let mac = LocalWindowedPreviewRecognizer(model: shared, governor: governor, source: .system, windowFrames: 16_000)
        let playback = packet(0, value: 5_000, ids: (UUID(), UUID(), Date()))
        let macInput = AsyncStream<CapturedAudio> { $0.yield(playback); $0.finish() }
        let macRun = Task { try await mac.run(input: macInput) { _ in } }
        await waitUntilQueued(.system, in: shared)
        fixtureAdmission.invalidate()
        gate.continuation.finish()
        _ = try await held.value
        try await macRun.value
        let metrics = await mac.metrics
        XCTAssertEqual(metrics.privacyRevoked, 1)
        XCTAssertEqual(metrics.inferenceStarted, 0)
        await governor.close()
    }

    private func waitUntilGovernorQueuesPreview(_ governor: BackgroundProcessingGovernor) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await governor.snapshot().waitingCount == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        let held = await governor.snapshot()
        XCTAssertEqual(held.waitingCount, 1)
        XCTAssertEqual(held.activeKind, .freshTranscription)
    }

    private func waitUntilQueued(_ source: AudioSource, in model: LocalWindowedPreviewModel) async {
        let until = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await model.waitingSources.contains(source)), ContinuousClock.now < until {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await model.waitingSources
        XCTAssertTrue(waiting.contains(source))
    }

    private func packet(_ offset: Int64, value: Int16, ids: (UUID, UUID, Date), source: AudioSource = .system,
                        frames: Int = 16_000, microphoneRoute: NativeMutationFence? = nil) -> CapturedAudio {
        let samples = [Int16](repeating: value, count: frames)
        return .init(timestamp: ids.2, audioData: samples.withUnsafeBytes { Data($0) }, duration: Double(frames) / 16_000, source: source,
            sampleIdentity: .init(recordingGeneration: ids.0, continuityID: ids.1, startSample: offset,
                                  sampleCount: Int64(frames), sampleRate: 16_000, approximateOrigin: ids.2),
            systemAudioAdmission: source == .system ? fixtureAdmission : nil,
            microphoneRouteAdmission: source == .microphone ? microphoneRoute : nil)
    }
}

private actor OnsetPacketFeed {
    private var packets: Array<CapturedAudio>.Iterator

    init(_ packets: [CapturedAudio]) { self.packets = packets.makeIterator() }

    func next() -> CapturedAudio? { packets.next() }
}

private actor RecordingWindowModel: TranscriptionProtocol {
    private var inputObserver: (@Sendable (Data) async -> Void)?
    func observeInputs(_ observer: @escaping @Sendable (Data) async -> Void) { inputObserver = observer }
    struct Input: Sendable { let pcm: Data; let threads: Int? }
    var windows: [Input] = []
    var cleanups = 0
    private let responses: [String]
    let firstInference: (@Sendable () async -> Void)?
    init(responses: [String] = [], firstInference: (@Sendable () async -> Void)? = nil) {
        self.responses = responses
        self.firstInference = firstInference
    }
    func initialize() {}
    func cleanup() { cleanups += 1 }
    func transcribe(_ audioData: Data) throws -> TranscriptionResult { throw VoiceRecognitionError.invalidInput }
    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?) async -> DetailedTranscriptionResult {
        windows.append(.init(pcm: pcm, threads: BackgroundProcessingContext.permit?.threadCount))
        await inputObserver?(pcm)
        if windows.count == 1 { await firstInference?() }
        let index = windows.count - 1
        return .init(text: responses.indices.contains(index) ? responses[index] : "Authored preview", words: [])
    }
}
