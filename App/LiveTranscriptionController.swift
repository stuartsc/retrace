import Foundation
import Processing
import Shared

/// Owns the independent preview subscriptions. Neither a model operation nor a
/// downstream marker/search write runs on the durable capture/write callback.
public actor LiveTranscriptionController {
    public nonisolated let input = LiveTranscriptionInput()
    private typealias RecognizerFactory = @Sendable () throws -> any VoiceRecognitionProtocol
    private let makeRecognizer: RecognizerFactory
    private let makeSystemRecognizer: RecognizerFactory
    private let makeWindowedRecognizer: @Sendable (AudioSource) throws -> (any VoiceRecognitionProtocol)?
    private let spellingHints: LiveSpellingHints?
    private let windowedModel: LocalWindowedPreviewModel
    private var savedWindows: WindowedRecordingExcerpts?
    private var decoderReload: Task<Void, Never>?
    private var pendingFallback: [AudioSource: (revision: UUID, reason: VoiceRecognitionError)] = [:]
    private let nativeSpeechAssetsInstalled: @Sendable () async -> Bool
    private let underPressure: @Sendable () async -> Bool
    private let cpuUsage: @Sendable () async -> ResourceUsageSnapshot
    private var pressure = LivePreviewPressure()
    private var pressureRead: UInt64 = 0
    private var appliedPressureRead: UInt64 = 0
    private let changed: @Sendable () -> Void
    private let microphoneEvent: (@Sendable (VoiceRecognitionEvent) async -> Void)?
    private let sourceIdleTimeout: Duration
    private let retryInterval: Duration
    private let warmup = LiveSpeechWarmupGate()
    static let stateLogRepeatSeconds: TimeInterval = 600

    private final class Lane {
        let source: AudioSource
        let packets: LiveDraftPacketQueue
        var snapshot: LiveTranscriptionSourceSnapshot
        var permitted: Bool
        var revision = UUID()
        var task: Task<Void, Never>?
        var retiring: [UUID: (task: Task<Void, Never>, native: Bool)] = [:]
        var recognizer: (any VoiceRecognitionProtocol)?
        var started = ContinuousClock.now
        var awaitingPacketAfter: UInt64?
        var retryAfter = ContinuousClock.now
        var nextInvalidInputRecovery = ContinuousClock.now
        var fallbackReason: VoiceRecognitionError?
        var nativePeerAtRefusal: UUID?
        var windowed: Bool { fallbackReason != nil }
        var failure: String?
        var loggedKey: String?
        var loggedAt: TimeInterval?
        var coverage = NativeFirstPassCoverage()
        var painted = Set<UUID>()
        var pendingTraces: [UUID: LivePreviewRecognitionTiming] = [:]
        var seenUtterance = false
        init(_ source: AudioSource, packets: LiveDraftPacketQueue, permitted: Bool) {
            self.source = source
            self.packets = packets
            self.permitted = permitted
            self.snapshot = .init(source: source)
        }
    }
    private let mic: Lane
    private let mac: Lane
    private var nativeFirstPassEnabled = false
    private var recording = false
    private var enabled = false
    private var terminal = false
    private var timer: Task<Void, Never>?
    private var drainingTimers: [UUID: Task<Void, Never>] = [:]
    private var closing: Task<Void, Never>?
    private var observation: [UUID: AsyncStream<LiveTranscriptionSnapshot>.Continuation] = [:]
    private var traces: [LivePreviewTraceReceipt] = []

    public init(previewGovernor: (any BackgroundProcessingProtocol)? = nil,
                previewModelURL: URL? = nil,
                savedWindows: WindowedRecordingExcerpts? = nil,
                spellingHints: LiveSpellingHints? = nil,
                underPressure: @escaping @Sendable () async -> Bool = { false },
                cpuUsage: @escaping @Sendable () async -> ResourceUsageSnapshot = { .unavailable },
                sourceIdleTimeout: Duration = .seconds(5),
                retryInterval: Duration = .seconds(30),
                changed: @escaping @Sendable () -> Void = {
                    NotificationCenter.default.post(name: .retraceLiveDraftChanged, object: nil)
                },
                microphoneEvent: (@Sendable (VoiceRecognitionEvent) async -> Void)? = nil,
                makeSystemRecognizer: @escaping @Sendable () throws -> any VoiceRecognitionProtocol = {
                    if #available(macOS 26.0, *) { return NativeStreamingSpeechService(source: .system) }
                    throw VoiceRecognitionError.unavailable
                },
                makeWindowedRecognizer: (@Sendable () throws -> any VoiceRecognitionProtocol)? = nil,
                makeMicrophoneWindowedRecognizer: (@Sendable () throws -> any VoiceRecognitionProtocol)? = nil,
                nativeSpeechAssetsInstalled: @escaping @Sendable () async -> Bool = {
                    if #available(macOS 26.0, *) { return await NativeStreamingSpeechService.hasInstalledAssets() }
                    return false
                },
                makeRecognizer: @escaping @Sendable () throws -> any VoiceRecognitionProtocol = {
                    if #available(macOS 26.0, *) { return NativeStreamingSpeechService() }
                    throw VoiceRecognitionError.unavailable
                }) {
        self.spellingHints = spellingHints
        self.savedWindows = savedWindows
        self.underPressure = underPressure
        self.cpuUsage = cpuUsage
        self.changed = changed
        self.microphoneEvent = microphoneEvent
        self.makeRecognizer = makeRecognizer
        self.makeSystemRecognizer = makeSystemRecognizer
        let windowedModel = LocalWindowedPreviewModel(modelURL: previewModelURL, spellingHints: spellingHints)
        self.windowedModel = windowedModel
        self.nativeSpeechAssetsInstalled = nativeSpeechAssetsInstalled
        self.makeWindowedRecognizer = { source in
            if let make = source == .microphone ? makeMicrophoneWindowedRecognizer : makeWindowedRecognizer { return try make() }
            guard let previewGovernor else { return nil }
            return try LocalWindowedPreviewRecognizer.installed(governor: previewGovernor, source: source, model: windowedModel)
        }
        self.sourceIdleTimeout = max(.milliseconds(20), sourceIdleTimeout)
        self.retryInterval = max(.milliseconds(20), retryInterval)
        self.mic = Lane(.microphone, packets: input.microphone, permitted: true)
        self.mac = Lane(.system, packets: input.system, permitted: false)
    }

    public func snapshot() -> LiveTranscriptionSnapshot {
        var result = LiveTranscriptionSnapshot()
        result.nativeStoreID = savedWindows?.storeID
        result.enabled = enabled
        result.nativeFirstPassEnabled = nativeFirstPassEnabled
        let now = Date()
        for lane in [mic, mac] {
            var current = lane.snapshot
            current.spans.removeAll {
                let end = $0.source.approximateOrigin.addingTimeInterval(Double($0.endSample) / 16_000)
                return now.timeIntervalSince(end) > 30 || !lane.packets.mayPublish(
                    generation: $0.source.recordingGeneration, continuity: $0.source.continuityID)
            }
            result.sources[lane.source] = current
            if lane.source == .microphone {
                result.state = current.state
                result.spans = current.spans
                result.firstUpdateMilliseconds = current.firstUpdateMilliseconds
            }
        }
        return result
    }

    public func updates() -> AsyncStream<LiveTranscriptionSnapshot> {
        let id = UUID()
        let pair = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pair.continuation.yield(snapshot())
        guard !terminal else { pair.continuation.finish(); return pair.stream }
        observation[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.endObservation(id) } }
        return pair.stream
    }
    private func endObservation(_ id: UUID) { observation[id] = nil }

    /// Numeric evidence for tests and diagnostics. No PCM, text or device names.
    public func measuredTraces() -> [LivePreviewTraceReceipt] { traces }

    public func measuredWindowedPreview(source: AudioSource = .system) async -> LocalWindowedPreviewMetrics? {
        guard source.isNativeCaptureTrack,
              let recognizer = (source == .microphone ? mic : mac).recognizer as? LocalWindowedPreviewRecognizer else { return nil }
        return await recognizer.metrics
    }

    func useSavedWindows(_ ledger: WindowedRecordingExcerpts?) async {
        let replacingLedger = savedWindows !== ledger
        if replacingLedger { savedWindows?.setEnabled(false) }
        savedWindows = ledger
        let local = [mic, mac].filter { $0.windowed }
        for lane in local {
            if replacingLedger { lane.packets.setSavesWindows(false) }
            lane.packets.setSavesWindows(ledger?.isEnabled == true)
        }
        for lane in local {
            if let recognizer = lane.recognizer as? LocalWindowedPreviewRecognizer {
                await Self.observeSavedWindows(ledger, on: recognizer, packets: lane.packets, source: lane.source)
            }
        }
    }

    private static func observeSavedWindows(_ ledger: WindowedRecordingExcerpts?, on recognizer: LocalWindowedPreviewRecognizer,
                                            packets: LiveDraftPacketQueue, source: AudioSource) async {
        guard let ledger else { await recognizer.observeWindows(nil); return }
        await recognizer.observeWindows(grant: { identity, output in
            let packet = identity.startSample..<(identity.startSample + identity.sampleCount)
            return packets.windowAdmission(identity, samples: packet, output: output)
        }) { identity, samples, pcm, output in
            guard let grant = packets.windowAdmission(identity, samples: samples, output: output) else { return nil }
            return ledger.submit(identity: identity, samples: samples, pcm: pcm, source: source, lane: grant, output: output)
        }
    }

    public func setNativeFirstPassEnabled(_ enabled: Bool) {
        nativeFirstPassEnabled = enabled
        mic.coverage.reset()
        mac.coverage.reset()
        publish()
    }

    public func firstPass(for batch: NativeFirstPassBatch) async throws -> NativeFirstPassText? {
        try Task.checkCancellation()
        let lane = batch.source == .system ? mac : mic
        guard nativeFirstPassEnabled, enabled, recording, !terminal, lane.snapshot.state == .listening,
              lane.packets.mayPublish(generation: batch.range.source.recordingGeneration, continuity: batch.range.source.continuityID),
              let recognizer = lane.recognizer else { return nil }
        if let text = lane.coverage.result(for: batch) { return text }
        let version = lane.revision
        do {
            try await recognizer.requestFinalization(source: batch.range.source,
                throughSample: batch.range.source.startSample + batch.frameCount)
        } catch { try Task.checkCancellation(); return nil }
        let until = ContinuousClock.now.advanced(by: .seconds(1))
        while ContinuousClock.now < until {
            try Task.checkCancellation()
            guard version == lane.revision, nativeFirstPassEnabled, !terminal, !lane.packets.didDrop,
                  lane.packets.mayPublish(generation: batch.range.source.recordingGeneration, continuity: batch.range.source.continuityID) else { return nil }
            if let text = lane.coverage.result(for: batch) { return text }
            try await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    public func setEnabled(_ enabled: Bool) async {
        guard !terminal else { return }
        self.enabled = enabled
        await configureBoth()
    }

    public func windowedDecoderStatus() async -> LivePreviewDecoderRuntime? {
        await windowedModel.status
    }

    public func reloadWindowedPreviewDecoder() async {
        if let decoderReload { await decoderReload.value; return }
        guard !terminal, enabled, recording else { return }
        let lanes = [mic, mac]
        guard lanes.contains(where: { $0.windowed || $0.retiring.values.contains(where: { !$0.native }) }) else { return }
        for lane in lanes {
            guard let reason = lane.fallbackReason else { continue }
            let revision = invalidate(lane, watch: true)
            pendingFallback[lane.source] = (revision, reason)
            setState(lane, .preparing)
        }
        let drain = Task { await self.finishDecoderReload() }
        decoderReload = drain
        await drain.value
    }

    private func finishDecoderReload() async {
        await join(mic, native: false)
        await join(mac, native: false)
        await refreshPressure()
        let pending = pendingFallback
        pendingFallback.removeAll()
        decoderReload = nil
        guard !terminal, enabled, recording else { return }
        for lane in [mic, mac] {
            guard let next = pending[lane.source], next.revision == lane.revision,
                  lane.permitted, lane.task == nil else { continue }
            lane.packets.watch()
            start(lane, fallback: next.reason)
        }
    }
    public func setRecording(_ recording: Bool) async {
        guard !terminal, self.recording != recording else { return }
        self.recording = recording
        await configureBoth()
    }
    public func setSystemAudioEnabled(_ permitted: Bool) async { await setPermission(mac, permitted) }
    public func setMicrophoneEnabled(_ permitted: Bool) async { await setPermission(mic, permitted) }

    private func setPermission(_ lane: Lane, _ permitted: Bool) async {
        guard !terminal, lane.permitted != permitted else { return }
        lane.permitted = permitted
        spellingHints?.invalidateContext()
        updateSpellingAdmission()
        lane.retryAfter = .now
        await configure(lane)
        if lane === mic { await startMacWhenReady() }
    }

    private func updateSpellingAdmission() {
        spellingHints?.setActive(enabled && recording && !terminal && (mic.permitted || mac.permitted))
    }

    private func configureBoth() async {
        updateSpellingAdmission()
        // Invalidate both streams before any await so pausing immediately fences stale callbacks.
        let micToken = invalidate(mic)
        let macToken = invalidate(mac)
        if !recording || !enabled {
            pressure = .init()
            appliedPressureRead = pressureRead
        }
        if recording && enabled && timer == nil {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    await self?.checkConditions()
                }
            }
        } else if !recording || !enabled {
            if let tick = timer {
                let id = UUID()
                timer = nil
                drainingTimers[id] = tick
                tick.cancel()
                await tick.value
                drainingTimers[id] = nil
            }
        }
        mic.retryAfter = .now
        mac.retryAfter = .now
        // Apple can refuse the new microphone while the prior Mac analyser is
        // still releasing its slot. Local Whisper shutdown uses separate resources.
        await join(mac, native: true)
        await configure(mic, token: micToken)
        await configure(mac, token: macToken)
    }

    private func invalidate(_ lane: Lane, watch: Bool = false) -> UUID {
        let previous = lane.revision
        lane.revision = UUID()
        lane.packets.stop(watch: watch)
        savedWindows?.discardWindows(source: lane.source)
        if let task = lane.task {
            lane.retiring[previous] = (task, !lane.windowed)
            task.cancel()
        }
        lane.task = nil
        lane.recognizer = nil
        lane.awaitingPacketAfter = nil
        lane.fallbackReason = nil
        lane.nativePeerAtRefusal = nil
        lane.coverage.reset()
        lane.pendingTraces.removeAll()
        lane.painted.removeAll()
        lane.seenUtterance = false
        lane.snapshot = .init(source: lane.source, state: .stopped)
        return lane.revision
    }

    private func join(_ lane: Lane, native: Bool? = nil) async {
        let pending = lane.retiring.filter { native == nil || $0.value.native == native }
        for item in pending.values { await item.task.value }
        for id in pending.keys { lane.retiring[id] = nil }
    }

    private func configure(_ lane: Lane, token: UUID? = nil) async {
        let version = token ?? invalidate(lane)
        await join(lane)
        guard lane.revision == version, !terminal else { return }
        guard enabled, lane.permitted else { setState(lane, .disabled); return }
        guard recording else { setState(lane, .waitingForMicrophone); return }
        lane.packets.watch()
        await refreshPressure()
        guard lane.revision == version, !terminal else { return }
        guard !pressure.deferWork else { setState(lane, .resourcePressure); return }
        if lane === mac && mic.permitted && mic.snapshot.state == .preparing {
            setState(mac, .preparing)
            return
        }
        start(lane)
    }

    private func startMacWhenReady() async {
        guard !terminal, recording, enabled, mac.permitted, mac.task == nil,
              !mic.permitted || mic.snapshot.state != .preparing,
              mac.snapshot.state == .preparing, mac.retiring.isEmpty else { return }
        start(mac)
    }

    private func start(_ lane: Lane, fallback reason: VoiceRecognitionError? = nil) {
        guard !terminal, recording, enabled, lane.permitted, lane.task == nil else { return }
        if pressure.deferWork {
            lane.fallbackReason = reason
            lane.retryAfter = .now
            setState(lane, .resourcePressure)
            return
        }
        // Routes and Apple refusals may arrive while old borrowers are unwinding.
        // Keep only the latest original refusal per lane until the shared decoder is free.
        if let reason, decoderReload != nil {
            pendingFallback[lane.source] = (lane.revision, reason)
            setState(lane, .preparing)
            return
        }
        lane.fallbackReason = reason
        lane.nativePeerAtRefusal = nil
        lane.snapshot.speechAssetsNeedPreparation = reason == .missingAssets
        do {
            let recognizer: any VoiceRecognitionProtocol
            if let reason {
                guard let local = try makeWindowedRecognizer(lane.source) else {
                    setState(lane, reason == .missingAssets ? .missingAssets : .windowedUnavailable)
                    return
                }
                recognizer = local
                if reason == .insufficientResources {
                    let peer = lane === mic ? mac : mic
                    if peer.task != nil && !peer.windowed { lane.nativePeerAtRefusal = peer.revision }
                    lane.retryAfter = .now
                }
            } else {
                recognizer = RollingLiveSpeechRecognizer(warmup: warmup,
                    makeRecognizer: lane === mic ? makeRecognizer : makeSystemRecognizer)
            }
            let version = lane.revision
            let savedWindows = lane.windowed ? self.savedWindows : nil
            let packets = lane.packets
            let stream = packets.install(savesWindows: savedWindows?.isEnabled == true)
            lane.recognizer = recognizer
            lane.awaitingPacketAfter = nil
            lane.started = .now
            setState(lane, .preparing)
            // Untimed short-window guesses must never settle or trigger a spoken action.
            let markerSink = lane === mic && !lane.windowed ? microphoneEvent : nil
            let source = lane.source
            lane.task = Task { [weak self] in
                let relay = markerSink.map { LiveMarkerEventRelay(consume: $0) }
                var failure: Error?
                do {
                    if let local = recognizer as? LocalWindowedPreviewRecognizer, let savedWindows {
                        await Self.observeSavedWindows(savedWindows, on: local, packets: packets, source: source)
                    }
                    try await recognizer.run(input: stream) { [weak self] event in
                        guard let self else { throw CancellationError() }
                        try await self.receive(event, source: source, version: version)
                        relay?.offer(event)
                    }
                } catch { failure = error }
                await relay?.close(discardPending: failure != nil || Task.isCancelled)
                await self?.finished(source: source, version: version, error: failure)
            }
        } catch {
            lane.failure = Self.failureKind(error)
            lane.retryAfter = .now.advanced(by: retryInterval)
            setState(lane, lane.windowed ? .windowedUnavailable : .unavailable)
        }
    }

    private func receive(_ event: VoiceRecognitionEvent, source: AudioSource, version: UUID) async throws {
        let lane = source == .system ? mac : mic
        try Task.checkCancellation()
        guard !terminal, lane.revision == version, lane.task != nil, !lane.packets.didDrop else { throw CancellationError() }
        switch event {
        case .update(let value) where !lane.packets.mayPublish(generation: value.source.recordingGeneration, continuity: value.source.continuityID): return
        case .finalized(let generation, let continuity, _) where !lane.packets.mayPublish(generation: generation, continuity: continuity): return
        default: break
        }
        if nativeFirstPassEnabled && !lane.windowed { try lane.coverage.receive(event) }
        switch event {
        case .ready:
            guard lane.snapshot.state != .resourcePressure else { return }
            setState(lane, lane.windowed ? .windowedPreview : .listening)
            if lane === mic { await startMacWhenReady() }
        case .discontinuity: throw VoiceRecognitionError.discontinuity
        case .finalized: return
        case .update(var update):
            guard lane.snapshot.state != .resourcePressure else { return }
            guard update.source.isValid, update.startSample >= update.source.startSample,
                  update.endSample > update.startSample, update.text.utf8.count <= 8_192 else {
                throw VoiceRecognitionError.invalidInput
            }
            if let previous = lane.snapshot.spans.first,
               previous.source.recordingGeneration != update.source.recordingGeneration ||
               previous.source.continuityID != update.source.continuityID ||
               previous.source.approximateOrigin != update.source.approximateOrigin { throw VoiceRecognitionError.discontinuity }
            let overlaps: (VoiceRecognitionUpdate) -> Bool = {
                $0.startSample < update.endSample && update.startSample < $0.endSample
            }
            let prior = lane.snapshot.spans.first(where: overlaps)
            lane.snapshot.spans.removeAll(where: overlaps)
            if !update.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let id = prior?.previewTraceID ?? UUID()
                update.previewTraceID = id
                update.timing = prior?.timing ?? update.timing
                if prior == nil {
                    let run: LivePreviewRunKind = lane.windowed ? .windowedFallback :
                        (update.afterRollover ? .rollover : (lane.seenUtterance ? .warm : .cold))
                    if traces.count == 128 { traces.removeFirst() }
                    traces.append(.init(id: id, source: lane.source, update: update, run: run))
                    lane.seenUtterance = true
                }
                if let timing = update.timing, !lane.painted.contains(id) {
                    lane.pendingTraces[id] = timing
                    if lane.snapshot.firstUpdateMilliseconds == nil, let tap = timing.tapContinuousNanos,
                       timing.partialContinuousNanos >= tap {
                        lane.snapshot.firstUpdateMilliseconds = Double(timing.partialContinuousNanos - tap) / 1_000_000
                    }
                }
                lane.snapshot.spans.append(update)
                lane.snapshot.spans.sort { $0.startSample < $1.startSample }
                lane.snapshot.spans = Array(lane.snapshot.spans.suffix(16))
            }
            let retained = Set(lane.snapshot.traceIDs)
            lane.painted.formIntersection(retained)
            lane.pendingTraces = lane.pendingTraces.filter { retained.contains($0.key) }
            publish()
        }
    }

    public func didPaint(_ id: UUID, continuousNanos paint: UInt64) {
        for lane in [mic, mac] {
            guard !lane.painted.contains(id), lane.snapshot.traceIDs.contains(id),
                  let index = traces.lastIndex(where: { $0.id == id }),
                  paint >= (traces[index].timing?.partialContinuousNanos ?? 0) else { continue }
            traces[index].drawContinuousNanos = paint
            let run = traces[index].run.rawValue
            let timing = lane.pendingTraces[id]
            lane.pendingTraces[id] = nil
            lane.painted.insert(id)
            guard let timing else { return }
            let source = lane.source.rawValue
            func measure(_ label: String, _ start: UInt64?, _ end: UInt64?) {
                guard let start, let end, end >= start else { return }
                Log.recordLatency("audio.live.\(source).\(run).\(label)_ms", valueMs: Double(end - start) / 1_000_000,
                                  category: .app, summaryEvery: 20, reportFirstSample: true)
            }
            measure("sample_to_callback", timing.tapContinuousNanos, timing.callbackContinuousNanos)
            measure("sample_to_append", timing.tapContinuousNanos, timing.appendContinuousNanos)
            measure("append_to_partial", timing.appendContinuousNanos, timing.partialContinuousNanos)
            measure("partial_to_draw", timing.partialContinuousNanos, paint)
            measure("sample_to_draw", timing.tapContinuousNanos, paint)
            return
        }
    }

    private func finished(source: AudioSource, version: UUID, error: Error?) async {
        let lane = source == .system ? mac : mic
        guard !terminal, lane.revision == version else { return }
        let wasWindowed = lane.windowed
        lane.task = nil
        lane.recognizer = nil
        lane.revision = UUID()
        let stoppedAt = lane.packets.stop(watch: recording && enabled && lane.permitted)
        savedWindows?.discardWindows(source: lane.source)
        lane.coverage.reset()
        lane.snapshot.spans = []
        lane.pendingTraces.removeAll()
        lane.painted.removeAll()
        lane.seenUtterance = false
        lane.failure = error.map(Self.failureKind)
        lane.retryAfter = .now.advanced(by: retryInterval)
        let reason = error as? VoiceRecognitionError
        if decoderReload != nil, !wasWindowed, let reason, [.insufficientResources, .missingAssets, .unavailable].contains(reason) {
            start(lane, fallback: reason)
        } else if !wasWindowed, lane === mic, reason == .insufficientResources, mac.task != nil, !mac.windowed {
            // Apple may revoke the microphone's capacity when it is recovering
            // from a route change while playback still owns a native analyzer.
            let micToken = lane.revision, macToken = invalidate(mac, watch: true)
            await join(mac)
            guard !terminal, lane.revision == micToken, mac.revision == macToken else { return }
            mac.retryAfter = .now.advanced(by: retryInterval)
            start(mic)
            start(mac, fallback: .insufficientResources)
        } else if !wasWindowed, let reason, [.insufficientResources, .missingAssets, .unavailable].contains(reason) {
            start(lane, fallback: reason)
        } else {
            setState(lane, wasWindowed ? .windowedUnavailable : .interrupted)
            // A single rejected native update used to silence Live for the entire
            // asset retry interval. Renew on valid PCM, keeping the normal backoff
            // for repeated refusals even if the recogniser announced readiness.
            let now = ContinuousClock.now
            let recoverInput = !wasWindowed && reason == .invalidInput && now >= lane.nextInvalidInputRecovery
            if recoverInput { lane.nextInvalidInputRecovery = now.advanced(by: retryInterval) }
            if recoverInput || reason == .discontinuity || reason == .droppedInput || lane.packets.didDrop {
                lane.retryAfter = .now
                waitForNextPacket(lane, after: stoppedAt)
            }
        }
        if lane === mic { await startMacWhenReady() }
    }

    private func waitForNextPacket(_ lane: Lane, after serial: UInt64) {
        let version = lane.revision
        let source = lane.source
        lane.awaitingPacketAfter = serial
        lane.packets.wakeAfter(serial) { [weak self] in Task { await self?.wake(source, version: version) } }
    }

    private func wake(_ source: AudioSource, version: UUID) async {
        let lane = source == .system ? mac : mic
        guard !terminal, enabled, recording, lane.permitted, lane.task == nil, lane.revision == version,
              lane.awaitingPacketAfter != nil else { return }
        lane.awaitingPacketAfter = nil
        await configure(lane, token: version)
    }

    private func refreshPressure() async {
        guard !terminal, enabled, recording else { return }
        pressureRead &+= 1
        let read = pressureRead
        let cpu = await cpuUsage()
        let immediate = await underPressure()
        guard !terminal, enabled, recording, read > appliedPressureRead else { return }
        appliedPressureRead = read
        pressure.update(cpu: cpu, immediate: immediate)
    }

    func checkConditions() async {
        guard !terminal, enabled, recording else { return }
        await refreshPressure()
        guard !terminal, enabled, recording else { return }
        // Fence both native lanes before waiting for either recogniser to exit.
        let stopNative = [mic, mac].filter { pressure.stopNative && !$0.windowed && $0.task != nil }
        for lane in stopNative { _ = invalidate(lane) }
        for lane in stopNative { setState(lane, .resourcePressure) }
        var installed: Bool?
        for lane in [mic, mac] where lane.permitted {
            if decoderReload != nil, pendingFallback[lane.source]?.revision == lane.revision { continue }
            let prior = lane.snapshot.spans.count
            lane.snapshot.spans.removeAll { span in
                let end = span.source.approximateOrigin.addingTimeInterval(Double(span.endSample) / 16_000)
                return Date().timeIntervalSince(end) > 30 || !lane.packets.mayPublish(
                    generation: span.source.recordingGeneration, continuity: span.source.continuityID)
            }
            if prior != lane.snapshot.spans.count { publish() }
            let activity = lane.packets.packetActivity
            let pressured = pressure.deferWork
            if lane.task != nil, ContinuousClock.now - max(lane.started, activity.time ?? lane.started) > sourceIdleTimeout {
                let version = invalidate(lane, watch: true)
                waitForNextPacket(lane, after: activity.serial)
                setState(lane, .waitingForMicrophone)
                await join(lane)
                guard version == lane.revision else { continue }
            } else if let local = lane.recognizer as? LocalWindowedPreviewRecognizer,
                      pressured || lane.snapshot.state == .resourcePressure {
                // Stop expensive work while keeping the exact input grant for
                // words that already returned. A route/privacy change still
                // tears down the whole stream and revokes those grants.
                if pressured, lane.snapshot.state != .resourcePressure {
                    setState(lane, .resourcePressure)
                }
                let version = lane.revision
                await local.setResourcePressure(pressured)
                if !pressured, !pressure.deferWork, lane.revision == version, !terminal {
                    setState(lane, .windowedPreview)
                }
            } else if pressured, lane.windowed, lane.task != nil {
                _ = invalidate(lane)
                setState(lane, .resourcePressure)
                await join(lane)
            } else if !pressured, ContinuousClock.now >= lane.retryAfter,
                      (lane.task == nil || lane.windowed),
                      lane.awaitingPacketAfter == nil || lane.awaitingPacketAfter != activity.serial {
                if lane === mac && mic.permitted && mic.snapshot.state == .preparing { continue }
                if lane.task == nil, lane.snapshot.state == .resourcePressure, let reason = lane.fallbackReason {
                    start(lane, fallback: reason)
                    continue
                }
                if lane.task != nil, lane.fallbackReason == .insufficientResources {
                    // Retrying the same contention every 30 seconds drops words and the
                    // warmed local model. Retry once the specific native peer has released
                    // its slot. A route change or explicit preparation also restarts a lane.
                    let peer = lane === mic ? mac : mic
                    guard let occupied = lane.nativePeerAtRefusal, peer.revision != occupied,
                          peer.task == nil || peer.windowed,
                          !peer.retiring.values.contains(where: { $0.native }) else { continue }
                }
                if lane.task != nil, lane.fallbackReason == .missingAssets || lane.fallbackReason == .unavailable {
                    // Keep transcribing while checking the exact Apple module. An absent
                    // asset can persist for days; polling must never tear down healthy PCM.
                    let version = lane.revision
                    lane.retryAfter = .now.advanced(by: retryInterval)
                    if installed == nil { installed = await nativeSpeechAssetsInstalled() }
                    guard installed == true, lane.revision == version, !terminal, recording, enabled, lane.permitted else { continue }
                }
                let version = invalidate(lane, watch: true)
                await configure(lane, token: version)
            }
        }
        for lane in stopNative { await join(lane) }
    }

    public func close() async {
        if let closing { await closing.value; return }
        terminal = true
        updateSpellingAdmission()
        _ = invalidate(mic)
        _ = invalidate(mac)
        timer?.cancel()
        let tick = timer
        let drain = Task {
            await self.join(self.mic)
            await self.join(self.mac)
            await self.decoderReload?.value
            await tick?.value
            for old in self.drainingTimers.values { await old.value }
            self.drainingTimers.removeAll()
            self.timer = nil
            self.publish()
            for observer in self.observation.values { observer.finish() }
            self.observation.removeAll()
            self.traces.removeAll()
        }
        closing = drain
        await drain.value
    }

    private func setState(_ lane: Lane, _ state: LiveTranscriptionState) {
        lane.snapshot.state = state
        let reason = state == .unavailable || state == .interrupted ? " reason=\(lane.failure ?? "none")" : ""
        let key = state.rawValue + reason
        let now = ProcessInfo.processInfo.systemUptime
        if Self.shouldLogState(state, key: key, lastKey: lane.loggedKey, lastLogged: lane.loggedAt, now: now) {
            lane.loggedKey = key
            lane.loggedAt = now
            Log.info("[LiveDraft] source=\(lane.source.rawValue) state=\(key)", category: .app)
        }
        publish()
    }

    private func publish() {
        if !observation.isEmpty {
            let current = snapshot()
            for observer in observation.values { observer.yield(current) }
        }
        changed()
    }

    static func shouldLogState(_ state: LiveTranscriptionState, key: String, lastKey: String?,
                               lastLogged: TimeInterval?, now: TimeInterval) -> Bool {
        guard state != .preparing else { return false }
        guard let lastKey, let lastLogged else { return true }
        return key != lastKey || now - lastLogged >= stateLogRepeatSeconds
    }

    static func failureKind(_ error: Error) -> String {
        if let error = error as? VoiceRecognitionError { return "\(error)" }
        if error is CancellationError { return "cancelled" }
        return String(describing: type(of: error))
    }
}

/// Windowed inference and cold starts yield immediately. A running native stream
/// relinquishes its sample clock only for heat or persistent host saturation.
private struct LivePreviewPressure {
    private static let sustainedSeconds: Double = 10
    private var lastSample: Double?
    private var busySince: Double?
    private(set) var deferWork = false
    private(set) var stopNative = false

    mutating func update(cpu: ResourceUsageSnapshot, immediate: Bool) {
        guard cpu.isCurrent, let time = cpu.sampleUptime, time.isFinite,
              let percent = cpu.systemFiveSecondCPUPercent, percent.isFinite, (0...100).contains(percent) else {
            self = Self()
            deferWork = immediate
            stopNative = immediate
            return
        }
        if let lastSample, time < lastSample || time - lastSample > 3 { busySince = nil }
        let busy = percent > 85
        busySince = busy ? (busySince ?? time) : nil
        lastSample = time
        deferWork = immediate || busy
        stopNative = immediate || busySince.map { time - $0 >= Self.sustainedSeconds } == true
    }
}

private final class LiveMarkerEventRelay: Sendable {
    let input: AsyncStream<VoiceRecognitionEvent>.Continuation
    let task: Task<Void, Never>
    init(consume: @escaping @Sendable (VoiceRecognitionEvent) async -> Void) {
        let pair = AsyncStream<VoiceRecognitionEvent>.makeStream(bufferingPolicy: .bufferingOldest(32))
        input = pair.continuation
        task = Task {
            for await event in pair.stream {
                if Task.isCancelled { break }
                await consume(event)
            }
            await consume(.discontinuity)
        }
    }
    func offer(_ event: VoiceRecognitionEvent) {
        if case .dropped = input.yield(event) { input.finish(); task.cancel() }
    }
    func close(discardPending: Bool) async {
        input.finish()
        if discardPending { task.cancel() }
        await task.value
    }
}
