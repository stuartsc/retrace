import Foundation
import Processing
import Shared

/// A short local preview used when Apple refuses concurrent analysis. Every
/// expensive window owns a real, time-bounded governor permit. Capture and
/// durable history keep their separate copies, including quiet or deferred PCM.
actor LocalWindowedPreviewRecognizer: VoiceRecognitionProtocol {
    private let service: any TranscriptionProtocol
    private let governor: any BackgroundProcessingProtocol
    private let windowFrames: Int
    private let admissionTimeout: Duration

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

    private struct Window {
        var pcm = Data()
        let first: CapturedAudio
        let offset: Int64
    }

    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        var window: Window?
        var quietTail: Window?
        var previous: LiveAudioSampleIdentity?
        do {
            try await receive(.ready)
            for await packet in input {
                try Task.checkCancellation()
                guard packet.source == .system, packet.sampleRate == 16_000, packet.channels == 1,
                      let source = packet.sampleIdentity, source.isValid,
                      packet.audioData.count == source.sampleCount * 2 else { throw VoiceRecognitionError.invalidInput }
                if let previous, previous.recordingGeneration != source.recordingGeneration ||
                   previous.continuityID != source.continuityID || previous.approximateOrigin != source.approximateOrigin ||
                   previous.startSample + previous.sampleCount != source.startSample { throw VoiceRecognitionError.discontinuity }
                previous = source
                var frame = 0
                while frame < source.sampleCount {
                    if window == nil { window = Window(first: packet, offset: Int64(frame)) }
                    let take = min(windowFrames - (window?.pcm.count ?? 0) / 2, Int(source.sampleCount) - frame)
                    let offset = packet.audioData.startIndex + frame * 2
                    window?.pcm.append(packet.audioData[offset..<(offset + take * 2)])
                    frame += take
                    if let complete = window, complete.pcm.count == windowFrames * 2 {
                        window = nil
                        quietTail = try await process(complete, quietTail: quietTail, receive: receive)
                    }
                }
            }
            try Task.checkCancellation()
            if let tail = window { _ = try await process(tail, quietTail: quietTail, receive: receive) }
            await service.cleanup()
        } catch {
            await service.cleanup()
            throw error
        }
    }

    /// On the next speech-like window replay the final 400 ms of quiet PCM once,
    /// preserving quiet consonants. The classification only saves live inference.
    private func process(_ window: Window, quietTail: Window?,
                         receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws -> Window? {
        let activity = AudioSpeechActivityPolicy.evaluate(window.pcm, sampleRate: 16_000, channels: 1)
        if activity.isProbablySilence {
            let frames = window.pcm.count / 2
            let keep = min(frames, Int(LiveDraftLookback.frameLimit))
            return Window(pcm: Data(window.pcm.suffix(keep * 2)), first: window.first,
                          offset: window.offset + Int64(frames - keep))
        }
        var audible = quietTail ?? window
        if quietTail != nil { audible.pcm.append(window.pcm) }
        guard let permit = try await acquireForPreview() else { return nil }
        let update: VoiceRecognitionUpdate?
        do {
            update = try await withTaskCancellationHandler {
                try await BackgroundProcessingContext.$permit.withValue(permit) {
                    try BackgroundProcessingContext.checkCancellation()
                    let value = try await self.recognize(audible)
                    try BackgroundProcessingContext.checkCancellation()
                    return value
                }
            } onCancel: { permit.cancellation.cancel() }
        } catch {
            await governor.release(permit)
            try Task.checkCancellation()
            if error is CancellationError { return nil }
            throw error
        }
        await governor.release(permit)
        try Task.checkCancellation()
        if let update { try await receive(.update(update)) }
        return nil
    }

    private func acquireForPreview() async throws -> BackgroundProcessingPermit? {
        let governor = self.governor, timeout = admissionTimeout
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
            guard !Task.isCancelled, !permit.cancellation.isCancelled else {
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
