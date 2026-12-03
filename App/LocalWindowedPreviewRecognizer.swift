import Foundation
import Processing
import Shared

/// Counters for a single Mac-audio fallback session. No words or audio leave the recogniser.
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

/// A short local preview used when Apple refuses concurrent analysis. Every
/// expensive window owns a real, time-bounded governor permit. Capture and
/// durable history keep their separate copies, including quiet or deferred PCM.
actor LocalWindowedPreviewRecognizer: VoiceRecognitionProtocol {
    private let service: any TranscriptionProtocol
    private let governor: any BackgroundProcessingProtocol
    private let windowFrames: Int
    private let admissionTimeout: Duration
    private(set) var metrics = LocalWindowedPreviewMetrics()

    init(service: any TranscriptionProtocol, governor: any BackgroundProcessingProtocol,
         windowFrames: Int = 19_200, admissionTimeout: Duration = .milliseconds(200)) {
        self.service = service
        self.governor = governor
        self.windowFrames = max(1, min(32_000, windowFrames))
        self.admissionTimeout = admissionTimeout
    }
    static func installed(governor: any BackgroundProcessingProtocol) throws -> LocalWindowedPreviewRecognizer {
        let model = WhisperConfigLoader.getModelPath()
        guard FileManager.default.isReadableFile(atPath: (model as NSString).expandingTildeInPath) else {
            throw VoiceRecognitionError.missingAssets
        }
        return LocalWindowedPreviewRecognizer(service: WhisperCppTranscriptionService(modelPath: model,
            modelResidency: .onDemand(idleTimeout: .seconds(15))), governor: governor)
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
    }

    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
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
            await service.cleanup()
            throw error
        }
        await assembly.value
        await service.cleanup()
    }

    private func assemble(_ input: AsyncStream<CapturedAudio>,
                          into pending: AsyncThrowingStream<Window, Error>.Continuation) async throws {
        var window: Window?
        var quietTail: Window?
        var previous: LiveAudioSampleIdentity?
        var priorAdmission: NativeMutationFence?
        for await packet in input {
            try Task.checkCancellation()
            guard packet.source == .system, packet.sampleRate == 16_000, packet.channels == 1,
                  let source = packet.sampleIdentity, source.isValid,
                  packet.audioData.count == source.sampleCount * 2 else { throw VoiceRecognitionError.invalidInput }
            guard let fence = packet.systemAudioAdmission, (try? fence.withAdmission { true }) == true else {
                throw CancellationError()
            }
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
                    quietTail = offer(complete, quietTail: quietTail, into: pending)
                }
            }
        }
        try Task.checkCancellation()
        if let tail = window { _ = offer(tail, quietTail: quietTail, into: pending) }
    }

    /// On the next speech-like window replay the final 400 ms of quiet PCM once.
    /// Real-time overload may displace waiting previews. Originals remain saved.
    private func offer(_ window: Window, quietTail: Window?,
                       into pending: AsyncThrowingStream<Window, Error>.Continuation) -> Window? {
        let activity = AudioSpeechActivityPolicy.evaluate(window.pcm, sampleRate: 16_000, channels: 1)
        if activity.isProbablySilence {
            metrics.quietWindows += 1
            let frames = window.pcm.count / 2
            let keep = min(frames, Int(LiveDraftLookback.frameLimit))
            guard let start = window.lookbackStart else { return nil }
            return Window(pcm: Data(window.pcm.suffix(keep * 2)), first: start.packet, offset: start.offset)
        }
        metrics.speechLikeWindows += 1
        let audible: Window
        if var prefix = quietTail {
            prefix.pcm.append(window.pcm)
            audible = prefix
        } else { audible = window }
        if case .dropped = pending.yield(audible) { metrics.supersededPendingWindows += 1 }
        return nil
    }

    private func process(_ audible: Window,
                         receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        guard let fence = audible.first.systemAudioAdmission, (try? fence.withAdmission { true }) == true else {
            metrics.privacyRevoked += 1
            return
        }
        guard let permit = try await acquireForPreview() else { metrics.admissionDeferred += 1; return }
        metrics.inferenceStarted += 1
        let began = AudioCaptureClock.nowNanos()
        let update: VoiceRecognitionUpdate?
        do {
            update = try await withTaskCancellationHandler {
                try await BackgroundProcessingContext.$permit.withValue(permit) {
                    try BackgroundProcessingContext.checkCancellation()
                    try fence.withAdmission {}
                    let value = try await self.recognize(audible)
                    try BackgroundProcessingContext.checkCancellation()
                    return value
                }
            } onCancel: { permit.cancellation.cancel() }
        } catch {
            await governor.release(permit)
            try Task.checkCancellation()
            if error is CancellationError { metrics.governorCancelled += 1; return }
            throw error
        }
        await governor.release(permit)
        try Task.checkCancellation()
        metrics.inferenceCompleted += 1
        let milliseconds = Double(AudioCaptureClock.nowNanos() - began) / 1_000_000
        metrics.maximumInferenceMilliseconds = max(milliseconds, metrics.maximumInferenceMilliseconds ?? 0)
        guard (try? fence.withAdmission { true }) == true else { metrics.privacyRevoked += 1; return }
        if let update {
            try await receive(.update(update))
            metrics.submittedResults += 1
        } else { metrics.blankResults += 1 }
    }

    private func acquireForPreview() async throws -> BackgroundProcessingPermit? {
        let governor = self.governor, timeout = admissionTimeout
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let acquire = Task { try await governor.acquire(.freshTranscription) }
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
        let result = try await service.transcribeWithTimestamps(window.pcm, wordLevel: false, initialPrompt: nil, languageHint: "en")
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
        // timing, a spoken action or saved coverage.
        return .init(source: source, startSample: start, endSample: start + Int64(window.pcm.count / 2),
                     text: text, tokens: [], isFinal: false, timing: timing)
    }
}
