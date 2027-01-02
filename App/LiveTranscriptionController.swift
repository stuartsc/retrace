import Foundation
import Processing
import Shared

/// Owns the independent preview subscriptions. Neither a model operation nor a
/// downstream marker/search write runs on the durable capture/write callback.
public actor LiveTranscriptionController {
    public nonisolated let input: LiveTranscriptionInput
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
    private let speechScheduler: (any LivePreviewSpeechScheduling)?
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

    private struct RetainedFirstPass {
        let revision: UUID
        let fence: NativeMutationFence
        let coverage: NativeFirstPassCoverage
        let expires: ContinuousClock.Instant
    }

    private struct PendingFirstPass {
        let id: UUID
        let revision: UUID
        let batch: NativeFirstPassBatch
        let fence: NativeMutationFence
        let expires: ContinuousClock.Instant
        let continuation: AsyncStream<NativeFirstPassText>.Continuation
        let expiryTask: Task<Void, Never>
    }

    private final class Lane {
        let source: AudioSource
        let packets: LiveDraftPacketQueue
        var snapshot: LiveTranscriptionSourceSnapshot
        var permitted: Bool
        var revision = UUID()
        var announcedSpeechThrough: Int64 = 0
        var task: Task<Void, Never>?
        var retiring: [UUID: (task: Task<Void, Never>, native: Bool)] = [:]
        var recognizer: (any VoiceRecognitionProtocol)?
        var started = ContinuousClock.now
        var needsFreshPacket = false
        var retryAfter = ContinuousClock.now
        var nextInvalidInputRecovery = ContinuousClock.now
        var fallbackReason: VoiceRecognitionError?
        var nativePeerAtRefusal: UUID?
        var windowed: Bool { fallbackReason != nil }
        var failure: String?
        var loggedKey: String?
        var loggedAt: TimeInterval?
        var coverage = NativeFirstPassCoverage()
        var coverageFence: NativeMutationFence?
        var coverageAcknowledged = false
        var pendingFirstPass: PendingFirstPass?
        var retainedFirstPass: [RetainedFirstPass] = []
        var watchingRetainedFirstPass = false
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
    private var forwardCheckpoint: (@Sendable (Int64) -> Void)?

    /// Test receipt from the recogniser's consumer task. No PCM or text
    /// crosses the checkpoint and the recording callback never waits on it.
    func setForwardCheckpointForTesting(_ callback: @escaping @Sendable (Int64) -> Void) {
        forwardCheckpoint = callback
    }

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
        self.speechScheduler = previewGovernor as? any LivePreviewSpeechScheduling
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
        let timeout = max(.milliseconds(20), sourceIdleTimeout)
        self.sourceIdleTimeout = timeout
        self.input = LiveTranscriptionInput(sourceIdleTimeout: timeout)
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

    public func setNativeFirstPassEnabled(_ enabled: Bool) async {
        guard !terminal, enabled != nativeFirstPassEnabled else { return }
        nativeFirstPassEnabled = enabled
        for lane in [mic, mac] {
            lane.packets.revokeFirstPassAdmission(discardLookback: true)
            resetLiveCoverage(lane)
            lane.retainedFirstPass.removeAll()
            stopRetainedFirstPassWatchIfEmpty(lane)
        }
        publish()
        // Both analysers use their first packet as the sample origin. Neither
        // can publish across a fresh opt-in, even if the hardware is unchanged.
        if enabled && self.enabled && recording { await configureBoth() }
    }

    public func firstPass(for batch: NativeFirstPassBatch) async throws -> NativeFirstPassText? {
        let reply = try await recordedFirstPassLookup(for: batch, reservesLate: false)
        if case .immediate(let text) = reply { return text }
        return nil
    }

    package func firstPassReply(for batch: NativeFirstPassBatch) async throws -> NativeDraftReply {
        try await recordedFirstPassLookup(for: batch, reservesLate: true)
    }

    private func recordedFirstPassLookup(for batch: NativeFirstPassBatch, reservesLate: Bool) async throws
        -> NativeDraftReply {
        do {
            let result = try await firstPassLookup(for: batch, reservesLate: reservesLate)
            NativeDraftReceipt.lookup(result.outcome, source: batch.source)
            return result.reply
        } catch {
            NativeDraftReceipt.lookup(error is CancellationError ? .cancelled : .interrupted, source: batch.source)
            throw error
        }
    }

    /// This reports recognition only. The independent file and SQLite
    /// checks still have to pass before the words are saved or searchable.
    func firstPassLookup(for batch: NativeFirstPassBatch) async throws
        -> (text: NativeFirstPassText?, outcome: NativeDraftReceipt.Lookup) {
        let result = try await firstPassLookup(for: batch, reservesLate: false)
        if case .immediate(let text) = result.reply { return (text, result.outcome) }
        return (nil, result.outcome)
    }

    private func firstPassLookup(for batch: NativeFirstPassBatch, reservesLate: Bool) async throws
        -> (reply: NativeDraftReply, outcome: NativeDraftReceipt.Lookup) {
        try Task.checkCancellation()
        let lane = batch.source == .system ? mac : mic
        guard nativeFirstPassEnabled, enabled, recording, !terminal else { return (.immediate(nil), .disabled) }
        guard let fence = lane.packets.firstPassAdmission(for: batch.range.source),
              admitsFirstPass(batch, lane: lane, fence: fence) else {
            return (.immediate(nil), lookupUnavailable(lane, otherwise: .noAdmission))
        }
        if let text = firstPassText(for: batch, lane: lane, fence: fence) {
            return (.immediate(text), text.text.isEmpty ? .empty : .covered)
        }
        guard lane.snapshot.state == .listening, !pressure.stopNative,
              let recognizer = lane.recognizer else {
            return (.immediate(nil), lookupUnavailable(lane, otherwise: .unavailable))
        }
        let version = lane.revision
        // Capturing and pulling the last packet are independent. Wait only for
        // that exact boundary. A successful request is not an acknowledgement.
        let started = ContinuousClock.now
        let until = started.advanced(by: .seconds(1))
        var requested = false
        var waitedForInput = false
        var checkedThrough: Int64?
        var outcome = "interrupted"
        defer {
            if waitedForInput {
                let duration = started.duration(to: .now).components
                Log.recordLatency("audio.native_boundary.\(lane.source.rawValue).\(outcome)_ms",
                    valueMs: Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15,
                    summaryEvery: 20, reportFirstSample: true)
            }
        }
        while ContinuousClock.now < until {
            try Task.checkCancellation()
            guard stillOwnsFirstPass(lane, version: version, fence: fence),
                  admitsFirstPass(batch, lane: lane, fence: fence) else { return (.immediate(nil), .interrupted) }
            if let text = firstPassText(for: batch, lane: lane, fence: fence) {
                outcome = text.text.isEmpty ? "empty" : "covered"
                return (.immediate(text), text.text.isEmpty ? .empty : .covered)
            }
            // Finalisation seals this prefix. Asking again cannot supply
            // token times for an update that already straddles the cut.
            if lane.coverageFence === fence, checkedThrough != lane.coverage.finalizedThrough {
                checkedThrough = lane.coverage.finalizedThrough
                if lane.coverage.unavailableReason(for: batch) == .unsliceable {
                    outcome = "unsliceable"
                    return (.immediate(nil), .unsliceable)
                }
            }
            guard version == lane.revision, lane.snapshot.state == .listening, !pressure.stopNative else {
                return (.immediate(nil), lookupUnavailable(lane, otherwise: .interrupted))
            }
            if !requested {
                do {
                    try await recognizer.requestFinalization(source: batch.range.source,
                        throughSample: batch.range.source.startSample + batch.frameCount)
                    requested = true
                    continue
                } catch VoiceRecognitionError.inputPending {
                    waitedForInput = true
                    guard ContinuousClock.now < until else { break }
                } catch {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < until, stillOwnsFirstPass(lane, version: version, fence: fence),
                          admitsFirstPass(batch, lane: lane, fence: fence) else { return (.immediate(nil), .interrupted) }
                    guard let text = firstPassText(for: batch, lane: lane, fence: fence) else {
                        return (.immediate(nil), .requestFailed)
                    }
                    outcome = text.text.isEmpty ? "empty" : "covered"
                    return (.immediate(text), text.text.isEmpty ? .empty : .covered)
                }
            }
            let nextCheck = ContinuousClock.now.advanced(by: .milliseconds(20))
            try await Task.sleep(until: min(until, nextCheck), clock: .continuous)
        }
        try Task.checkCancellation()
        let timeout: NativeDraftReceipt.Lookup = requested ? .ackTimeout : .inputTimeout
        outcome = timeout.rawValue
        guard requested || (reservesLate && waitedForInput) else { return (.immediate(nil), timeout) }
        guard stillOwnsFirstPass(lane, version: version, fence: fence),
              admitsFirstPass(batch, lane: lane, fence: fence) else { return (.immediate(nil), .interrupted) }
        if lane.coverageFence === fence, let reason = lane.coverage.unavailableReason(for: batch) {
            outcome = reason.rawValue
            return (.immediate(nil), reason)
        }
        if reservesLate, lane.revision == version, lane.snapshot.state == .listening,
           lane.recognizer != nil, !pressure.stopNative {
            discardInvalidLateFirstPass(lane)
            let expires = until.advanced(by: .seconds(4))
            if lane.pendingFirstPass == nil, expires > .now {
                // The analyser can settle this boundary naturally even if it
                // had not pulled the last input when polling stopped. Listen
                // only on this lane, without retrying or delaying CPU fallback.
                // A final event during the last sleep uses the same deadline.
                let reply = reserveLateFirstPass(batch, lane: lane, fence: fence, expires: expires)
                resolveLateFirstPass(lane)
                return (.pending(reply), timeout)
            }
        }
        return (.immediate(nil), timeout)
    }

    private func lookupUnavailable(_ lane: Lane, otherwise: NativeDraftReceipt.Lookup) -> NativeDraftReceipt.Lookup {
        if lane.snapshot.state == .resourcePressure || pressure.stopNative { return .pressure }
        if lane.snapshot.state == .windowedPreview { return .windowed }
        return otherwise
    }

    private func stillOwnsFirstPass(_ lane: Lane, version: UUID, fence: NativeMutationFence) -> Bool {
        lane.revision == version || lane.retainedFirstPass.contains {
            $0.revision == version && $0.fence === fence && $0.expires > .now
        }
    }

    private func admitsFirstPass(_ batch: NativeFirstPassBatch, lane: Lane, fence: NativeMutationFence) -> Bool {
        let source = batch.range.source
        guard nativeFirstPassEnabled, enabled, recording, !terminal, lane.permitted, !lane.packets.didDrop,
              lane.packets.mayPublish(generation: source.recordingGeneration, continuity: source.continuityID) else { return false }
        guard lane.packets.firstPassAdmission(for: source) === fence else { return false }
        guard let last = lane.packets.packetActivity.time, ContinuousClock.now - last < sourceIdleTimeout else {
            lane.packets.revokeFirstPassAdmission(fence, discardLookback: true)
            lane.retainedFirstPass.removeAll { $0.fence === fence }
            stopRetainedFirstPassWatchIfEmpty(lane)
            return false
        }
        return (try? fence.withAdmission { true }) == true
    }

    private func firstPassText(for batch: NativeFirstPassBatch, lane: Lane, fence: NativeMutationFence) -> NativeFirstPassText? {
        guard let last = lane.packets.packetActivity.time else { return nil }
        let deadline = last.advanced(by: sourceIdleTimeout)
        guard deadline > .now else { return nil }
        for retained in lane.retainedFirstPass.reversed() where retained.fence === fence && retained.expires > .now {
            if let text = retained.coverage.result(for: batch) {
                return lane.packets.authorisedFirstPassText(text, using: fence, until: min(deadline, retained.expires))
            }
        }
        guard lane.coverageFence === fence, lane.snapshot.state == .listening,
              let text = lane.coverage.result(for: batch) else { return nil }
        return lane.packets.authorisedFirstPassText(text, using: fence, until: deadline)
    }

    private func reserveLateFirstPass(_ batch: NativeFirstPassBatch, lane: Lane,
                                      fence: NativeMutationFence, expires: ContinuousClock.Instant)
        -> AsyncStream<NativeFirstPassText> {
        let id = UUID()
        let source = lane.source
        let pair = AsyncStream<NativeFirstPassText>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let continuation = pair.continuation
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task { await self?.discardLateFirstPass(source: source, id: id) }
        }
        let expiryTask = Task { [weak self] in
            do { try await Task.sleep(until: expires, clock: .continuous) } catch { return }
            if let self {
                await self.discardLateFirstPass(source: source, id: id)
            } else {
                continuation.finish()
            }
        }
        lane.pendingFirstPass = .init(id: id, revision: lane.revision, batch: batch, fence: fence,
            expires: expires, continuation: continuation, expiryTask: expiryTask)
        return pair.stream
    }

    private func discardLateFirstPass(source: AudioSource, id: UUID) {
        let lane = source == .system ? mac : mic
        guard lane.pendingFirstPass?.id == id else { return }
        finishLateFirstPass(lane)
    }

    private func finishLateFirstPass(_ lane: Lane, with text: NativeFirstPassText? = nil) {
        guard let pending = lane.pendingFirstPass else { return }
        lane.pendingFirstPass = nil
        pending.expiryTask.cancel()
        // The packet route can be revoked concurrently with the analyser callback.
        if let text, let grant = text.publicationGrant {
            _ = try? grant.withPublicationAdmission { pending.continuation.yield(text) }
        }
        pending.continuation.finish()
    }

    private func discardInvalidLateFirstPass(_ lane: Lane) {
        guard let pending = lane.pendingFirstPass else { return }
        if pending.expires <= .now || pending.revision != lane.revision ||
            lane.snapshot.state != .listening || pressure.stopNative ||
            !admitsFirstPass(pending.batch, lane: lane, fence: pending.fence) {
            finishLateFirstPass(lane)
        }
    }

    private func resolveLateFirstPass(_ lane: Lane) {
        guard let pending = lane.pendingFirstPass, lane.coverageFence === pending.fence,
              lane.coverage.covers(pending.batch) else { return }
        guard let text = lane.coverage.lateResult(for: pending.batch),
              let last = lane.packets.packetActivity.time else {
            finishLateFirstPass(lane)
            return
        }
        let deadline = min(pending.expires, last.advanced(by: sourceIdleTimeout))
        guard deadline > .now,
              let candidate = lane.packets.authorisedFirstPassText(text, using: pending.fence, until: deadline) else {
            finishLateFirstPass(lane)
            return
        }
        finishLateFirstPass(lane, with: candidate)
    }

    private func resetLiveCoverage(_ lane: Lane, preservingPendingFor fence: NativeMutationFence? = nil) {
        if fence == nil || lane.pendingFirstPass?.fence !== fence { finishLateFirstPass(lane) }
        lane.coverage.reset()
        lane.coverageFence = nil
        lane.coverageAcknowledged = false
    }

    private func stopRetainedFirstPassWatchIfEmpty(_ lane: Lane) {
        guard lane.watchingRetainedFirstPass, lane.retainedFirstPass.isEmpty, lane.task == nil,
              lane.snapshot.state == .resourcePressure else { return }
        lane.watchingRetainedFirstPass = false
        lane.packets.stop()
    }

    public func setEnabled(_ enabled: Bool) async {
        guard !terminal else { return }
        if !enabled { savedWindows?.revokeSavedComparisons(for: [.microphone, .system]) }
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
        if !permitted { savedWindows?.revokeSavedComparisons(for: [lane.source]) }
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

    private func invalidate(_ lane: Lane, watch: Bool = false, forPressure: Bool = false) -> UUID {
        let previous = lane.revision
        lane.revision = UUID()
        if forPressure && lane === mic && nativeFirstPassEnabled {
            // Stop extending coverage before detaching the analyser. The input
            // queue continues to verify continuity while recognition is suspended.
            if lane.coverageAcknowledged, !lane.packets.didDrop, let fence = lane.coverageFence,
               (try? fence.withAdmission { true }) == true {
                lane.retainedFirstPass.append(.init(revision: previous, fence: fence, coverage: lane.coverage,
                                                    expires: .now.advanced(by: .seconds(60))))
                // The ledger itself retains at most 60 seconds and 128 spans.
                if lane.retainedFirstPass.count > 2 { lane.retainedFirstPass.removeFirst() }
            }
        } else {
            lane.retainedFirstPass.removeAll()
        }
        let preserveInput = !lane.retainedFirstPass.isEmpty
        lane.watchingRetainedFirstPass = preserveInput
        lane.packets.stop(watch: watch || preserveInput, preservingFirstPass: preserveInput)
        savedWindows?.discardWindows(source: lane.source)
        if let task = lane.task {
            lane.retiring[previous] = (task, !lane.windowed)
            task.cancel()
        }
        lane.task = nil
        lane.recognizer = nil
        lane.needsFreshPacket = false
        lane.fallbackReason = nil
        lane.nativePeerAtRefusal = nil
        resetLiveCoverage(lane)
        lane.pendingTraces.removeAll()
        lane.painted.removeAll()
        lane.seenUtterance = false
        lane.announcedSpeechThrough = 0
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
        savedWindows?.beginSavedComparisons(for: lane.source)
        if pressure.deferWork {
            lane.fallbackReason = reason
            lane.retryAfter = .now
            setState(lane, .resourcePressure)
            return
        }
        // A packet can be withdrawn between the queue notification and
        // this point. Re-arm at the observed position without losing an
        // arrival between checking the route and attaching the next wake.
        if lane.needsFreshPacket, let serial = lane.packets.waitForInputAfter {
            waitForNextPacket(lane, after: serial)
            setState(lane, .waitingForMicrophone)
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
                recognizer = RollingLiveSpeechRecognizer(warmup: warmup, forwarded: forwardCheckpoint,
                    makeRecognizer: lane === mic ? makeRecognizer : makeSystemRecognizer)
            }
            let version = lane.revision
            let savedWindows = lane.windowed ? self.savedWindows : nil
            let packets = lane.packets
            let stream = packets.install(savesWindows: savedWindows?.isEnabled == true, nativeStreaming: !lane.windowed)
            lane.watchingRetainedFirstPass = false
            lane.recognizer = recognizer
            lane.needsFreshPacket = false
            lane.started = .now
            setState(lane, .preparing)
            // Untimed short-window guesses must never settle or trigger a spoken action.
            let markerSink = lane === mic && !lane.windowed ? microphoneEvent : nil
            // The windowed recogniser already notifies the scheduler on its own.
            let scheduler = lane.windowed ? nil : speechScheduler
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
                        let newSpeech = try await self.receive(event, source: source, version: version)
                        relay?.offer(event)
                        // Publish and relay the words first. The governor needs only a signal.
                        if let newSpeech { await scheduler?.livePreviewSpeechWindowArrived(requiring: newSpeech) }
                    }
                } catch { failure = error }
                await self?.recognitionInputEnded(source: source, version: version)
                await relay?.close(discardPending: failure != nil || Task.isCancelled)
                let overflow = await (recognizer as? RollingLiveSpeechRecognizer)?.overflowedAt
                await self?.finished(source: source, version: version, error: failure, overflowedAt: overflow)
            }
        } catch {
            lane.failure = Self.failureKind(error)
            lane.retryAfter = .now.advanced(by: retryInterval)
            setState(lane, lane.windowed ? .windowedUnavailable : .unavailable)
        }
    }

    private func recognitionInputEnded(source: AudioSource, version: UUID) {
        let lane = source == .system ? mac : mic
        guard lane.revision == version else { return }
        lane.recognizer = nil
        finishLateFirstPass(lane)
    }

    private func receive(_ event: VoiceRecognitionEvent, source: AudioSource, version: UUID) async throws -> NativeMutationFence? {
        let lane = source == .system ? mac : mic
        try Task.checkCancellation()
        guard !terminal, lane.revision == version, lane.task != nil else { throw CancellationError() }
        discardInvalidLateFirstPass(lane)
        guard !lane.packets.didDrop else { throw CancellationError() }
        switch event {
        case .update(let value) where !lane.packets.mayPublish(generation: value.source.recordingGeneration, continuity: value.source.continuityID):
            if lane === mic { throw VoiceRecognitionError.discontinuity }
            return nil
        case .finalized(let generation, let continuity, _) where !lane.packets.mayPublish(generation: generation, continuity: continuity):
            if lane === mic { throw VoiceRecognitionError.discontinuity }
            return nil
        default: break
        }
        if nativeFirstPassEnabled && !lane.windowed {
            try receiveFirstPassCoverage(event, lane: lane)
        }
        switch event {
        case .ready:
            guard lane.snapshot.state != .resourcePressure else { return nil }
            setState(lane, lane.windowed ? .windowedPreview : .listening)
            if lane === mic { await startMacWhenReady() }
        case .discontinuity: throw VoiceRecognitionError.discontinuity
        case .finalized: return nil
        case .update(var update):
            guard lane.snapshot.state != .resourcePressure else { return nil }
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
            var newSpeech: NativeMutationFence?
            if TranscriptDisplayText.spokenWords(update.text) != nil {
                // A word revision or a second final for the same samples must
                // not keep cancelling the next turn of saved-audio work.
                if !lane.windowed, update.endSample > lane.announcedSpeechThrough,
                   let admission = lane.packets.firstPassAdmission(for: update.source) {
                    lane.announcedSpeechThrough = update.endSample
                    newSpeech = admission
                }
                let prior = lane.snapshot.spans.first(where: overlaps)
                lane.snapshot.spans.removeAll(where: overlaps)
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
            } else {
                guard let index = lane.snapshot.spans.firstIndex(where: {
                    update.cueWithdraws($0, windowed: lane.windowed)
                }) else { return nil }
                lane.snapshot.spans.remove(at: index)
            }
            let retained = Set(lane.snapshot.traceIDs)
            lane.painted.formIntersection(retained)
            lane.pendingTraces = lane.pendingTraces.filter { retained.contains($0.key) }
            publish()
            return newSpeech
        }
        return nil
    }

    private func receiveFirstPassCoverage(_ event: VoiceRecognitionEvent, lane: Lane) throws {
        if case .update(let update) = event {
            guard let fence = lane.packets.firstPassAdmission(for: update.source) else { return }
            if lane.coverageFence !== fence {
                // The first words can arrive after the request deadline.
                resetLiveCoverage(lane, preservingPendingFor: fence)
                lane.coverageFence = fence
            }
        }
        guard lane.coverageFence != nil else { return }
        do {
            try lane.coverage.receive(event)
        } catch {
            finishLateFirstPass(lane)
            throw error
        }
        if case .finalized = event {
            lane.coverageAcknowledged = true
            resolveLateFirstPass(lane)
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

    private func finished(source: AudioSource, version: UUID, error: Error?,
                          overflowedAt: LiveAudioSampleIdentity?) async {
        let lane = source == .system ? mac : mic
        guard !terminal else { return }
        guard lane.revision == version else {
            if let error, !(error is CancellationError),
               let retained = lane.retainedFirstPass.first(where: { $0.revision == version }) {
                lane.packets.revokeFirstPassAdmission(retained.fence)
                lane.retainedFirstPass.removeAll { $0.fence === retained.fence }
                stopRetainedFirstPassWatchIfEmpty(lane)
            }
            return
        }
        let wasWindowed = lane.windowed
        lane.task = nil
        lane.recognizer = nil
        lane.revision = UUID()
        let stoppedAt = lane.packets.stop(watch: recording && enabled && lane.permitted)
        savedWindows?.discardWindows(source: lane.source)
        resetLiveCoverage(lane)
        lane.retainedFirstPass.removeAll()
        lane.snapshot.spans = []
        lane.pendingTraces.removeAll()
        lane.painted.removeAll()
        lane.seenUtterance = false
        lane.announcedSpeechThrough = 0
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
                waitForNextPacket(lane, after: stoppedAt, overflowedAt: overflowedAt)
            }
        }
        if lane === mic { await startMacWhenReady() }
    }

    private func waitForNextPacket(_ lane: Lane, after serial: UInt64, overflowedAt: LiveAudioSampleIdentity? = nil) {
        let version = lane.revision
        let source = lane.source
        lane.needsFreshPacket = true
        lane.packets.wakeAfter(serial, overflowedAt: overflowedAt) { [weak self] in
            Task { await self?.wake(source, version: version) }
        }
    }

    private func wake(_ source: AudioSource, version: UUID) async {
        let lane = source == .system ? mac : mic
        guard !terminal, enabled, recording, lane.permitted, lane.task == nil, lane.revision == version,
              lane.needsFreshPacket else { return }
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
        for lane in stopNative { _ = invalidate(lane, forPressure: true) }
        for lane in stopNative { setState(lane, .resourcePressure) }
        var installed: Bool?
        for lane in [mic, mac] where lane.permitted {
            discardInvalidLateFirstPass(lane)
            if decoderReload != nil, pendingFallback[lane.source]?.revision == lane.revision { continue }
            let prior = lane.snapshot.spans.count
            lane.snapshot.spans.removeAll { span in
                let end = span.source.approximateOrigin.addingTimeInterval(Double(span.endSample) / 16_000)
                return Date().timeIntervalSince(end) > 30 || !lane.packets.mayPublish(
                    generation: span.source.recordingGeneration, continuity: span.source.continuityID)
            }
            if prior != lane.snapshot.spans.count { publish() }
            let activity = lane.packets.packetActivity
            lane.retainedFirstPass.removeAll {
                $0.expires <= .now || (try? $0.fence.withAdmission { true }) != true
            }
            if !lane.retainedFirstPass.isEmpty, let time = activity.time, ContinuousClock.now - time > sourceIdleTimeout {
                lane.packets.revokeFirstPassAdmission(discardLookback: true)
                lane.retainedFirstPass.removeAll()
            }
            stopRetainedFirstPassWatchIfEmpty(lane)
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
                      !lane.needsFreshPacket || lane.snapshot.state == .resourcePressure {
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
                let pendingWake = lane.needsFreshPacket || !lane.retainedFirstPass.isEmpty
                let version = lane.snapshot.state == .resourcePressure && pendingWake
                    ? lane.revision : invalidate(lane, watch: true)
                await configure(lane, token: version)
            }
        }
        for lane in stopNative { await join(lane) }
    }

    public func close() async {
        if let closing { await closing.value; return }
        savedWindows?.revokeSavedComparisons(for: [.microphone, .system])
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
