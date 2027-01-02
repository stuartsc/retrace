import AVFAudio
import CryptoKit
import Darwin
import Foundation
import Processing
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
        let model = LocalWindowedPreviewModel(selection: { selection })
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
                                  microphone: microphone, system: system)
        } catch {
            await controller.close()
            await governor.close()
            throw error
        }
        await controller.close()
        await governor.close()
    }

    private static func replay(cycles: Int, sweep: Bool, tracks: [AudioSource: Track], controller: LiveTranscriptionController,
                               microphone: LocalWindowedPreviewRecognizer, system: LocalWindowedPreviewRecognizer) async throws {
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
