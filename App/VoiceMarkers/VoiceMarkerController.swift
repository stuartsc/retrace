import Foundation
import AppKit
import Shared
import Processing

/// Bounded, nonblocking secondary microphone subscription. Capture persistence
/// never awaits recognition, database writes or a model. Overflow ends recognition
/// coverage instead of silently joining nonadjacent PCM.
public final class VoiceMarkerInput: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<CapturedAudio>.Continuation?
    private var generation: UUID?
    private var failure: VoiceMarkerState?
    private var playbackRevision: UInt64?
    private var recovery = VoiceMarkerCaptureCoverage()
    private var proofOnly = false
    private var covered: (identity: LiveAudioSampleIdentity, end: Int64)?
    private var echoSource: LiveAudioSampleIdentity?
    private var echoRanges: [Range<Int64>] = []
    private var echoHistoryFloor: Int64 = 0
    private let playback: RetracePlaybackGate
    init(playback: RetracePlaybackGate) { self.playback = playback }

    var needsPackets: Bool { lock.withLock { continuation != nil || recovery.enabled } }

    func configureRecovery(_ rules: [KeywordRule], clearHistory: Bool = false) {
        lock.withLock { recovery.configure(rules, at: AudioCaptureClock.nowNanos(), clearHistory: clearHistory) }
    }

    func admittedRecoverySpans(for mappings: [AudioBatchSourceRange]) -> [VoiceMarkerCaptureSpan] {
        // Copy-on-write lets manifest construction do its intersection outside the capture lock.
        let snapshot = lock.withLock { recovery }
        return snapshot.clipped(to: mappings)
    }

    public func offer(_ audio: CapturedAudio) {
        guard audio.source == .microphone else { return }
        lock.lock(); defer { lock.unlock() }
        let current = playback.admission
        recovery.append(audio, playback: current)
        guard let continuation else { return }
        guard !current.suppressed, playbackRevision == current.revision,
              let captured = audio.voiceMarkerPlaybackAdmission, !captured.suppressed,
              captured.revision == current.revision else {
            failure = .playbackSuppressed; self.continuation = nil; continuation.finish(); return
        }
        guard let identity = audio.sampleIdentity, identity.isValid,
              audio.audioData.count <= 32_000, audio.audioData.count == identity.sampleCount * 2 else {
            failure = .droppedInput; self.continuation = nil; continuation.finish(); return
        }
        if audio.confirmedPlaybackEcho {
            if echoSource?.recordingGeneration != identity.recordingGeneration ||
                echoSource?.continuityID != identity.continuityID {
                echoRanges.removeAll(keepingCapacity: true)
                echoHistoryFloor = 0
            }
            echoSource = identity
            let end = identity.startSample + identity.sampleCount
            if let last = echoRanges.last, last.upperBound == identity.startSample {
                echoRanges[echoRanges.count - 1] = last.lowerBound..<end
            } else {
                if echoRanges.count == 64 { echoHistoryFloor = echoRanges.removeFirst().upperBound }
                echoRanges.append(identity.startSample..<end)
            }
        }
        if proofOnly {
            let end = identity.startSample + identity.sampleCount
            if let prior = covered, prior.end == identity.startSample,
               prior.identity.recordingGeneration == identity.recordingGeneration,
               prior.identity.continuityID == identity.continuityID,
               prior.identity.approximateOrigin == identity.approximateOrigin {
                covered = (prior.identity, end)
            } else if covered == nil { covered = (identity, end) }
            else { failure = .droppedInput; self.continuation = nil; continuation.finish() }
            return
        }
        if case .dropped = continuation.yield(audio) {
            failure = .droppedInput; self.continuation = nil; continuation.finish()
        }
    }
    func install(id: UUID, proofOnly: Bool = false) -> AsyncStream<CapturedAudio> {
        lock.lock(); defer { lock.unlock() }
        continuation?.finish()
        let pair = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(256))
        continuation = pair.continuation; generation = id; failure = nil
        self.proofOnly = proofOnly; covered = nil
        echoSource = nil; echoHistoryFloor = 0; echoRanges.removeAll(keepingCapacity: true)
        playbackRevision = playback.admission.revision
        return pair.stream
    }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        generation = nil; covered = nil; continuation?.finish(); continuation = nil
        echoSource = nil; echoRanges.removeAll(keepingCapacity: true)
    }

    func permitsMarker(source: LiveAudioSampleIdentity, range: Range<Int64>, id: UUID) -> Bool {
        lock.withLock {
            guard generation == id, continuation != nil, failure == nil else { return false }
            guard echoSource?.recordingGeneration == source.recordingGeneration,
                  echoSource?.continuityID == source.continuityID else { return true }
            return range.lowerBound >= echoHistoryFloor && !echoRanges.contains { $0.overlaps(range) }
        }
    }

    /// Cover the entire timed hypothesis with microphone packets admitted in one playback epoch.
    func permitsShared(_ event: VoiceRecognitionEvent, id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = playback.admission
        guard proofOnly, generation == id, continuation != nil, failure == nil, !now.suppressed,
              playbackRevision == now.revision, let covered else { return false }
        switch event {
        case .update(let update):
            return update.source.recordingGeneration == covered.identity.recordingGeneration &&
                update.source.continuityID == covered.identity.continuityID &&
                update.source.approximateOrigin == covered.identity.approximateOrigin &&
                update.startSample >= covered.identity.startSample && update.endSample <= covered.end
        case .finalized(let generation, let continuity, let through):
            return generation == covered.identity.recordingGeneration && continuity == covered.identity.continuityID &&
                through >= covered.identity.startSample && through <= covered.end
        case .ready, .discontinuity: return false
        }
    }
    func state(for id: UUID) -> VoiceMarkerState? {
        lock.lock(); defer { lock.unlock() }
        guard generation == id else { return .stopped }
        if playbackRevision != playback.admission.revision { return .playbackSuppressed }
        return failure
    }
}

/// App owner for rule activation, native task lifetime, durable acknowledgement and
/// controlled retries. No speaker inference or semantic action can trigger rules.
public actor VoiceMarkerController {
    public nonisolated let input: VoiceMarkerInput
    private let markers: TimelineMarkerService
    private let nativeStoreID: @Sendable () async throws -> UUID
    private let makeRecognizer: @Sendable () throws -> any VoiceRecognitionProtocol
    private let underPressure: @Sendable () async -> Bool
    private let acknowledgementEnabled: @Sendable () -> Bool
    private let playback: RetracePlaybackGate
    private var rules: [KeywordRule] = []
    private var recording = false
    private var usesSharedPreview: Bool
    private var sharedReady = false
    private var terminal = false
    private var started = false
    private var revision = UUID()
    private var active: (id: UUID, task: Task<Void, Never>)?
    private var retiring: [UUID: Task<Void, Never>] = [:]
    private var closing: Task<Void, Never>?
    private var ruleTask: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var chime: Task<Void, Never>?
    private var assetPreparation: Task<Void, Error>?
    private var ruleSignal: AsyncStream<Void>.Continuation?
    private var state = VoiceMarkerStatus()
    private var matcher = VoicePhraseMatcher(rules: [])
    private var observationRevisions: [UUID: (revision: UUID, status: SpokenRecognitionStatus, qualitySettled: Bool)] = [:]
    private var storeID: UUID?
    private var retryAfter = ContinuousClock.now

    public init(markers: TimelineMarkerService, nativeStoreID: @escaping @Sendable () async throws -> UUID,
                playback: RetracePlaybackGate = .shared,
                usesSharedPreview: Bool = false,
                acknowledgementEnabled: @escaping @Sendable () -> Bool = {
                    (UserDefaults(suiteName: "io.retrace.app") ?? .standard)
                        .bool(forKey: "voiceMarkersAcknowledgementSoundEnabled")
                },
                underPressure: @escaping @Sendable () async -> Bool = { false },
                makeRecognizer: @escaping @Sendable () throws -> any VoiceRecognitionProtocol = {
                    if #available(macOS 26.0, *) { return NativeStreamingSpeechService() }
                    throw VoiceRecognitionError.unavailable
                }) {
        self.markers = markers; self.nativeStoreID = nativeStoreID; self.playback = playback
        self.underPressure = underPressure; self.makeRecognizer = makeRecognizer
        self.usesSharedPreview = usesSharedPreview
        self.acknowledgementEnabled = acknowledgementEnabled
        input = VoiceMarkerInput(playback: playback)
    }

    public func start() async {
        guard !started, !terminal else { return }
        started = true
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        ruleSignal = signal
        let input = self.input
        await markers.setRulesChangedHandler { input.configureRecovery([]); input.stop(); signal.yield(()) }
        ruleTask = Task { [weak self] in
            for await _ in changes { guard !Task.isCancelled else { break }; await self?.reloadRules() }
        }
        await reloadRules()
    }

    public func setRecording(_ enabled: Bool) async {
        guard !terminal else { return }
        if !enabled { input.configureRecovery([], clearHistory: true) }
        recording = enabled; revision = UUID()
        let token = revision
        if enabled && timer == nil {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { break }
                    await self?.checkConditions()
                }
            }
        }
        // Once created, the cheap condition timer remains owned across pauses.
        // checkConditions is inert while paused or disabled; terminal close joins
        // it. A stale pause can therefore never remove a newer recording's timer.
        await reconcile(token)
    }

    public func status() -> VoiceMarkerStatus { state }

    func setSharedPreviewEnabled(_ enabled: Bool) async {
        guard !terminal, enabled != usesSharedPreview else { return }
        usesSharedPreview = enabled; sharedReady = false; revision = UUID()
        await reconcile(revision)
    }

    func receiveSharedPreview(_ event: VoiceRecognitionEvent) async {
        guard !terminal, usesSharedPreview else { return }
        switch event {
        case .ready:
            sharedReady = true
            if let id = active?.id, input.state(for: id) == nil { state.state = .listening }
        case .discontinuity:
            sharedReady = false; revision = UUID(); await reconcile(revision)
        case .update, .finalized:
            guard sharedReady, let id = active?.id, input.permitsShared(event, id: id) else { return }
            do { try await receive(event, id: id) }
            catch { if active?.id == id { input.stop() } }
        }
    }
    public func markMediaMappingIncomplete() { state.mediaMappingIncomplete = true }

    public func prepareAssets() async throws {
        guard !terminal else { throw ContextStoreError.closed }
        if let task = assetPreparation { try await task.value; return }
        guard #available(macOS 26.0, *) else { throw VoiceRecognitionError.unavailable }
        let task = Task { try await NativeStreamingSpeechService.prepareAssets() }
        assetPreparation = task
        do {
            try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            assetPreparation = nil
            guard !terminal else { throw ContextStoreError.closed }
            try Task.checkCancellation()
            await reloadRules()
        } catch { assetPreparation = nil; throw error }
    }

    public func close() async {
        if let closing { await closing.value; return }
        terminal = true; recording = false; revision = UUID(); input.configureRecovery([], clearHistory: true); input.stop()
        ruleSignal?.finish(); ruleSignal = nil
        ruleTask?.cancel(); timer?.cancel(); chime?.cancel(); assetPreparation?.cancel()
        let rules = ruleTask, tick = timer, sound = chime, assets = assetPreparation
        let drain = Task {
            await self.retireAndJoinRecognition()
            await rules?.value; await tick?.value; await sound?.value
            if let assets { _ = await assets.result }
            self.assetPreparation = nil
            self.ruleTask = nil; self.timer = nil; self.chime = nil; self.state.state = .stopped
        }
        closing = drain
        await drain.value
    }

    private func retireAndJoinRecognition() async {
        if let old = active {
            active = nil; retiring[old.id] = old.task; old.task.cancel()
        }
        let pending = retiring
        for task in pending.values { await task.value }
        for id in pending.keys { retiring[id] = nil }
    }

    private func reloadRules() async {
        guard !terminal else { return }
        revision = UUID()
        let token = revision
        input.stop()
        await retireAndJoinRecognition()
        guard revision == token, !terminal else { if !terminal { ruleSignal?.yield(()) }; return }
        do {
            var loaded: [KeywordRule] = []
            var after: UUID?
            repeat {
                let page = try await markers.listKeywordRules(afterID: after, limit: 100)
                loaded += page
                guard loaded.count <= 128 else { throw ContextStoreError.capacityExceeded }
                if page.count < 100 { break }
                after = page.last?.id
            } while true
            let id = try await nativeStoreID()
            guard revision == token, !terminal else { if !terminal { ruleSignal?.yield(()) }; return }
            rules = loaded.filter(\.enabled); storeID = id
            state.enabledRuleCount = rules.count
            matcher = VoicePhraseMatcher(rules: rules); observationRevisions = [:]
            retryAfter = .now
            await reconcile(token)
        } catch {
            guard revision == token, !terminal else { return }
            state.state = .writeFailed
        }
    }

    private func checkConditions() async {
        guard !terminal, recording, !rules.isEmpty else { return }
        let observed = revision
        let pressure = await underPressure()
        guard observed == revision, !terminal, recording else { return }
        if pressure || playback.isSuppressed {
            input.configureRecovery([])
            revision = UUID(); input.stop()
            let token = revision
            await retireAndJoinRecognition()
            guard token == revision, !terminal else { return }
            state.state = pressure ? .resourcePressure : .playbackSuppressed
        } else if active == nil, ContinuousClock.now >= retryAfter {
            await reconcile(revision)
        }
    }

    private func reconcile(_ expected: UUID) async {
        input.stop()
        await retireAndJoinRecognition()
        guard expected == revision, !terminal else { return }
        guard !rules.isEmpty else { input.configureRecovery([]); state.state = .disabled; return }
        guard recording else { state.state = .waitingForMicrophone; return }
        guard !playback.isSuppressed else { input.configureRecovery([]); state.state = .playbackSuppressed; return }
        let pressure = await underPressure()
        guard expected == revision, !terminal else { return }
        guard !pressure else { input.configureRecovery([]); state.state = .resourcePressure; return }
        input.configureRecovery(rules)
        do {
            let id = UUID()
            // A recognizer restart is a new coverage interval even if capture
            // itself remained continuous (playback, resource deferral or loss).
            matcher = VoicePhraseMatcher(rules: rules)
            observationRevisions = [:]
            let stream = input.install(id: id, proofOnly: usesSharedPreview)
            state.state = usesSharedPreview && sharedReady ? .listening : .preparing
            if usesSharedPreview {
                let watch = Task { [weak self] in
                    for await _ in stream { }
                    await self?.finished(id: id, error: nil)
                }
                active = (id, watch)
                return
            }
            let recognizer = try makeRecognizer()
            let task = Task { [weak self] in
                do {
                    try await recognizer.run(input: stream) { [weak self] event in
                        guard let self else { throw CancellationError() }
                        try await self.receive(event, id: id)
                    }
                    await self?.finished(id: id, error: nil)
                } catch { await self?.finished(id: id, error: error) }
            }
            active = (id, task)
        } catch { input.stop(); state.state = .unavailable; retryAfter = .now.advanced(by: .seconds(30)) }
    }

    private func receive(_ event: VoiceRecognitionEvent, id: UUID) async throws {
        try Task.checkCancellation()
        guard !terminal, active?.id == id, input.state(for: id) == nil, !playback.isSuppressed else {
            throw CancellationError()
        }
        let changes: [VoicePhraseChange]
        switch event {
        case .ready: state.state = .listening; return
        case .discontinuity: throw VoiceRecognitionError.discontinuity
        case .update(let update): changes = try matcher.receive(update)
        case .finalized(let generation, let continuity, let through):
            changes = matcher.finalize(recordingGeneration: generation, continuityID: continuity, throughSample: through)
        }
        observationRevisions = observationRevisions.filter { matcher.retainedOccurrenceIDs.contains($0.key) }
        guard let storeID else { throw ContextStoreError.notInitialized }
        for change in changes {
            try Task.checkCancellation()
            guard active?.id == id, !playback.isSuppressed else { throw CancellationError() }
            guard input.permitsMarker(source: change.source, range: change.startSample..<change.endSample, id: id)
                    || (change.status == .withdrawn && observationRevisions[change.occurrenceID] != nil) else { continue }
            let anchor = SpokenMarkerAnchor(nativeStoreID: storeID,
                recordingGeneration: change.source.recordingGeneration, continuityID: change.source.continuityID,
                startSample: change.startSample, endSample: change.endSample,
                approximateOrigin: change.source.approximateOrigin, timingPrecision: change.precision)
            let previous = observationRevisions[change.occurrenceID]
            if previous?.qualitySettled == true { continue }
            let command = SpokenObservationCommand(occurrenceID: change.occurrenceID, expectedRevision: previous?.revision,
                status: change.status, anchor: anchor, ruleSnapshot: change.rule,
                matchedPhrase: change.matchedPhrase, explanation: change.explanation)
            let receipt: SpokenMarkerReceipt
            do { receipt = try await markers.applySpokenObservation(command) }
            catch { state.state = .writeFailed; retryAfter = .now.advanced(by: .seconds(30)); throw error }
            observationRevisions[change.occurrenceID] = (receipt.observation.revision, receipt.observation.status, receipt.observation.qualityRecovered == true)
            guard active?.id == id, !terminal, !receipt.suppressed, receipt.observation.qualityRecovered != true,
                  receipt.observation.status != .withdrawn else { continue }
            // Notification follows successful commit AND current-state reread.
            if previous == nil {
                state.lastMarkerID = receipt.marker.id; state.lastAcknowledgedAt = Date()
                state.lastAcknowledgementMilliseconds = max(0, Date().timeIntervalSince(
                    anchor.approximateOrigin.addingTimeInterval(Double(anchor.endSample) / 16_000)) * 1_000)
                state.acknowledgedProvisional = receipt.observation.status == .provisional
            } else if state.lastMarkerID == receipt.marker.id {
                state.acknowledgedProvisional = receipt.observation.status == .provisional
            }
            // A provisional chime would suppress the endpoint that settles the marker.
            if receipt.observation.status == .confirmed && previous?.status != .confirmed {
                playAcknowledgementIfEnabled()
            }
        }
    }

    private func playAcknowledgementIfEnabled() {
        guard acknowledgementEnabled() else { return }
        chime?.cancel()
        let playback = self.playback
        let lease = playback.acquire()
        chime = Task {
            await MainActor.run {
                #if DEBUG
                if ProcessInfo.processInfo.environment["RETRACE_TEST_NONINTERACTIVE"] == "1" { return }
                #endif
                _ = NSSound(named: NSSound.Name("Pop"))?.play()
            }
            try? await Task.sleep(for: .seconds(1))
            playback.release(lease)
        }
    }

    private func finished(id: UUID, error: Error?) {
        guard active?.id == id, !terminal else { return }
        let inputFailure = input.state(for: id)
        active = nil; input.stop()
        if let inputFailure { state.state = inputFailure }
        else if let error = error as? VoiceRecognitionError {
            switch error {
            case .missingAssets: state.state = .missingAssets
            case .droppedInput, .discontinuity, .invalidInput: state.state = .droppedInput
            default: state.state = .unavailable
            }
        } else if state.state != .writeFailed { state.state = error == nil ? .waitingForMicrophone : .unavailable }
        retryAfter = .now.advanced(by: state.state == .missingAssets || state.state == .writeFailed ? .seconds(30) : .seconds(2))
    }
}
