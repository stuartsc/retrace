import AVFAudio
import CryptoKit
import Darwin
import Foundation
@testable import Processing
import Shared
import XCTest
@testable import App

final class ContinuousPreviewLoadTests: XCTestCase {
    private static let sources: [AudioSource] = [.microphone, .system]
    private static let rate = 16_000
    private static let packetFrames = 1_600
    private static let cycleSeconds = 15
    private static let cycleFrames = rate * cycleSeconds
    private static let packetsPerCycle = cycleFrames / packetFrames
    private static let maximumLeadPackets = 16
    // A 15 s cycle also advances the 1.2 s fallback clock by 600 ms.
    // Moving by one more packet therefore samples all twelve offsets.
    private static func leadPackets(_ cycle: Int, sweep: Bool) -> Int {
        sweep ? 5 + (cycle % 12) : 10
    }

    private struct Track: Sendable {
        let continuity = UUID()
        let speechFrames: Int
        let packets: [Data]
    }

    private struct Delivery {
        var firstMilliseconds: Double?
        var openingCorrect: Bool?
        var initialWordCorrect: Bool?
        var firstOpeningMilliseconds: Double?
        var endingSeen = false
        var lastWindowFrame = 0
    }

    private struct FeedReceipt {
        var maximumLateness = 0.0
        var latePackets = 0
    }

    func testPacedDualCPUFallback() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let requestedCycles = environment["RETRACE_PREVIEW_LOAD_CYCLES"] else {
            throw XCTSkip("Set RETRACE_PREVIEW_LOAD_CYCLES to run the paced local two-track load test")
        }
        let cycles = try XCTUnwrap(Int(requestedCycles))
        guard (1...240).contains(cycles) else { throw VoiceRecognitionError.invalidInput }
        let modelPath = try XCTUnwrap(environment["RETRACE_SUSTAINED_PREVIEW_MODEL"])
        let fixturePath = try XCTUnwrap(environment["RETRACE_SUSTAINED_PREVIEW_FIXTURES"])
        let modelURL = URL(fileURLWithPath: modelPath)
        try Self.verifyDigest(modelURL, "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b",
                              maximumBytes: 100_000_000)
        let folder = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let tracks = try [
            AudioSource.microphone: Self.readTrack(folder.appendingPathComponent("microphone.wav"),
                digest: "be77a37682c223cbb00023fc4795e1936a56e46eccdb590cfec401193960687c"),
            AudioSource.system: Self.readTrack(folder.appendingPathComponent("system.wav"),
                digest: "9ecbe1542c305ed65439804e76921a50241596e691e555700fe04bae884f5351")
        ]

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "io.retrace.preview-load.\(UUID())"))
        let selection = LivePreviewDecoderSelection.read(from: defaults, configuredPath: modelURL.path)
        guard selection.modelURL == modelURL, selection.modelIsReadable, !selection.requestsMetal else {
            throw VoiceRecognitionError.invalidInput
        }
        let model: LocalWindowedPreviewModel
        let savedSpeech: SavedSpeechLoad?
        if let smallPath = environment["RETRACE_PREVIEW_LOAD_SMALL_MODEL"] {
            #if DEBUG
            guard environment["RETRACE_TEST_DISABLE_FILE_LOGGING"] == "1" else {
                XCTFail("Launch the Small overlap test with RETRACE_TEST_DISABLE_FILE_LOGGING=1")
                return
            }
            let track = try XCTUnwrap(tracks[.microphone])
            let load = try await SavedSpeechLoad.prepare(path: smallPath, track: track)
            let tiny = WhisperCppTranscriptionService(modelPath: modelURL.path, useGPU: false,
                modelResidency: .onDemand(idleTimeout: .seconds(15)), livePreview: true)
            let witness = load.witness
            await tiny.setNativeInferenceStartedForTesting { witness.previewStarted() }
            model = LocalWindowedPreviewModel(selection: { selection }, makeDecoder: { _, _ in tiny })
            savedSpeech = load
            #else
            throw XCTSkip("Small overlap requires a debug test build")
            #endif
        } else {
            model = LocalWindowedPreviewModel(selection: { selection })
            savedSpeech = nil
        }
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let microphone = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .microphone)
        let system = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .system)
        let controller = LiveTranscriptionController(previewGovernor: governor, changed: {},
            makeSystemRecognizer: { throw VoiceRecognitionError.missingAssets },
            makeWindowedRecognizer: { system }, makeMicrophoneWindowedRecognizer: { microphone },
            nativeSpeechAssetsInstalled: { false }, makeRecognizer: { throw VoiceRecognitionError.missingAssets })
        await governor.updateEnvironment(.init(idleSeconds: 0))
        await controller.setSystemAudioEnabled(true)
        await controller.setEnabled(true)
        await controller.setRecording(true)
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while true {
                let snapshot = await controller.snapshot()
                if Self.sources.allSatisfy({ snapshot.sources[$0]?.state == .windowedPreview }) { break }
                guard ContinuousClock.now < deadline else { throw VoiceRecognitionError.unavailable }
                try await Task.sleep(for: .milliseconds(10))
            }
            let sweep = environment["RETRACE_PREVIEW_LOAD_SWEEP"] == "1"
            try await Self.replay(cycles: cycles, sweep: sweep, tracks: tracks, controller: controller,
                                  microphone: microphone, system: system, savedSpeech: savedSpeech)
        } catch {
            await controller.close()
            await governor.close()
            await savedSpeech?.decoder.cleanup()
            throw error
        }
        await controller.close()
        await governor.close()
        await savedSpeech?.decoder.cleanup()
    }

    private static func replay(cycles: Int, sweep: Bool, tracks: [AudioSource: Track], controller: LiveTranscriptionController,
                               microphone: LocalWindowedPreviewRecognizer, system: LocalWindowedPreviewRecognizer,
                               savedSpeech: SavedSpeechLoad?) async throws {
        let bridge = LiveRecognitionPacketBridge()
        let input = controller.input
        // Give the bridge a separate consumer, as in the app. Per-source drop
        // flags also cover the downstream input queue, where no total is exposed.
        let drops = InputDrops()
        let consumer = Task.detached(priority: .userInitiated) {
            var echo = RecognitionEchoFilter()
            for await _ in bridge.arrivals {
                while let event = bridge.next() {
                    switch event {
                    case .reset: echo.reset()
                    case .audio(let packet):
                        let queue = packet.source == .microphone ? input.microphone : input.system
                        let hadDropped = queue.didDrop
                        input.offer(echo.recognitionPacket(packet))
                        if !hadDropped && queue.didDrop { drops.increment(packet.source) }
                    }
                }
            }
        }
        let generation = UUID()
        print("PREVIEW_LOAD_START cycles=\(cycles) seconds_per_cycle=\(cycleSeconds) packet_ms=100 decoder=tiny_cpu cold_start=true")
        fflush(nil)
        let origin = Date()
        let captureStart = AudioCaptureClock.nowNanos()
        let started = ContinuousClock.now
        do {
            async let feed = Self.feed(cycles: cycles, sweep: sweep, tracks: tracks, bridge: bridge, generation: generation,
                                 started: started, captureStart: captureStart, origin: origin)
            async let foreground = foregroundProbe(seconds: cycles * cycleSeconds, started: started)
            async let overlap = savedSpeech?.run(seconds: cycles * cycleSeconds, sweep: sweep, started: started)
            var firstMisses: [AudioSource: Int] = [:]
            var missingEndings: [AudioSource: Int] = [:]
            var incompleteWindows: [AudioSource: Int] = [:]
            var wrongOpenings: [AudioSource: Int] = [:]
            var wrongFirstWords: [AudioSource: Int] = [:]
            var totalEdits: [AudioSource: Int] = [:]
            var maximumFirst: [AudioSource: Double] = [:]
            var previousResults: [AudioSource: Int] = [:]
            for cycle in 0..<cycles {
                let cycleStart = cycle * cycleFrames
                let deadline = started.advanced(by: .seconds((cycle + 1) * cycleSeconds))
                let lead = leadPackets(cycle, sweep: sweep)
                let leadFrames = lead * packetFrames
                let speechStartTime = started.advanced(by: .milliseconds((cycle * packetsPerCycle + lead) * 100))
                var delivery: [AudioSource: Delivery] = [:]
                var last: LiveTranscriptionSnapshot?
                // Independent of the feeder. A slow snapshot never delays the next packet.
                // We poll midway between callbacks and score only observations before the cycle ends.
                for poll in 0..<packetsPerCycle {
                    let due = started.advanced(by: .milliseconds((cycle * packetsPerCycle + poll) * 100 + 50))
                    try await Task.sleep(until: due, clock: .continuous)
                    guard ContinuousClock.now < deadline else { break }
                    let snapshot = await controller.snapshot()
                    let observed = ContinuousClock.now
                    guard observed < deadline else { break }
                    last = snapshot
                    for source in sources {
                        guard let track = tracks[source], let lane = snapshot.sources[source] else { continue }
                        let speechStart = Int64(cycleStart + leadFrames)
                        let speechEnd = Int64(cycleStart + leadFrames + track.speechFrames)
                        var result = delivery[source] ?? Delivery()
                        for span in lane.spans where span.source.recordingGeneration == generation
                            && span.source.continuityID == track.continuity
                            // A lookback that includes the previous cycle's trailing silence
                            // is valid. Only score a window reaching into this utterance.
                            && span.startSample >= Int64(cycleStart - 2 * rate)
                            && span.startSample < speechEnd && span.endSample > max(speechStart, span.startSample)
                            && !span.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let words = span.text.lowercased().split { !$0.isLetter && !$0.isNumber }
                            let opening = source == .microphone ? ["on", "thursday"] : ["please", "move"]
                            let matches = words.prefix(2).map(String.init) == opening
                            let elapsed = milliseconds(observed - speechStartTime)
                            if result.firstMilliseconds == nil {
                                result.firstMilliseconds = elapsed
                                result.initialWordCorrect = words.first.map(String.init) == opening[0]
                                result.openingCorrect = matches
                            }
                            if result.firstOpeningMilliseconds == nil && matches {
                                result.firstOpeningMilliseconds = elapsed
                            }
                            let through = Int(min(span.endSample, speechEnd) - speechStart)
                            result.lastWindowFrame = max(result.lastWindowFrame, through)
                            if words.last == (source == .microphone ? "station" : "begins") {
                                result.endingSeen = true
                            }
                        }
                        delivery[source] = result
                    }
                }
                var readings: [String] = []
                for source in sources {
                    let metrics = await (source == .microphone ? microphone : system).metrics
                    let observed = delivery[source] ?? Delivery()
                    if let first = observed.firstMilliseconds {
                        maximumFirst[source] = max(maximumFirst[source] ?? 0, first)
                    } else {
                        firstMisses[source, default: 0] += 1
                    }
                    let target = tracks[source]?.speechFrames ?? 0
                    // The recogniser timestamps a window, including audio where
                    // no word was decoded. Score heard words independently.
                    if observed.lastWindowFrame < target { incompleteWindows[source, default: 0] += 1 }
                    if !observed.endingSeen { missingEndings[source, default: 0] += 1 }
                    if observed.openingCorrect == false { wrongOpenings[source, default: 0] += 1 }
                    if observed.initialWordCorrect == false { wrongFirstWords[source, default: 0] += 1 }
                    let words = last?.sources[source]?.spans.filter {
                        $0.source.recordingGeneration == generation && $0.source.continuityID == tracks[source]?.continuity &&
                        $0.startSample < Int64(cycleStart + leadFrames + target) &&
                        $0.endSample > Int64(cycleStart + leadFrames)
                    }.sorted { $0.startSample < $1.startSample }.flatMap { span in
                        span.text.lowercased().split { !$0.isLetter && !$0.isNumber }.map { $0 == "12" ? "twelve" : String($0) }
                    } ?? []
                    let edits = wordEdits(reference: reference(source), observed: words)
                    totalEdits[source, default: 0] += edits
                    let results = metrics.submittedResults - (previousResults[source] ?? 0)
                    previousResults[source] = metrics.submittedResults
                    let opening = observed.openingCorrect.map(String.init) ?? "missing"
                    let initial = observed.initialWordCorrect.map(String.init) ?? "missing"
                    readings.append("\(source.rawValue)_edits=\(edits) \(source.rawValue)_first_word=\(initial) \(source.rawValue)_pair_ms=\(format(observed.firstOpeningMilliseconds)) \(source.rawValue)_opening=\(opening) \(source.rawValue)_ending_seen=\(observed.endingSeen) \(source.rawValue)_first_ms=\(format(observed.firstMilliseconds)) \(source.rawValue)_window_frames=\(observed.lastWindowFrame)/\(target) \(source.rawValue)_results=\(results)")
                }
                print("PREVIEW_LOAD_CYCLE cycle=\(cycle + 1) quiet_lead_ms=\(lead * 100) \(readings.joined(separator: " "))")
                fflush(nil)
            }
            let receipt = try await feed
            let foregroundReceipt = try await foreground
            bridge.finish()
            await consumer.value
            let duration = milliseconds(ContinuousClock.now - started) / 1_000
            print("PREVIEW_LOAD_SUMMARY cycles=\(cycles) packets_per_source=\(cycles * packetsPerCycle) elapsed_s=\(format(duration)) max_feed_late_ms=\(format(receipt.maximumLateness)) packets_late_100ms=\(receipt.latePackets) main_hops=\(foregroundReceipt.count) p95_main_hop_ms=\(format(foregroundReceipt.p95)) max_main_hop_ms=\(format(foregroundReceipt.maximum))")
            for source in sources {
                let metrics = await (source == .microphone ? microphone : system).metrics
                print("PREVIEW_LOAD_SOURCE source=\(source.rawValue) first_misses=\(firstMisses[source, default: 0]) wrong_first_words=\(wrongFirstWords[source, default: 0]) short_or_wrong_openings=\(wrongOpenings[source, default: 0]) final_edits=\(totalEdits[source, default: 0]) reference_words=\(reference(source).count * cycles) missing_endings=\(missingEndings[source, default: 0]) incomplete_windows=\(incompleteWindows[source, default: 0]) max_first_ms=\(format(maximumFirst[source])) bridge_drops=\(bridge.losses.counts[source, default: 0]) input_drop_episodes=\(drops.count(source)) inferences=\(metrics.inferenceCompleted)/\(metrics.inferenceStarted) submitted=\(metrics.submittedResults) blank=\(metrics.blankResults) superseded=\(metrics.supersededPendingWindows) deferred=\(metrics.admissionDeferred) cancelled=\(metrics.governorCancelled) max_inference_ms=\(format(metrics.maximumInferenceMilliseconds))")
            }
            if let overlapReceipt = try await overlap {
                overlapReceipt.reportAndCheck()
                let bridgeDrops = sources.reduce(0) { $0 + bridge.losses.counts[$1, default: 0] }
                let inputDrops = sources.reduce(0) { $0 + drops.count($1) }
                XCTAssertEqual(bridgeDrops, 0, "Overlapping load comparison has bridge drops")
                XCTAssertEqual(inputDrops, 0, "Overlapping load comparison has input drops")
                let expectedPackets = UInt64(cycles * packetsPerCycle)
                XCTAssertEqual(input.microphone.packetActivity.serial, expectedPackets, "Microphone input did not receive every packet")
                XCTAssertEqual(input.system.packetActivity.serial, expectedPackets, "Mac audio input did not receive every packet")
                XCTAssertEqual(receipt.latePackets, 0, "Overlapping load comparison has packets at least 100 ms late")
            }
            fflush(nil)
        } catch {
            bridge.finish()
            await consumer.value
            throw error
        }
    }

    private static func feed(cycles: Int, sweep: Bool, tracks: [AudioSource: Track], bridge: LiveRecognitionPacketBridge,
                             generation: UUID, started: ContinuousClock.Instant, captureStart: UInt64,
                             origin: Date) async throws -> FeedReceipt {
        let outputAdmission = NativeMutationFence()
        var total = FeedReceipt()
        for cycle in 0..<cycles {
            let skip = maximumLeadPackets - leadPackets(cycle, sweep: sweep)
            var maximumLateness = 0.0
            for index in 0..<packetsPerCycle {
                let tick = cycle * packetsPerCycle + index
                let offset = tick * packetFrames
                let due = started.advanced(by: .milliseconds((tick + 1) * 100))
                try await Task.sleep(until: due, clock: .continuous)
                let lateness = max(0, milliseconds(ContinuousClock.now - due))
                maximumLateness = max(maximumLateness, lateness)
                if lateness >= 100 { total.latePackets += 1 }
                for source in sources {
                    guard let track = tracks[source] else { throw VoiceRecognitionError.invalidInput }
                    bridge.offer(.init(timestamp: origin.addingTimeInterval(Double(offset) / Double(rate)),
                        audioData: track.packets[index + skip], duration: 0.1, source: source,
                        sampleIdentity: .init(recordingGeneration: generation, continuityID: track.continuity,
                            startSample: Int64(offset), sampleCount: Int64(packetFrames), sampleRate: rate, approximateOrigin: origin),
                        clockAnchor: .init(sampleContinuousNanos: captureStart + UInt64(offset) * 62_500,
                            // Authored PCM on a shared synthetic clock. A missing
                            // uncertainty would bypass the production echo filter.
                            callbackContinuousNanos: AudioCaptureClock.nowNanos(), uncertaintyNanos: 0,
                            nativePresentationValue: Int64(offset), nativePresentationTimescale: Int32(rate),
                            nativeSampleRate: Double(rate), nativeFrameCount: packetFrames),
                        systemAudioAdmission: source == .system ? outputAdmission : nil))
                }
            }
            total.maximumLateness = max(total.maximumLateness, maximumLateness)
            let loss = bridge.losses.counts
            print("PREVIEW_LOAD_FEED cycle=\(cycle + 1) max_feed_late_ms=\(format(maximumLateness)) mic_bridge_drops_total=\(loss[.microphone, default: 0]) system_bridge_drops_total=\(loss[.system, default: 0])")
        }
        return total
    }

    private struct SavedSpeechLoad: Sendable {
        let decoder: SavedSpeechDecoder
        let pcm: Data
        var witness: OverlapWitness { decoder.witness }

        #if DEBUG
        static func prepare(path: String, track: Track) async throws -> Self {
            let url = URL(fileURLWithPath: path)
            try verifyDigest(url, "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
                             maximumBytes: 500_000_000)
            // Reuse the pinned microphone sentence with 1.6 s of initial
            // silence and at least 2 s of trailing silence in exactly 15 s of PCM.
            var pcm = Data(capacity: cycleFrames * MemoryLayout<Int16>.size)
            for packet in track.packets.prefix(packetsPerCycle) { pcm.append(packet) }
            guard pcm.count == cycleFrames * MemoryLayout<Int16>.size else {
                throw VoiceRecognitionError.invalidInput
            }
            let native = WhisperCppTranscriptionService(modelPath: url.path, useGPU: false)
            let trace = OverlapWitness()
            await native.setNativeInferenceStartedForTesting { trace.savedSpeechStarted() }
            let load = Self(decoder: SavedSpeechDecoder(native: native, witness: trace), pcm: pcm)
            // Warm just the Small context before the test clock. Tiny still
            // loads on demand, as it does in the comparison without Small.
            do {
                try await load.decoder.initialize()
            } catch {
                await load.decoder.cleanup()
                throw error
            }
            return load
        }
        #endif

        func run(seconds: Int, sweep: Bool, started: ContinuousClock.Instant) async throws -> OverlapReceipt {
            var receipt = OverlapReceipt()
            let replayEnd = started.advanced(by: .seconds(seconds))
            let firstOnset = leadPackets(0, sweep: sweep) * 100
            for minute in stride(from: 0, to: seconds, by: 60) {
                let due = started.advanced(by: .milliseconds(minute * 1_000 + firstOnset))
                // The trial has a 100 ms launch deadline. Distinguish OS
                // wake-up delay from actual time spent preparing the PCM.
                try await Task.sleep(until: due, tolerance: .milliseconds(1), clock: .continuous)
                receipt.scheduled += 1
                let wake = ContinuousClock.now
                receipt.maximumWakeDelay = max(receipt.maximumWakeDelay, milliseconds(wake - due))
                receipt.maximumStartLateness = max(receipt.maximumStartLateness, receipt.maximumWakeDelay)
                let nextPacket = due.advanced(by: .milliseconds(100))
                guard wake < nextPacket else { receipt.lateStarts += 1; continue }

                let cycle = minute / cycleSeconds
                let speech = started.advanced(by: .milliseconds(minute * 1_000 + leadPackets(cycle, sweep: sweep) * 100))
                let cycleEnd = started.advanced(by: .seconds(minute + cycleSeconds))
                witness.expectPreview(in: speech..<cycleEnd)
                // This permit is deliberately independent of the preview governor.
                // The native abort callback checks elapsed wall time synchronously.
                let permit = BackgroundProcessingPermit(threadCount: 1)
                permit.cancellation.expire(at: 20) { (ContinuousClock.now - due) / .seconds(1) }
                let decision = try? await withTaskCancellationHandler {
                    try await BackgroundProcessingContext.$permit.withValue(permit) {
                        try await AudioTranscriptionRetryPipeline.transcribeBest(audioData: pcm,
                            sampleRate: rate, channels: 1, transcriptionService: decoder, wordLevel: false,
                            initialPrompt: nil, profile: .liveFirstPass)
                    }
                } onCancel: { permit.cancellation.cancel() }
                let completedAt = ContinuousClock.now
                let observed = witness.finish()
                try Task.checkCancellation()

                if permit.cancellation.didExpire || completedAt >= due.advanced(by: .seconds(20)) {
                    receipt.timeouts += 1
                }
                if completedAt > replayEnd { receipt.finishedAfterFeed += 1 }
                if let began = observed.start {
                    receipt.maximumPreparation = max(receipt.maximumPreparation, milliseconds(began - wake))
                    receipt.maximumStartLateness = max(receipt.maximumStartLateness, milliseconds(began - due))
                    if began >= nextPacket { receipt.lateStarts += 1 }
                    if let returned = observed.end {
                        receipt.maximumRun = max(receipt.maximumRun, milliseconds(returned - began))
                    }
                }
                if observed.count == 1, let decision, decision.attempts == 1,
                   case .small? = decision.transcription.whisperArchitecture,
                   decision.transcription.duration == Double(cycleSeconds) {
                    receipt.completed += 1
                    if observed.previewStarts > 0 { receipt.overlapped += 1 }
                    receipt.previewStartsWhileActive += observed.previewStarts
                }
            }
            return receipt
        }
    }

    private struct OverlapReceipt {
        var scheduled = 0
        var completed = 0
        var overlapped = 0
        var previewStartsWhileActive = 0
        var timeouts = 0
        var lateStarts = 0
        var finishedAfterFeed = 0
        var maximumWakeDelay = 0.0
        var maximumPreparation = 0.0
        var maximumStartLateness = 0.0
        var maximumRun = 0.0

        func reportAndCheck() {
            print("PREVIEW_LOAD_SMALL scheduled=\(scheduled) completed=\(completed) overlapped=\(overlapped) tiny_starts_during_small=\(previewStartsWhileActive) timed_out=\(timeouts) late_starts=\(lateStarts) finished_after_feed=\(finishedAfterFeed) max_wake_late_ms=\(format(maximumWakeDelay)) max_prep_ms=\(format(maximumPreparation)) max_start_late_ms=\(format(maximumStartLateness)) max_decode_ms=\(format(maximumRun))")
            XCTAssertEqual(completed, scheduled, "Each scheduled load needs one completed native Small first pass")
            XCTAssertEqual(overlapped, scheduled, "Each Small pass needs a Tiny native start during the target speech cycle")
            XCTAssertEqual(timeouts, 0, "A Small pass exceeded its 20-second permit")
            XCTAssertEqual(lateStarts, 0, "A Small pass started at least one packet late")
            XCTAssertEqual(finishedAfterFeed, 0, "A Small pass finished after the paced replay")
        }
    }

    /// Records when Whisper returns, before the retry pipeline assesses the text.
    private actor SavedSpeechDecoder: TranscriptionProtocol {
        private let native: WhisperCppTranscriptionService
        nonisolated let witness: OverlapWitness

        init(native: WhisperCppTranscriptionService, witness: OverlapWitness) {
            self.native = native
            self.witness = witness
        }

        func initialize() async throws { try await native.initialize() }
        func cleanup() async { await native.cleanup() }

        func transcribe(_ audioData: Data) async throws -> TranscriptionResult {
            try await native.transcribe(audioData)
        }

        func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool,
                                      initialPrompt: String?) async throws -> DetailedTranscriptionResult {
            try await transcribeWithTimestamps(audioData, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
        }

        func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool,
                                      initialPrompt: String?, languageHint: String?) async throws -> DetailedTranscriptionResult {
            defer { witness.savedSpeechReturned() }
            return try await native.transcribeWithTimestamps(audioData, wordLevel: wordLevel,
                                                              initialPrompt: initialPrompt, languageHint: languageHint)
        }
    }

    /// The existing Whisper hooks record entry to actual native inference.
    /// Count only Tiny entries between Small's native entry and decoder return,
    /// during the targeted cycle after its first authored speech sample.
    private final class OverlapWitness: @unchecked Sendable {
        private let lock = NSLock()
        private var speech: Range<ContinuousClock.Instant>?
        private var start: ContinuousClock.Instant?
        private var end: ContinuousClock.Instant?
        private var smallStarts = 0
        private var previewStarts = 0

        func expectPreview(in speech: Range<ContinuousClock.Instant>) {
            lock.withLock { self.speech = speech }
        }

        func savedSpeechStarted() {
            lock.withLock {
                start = ContinuousClock.now
                smallStarts += 1
            }
        }

        func savedSpeechReturned() {
            lock.withLock { end = ContinuousClock.now }
        }

        func previewStarted() {
            lock.withLock {
                if start != nil, end == nil, speech?.contains(ContinuousClock.now) == true { previewStarts += 1 }
            }
        }

        func finish() -> (start: ContinuousClock.Instant?, end: ContinuousClock.Instant?, count: Int, previewStarts: Int) {
            lock.withLock {
                let observed = (start, end, smallStarts, previewStarts)
                speech = nil
                start = nil
                end = nil
                smallStarts = 0
                previewStarts = 0
                return observed
            }
        }
    }

    private static func foregroundProbe(seconds: Int, started: ContinuousClock.Instant) async throws -> (count: Int, p95: Double, maximum: Double) {
        var latencies: [Double] = []
        for second in 0..<seconds {
            try await Task.sleep(until: started.advanced(by: .milliseconds(second * 1_000 + 250)), clock: .continuous)
            let beforeHop = ContinuousClock.now
            let onMain = await MainActor.run { ContinuousClock.now }
            latencies.append(milliseconds(onMain - beforeHop))
        }
        latencies.sort()
        return (seconds, latencies[(seconds * 95 - 1) / 100], latencies[seconds - 1])
    }

    private static func readTrack(_ url: URL, digest: String) throws -> Track {
        try verifyDigest(url, digest, maximumBytes: 640_000)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let leadFrames = maximumLeadPackets * packetFrames
        let maximumSpeechFrames = cycleFrames - leadFrames - 2 * rate
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == Double(rate),
              file.length > 0, file.length <= Int64(maximumSpeechFrames),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192) else {
            throw VoiceRecognitionError.invalidInput
        }
        var samples = [Int16](repeating: 0, count: leadFrames)
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.int16ChannelData?[0] else {
                throw VoiceRecognitionError.invalidInput
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        let speechEnd = samples.count
        guard speechEnd == leadFrames + Int(file.length), samples.contains(where: { $0 != 0 }) else {
            throw VoiceRecognitionError.invalidInput
        }
        samples.append(contentsOf: repeatElement(0, count: cycleFrames + leadFrames - speechEnd))
        let packets = stride(from: 0, to: samples.count, by: packetFrames).map { start in
            samples[start..<(start + packetFrames)].withUnsafeBytes { Data($0) }
        }
        return Track(speechFrames: speechEnd - leadFrames, packets: packets)
    }

    private static func verifyDigest(_ url: URL, _ expected: String, maximumBytes: Int) throws {
        let file = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard file.isRegularFile == true, file.isSymbolicLink != true, (1...maximumBytes).contains(file.fileSize ?? 0),
              SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
                .map({ String(format: "%02x", $0) }).joined() == expected else {
            throw VoiceRecognitionError.invalidInput
        }
    }

    private static func reference(_ source: AudioSource) -> [String] {
        let prompt = source == .microphone
            ? "on thursday the courier counted twelve green folders before returning to the railway station"
            : "please move the copper lantern to the northern balcony before the evening concert begins"
        return prompt.split(separator: " ").map(String.init)
    }

    // Whole final controller text, including repeats. No credit for an earlier
    // correct hypothesis if it disappeared again before the cycle ended.
    private static func wordEdits(reference: [String], observed: [String]) -> Int {
        var costs = Array(0...reference.count)
        for word in observed {
            var diagonal = costs[0]
            costs[0] += 1
            for (i, expected) in reference.enumerated() {
                let nextDiagonal = costs[i + 1]
                costs[i + 1] = min(diagonal + (word == expected ? 0 : 1), min(costs[i], nextDiagonal) + 1)
                diagonal = nextDiagonal
            }
        }
        return costs[reference.count]
    }

    private static func milliseconds(_ duration: Duration) -> Double { duration / .milliseconds(1) }
    private static func format(_ value: Double?) -> String { value.map { String(format: "%.3f", $0) } ?? "missing" }

    private final class InputDrops: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [AudioSource: Int] = [:]
        func increment(_ source: AudioSource) { lock.withLock { counts[source, default: 0] += 1 } }
        func count(_ source: AudioSource) -> Int { lock.withLock { counts[source, default: 0] } }
    }
}
