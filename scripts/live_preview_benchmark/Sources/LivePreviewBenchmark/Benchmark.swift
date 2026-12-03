import AVFoundation
import App
import CryptoKit
import Foundation
import Processing
import Shared
import Speech

struct Oracle: Decodable {
    struct Utterance: Decodable {
        let source: String
        let ordinal: Int
        let text: String
        let onsetFrame: Int
        let endFrame: Int
        var words: [String] { normalized(text) }
    }
    let version: Int
    let sampleRate: Int
    let frames: Int
    let file: String
    let fileSHA256: String
    let utterances: [Utterance]
}

enum FixtureError: Error { case invalidInput, timedOut }
func normalized(_ value: String) -> [String] {
    value.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
}

func initialWordAssessment(_ observed: String, reference: [String]) -> String {
    let wanted = reference[0]
    if observed == wanted { return "correct" }
    if observed.allSatisfy(\.isNumber), let number = Int(observed), (0...9_999).contains(number) {
        let spell = NumberFormatter()
        spell.locale = Locale(identifier: "en_AU")
        spell.numberStyle = .spellOut
        if let rendered = spell.string(from: NSNumber(value: number)), normalized(rendered) == [wanted] {
            return "sameNumberFormatting"
        }
    }
    if wanted.hasSuffix(observed) { return "missingLeadingLetters" }
    if reference.dropFirst().contains(observed) { return "firstWordOmitted" }
    return "otherSubstitution"
}

struct Row: Encodable {
    let ordinal: Int
    let referenceOnsetFrame: Int
    let referenceFirstWord: String
    let run: String
    var firstWordsSeconds: Double?
    var firstRecognisedFrame: Int64?
    var firstWord: String?
    var initialWordAssessment: String?
    var settledFirstWord: String?
}

struct TrackReport: Encodable {
    let source: String
    var attempt: String
    let expectedUtterances: Int
    var fedFrames = 0
    var ready = false
    var nonemptyUpdatesObserved = 0
    var unmatchedUpdates = 0
    var windowedMeasures: LocalWindowedPreviewMetrics?
    var firstWordsObserved = 0
    var missingPreviews: Int?
    var readySeconds: Double?
    var p95FirstPartialSeconds: Double?
    var rows: [Row]
}

actor Observations {
    let labels: [Oracle.Utterance]
    let origin: UInt64
    var report: TrackReport
    init(source: AudioSource, labels: [Oracle.Utterance], origin: UInt64) {
        self.origin = origin
        self.labels = labels
        self.report = TrackReport(source: source.rawValue, attempt: "running", expectedUtterances: labels.count,
            rows: labels.map { Row(ordinal: $0.ordinal, referenceOnsetFrame: $0.onsetFrame,
                referenceFirstWord: $0.words[0], run: $0.ordinal == 0 ? "cold" : "warm") })
    }
    func observe(_ event: VoiceRecognitionEvent) {
        switch event {
        case .ready:
            report.ready = true
            report.readySeconds = Double(AudioCaptureClock.nowNanos() - origin) / 1e9
        case .update(let update):
            guard !normalized(update.text).isEmpty else { return }
            report.nonemptyUpdatesObserved += 1
            var matched = false
            let now = update.timing?.partialContinuousNanos ?? AudioCaptureClock.nowNanos()
            for (i, truth) in labels.enumerated() {
                let between: (Int64) -> Bool = { frame in
                    frame >= truth.onsetFrame - 1_600 && frame < truth.endFrame
                }
                // Apple sometimes groups utterances. Attribute only a timed lexical run inside
                // the independently authored interval, or the start of an ungrouped timed range.
                let timed = update.tokens.first { $0.hasStartBoundary && between($0.startSample) && !normalized($0.text).isEmpty }
                let word: String?
                let start: Int64
                if let timed { word = normalized(timed.text).first; start = timed.startSample }
                else if between(update.startSample) { word = normalized(update.text).first; start = update.startSample }
                else if update.tokens.isEmpty, labels.filter({ update.startSample < $0.endFrame && update.endSample > $0.onsetFrame }).count == 1,
                        update.startSample < truth.endFrame && update.endSample > truth.onsetFrame {
                    word = normalized(update.text).first
                    start = -1 // Local windows have no acoustic first-word timestamp.
                }
                else { continue }
                guard let word else { continue }
                matched = true
                if report.rows[i].firstWord == nil {
                    let onset = origin + UInt64(truth.onsetFrame) * 62_500
                    guard now >= onset else { continue }
                    report.rows[i].firstWordsSeconds = Double(now - onset) / 1e9
                    report.rows[i].firstRecognisedFrame = timed != nil && start >= 0 ? start : nil
                    report.rows[i].firstWord = word
                    report.rows[i].initialWordAssessment = initialWordAssessment(word, reference: truth.words)
                }
                if update.isFinal, report.rows[i].settledFirstWord == nil { report.rows[i].settledFirstWord = word }
            }
            if !matched { report.unmatchedUpdates += 1 }
        default: break
        }
    }
    func finish(_ disposition: String, fed: Int, attempted: Bool) -> TrackReport {
        report.fedFrames = fed
        report.attempt = disposition
        let delays = report.rows.compactMap(\.firstWordsSeconds).sorted()
        report.firstWordsObserved = delays.count
        report.missingPreviews = attempted ? labels.count - delays.count : nil
        if !delays.isEmpty { report.p95FirstPartialSeconds = delays[Int(ceil(Double(delays.count) * 0.95)) - 1] }
        return report
    }
}

@main struct Benchmark {
    struct Receipt: Encodable {
        let schemaVersion = 1
        let measuredAt: Date
        let appIdentity: String
        let processName: String
        let os: String
        let nativeEngineAvailable: Bool
        let nativeModuleStatus: String
        let engine: String
        let localeListedInstalled: Bool
        let localeReservedForIdentity: Bool
        let fixtureSHA256: String
        let sampleRate: Int
        let presentation = "Not observed. Headless benchmark has no window."
        let visibleDraws = 0
        let releaseLatencyGate = "Requires a separately observed in-window draw and a representative p95 population."
        let sources: [TrackReport]
    }

    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let fallback = args.count == 2 && args.last == "--windowed"
        guard #available(macOS 26, *), args.count == 1 || fallback else {
            FileHandle.standardError.write(Data("Usage: RetraceLivePreviewBenchmark /path/to/oracle.json [--windowed]\n".utf8))
            throw FixtureError.invalidInput
        }
        let oracleURL = URL(fileURLWithPath: args[0])
        let oracle = try JSONDecoder().decode(Oracle.self, from: Data(contentsOf: oracleURL))
        let pcm = try load(oracle, at: oracleURL.deletingLastPathComponent())
        let tracks: [AudioSource] = [.microphone, .system]
        let locale = Locale(identifier: "en-AU")
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults],
                                       attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        let status = await AssetInventory.status(forModules: [module])
        let installed = await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == "en-AU" }
        let reserved = await AssetInventory.reservedLocales.contains { $0.identifier(.bcp47) == "en-AU" }
        let began = ContinuousClock.now, start = AudioCaptureClock.nowNanos()
        let measuredAt = Date()
        let reports: [TrackReport]
        if fallback {
            guard ProcessInfo.processInfo.environment["RETRACE_TEST_DISABLE_FILE_LOGGING"] == "1" else {
                throw FixtureError.invalidInput
            }
            let labels = oracle.utterances.filter { $0.source == "system" }
            reports = [try await windowed(pcm[1], labels: labels)]
        } else { reports = await withTaskGroup(of: TrackReport.self) { group in
            for (channel, track) in tracks.enumerated() {
                group.addTask {
                    let labels = oracle.utterances.filter { $0.source == track.rawValue }
                    let observations = Observations(source: track, labels: labels, origin: start)
                    guard SpeechTranscriber.isAvailable, status == .installed else {
                        return await observations.finish("notRunExactModuleUnavailable", fed: 0, attempted: false)
                    }
                    return await paced(pcm[channel], track: track, start: start, began: began, observations: observations)
                }
            }
            var value: [TrackReport] = []
            for await report in group { value.append(report) }
            return value.sorted { $0.source < $1.source }
        } }
        let receipt = Receipt(measuredAt: measuredAt, appIdentity: Bundle.main.bundleIdentifier ?? "unbundled",
            processName: ProcessInfo.processInfo.processName, os: ProcessInfo.processInfo.operatingSystemVersionString,
            nativeEngineAvailable: SpeechTranscriber.isAvailable, nativeModuleStatus: String(describing: status), engine: fallback ? "localWindowedWhisperForcedRefusal" : "nativeStreaming",
            localeListedInstalled: installed,
            localeReservedForIdentity: reserved, fixtureSHA256: oracle.fileSHA256, sampleRate: oracle.sampleRate, sources: reports)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(receipt)
        if let path = ProcessInfo.processInfo.environment["RETRACE_LIVE_PREVIEW_FIXTURE_REPORT"] {
            try (json + Data([0x0a])).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
        FileHandle.standardOutput.write(json)
        FileHandle.standardOutput.write(Data([0x0a]))
    }

    static func windowed(_ pcm: Data, labels: [Oracle.Utterance]) async throws -> TrackReport {
        // Run the actual governor in a controlled active-user environment and
        // the actual fallback selected by the production controller on refusal.
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let thermal = ProcessInfo.processInfo.thermalState
        await governor.updateEnvironment(.init(idleSeconds: 0, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            pressureAllowsProcessing: thermal == .nominal || thermal == .fair))
        let owner = LiveTranscriptionController(previewGovernor: governor, sourceIdleTimeout: .seconds(75), retryInterval: .seconds(120),
                                               changed: {}, makeSystemRecognizer: { RefusedNative() })
        await owner.setMicrophoneEnabled(false)
        await owner.setSystemAudioEnabled(true)
        await owner.setRecording(true)
        await owner.setEnabled(true)
        let clock = ContinuousClock(), began = clock.now, start = AudioCaptureClock.nowNanos()
        let observations = Observations(source: .system, labels: labels, origin: start)
        let stream = await owner.updates()
        let observation = Task {
            var seen = Set<UUID>()
            for await value in stream {
                guard let lane = value.sources[.system] else { continue }
                if lane.state == .windowedPreview, !(await observations.report.ready) { await observations.observe(.ready) }
                for span in lane.spans {
                    guard let id = span.previewTraceID, seen.insert(id).inserted else { continue }
                    await observations.observe(.update(span))
                }
            }
        }
        let generation = UUID(), continuity = UUID(), wall = Date()
        let authoredPlayback = NativeMutationFence()
        var frame = 0
        do {
            while frame < pcm.count / 2 {
                let n = min(800, pcm.count / 2 - frame)
                try await clock.sleep(until: began.advanced(by: .seconds(Double(frame + n) / 16_000)))
                let id = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: Int64(frame),
                    sampleCount: Int64(n), sampleRate: 16_000, approximateOrigin: wall)
                let anchor = AudioCaptureClockAnchor(sampleContinuousNanos: start + UInt64(frame) * 62_500,
                    callbackContinuousNanos: AudioCaptureClock.nowNanos(), uncertaintyNanos: 0, nativePresentationValue: Int64(frame),
                    nativePresentationTimescale: 16_000, nativeSampleRate: 16_000, nativeFrameCount: n)
                owner.input.offer(.init(timestamp: wall.addingTimeInterval(Double(frame)/16_000),
                    audioData: pcm.subdata(in: frame*2..<(frame+n)*2), duration: Double(n)/16_000, source: .system,
                    sampleIdentity: id, clockAnchor: anchor, systemAudioAdmission: authoredPlayback))
                frame += n
            }
            // Cold vendor initialisation may take many seconds. Continue observing
            // eventual words; the independently measured latency still includes that wait.
            let deadline = clock.now.advanced(by: .seconds(45))
            while clock.now < deadline {
                let r = await observations.report
                if r.rows.allSatisfy({ $0.firstWord != nil }), let checks = await owner.measuredWindowedPreview(),
                   checks.inferenceCompleted == checks.inferenceStarted,
                   checks.inferenceCompleted + checks.admissionDeferred + checks.supersededPendingWindows ==
                        checks.speechLikeWindows { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            await owner.close()
            await observation.value
            await governor.close()
            throw error
        }
        let finalState = await owner.snapshot().sources[.system]?.state.rawValue ?? "unknown"
        let measures = await owner.measuredWindowedPreview()
        await owner.close()
        await observation.value
        await governor.close()
        var report = await observations.finish(finalState, fed: frame, attempted: true)
        report.windowedMeasures = measures
        return report
    }

    static func load(_ oracle: Oracle, at directory: URL) throws -> [Data] {
        guard oracle.version == 1, oracle.sampleRate == 16_000, oracle.frames > 0, oracle.frames <= 16_000 * 60,
              oracle.file == "conversation.wav" else { throw FixtureError.invalidInput }
        let url = directory.appendingPathComponent(oracle.file)
        let encoded = try Data(contentsOf: url)
        guard SHA256.hash(data: encoded).map({ String(format: "%02x", $0) }).joined() == oracle.fileSHA256 else {
            throw FixtureError.invalidInput
        }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.channelCount == 2, file.processingFormat.sampleRate == 16_000,
              file.length == oracle.frames,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(oracle.frames)) else {
            throw FixtureError.invalidInput
        }
        try file.read(into: buffer)
        guard buffer.frameLength == oracle.frames, let samples = buffer.int16ChannelData else { throw FixtureError.invalidInput }
        for (channel, name) in ["microphone", "system"].enumerated() {
            var previous = 0
            let labelled = oracle.utterances.filter { $0.source == name }
            guard !labelled.isEmpty else { throw FixtureError.invalidInput }
            for (ordinal, row) in labelled.enumerated() {
                guard row.ordinal == ordinal, !row.words.isEmpty, row.onsetFrame > previous, row.endFrame > row.onsetFrame,
                      row.endFrame <= oracle.frames, samples[channel][row.onsetFrame] != 0,
                      (previous..<row.onsetFrame).allSatisfy({ samples[channel][$0] == 0 }) else { throw FixtureError.invalidInput }
                previous = row.endFrame
            }
        }
        return [0, 1].map { Data(bytes: samples[$0], count: oracle.frames * 2) }
    }

    @available(macOS 26, *)
    static func paced(_ pcm: Data, track: AudioSource, start: UInt64, began: ContinuousClock.Instant, observations: Observations) async -> TrackReport {
        let input = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let clock = ContinuousClock(), origin = Date(), generation = UUID(), continuity = UUID()
        let authoredPlayback = track == .system ? NativeMutationFence() : nil
        let native = NativeStreamingSpeechService(source: track)
        let recognition = Task {
            try await native.run(input: input.stream) { event in await observations.observe(event) }
        }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            input.continuation.finish()
            recognition.cancel()
        }
        var frame = 0
        var disposition = "completed"
        do {
            while frame < pcm.count / 2 {
                let n = min(800, pcm.count / 2 - frame)
                // A callback fires after the last sample in the packet: keep its
                // simulated arrival separate from the authored first-frame time.
                try await clock.sleep(until: began.advanced(by: .seconds(Double(frame + n) / 16_000)))
                let id = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: Int64(frame),
                    sampleCount: Int64(n), sampleRate: 16_000, approximateOrigin: origin)
                let anchor = AudioCaptureClockAnchor(sampleContinuousNanos: start + UInt64(frame) * 62_500,
                    callbackContinuousNanos: AudioCaptureClock.nowNanos(), uncertaintyNanos: 0, nativePresentationValue: Int64(frame),
                    nativePresentationTimescale: 16_000, nativeSampleRate: 16_000, nativeFrameCount: n)
                let offered = input.continuation.yield(.init(timestamp: origin.addingTimeInterval(Double(frame) / 16_000),
                    audioData: pcm.subdata(in: frame*2..<(frame+n)*2), duration: Double(n)/16_000, source: track,
                    sampleIdentity: id, clockAnchor: anchor, systemAudioAdmission: authoredPlayback))
                guard case .enqueued = offered else { throw VoiceRecognitionError.droppedInput }
                frame += n
            }
            input.continuation.finish()
            try await recognition.value
        } catch {
            input.continuation.finish()
            recognition.cancel()
            _ = await recognition.result
            disposition = error is CancellationError ? "interruptedOrTimedOut" : (error as? VoiceRecognitionError).map { String(describing: $0) } ?? "nativeFailure"
        }
        timeout.cancel()
        await timeout.value
        return await observations.finish(disposition, fed: frame, attempted: true)
    }
}

private actor RefusedNative: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) throws {
        throw VoiceRecognitionError.insufficientResources
    }
}
