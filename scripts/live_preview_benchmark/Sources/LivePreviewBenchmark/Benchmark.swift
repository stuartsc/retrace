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

enum FixtureError: Error { case invalidInput, timedOut, requiresIsolatedDebugBuild, incompleteRecording }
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
    var firstCorrectOpeningSeconds: Double?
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
    private var lastSpans: [UUID: VoiceRecognitionUpdate] = [:]
    private var openingByOrdinal: [Int: (trace: UUID?, startSample: Int64)] = [:]
    init(source: AudioSource, labels: [Oracle.Utterance], origin: UInt64) {
        self.origin = origin
        self.labels = labels
        self.report = TrackReport(source: source.rawValue, attempt: "running", expectedUtterances: labels.count,
            rows: labels.map { Row(ordinal: $0.ordinal, referenceOnsetFrame: $0.onsetFrame,
                referenceFirstWord: $0.words[0], run: $0.ordinal == 0 ? "cold" : "warm") })
    }
    /// Snapshots repeat earlier spans whenever another source or a status changes.
    /// The controller keeps the original trace ID and timing when it revises words.
    func observe(_ lane: LiveTranscriptionSourceSnapshot, receivedAt: UInt64) {
        if (lane.state == .windowedPreview || lane.state == .listening), !report.ready {
            observe(.ready, receivedAt: receivedAt)
        }
        for span in lane.spans {
            guard let id = span.previewTraceID else { continue }
            if lastSpans[id] != span {
                observe(.update(span), receivedAt: receivedAt, isRevision: lastSpans[id] != nil)
                lastSpans[id] = span
            }
        }
    }

    func observe(_ event: VoiceRecognitionEvent, receivedAt: UInt64 = AudioCaptureClock.nowNanos(), isRevision: Bool = false) {
        switch event {
        case .ready:
            report.ready = true
            if report.readySeconds == nil, receivedAt >= origin {
                report.readySeconds = Double(receivedAt - origin) / 1e9
            }
        case .update(let update):
            guard !normalized(update.text).isEmpty else { return }
            report.nonemptyUpdatesObserved += 1
            var matched = false
            let now = isRevision ? receivedAt : (update.timing?.partialContinuousNanos ?? receivedAt)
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
                let onset = origin + UInt64(truth.onsetFrame) * 62_500
                guard now >= onset else { continue }
                let delay = Double(now - onset) / 1e9
                let assessment = initialWordAssessment(word, reference: truth.words)
                if report.rows[i].firstWord == nil {
                    report.rows[i].firstWordsSeconds = delay
                    report.rows[i].firstRecognisedFrame = timed != nil && start >= 0 ? start : nil
                    report.rows[i].firstWord = word
                    report.rows[i].initialWordAssessment = assessment
                    openingByOrdinal[truth.ordinal] = (update.previewTraceID, timed?.startSample ?? update.startSample)
                }
                // A later window can start halfway through the same utterance. Its first
                // word cannot correct the opening unless the recogniser links the spans.
                guard let opening = openingByOrdinal[truth.ordinal],
                      (opening.trace != nil && opening.trace == update.previewTraceID)
                        || opening.startSample == (timed?.startSample ?? update.startSample) else { continue }
                if report.rows[i].firstCorrectOpeningSeconds == nil,
                   assessment == "correct" || assessment == "sameNumberFormatting" {
                    report.rows[i].firstCorrectOpeningSeconds = delay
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
    struct DecoderReceipt: Encodable {
        let route: String
        let state: String
        let requestsMetal: Bool
        let requestedFileDecoded: Bool?
        let selectedConfiguredReplacement: Bool

        init(_ runtime: LivePreviewDecoderRuntime, requested: URL?, route: String) {
            self.route = route
            state = runtime.state.rawValue
            requestsMetal = runtime.requestsMetal
            requestedFileDecoded = requested.map {
                runtime.state == .decoded && runtime.modelURL.resolvingSymlinksInPath() == $0.resolvingSymlinksInPath()
            }
            selectedConfiguredReplacement = runtime.replacedModelURL != nil
        }
    }

    struct SavedPermitContention: Encodable {
        let permitKind = "freshTranscription"
        let realPermitAcquired = true
        let cancellationObserved: Bool
        let syntheticUnwindSeconds: Double
        let cancelAfterPacingStartSeconds: Double?
        let releaseAfterPacingStartSeconds: Double
    }

    struct Receipt: Encodable {
        let schemaVersion = 3
        let measuredAt: Date
        let appIdentity: String
        let processName: String
        let os: String
        let nativeEngineAvailable: Bool
        let nativeModuleStatus: String
        let engine: String
        let windowedMetalRequested: Bool
        let windowedDecoder: DecoderReceipt?
        let localeListedInstalled: Bool
        let localeReservedForIdentity: Bool
        let fixtureSHA256: String
        let sampleRate: Int
        let presentation = "Not observed. Headless benchmark has no window."
        let visibleDraws = 0
        let releaseLatencyGate = "Requires a separately observed in-window draw and a representative p95 population."
        let sources: [TrackReport]
        let workload: PreviewWorkloadReceipt?
        let heldSavedPermit: SavedPermitContention?
    }

    static func main() async throws {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["RETRACE_TEST_DISABLE_FILE_LOGGING"] == "1" else {
            throw FixtureError.requiresIsolatedDebugBuild
        }
        #else
        // Release builds of Shared.Logging always persist diagnostics to the live directory.
        throw FixtureError.requiresIsolatedDebugBuild
        #endif
        let args = Array(CommandLine.arguments.dropFirst())
        let fallback = args.count == 2 && args.last == "--windowed"
        let conversation = args.count == 2 && args.last == "--conversation"
        guard #available(macOS 26, *), args.count == 1 || fallback || conversation else {
            FileHandle.standardError.write(Data("Usage: RetraceLivePreviewBenchmark /path/to/oracle.json [--windowed|--conversation]\n".utf8))
            throw FixtureError.invalidInput
        }
        let environment = ProcessInfo.processInfo.environment
        let bundledDefaults = environment["RETRACE_LIVE_PREVIEW_BUNDLED_DEFAULTS"] == "1"
        let metalOverride = environment["RETRACE_LIVE_PREVIEW_FIXTURE_METAL"] == "1"
        let modelOverride = environment["RETRACE_LIVE_PREVIEW_FIXTURE_MODEL"].map { URL(fileURLWithPath: $0) }
        let holdSavedPermit = environment["RETRACE_LIVE_PREVIEW_FIXTURE_HOLD_SAVED_PERMIT"] == "1"
        // Only this disposable process reads these trial defaults. A replay never changes the installed app.
        let requestedExcerpts = ProcessInfo.processInfo.environment["RETRACE_LIVE_PREVIEW_FIXTURE_EXCERPTS"]
        let excerptMode = requestedExcerpts.flatMap(ExcerptReplayMode.init(rawValue:))
        guard requestedExcerpts == nil || (conversation && excerptMode != nil) else { throw FixtureError.invalidInput }
        guard !holdSavedPermit || (conversation && bundledDefaults && excerptMode == .fullRecording) else {
            throw FixtureError.invalidInput
        }
        var preferences: [String: Any] = ["liveMicrophoneDraftTrialEnabled": true,
            WindowedRecordingExcerpts.preferenceKey: excerptMode != nil]
        if bundledDefaults {
            guard conversation, excerptMode != nil, !metalOverride, modelOverride == nil,
                  LivePreviewDecoderSelection.includedModelURL != nil,
                  UserDefaults.standard.object(forKey: LivePreviewDecoderSelection.metalTrialKey) == nil,
                  UserDefaults.standard.object(forKey: LivePreviewDecoderSelection.localModelKey) == nil else {
                throw FixtureError.invalidInput
            }
        } else {
            preferences[LivePreviewDecoderSelection.metalTrialKey] = metalOverride
            preferences[LivePreviewDecoderSelection.localModelKey] = metalOverride ? (modelOverride?.path ?? "") : ""
        }
        UserDefaults.standard.setVolatileDomain(preferences, forName: UserDefaults.argumentDomain)
        let metal = bundledDefaults ? LivePreviewDecoderSelection.current().requestsMetal : metalOverride
        let model = bundledDefaults ? LivePreviewDecoderSelection.includedModelURL : modelOverride
        let oracleURL = URL(fileURLWithPath: args[0])
        let oracle = try JSONDecoder().decode(Oracle.self, from: Data(contentsOf: oracleURL))
        let original = try load(oracle, at: oracleURL.deletingLastPathComponent())
        let pcm = try excerptMode?.prepare(original) ?? original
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
        var workload: PreviewWorkloadReceipt?
        var decoder: DecoderReceipt?
        var heldSavedPermit: SavedPermitContention?
        if fallback || conversation {
            (reports, workload, decoder, heldSavedPermit) = try await controllerReplay(pcm, oracle: oracle, forcedMacRefusal: fallback,
                                                                      metal: metal, model: model, bundledDefaults: bundledDefaults,
                                                                      excerptMode: excerptMode, holdSavedPermit: holdSavedPermit)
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
            nativeEngineAvailable: SpeechTranscriber.isAvailable, nativeModuleStatus: String(describing: status),
            engine: excerptMode != nil ? "dualSourceWindowedExcerptReplay" :
                (conversation ? "productionDualSource" : (fallback ? "localWindowedWhisperForcedRefusal" : "nativeStreaming")),
            windowedMetalRequested: metal, windowedDecoder: decoder,
            localeListedInstalled: installed,
            localeReservedForIdentity: reserved, fixtureSHA256: oracle.fileSHA256, sampleRate: oracle.sampleRate,
            sources: reports, workload: workload, heldSavedPermit: heldSavedPermit)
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

    static func controllerReplay(_ pcm: [Data], oracle: Oracle, forcedMacRefusal: Bool, metal: Bool, model: URL?, bundledDefaults: Bool,
                                 excerptMode: ExcerptReplayMode?, holdSavedPermit: Bool) async throws
        -> ([TrackReport], PreviewWorkloadReceipt?, DecoderReceipt?, SavedPermitContention?) {
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let thermal = ProcessInfo.processInfo.thermalState
        await governor.updateEnvironment(.init(idleSeconds: 0, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            pressureAllowsProcessing: thermal == .nominal || thermal == .fair))
        let workload: PreviewWorkload?
        do {
            workload = forcedMacRefusal ? nil : try await PreviewWorkload.start(pcm: pcm, governor: governor, excerptMode: excerptMode)
        } catch {
            await governor.close()
            throw error
        }
        let owner: LiveTranscriptionController
        let fixtureModel = (metal || bundledDefaults) ? nil : model
        if forcedMacRefusal {
            owner = LiveTranscriptionController(previewGovernor: governor, previewModelURL: fixtureModel, sourceIdleTimeout: .seconds(75),
                retryInterval: .seconds(120), changed: {}, makeSystemRecognizer: { RefusedNative() })
            await owner.setMicrophoneEnabled(false)
        } else if let excerpts = workload?.excerpts {
            // Exercise the actual local decoder even on machines with native speech assets installed.
            owner = LiveTranscriptionController(previewGovernor: governor, previewModelURL: fixtureModel,
                savedWindows: excerpts.ledger, sourceIdleTimeout: .seconds(75), changed: {},
                makeSystemRecognizer: { throw VoiceRecognitionError.missingAssets }, nativeSpeechAssetsInstalled: { false },
                makeRecognizer: { throw VoiceRecognitionError.missingAssets })
        } else {
            owner = LiveTranscriptionController(previewGovernor: governor, previewModelURL: fixtureModel, sourceIdleTimeout: .seconds(75),
                changed: {})
        }
        do {
            await owner.setSystemAudioEnabled(true)
            await owner.setRecording(true)
            await owner.setEnabled(true)
            let sources: [AudioSource] = forcedMacRefusal ? [.system] : [.microphone, .system]
            let release = holdSavedPermit ? try await holdAutomaticSavedPermit(governor) : nil
            let reports: [TrackReport]
            do {
                reports = try await replayTogether(owner: owner, sources: sources, pcm: pcm, oracle: oracle, workload: workload)
            } catch {
                release?.cancel()
                _ = await release?.value
                throw error
            }
            let held = await release?.value
            if let held, !held.cancellationObserved { throw FixtureError.timedOut }
            let runtime = await owner.windowedDecoderStatus()
            let route = bundledDefaults ? "bundledDefaults" : (fixtureModel == nil ? "audioSettings" : "fixtureOverride")
            let decoder = runtime.map { DecoderReceipt($0, requested: model, route: route) }
            let load = try await workload?.finish(snapshot: await owner.snapshot())
            await owner.close()
            await governor.close()
            return (reports, load, decoder, held)
        } catch {
            await workload?.close()
            await owner.close()
            await governor.close()
            throw error
        }
    }

    /// Hold the real permit while simulating 400 ms of native unwind after cancellation.
    private static func holdAutomaticSavedPermit(_ governor: BackgroundProcessingGovernor) async throws
        -> Task<SavedPermitContention, Never> {
        guard let permit = try await governor.tryAcquire(.freshTranscription) else { throw FixtureError.invalidInput }
        guard !permit.cancellation.isCancelled else {
            await governor.release(permit)
            throw FixtureError.invalidInput
        }
        let start = AudioCaptureClock.nowNanos()
        return Task {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while !permit.cancellation.isCancelled, !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let cancelledAt = permit.cancellation.isCancelled ? AudioCaptureClock.nowNanos() : nil
            let unwind = AudioCaptureClock.nowNanos()
            try? await Task.sleep(for: .milliseconds(400))
            await governor.release(permit)
            let returnedAt = AudioCaptureClock.nowNanos()
            return SavedPermitContention(cancellationObserved: cancelledAt != nil,
                syntheticUnwindSeconds: Double(returnedAt - unwind) / 1e9,
                cancelAfterPacingStartSeconds: cancelledAt.map { Double($0 - start) / 1e9 },
                releaseAfterPacingStartSeconds: Double(returnedAt - start) / 1e9)
        }
    }

    private static func replayTogether(owner: LiveTranscriptionController, sources: [AudioSource],
                                       pcm: [Data], oracle: Oracle, workload: PreviewWorkload?) async throws -> [TrackReport] {
        let clock = ContinuousClock(), began = clock.now, start = AudioCaptureClock.nowNanos()
        let stream = await owner.updates()
        let frames = pcm[0].count / 2
        let observers = sources.map { source in
            Observations(source: source, labels: oracle.utterances.filter { $0.source == source.rawValue && $0.onsetFrame < frames },
                         origin: start)
        }
        let observation = Task {
            for await snapshot in stream {
                let arrived = AudioCaptureClock.nowNanos()
                for (i, source) in sources.enumerated() {
                    if let lane = snapshot.sources[source] { await observers[i].observe(lane, receivedAt: arrived) }
                }
            }
        }
        let generation = UUID(), continuity = sources.map { _ in UUID() }, wall = Date()
        let authoredPlayback = NativeMutationFence()
        var frame = 0
        do {
            while frame < frames {
                let n = min(800, frames - frame)
                try await clock.sleep(until: began.advanced(by: .seconds(Double(frame + n) / 16_000)))
                for (i, source) in sources.enumerated() {
                    let id = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity[i],
                        startSample: Int64(frame), sampleCount: Int64(n), sampleRate: 16_000, approximateOrigin: wall)
                    let anchor = AudioCaptureClockAnchor(sampleContinuousNanos: start + UInt64(frame) * 62_500,
                        callbackContinuousNanos: AudioCaptureClock.nowNanos(), uncertaintyNanos: 0,
                        nativePresentationValue: Int64(frame), nativePresentationTimescale: 16_000,
                        nativeSampleRate: 16_000, nativeFrameCount: n)
                    let data = pcm[source == .system ? 1 : 0].subdata(in: frame * 2..<(frame+n) * 2)
                    let packet = CapturedAudio(timestamp: wall.addingTimeInterval(Double(frame) / 16_000),
                        audioData: data, duration: Double(n) / 16_000, source: source, sampleIdentity: id,
                        clockAnchor: anchor, systemAudioAdmission: source == .system ? authoredPlayback : nil)
                    try workload?.offer(packet)
                    owner.input.offer(packet)
                }
                frame += n
            }
            // Ending the authored input lets the normal recording pipeline flush both AAC tails.
            workload?.finishInput()
            try await workload?.stopIfRequested(owner: owner)
            try await workload?.observeSavedExcerpts()
            // A recognition task can still be processing audio after the last input packet.
            // Always retain the slow or missing observations in the result.
            let deadline = clock.now.advanced(by: .seconds(45))
            while workload?.excerpts?.mode != .revoke, clock.now < deadline {
                var drained = true
                for (i, source) in sources.enumerated() {
                    let state = await owner.snapshot().sources[source]?.state
                    if state == .missingAssets || state == .unavailable || state == .windowedUnavailable { continue }
                    let report = await observers[i].report
                    if let m = await owner.measuredWindowedPreview(source: source) {
                        drained = drained && report.rows.allSatisfy { $0.firstWord != nil } &&
                            m.inferenceCompleted == m.inferenceStarted &&
                            m.inferenceCompleted + m.admissionDeferred + m.supersededPendingWindows == m.speechLikeWindows
                    } else {
                        drained = drained && report.rows.allSatisfy { $0.settledFirstWord != nil }
                    }
                }
                if drained { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            observation.cancel()
            await observation.value
            throw error
        }
        let snapshot = await owner.snapshot()
        observation.cancel()
        await observation.value
        var reports: [TrackReport] = []
        for (i, source) in sources.enumerated() {
            if let lane = snapshot.sources[source] { await observers[i].observe(lane, receivedAt: AudioCaptureClock.nowNanos()) }
            let state = snapshot.sources[source]?.state.rawValue ?? "unknown"
            var report = await observers[i].finish(state, fed: frame, attempted: true)
            report.windowedMeasures = await owner.measuredWindowedPreview(source: source)
            reports.append(report)
        }
        return reports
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
