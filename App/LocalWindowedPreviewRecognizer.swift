import Foundation
import Processing
import Shared

/// Counters for one source's fallback session. No words or audio leave the recogniser.
public struct LocalWindowedPreviewMetrics: Encodable, Sendable {
    public fileprivate(set) var quietWindows = 0
    public fileprivate(set) var speechLikeWindows = 0
    public fileprivate(set) var supersededPendingWindows = 0
    public fileprivate(set) var admissionDeferred = 0
    public fileprivate(set) var inferenceStarted = 0
    public fileprivate(set) var inferenceCompleted = 0
    public fileprivate(set) var blankResults = 0
    public fileprivate(set) var submittedResults = 0
    public fileprivate(set) var governorCancelled = 0
    public fileprivate(set) var privacyRevoked = 0
    public fileprivate(set) var maximumInferenceMilliseconds: Double?
}

/// Both fallback lanes borrow one native model while they are active. The last
/// lane joins cleanup. A new run waits for that cleanup before starting inference.
actor LocalWindowedPreviewModel {
    private struct WaitingTurn {
        let id: UUID
        let source: AudioSource
        let continuation: CheckedContinuation<Bool, Never>
    }

    typealias MakeDecoder = @Sendable (URL, Bool) -> any TranscriptionProtocol
    private struct Choice {
        let decoder: any TranscriptionProtocol
        let status: LivePreviewDecoderRuntime?
        var useConfigured: (@Sendable () -> Choice)?
    }
    private let spellingHints: LiveSpellingHints?
    private let initialChoice: @Sendable () throws -> Choice
    private var current: Choice?
    private(set) var status: LivePreviewDecoderRuntime?
    private var subscribers = 0
    private var retiring: (id: UUID, task: Task<Void, Never>)?
    private var activeTurn: UUID?
    private var waiting: [WaitingTurn] = []

    var waitingSources: [AudioSource] { waiting.map(\.source) }

    init(modelURL: URL? = nil, spellingHints: LiveSpellingHints? = nil, selection: @escaping @Sendable () -> LivePreviewDecoderSelection = { .current() },
         makeDecoder: @escaping MakeDecoder = { url, metal in
             WhisperCppTranscriptionService(modelPath: url.path, useGPU: metal,
                 modelResidency: .onDemand(idleTimeout: .seconds(15)))
         }) {
        self.spellingHints = spellingHints
        initialChoice = {
            // An explicit fixture URL is strict and never falls back to a personal model.
            if let modelURL {
                let metal = UserDefaults.standard.bool(forKey: LivePreviewDecoderSelection.metalTrialKey)
                guard FileManager.default.isReadableFile(atPath: modelURL.path) else { throw VoiceRecognitionError.missingAssets }
                return Choice(decoder: makeDecoder(modelURL, metal), status: .init(modelURL: modelURL,
                    requestsMetal: metal, replacedModelURL: nil, state: .selected))
            }
            let choice = selection()
            guard choice.modelIsReadable else { throw VoiceRecognitionError.missingAssets }
            let requested = choice.modelURL, metal = choice.requestsMetal
            var primary = Choice(decoder: makeDecoder(requested, metal), status: .init(modelURL: requested,
                requestsMetal: metal, replacedModelURL: choice.selectedFileUnavailable ? choice.selectedURL : nil, state: .selected))
            let configured = choice.configuredURL
            if requested.standardizedFileURL != configured.standardizedFileURL {
                primary.useConfigured = {
                    Choice(decoder: makeDecoder(configured, metal), status: .init(modelURL: configured,
                        requestsMetal: metal, replacedModelURL: requested, state: .selected))
                }
            }
            return primary
        }
    }

    init(spellingHints: LiveSpellingHints? = nil, makeService: @escaping @Sendable () throws -> any TranscriptionProtocol) {
        self.spellingHints = spellingHints
        initialChoice = { Choice(decoder: try makeService(), status: nil) }
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if current == nil {
            status = nil
            let choice = try initialChoice()
            current = choice
            status = choice.status
        }
        subscribers += 1
        await retiring?.task.value
    }

    /// Callers already own the shared turn and a governor permit. A load failure can
    /// happen after an idle unload. Switch once for both tracks, before any decode.
    func transcribe(_ pcm: Data, admission: NativeMutationFence?) async throws -> DetailedTranscriptionResult {
        guard var choice = current else { throw VoiceRecognitionError.missingAssets }
        while true {
            try BackgroundProcessingContext.checkCancellation()
            try admission?.withAdmission {}
            do {
                let lease = spellingHints?.snapshot()
                let result = try await choice.decoder.transcribeWithTimestamps(pcm, wordLevel: false,
                    initialPrompt: lease?.whisperPrompt, languageHint: "en")
                if let lease, spellingHints?.admits(lease) != true { throw CancellationError() }
                try BackgroundProcessingContext.checkCancellation()
                status?.state = .decoded
                return result
            } catch let error as TranscriptionError {
                guard case .modelLoadFailed = error else { throw error }
                try BackgroundProcessingContext.checkCancellation()
                guard let fallback = choice.useConfigured else { status?.state = .unavailable; throw error }
                await choice.decoder.cleanup()
                choice = fallback()
                current = choice
                status = choice.status
            }
        }
    }

    func release() async {
        precondition(subscribers > 0)
        subscribers -= 1
        guard subscribers == 0, let choice = current else { return }
        current = nil
        let id = UUID()
        let task = Task { await choice.decoder.cleanup() }
        retiring = (id, task)
        await task.value
        if retiring?.id == id { retiring = nil }
    }

    /// A sibling's in-flight preview should not consume the short admission
    /// budget for external system pressure. Give each source one waiting turn.
    func withTurn(for source: AudioSource,
                  decode: @Sendable () async throws -> VoiceRecognitionUpdate?) async throws -> VoiceRecognitionUpdate? {
        try Task.checkCancellation()
        let id = UUID()
        if activeTurn == nil {
            activeTurn = id
        } else {
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if let older = waiting.firstIndex(where: { $0.source == source }) {
                        waiting.remove(at: older).continuation.resume(returning: false)
                    }
                    waiting.append(WaitingTurn(id: id, source: source, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaitingTurn(id) }
            }
            guard admitted else { try Task.checkCancellation(); return nil }
        }
        defer { finishTurn(id) }
        try Task.checkCancellation()
        return try await decode()
    }

    private func cancelWaitingTurn(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(returning: false)
    }

    private func finishTurn(_ id: UUID) {
        precondition(activeTurn == id)
        if waiting.isEmpty {
            activeTurn = nil
        } else {
            let next = waiting.removeFirst()
            activeTurn = next.id
            next.continuation.resume(returning: true)
        }
    }
}

/// A short local preview used when Apple's stream is unavailable. Every
/// expensive window owns a real, time-bounded governor permit. Capture and
/// durable history keep their separate copies, including quiet or deferred PCM.
actor LocalWindowedPreviewRecognizer: VoiceRecognitionProtocol {
    private let model: LocalWindowedPreviewModel
    private let source: AudioSource
    private let governor: any BackgroundProcessingProtocol
    private let windowFrames: Int
    private let admissionTimeout: Duration
    typealias WindowObserver = @Sendable (LiveAudioSampleIdentity, Range<Int64>, Data, NativeMutationFence?) -> WindowedRecordingExcerpts.Completion?
    private var windowObserver: WindowObserver?
    func observeWindows(_ observer: @escaping WindowObserver) { windowObserver = observer }
    private(set) var metrics = LocalWindowedPreviewMetrics()

    init(model: LocalWindowedPreviewModel, governor: any BackgroundProcessingProtocol, source: AudioSource,
         windowFrames: Int = 19_200, admissionTimeout: Duration = .milliseconds(200)) {
        self.model = model
        self.governor = governor
        self.source = source
        self.windowFrames = max(1, min(32_000, windowFrames))
        self.admissionTimeout = admissionTimeout
    }
    init(service: any TranscriptionProtocol, governor: any BackgroundProcessingProtocol, source: AudioSource = .system,
         windowFrames: Int = 19_200, admissionTimeout: Duration = .milliseconds(200)) {
        self.init(model: LocalWindowedPreviewModel { service }, governor: governor, source: source,
                  windowFrames: windowFrames, admissionTimeout: admissionTimeout)
    }

    static func installed(governor: any BackgroundProcessingProtocol, source: AudioSource = .system,
                          model: LocalWindowedPreviewModel = LocalWindowedPreviewModel()) throws -> LocalWindowedPreviewRecognizer {
        guard source.isNativeCaptureTrack else { throw VoiceRecognitionError.invalidInput }
        return LocalWindowedPreviewRecognizer(model: model, governor: governor, source: source)
    }

    private struct Position: Sendable {
        let packet: CapturedAudio
        let offset: Int64
    }

    private struct Window: Sendable {
        var pcm = Data()
        let first: CapturedAudio
        let offset: Int64
        var lookbackStart: Position? = nil
        var completion: WindowedRecordingExcerpts.Completion?
    }

    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await model.acquire()
        // Whisper cold start can take many seconds. Drain the capture subscription
        // during inference so model latency cannot overflow and invalidate its cursor.
        let work = AsyncThrowingStream<Window, Error>.makeStream(bufferingPolicy: .bufferingNewest(2))
        let assembly = Task {
            do {
                try await assemble(input, into: work.continuation)
                work.continuation.finish()
            } catch {
                work.continuation.finish(throwing: error)
            }
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await receive(.ready)
                for try await window in work.stream {
                    try Task.checkCancellation()
                    try await process(window, receive: receive)
                }
            } onCancel: {
                assembly.cancel()
                work.continuation.finish(throwing: CancellationError())
            }
            try Task.checkCancellation()
        } catch {
            assembly.cancel()
            work.continuation.finish()
            await assembly.value
            await model.release()
            throw error
        }
        await assembly.value
        await model.release()
    }

    private func assemble(_ input: AsyncStream<CapturedAudio>,
                          into pending: AsyncThrowingStream<Window, Error>.Continuation) async throws {
        var window: Window?
        var quietTail: Window?
        var previous: LiveAudioSampleIdentity?
        var priorAdmission: NativeMutationFence?
        for await packet in input {
            try Task.checkCancellation()
            guard packet.source == self.source, self.source.isNativeCaptureTrack,
                  packet.sampleRate == 16_000, packet.channels == 1,
                  let source = packet.sampleIdentity, source.isValid,
                  packet.audioData.count == source.sampleCount * 2 else { throw VoiceRecognitionError.invalidInput }
            let fence = try admission(for: packet)
            if let priorAdmission, priorAdmission !== fence { throw VoiceRecognitionError.discontinuity }
            priorAdmission = fence
            if let previous, previous.recordingGeneration != source.recordingGeneration ||
               previous.continuityID != source.continuityID || previous.approximateOrigin != source.approximateOrigin ||
               previous.startSample + previous.sampleCount != source.startSample { throw VoiceRecognitionError.discontinuity }
            previous = source
            var frame = 0
            while frame < source.sampleCount {
                if window == nil { window = Window(first: packet, offset: Int64(frame)) }
                let count = (window?.pcm.count ?? 0) / 2
                let take = min(windowFrames - count, Int(source.sampleCount) - frame)
                let lookbackFrame = max(0, windowFrames - Int(LiveDraftLookback.frameLimit))
                if (count..<(count + take)).contains(lookbackFrame) {
                    // The suffix may begin several callbacks after the first packet.
                    // Retain its actual tap and callback pair for the downstream trace.
                    window?.lookbackStart = Position(packet: packet, offset: Int64(frame + lookbackFrame - count))
                }
                let offset = packet.audioData.startIndex + frame * 2
                window?.pcm.append(packet.audioData[offset..<(offset + take * 2)])
                frame += take
                if let complete = window, complete.pcm.count == windowFrames * 2 {
                    window = nil
                    quietTail = await offer(complete, quietTail: quietTail, into: pending)
                }
            }
        }
        try Task.checkCancellation()
        if let tail = window { _ = await offer(tail, quietTail: quietTail, into: pending) }
    }

    /// On the next speech-like window replay the final 400 ms of quiet PCM once.
    /// Real-time overload may displace waiting previews. Originals remain saved.
    private func offer(_ window: Window, quietTail: Window?,
                       into pending: AsyncThrowingStream<Window, Error>.Continuation) async -> Window? {
        let activity = AudioSpeechActivityPolicy.evaluate(window.pcm, sampleRate: 16_000, channels: 1)
        if activity.isProbablySilence {
            metrics.quietWindows += 1
            let frames = window.pcm.count / 2
            let keep = min(frames, Int(LiveDraftLookback.frameLimit))
            guard let start = window.lookbackStart else { return nil }
            return Window(pcm: Data(window.pcm.suffix(keep * 2)), first: start.packet, offset: start.offset)
        }
        metrics.speechLikeWindows += 1
        var audible: Window
        if var prefix = quietTail {
            prefix.pcm.append(window.pcm)
            audible = prefix
        } else { audible = window }
        if let identity = audible.first.sampleIdentity, let windowObserver {
            let start = identity.startSample + audible.offset
            audible.completion = windowObserver(identity, start..<(start + Int64(audible.pcm.count / 2)),
                                                audible.pcm, audible.first.systemAudioAdmission)
        }
        switch pending.yield(audible) {
        case .dropped(let displaced): displaced.completion?(nil); metrics.supersededPendingWindows += 1
        case .terminated: audible.completion?(nil); return nil
        default: break
        }
        // Arrival, including while the decoder is busy. This is the independent preview
        // subscription; recording never waits on inference or its scheduler.
        if !Task.isCancelled, let scheduler = governor as? any LivePreviewSpeechScheduling,
           audible.first.systemAudioAdmission.map({ (try? $0.withAdmission { true }) == true }) ?? true {
            await scheduler.livePreviewSpeechWindowArrived()
        }
        return nil
    }

    private func admission(for packet: CapturedAudio) throws -> NativeMutationFence? {
        if source == .system {
            guard let fence = packet.systemAudioAdmission else { throw CancellationError() }
            try fence.withAdmission {}
            return fence
        }
        guard packet.systemAudioAdmission == nil else { throw VoiceRecognitionError.invalidInput }
        return nil
    }

    private func process(_ audible: Window,
                         receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        defer { audible.completion?(nil) }
        let update = try await model.withTurn(for: source) {
            try await self.infer(audible)
        }
        try Task.checkCancellation()
        guard let update else { return }
        if let fence = audible.first.systemAudioAdmission, (try? fence.withAdmission { true }) != true {
            metrics.privacyRevoked += 1
            return
        }
        audible.completion?(update)
        try await receive(.update(update))
        metrics.submittedResults += 1
    }

    private func infer(_ audible: Window) async throws -> VoiceRecognitionUpdate? {
        let fence: NativeMutationFence?
        do { fence = try admission(for: audible.first) } catch {
            metrics.privacyRevoked += 1
            return nil
        }
        guard let permit = try await acquireForPreview() else { metrics.admissionDeferred += 1; return nil }
        metrics.inferenceStarted += 1
        let began = AudioCaptureClock.nowNanos()
        let update: VoiceRecognitionUpdate?
        do {
            update = try await withTaskCancellationHandler {
                try await BackgroundProcessingContext.$permit.withValue(permit) {
                    try BackgroundProcessingContext.checkCancellation()
                    try fence?.withAdmission {}
                    let value = try await self.recognize(audible)
                    try BackgroundProcessingContext.checkCancellation()
                    return value
                }
            } onCancel: { permit.cancellation.cancel() }
        } catch {
            await governor.release(permit)
            try Task.checkCancellation()
            if error is CancellationError { metrics.governorCancelled += 1; return nil }
            throw error
        }
        await governor.release(permit)
        try Task.checkCancellation()
        metrics.inferenceCompleted += 1
        let milliseconds = Double(AudioCaptureClock.nowNanos() - began) / 1_000_000
        metrics.maximumInferenceMilliseconds = max(milliseconds, metrics.maximumInferenceMilliseconds ?? 0)
        if update == nil { metrics.blankResults += 1 }
        return update
    }

    private func acquireForPreview() async throws -> BackgroundProcessingPermit? {
        let governor = self.governor, timeout = admissionTimeout
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let acquire = Task { try await governor.acquire(.livePreview) }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            acquire.cancel()
        }
        do {
            let permit = try await withTaskCancellationHandler {
                try await acquire.value
            } onCancel: { acquire.cancel() }
            timer.cancel()
            await timer.value
            guard !Task.isCancelled, !permit.cancellation.isCancelled, ContinuousClock.now < deadline else {
                await governor.release(permit)
                try Task.checkCancellation()
                return nil
            }
            return permit
        } catch {
            timer.cancel()
            await timer.value
            try Task.checkCancellation()
            if error is CancellationError || error is BackgroundProcessingAdmissionError { return nil }
            throw error
        }
    }

    private func recognize(_ window: Window) async throws -> VoiceRecognitionUpdate? {
        guard let source = window.first.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
        let appended = AudioCaptureClock.nowNanos()
        let result = try await model.transcribe(window.pcm, admission: window.first.systemAudioAdmission)
        let returned = AudioCaptureClock.nowNanos()
        try Task.checkCancellation()
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let anchor = window.first.clockAnchor?.advanced(byFrames: window.offset, sampleRate: source.sampleRate)
        let start = source.startSample + window.offset
        let timing = LivePreviewRecognitionTiming(tapContinuousNanos: anchor?.sampleContinuousNanos,
            callbackContinuousNanos: anchor?.callbackContinuousNanos, appendContinuousNanos: appended,
            partialContinuousNanos: returned, uncertaintyNanos: anchor?.uncertaintyNanos)
        // This range describes the submitted original media, never token-level
        // timing, a spoken action or complete first-pass coverage.
        return .init(source: source, startSample: start, endSample: start + Int64(window.pcm.count / 2),
                     text: text, tokens: [], isFinal: false, timing: timing)
    }
}
