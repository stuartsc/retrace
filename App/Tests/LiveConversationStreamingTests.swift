import Foundation
import XCTest
import Shared
@testable import App

final class LiveConversationStreamingTests: XCTestCase {
    func testBothTracksPublishIndependentlyAndMacRevocationClearsOnlyMac() async throws {
        let mic = PreviewProbe(), mac = PreviewProbe()
        let owner = LiveTranscriptionController(changed: {}, makeSystemRecognizer: { mac }, makeRecognizer: { mic })
        let feed = await owner.updates()
        var iterator = feed.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial?.enabled, false)
        await owner.setSystemAudioEnabled(true)
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { await owner.snapshot().sources[.system]?.state == .listening }
        let ids = (UUID(), UUID(), Date())
        owner.input.offer(packet(.microphone, 0, 160, ids: ids))
        let admission = NativeMutationFence()
        owner.input.offer(packet(.system, 0, 160, ids: ids, admission: admission))
        try await until {
            let s = await owner.snapshot()
            return s.sources[.microphone]?.spans.last?.text == "microphone" && s.sources[.system]?.spans.last?.text == "system"
        }
        let update = await iterator.next()
        let micID = try XCTUnwrap(update?.sources[.microphone]?.spans.first?.previewTraceID)
        let macID = try XCTUnwrap(update?.sources[.system]?.spans.first?.previewTraceID)
        XCTAssertNotEqual(micID, macID)
        admission.invalidate()
        let revoked = await owner.snapshot()
        XCTAssertTrue(revoked.sources[.system]?.spans.isEmpty == true)
        XCTAssertEqual(revoked.spans.first?.previewTraceID, micID)
        await owner.setSystemAudioEnabled(false)
        let left = await owner.snapshot()
        XCTAssertTrue(left.sources[.system]?.spans.isEmpty == true)
        XCTAssertEqual(left.spans.first?.previewTraceID, micID)
        await owner.close()
        let terminal = await iterator.next()
        XCTAssertEqual(terminal?.state, .stopped)
        let end = await iterator.next()
        XCTAssertNil(end)
    }

    func testInsufficientAppleResourcesSwitchesOnlyMacToLocalWindowedRecognizer() async throws {
        let mic = PreviewProbe(), short = PreviewProbe()
        let attempts = PreviewAttempts()
        let owner = LiveTranscriptionController(changed: {}, makeSystemRecognizer: {
            attempts.increment()
            return RefusedPreview()
        }, makeWindowedRecognizer: { short }, makeRecognizer: { mic })
        await owner.setSystemAudioEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await until { await owner.snapshot().sources[.system]?.state == .windowedPreview }
        owner.input.offer(packet(.system, 0, 160))
        owner.input.offer(packet(.microphone, 0, 160))
        try await until { let s = await owner.snapshot(); return s.sources.values.allSatisfy { $0.spans.count == 1 } }
        let state = await owner.snapshot()
        let starts = await mic.starts
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(state.state, .listening)
        XCTAssertEqual(state.sources[.system]?.spans.first?.text, "system")
        await owner.reloadWindowedPreviewDecoder()
        try await until { await short.starts == 2 }
        let updated = await owner.snapshot()
        let microphoneStarts = await mic.starts
        XCTAssertEqual(microphoneStarts, 1)
        XCTAssertEqual(updated.sources[.microphone]?.spans.first?.previewTraceID,
                       state.sources[.microphone]?.spans.first?.previewTraceID)
        await owner.close()
    }

    func testChangingDecoderWaitsForFallbackStopWithoutReprobingAppleOrInterruptingNativePlayback() async throws {
        let attempts = PreviewAttempts(), fallback = HeldWindowedDecoder(), mac = PreviewProbe()
        let owner = LiveTranscriptionController(retryInterval: .milliseconds(20), changed: {},
            makeSystemRecognizer: { mac }, makeMicrophoneWindowedRecognizer: { fallback }, makeRecognizer: {
                attempts.increment()
                return RefusedPreview(attempts.count == 1 ? .missingAssets : .insufficientResources)
            })
        await owner.setSystemAudioEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await until {
            let view = await owner.snapshot()
            return view.sources[.microphone]?.state == .windowedPreview && view.sources[.system]?.state == .listening
        }
        let restart = Task { await owner.reloadWindowedPreviewDecoder() }
        try await until { await fallback.waitingToStop }
        try await Task.sleep(for: .milliseconds(25))
        await owner.checkConditions()
        owner.input.offer(packet(.system, 0, 160))
        try await until { await owner.snapshot().sources[.system]?.spans.count == 1 }
        let startsWhileDraining = await fallback.starts
        XCTAssertEqual(startsWhileDraining, 1)
        XCTAssertEqual(attempts.count, 1)
        await fallback.finishFirstStop()
        await restart.value
        try await until { await fallback.starts == 2 }
        let macStarts = await mac.starts
        XCTAssertEqual(macStarts, 1)
        XCTAssertEqual(attempts.count, 1)
        await owner.close()
    }

    func testPersistentCapacityRefusalKeepsMacWordsAndRetriesAfterMicrophoneReleasesNative() async throws {
        let attempts = PreviewAttempts(), capacity = PreviewAssetAvailability(), short = PreviewProbe()
        let owner = LiveTranscriptionController(retryInterval: .milliseconds(20), changed: {}, makeSystemRecognizer: {
            attempts.increment()
            if capacity.installed { return PreviewProbe() }
            return RefusedPreview()
        }, makeWindowedRecognizer: { short }, makeRecognizer: { PreviewProbe() })
        await owner.setSystemAudioEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await until { (await owner.snapshot()).sources[.system]?.state == .windowedPreview }
        let ids = (UUID(), UUID(), Date()), admission = NativeMutationFence()
        owner.input.offer(packet(.system, 0, 160, ids: ids, admission: admission))
        try await until { (await owner.snapshot()).sources[.system]?.spans.count == 1 }
        let before = await owner.snapshot()
        let trace = try XCTUnwrap(before.sources[.system]?.spans.first?.previewTraceID)
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(25))
            await owner.checkConditions()
        }
        owner.input.offer(packet(.system, 160, 160, ids: ids, admission: admission))
        try await until { (await owner.snapshot()).sources[.system]?.spans.count == 2 }
        let working = await owner.snapshot(), shortStarts = await short.starts
        XCTAssertEqual(working.sources[.system]?.spans.first?.previewTraceID, trace)
        XCTAssertEqual(shortStarts, 1)
        XCTAssertEqual(attempts.count, 1)
        capacity.setInstalled()
        await owner.setMicrophoneEnabled(false)
        await owner.checkConditions()
        try await until { (await owner.snapshot()).sources[.system]?.state == .listening }
        XCTAssertEqual(attempts.count, 2)
        await owner.close()
    }

    func testMissingAppleAssetsUseTwoIndependentPreviewsAndWithholdMarkerAndCoverageEvidence() async throws {
        let mic = PreviewProbe(), mac = PreviewProbe(), markers = PreviewMarkerCount()
        let owner = LiveTranscriptionController(changed: {}, microphoneEvent: { await markers.observe($0) },
            makeSystemRecognizer: { RefusedPreview(.missingAssets) }, makeWindowedRecognizer: { mac },
            makeMicrophoneWindowedRecognizer: { mic }, makeRecognizer: { RefusedPreview(.missingAssets) })
        await owner.setNativeFirstPassEnabled(true)
        await owner.setSystemAudioEnabled(true)
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { (await owner.snapshot()).sources.values.allSatisfy { $0.state == .windowedPreview } }
        let ids = (UUID(), UUID(), Date())
        let microphone = packet(.microphone, 0, 160, ids: ids)
        let permitted = NativeMutationFence()
        owner.input.offer(microphone)
        owner.input.offer(packet(.system, 0, 160, ids: ids, admission: permitted))
        try await until { (await owner.snapshot()).sources.values.allSatisfy { $0.spans.count == 1 } }
        let initial = await owner.snapshot()
        XCTAssertTrue(initial.sources.values.allSatisfy(\.speechAssetsNeedPreparation))
        let observations = await owner.measuredTraces()
        XCTAssertEqual(Set(observations.map(\.source)), [.microphone, .system])
        XCTAssertTrue(observations.allSatisfy { $0.run == .windowedFallback })
        let batch = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/fixture.m4a",
            encodedSHA256: String(repeating: "a", count: 64), frameCount: 160, source: .microphone,
            sampleRate: 16_000, channels: 1, ranges: [.init(source: try XCTUnwrap(microphone.sampleIdentity), batchStartSample: 0)],
            mappingIncomplete: false))
        let reusable = try await owner.firstPass(for: batch)
        XCTAssertNil(reusable)
        permitted.invalidate()
        let revoked = await owner.snapshot()
        XCTAssertTrue(revoked.sources[.system]?.spans.isEmpty == true)
        XCTAssertEqual(revoked.text, "microphone")
        await owner.close()
        let markerEvents = await markers.recognitionEvents
        XCTAssertEqual(markerEvents, 0)
    }

    func testMissingAssetsProbePreservesActivePreviewUntilNativeRecognitionCanResume() async throws {
        let assets = PreviewAssetAvailability(), attempts = PreviewAttempts(), windowed = PreviewProbe()
        let owner = LiveTranscriptionController(retryInterval: .milliseconds(20), changed: {},
            makeMicrophoneWindowedRecognizer: { windowed }, nativeSpeechAssetsInstalled: { assets.installed },
            makeRecognizer: {
                attempts.increment()
                if assets.installed { return PreviewProbe() }
                return RefusedPreview(.missingAssets)
            })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { (await owner.snapshot()).state == .windowedPreview }
        owner.input.offer(packet(.microphone, 0, 160))
        try await until { (await owner.snapshot()).spans.count == 1 }
        let initial = await owner.snapshot()
        try await Task.sleep(for: .milliseconds(30))
        await owner.checkConditions()
        let stillRunning = await owner.snapshot(), starts = await windowed.starts
        XCTAssertEqual(stillRunning.spans.first?.previewTraceID, initial.spans.first?.previewTraceID)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(attempts.count, 1)
        assets.setInstalled()
        try await Task.sleep(for: .milliseconds(30))
        await owner.checkConditions()
        try await until { (await owner.snapshot()).state == .listening }
        let recovered = await owner.snapshot()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(recovered.sources[.microphone]?.speechAssetsNeedPreparation, false)
        await owner.close()
    }

    func testRestartWaitsForRetiringMacAnalyzerBeforeStartingTheNextMicrophoneAnalyzer() async throws {
        let mac = HeldNativeShutdown(), micAttempts = PreviewAttempts()
        let owner = LiveTranscriptionController(changed: {}, makeSystemRecognizer: { mac }, makeRecognizer: {
            micAttempts.increment()
            return PreviewProbe()
        })
        await owner.setSystemAudioEnabled(true)
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { (await owner.snapshot()).sources.values.allSatisfy { $0.state == .listening } }
        let restart = Task { await owner.setEnabled(true) }
        try await until { await mac.retiring }
        XCTAssertEqual(micAttempts.count, 1, "The old Mac analyser still occupies Apple's streaming capacity")
        await mac.release()
        await restart.value
        try await until { (await owner.snapshot()).sources.values.allSatisfy { $0.state == .listening } }
        XCTAssertEqual(micAttempts.count, 2)
        await owner.close()
    }

    func testPaintMeasuresActualPresentationOnceAcrossMultiplePartials() async throws {
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { TimedPreviewFixture() })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { await owner.snapshot().state == .listening }
        owner.input.offer(packet(.microphone, 0, 160))
        try await until { await owner.snapshot().spans.first?.isFinal == true }
        let before = await owner.measuredTraces()
        let first = try XCTUnwrap(before.first)
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(first.run, .cold)
        XCTAssertNil(first.drawContinuousNanos)
        XCTAssertEqual(first.timing?.partialContinuousNanos, 3_000)
        await owner.didPaint(first.id, continuousNanos: 2_000) // Impossible delivery order.
        await owner.didPaint(first.id, continuousNanos: 8_000)
        await owner.didPaint(first.id, continuousNanos: 9_000)
        let after = await owner.measuredTraces()
        XCTAssertEqual(after.first?.drawContinuousNanos, 8_000)
        await owner.close()
    }

    func testFirstSpokenWordsOwnTimingAndIdentityAcrossRevisionsAndWithdrawal() async throws {
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { CuePreviewFixture() })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { await owner.snapshot().state == .listening }
        let ids = (UUID(), UUID(), Date())
        owner.input.offer(packet(.microphone, 0, 160, ids: ids))
        try await until { await owner.snapshot().spans.last?.text == "[music] go go" }
        let first = await owner.snapshot()
        let initialTraces = await owner.measuredTraces()
        let spoken = try XCTUnwrap(first.spans.last)
        let trace = try XCTUnwrap(initialTraces.last)
        XCTAssertEqual(first.spans.map(\.text), ["[music] go go"])
        XCTAssertEqual(first.sources[.microphone]?.firstUpdateMilliseconds, 4)
        XCTAssertEqual(initialTraces.count, 1)
        XCTAssertEqual(trace.run, .cold)
        XCTAssertEqual(trace.id, spoken.previewTraceID)
        XCTAssertEqual(trace.timing?.partialContinuousNanos, 5_000_000)

        owner.input.offer(packet(.microphone, 160, 160, ids: ids))
        try await until { await owner.snapshot().spans.last?.text == "[music] go go now" }
        let revised = await owner.snapshot()
        let revisedTraces = await owner.measuredTraces()
        XCTAssertEqual(revised.spans.map(\.previewTraceID), [spoken.previewTraceID])
        XCTAssertEqual(revised.spans.last?.timing, spoken.timing)
        XCTAssertEqual(revisedTraces, initialTraces)

        owner.input.offer(packet(.microphone, 320, 160, ids: ids))
        try await until { await owner.snapshot().spans.last?.text == "go go" }
        let withdrawn = await owner.snapshot()
        let resultingTraces = await owner.measuredTraces()
        XCTAssertEqual(withdrawn.spans.map(\.text), ["go go"])
        XCTAssertNotEqual(withdrawn.spans.last?.previewTraceID, spoken.previewTraceID)
        XCTAssertEqual(resultingTraces.map(\.run), [.cold, .warm])
        await owner.close()
    }

    func testCuesKeepUnrelatedWordsAndEmptyNativeRevisionRetractsOnlyItsDraft() async throws {
        let owner = LiveTranscriptionController(changed: {}, makeRecognizer: { CueWithdrawalFixture() })
        await owner.setRecording(true)
        await owner.setEnabled(true)
        try await until { await owner.snapshot().state == .listening }
        let ids = (UUID(), UUID(), Date())
        owner.input.offer(packet(.microphone, 0, 160, ids: ids))
        try await until { await owner.snapshot().spans.count == 3 }
        let opening = await owner.snapshot()

        owner.input.offer(packet(.microphone, 160, 160, ids: ids))
        try await until { await owner.snapshot().spans.last?.text == "First checkpoint" }
        let afterCues = await owner.snapshot()
        XCTAssertEqual(Array(afterCues.spans.dropLast()), opening.spans)

        owner.input.offer(packet(.microphone, 320, 160, ids: ids))
        try await until { await owner.snapshot().spans.last?.text == "Second checkpoint" }
        let afterEmpty = await owner.snapshot()
        XCTAssertEqual(afterEmpty.spans.map(\.text), ["Settled", "Other provisional", "First checkpoint", "Second checkpoint"])
        XCTAssertEqual(Array(afterEmpty.spans.prefix(2)), opening.spans.filter { $0.text != "Provisional" })
        await owner.close()
    }

    func testFourHundredMillisecondLookbackIsClippedAndDeliveredExactlyOnce() async throws {
        let q = LiveDraftPacketQueue(source: .microphone)
        let ids = (UUID(), UUID(), Date())
        q.watch()
        for start in stride(from: 0, to: 8_000, by: 2_000) {
            q.offer(packet(.microphone, Int64(start), 2_000, ids: ids))
        }
        var iterator = q.install().makeAsyncIterator()
        q.offer(packet(.microphone, 8_000, 200, ids: ids))
        let prefix = await iterator.next(), next = await iterator.next()
        XCTAssertEqual(prefix?.sampleIdentity?.startSample, 1_600)
        XCTAssertEqual(prefix?.sampleIdentity?.sampleCount, 6_400)
        XCTAssertEqual(prefix?.clockAnchor?.sampleContinuousNanos, 1_100_000_000)
        let expected = (1_600..<8_000).map(Int16.init)
        XCTAssertEqual(prefix?.audioData, expected.withUnsafeBytes { Data($0) })
        XCTAssertEqual(next?.sampleIdentity?.startSample, 8_000)
        q.stop()
        let end = await iterator.next()
        XCTAssertNil(end)
    }

    func testFallbackKeepsPrerollWhenTheFirstSubscriberRefusesBeforeAnotherPacket() async throws {
        let q = LiveDraftPacketQueue(source: .system)
        let ids = (UUID(), UUID(), Date()), permission = NativeMutationFence()
        let original = packet(.system, 0, 160, ids: ids, admission: permission)
        q.watch()
        q.offer(original)
        var first = q.install().makeAsyncIterator()
        let offered = await first.next()
        XCTAssertEqual(offered?.audioData, original.audioData)
        q.stop(watch: true)
        var replacement = q.install().makeAsyncIterator()
        q.offer(packet(.system, 160, 160, ids: ids, admission: permission))
        let replayed = await replacement.next(), fresh = await replacement.next()
        XCTAssertEqual(replayed?.sampleIdentity, original.sampleIdentity)
        XCTAssertEqual(fresh?.sampleIdentity?.startSample, 160)
        permission.invalidate()
        q.stop(watch: true)
        var revoked = q.install().makeAsyncIterator()
        q.stop()
        let end = await revoked.next()
        XCTAssertNil(end, "A replaced recogniser cannot acquire the revoked Mac-audio prefix")
    }

    func testPausedOrReplacedContinuityDoesNotReplayItsEarlierPCM() async throws {
        let q = LiveDraftPacketQueue(source: .system)
        q.watch(); q.offer(packet(.system, 0, 3_200))
        let fresh = packet(.system, 0, 160)
        q.offer(fresh)
        var first = q.install().makeAsyncIterator()
        let value = await first.next()
        XCTAssertEqual(value?.sampleIdentity, fresh.sampleIdentity)
        q.stop()
        q.offer(packet(.system, 160, 160))
        var next = q.install().makeAsyncIterator()
        q.stop()
        let inactive = await next.next()
        XCTAssertNil(inactive)
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !((await condition())) {
            guard ContinuousClock.now < deadline else { XCTFail("Live source did not reach the expected state"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func packet(_ track: AudioSource, _ start: Int64, _ length: Int64,
                        ids: (UUID, UUID, Date) = (UUID(), UUID(), Date()),
                        admission: NativeMutationFence = NativeMutationFence()) -> CapturedAudio {
        let identity = LiveAudioSampleIdentity(recordingGeneration: ids.0, continuityID: ids.1,
            startSample: start, sampleCount: length, sampleRate: 16_000, approximateOrigin: ids.2)
        let pcm = (start..<(start + length)).map(Int16.init)
        let time = 1_000_000_000 + UInt64(start) * 62_500
        return CapturedAudio(timestamp: ids.2.addingTimeInterval(Double(start) / 16_000),
            audioData: pcm.withUnsafeBytes { Data($0) }, duration: Double(length) / 16_000, source: track,
            sampleIdentity: identity, clockAnchor: .init(sampleContinuousNanos: time, callbackContinuousNanos: time + 9_000,
                uncertaintyNanos: 100, nativePresentationValue: start, nativePresentationTimescale: 16_000,
                nativeSampleRate: 16_000, nativeFrameCount: Int(length)),
            systemAudioAdmission: track == .system ? admission : nil)
    }
}

private actor TimedPreviewFixture: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await receive(.ready)
        for await packet in input {
            guard let identity = packet.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            for (text, final, partial) in [("early", false, UInt64(3_000)), ("settled", true, UInt64(5_000))] {
                let timing = LivePreviewRecognitionTiming(tapContinuousNanos: 1_000, callbackContinuousNanos: 1_500,
                    appendContinuousNanos: 2_000, partialContinuousNanos: partial, uncertaintyNanos: 10)
                try await receive(.update(.init(source: identity, startSample: 0, endSample: identity.sampleCount,
                    text: text, tokens: [], isFinal: final, timing: timing)))
            }
        }
    }
}

private actor CuePreviewFixture: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await receive(.ready)
        var opening: LiveAudioSampleIdentity?
        for await packet in input {
            guard let source = packet.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            if source.startSample == 0 { opening = source }
            guard let opening else { throw VoiceRecognitionError.invalidInput }
            switch source.startSample {
            case 0:
                try await receive(event("…", source: opening, range: 0..<20, partial: 2_000_000))
                try await receive(event("[_tt_12]", source: opening, range: 20..<40, partial: 3_000_000))
                try await receive(event("[applause]", source: opening, range: 40..<60, partial: 4_000_000))
                try await receive(event("[music] go go", source: opening, range: 60..<160, partial: 5_000_000))
            case 160:
                try await receive(event("[music] go go now", source: opening, range: 60..<160, partial: 6_000_000))
            case 320:
                try await receive(event("(silence)", source: opening, range: 60..<160, partial: 7_000_000, final: true))
                try await receive(event("go go", source: source, range: 320..<480, partial: 8_000_000))
            default: throw VoiceRecognitionError.invalidInput
            }
        }
    }

    private func event(_ text: String, source: LiveAudioSampleIdentity, range: Range<Int64>, partial: UInt64,
                       final: Bool = false) -> VoiceRecognitionEvent {
        .update(.init(source: source, startSample: range.lowerBound, endSample: range.upperBound,
            text: text, tokens: [], isFinal: final,
            timing: .init(tapContinuousNanos: 1_000_000, callbackContinuousNanos: 1_100_000,
                appendContinuousNanos: 1_200_000, partialContinuousNanos: partial, uncertaintyNanos: 10)))
    }
}

private actor CueWithdrawalFixture: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await receive(.ready)
        var opening: LiveAudioSampleIdentity?
        for await packet in input {
            guard let source = packet.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            if source.startSample == 0 { opening = source }
            guard let opening else { throw VoiceRecognitionError.invalidInput }
            switch source.startSample {
            case 0:
                try await receive(event("Settled", source: opening, range: 0..<40, final: true))
                try await receive(event("Provisional", source: opening, range: 40..<80))
                try await receive(event("Other provisional", source: opening, range: 80..<120))
            case 160:
                try await receive(event("[music]", source: opening, range: 60..<100, final: true))
                try await receive(event("…", source: opening, range: 40..<80))
                try await receive(event("[blank_audio]", source: opening, range: 0..<40, final: true))
                try await receive(event("First checkpoint", source: source, range: 160..<320))
            case 320:
                try await receive(event("", source: opening, range: 40..<80))
                try await receive(event("Second checkpoint", source: source, range: 320..<480))
            default: throw VoiceRecognitionError.invalidInput
            }
        }
    }

    private func event(_ text: String, source: LiveAudioSampleIdentity, range: Range<Int64>, final: Bool = false) -> VoiceRecognitionEvent {
        .update(.init(source: source, startSample: range.lowerBound, endSample: range.upperBound,
            text: text, tokens: [], isFinal: final))
    }
}

private actor HeldWindowedDecoder: VoiceRecognitionProtocol {
    private(set) var starts = 0
    private var stopping: CheckedContinuation<Void, Never>?
    var waitingToStop: Bool { stopping != nil }
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        starts += 1
        try await receive(.ready)
        for await _ in input {}
        if starts == 1 { await withCheckedContinuation { stopping = $0 } }
    }
    func finishFirstStop() {
        stopping?.resume()
        stopping = nil
    }
}

private actor PreviewProbe: VoiceRecognitionProtocol {
    private(set) var starts = 0
    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        starts += 1
        try await receive(.ready)
        for await audio in input {
            try Task.checkCancellation()
            guard let id = audio.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            try await receive(.update(.init(source: id, startSample: id.startSample, endSample: id.startSample + id.sampleCount,
                                            text: audio.source.rawValue, tokens: [], isFinal: false)))
        }
    }
}

private final class PreviewAttempts: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

private actor RefusedPreview: VoiceRecognitionProtocol {
    private let reason: VoiceRecognitionError
    init(_ reason: VoiceRecognitionError = .insufficientResources) { self.reason = reason }
    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) throws {
        throw reason
    }
}

private final class PreviewAssetAvailability: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var installed: Bool { lock.withLock { value } }
    func setInstalled() { lock.withLock { value = true } }
}

private actor PreviewMarkerCount {
    private(set) var recognitionEvents = 0
    func observe(_ event: VoiceRecognitionEvent) {
        switch event {
        case .discontinuity: break
        default: recognitionEvents += 1
        }
    }
}

private actor HeldNativeShutdown: VoiceRecognitionProtocol {
    private var mayFinish = false
    private var waiter: CheckedContinuation<Void, Never>?
    var retiring: Bool { waiter != nil }
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await receive(.ready)
        for await _ in input {}
        if !mayFinish { await withCheckedContinuation { waiter = $0 } }
    }
    func release() {
        mayFinish = true
        waiter?.resume()
        waiter = nil
    }
}
