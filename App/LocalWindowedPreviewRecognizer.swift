import Foundation
import Processing
import Shared

/// A separate, short-lived on-device context is acquired only when Apple refuses
/// concurrent analysis. No durable queue or remote quality worker is involved.
actor LocalWindowedPreviewRecognizer: VoiceRecognitionProtocol {
    private let service: any TranscriptionProtocol
    private let windowFrames: Int
    init(service: any TranscriptionProtocol, windowFrames: Int = 19_200) {
        self.service = service
        self.windowFrames = windowFrames
    }
    static func installed() throws -> LocalWindowedPreviewRecognizer {
        let model = WhisperConfigLoader.getModelPath()
        guard FileManager.default.isReadableFile(atPath: (model as NSString).expandingTildeInPath) else {
            throw VoiceRecognitionError.missingAssets
        }
        return LocalWindowedPreviewRecognizer(service: WhisperCppTranscriptionService(modelPath: model,
            modelResidency: .onDemand(idleTimeout: .seconds(15))))
    }

    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        var pcm = Data(capacity: windowFrames * 2)
        var first: CapturedAudio?
        var firstOffset: Int64 = 0
        var identity: LiveAudioSampleIdentity?
        var expected: Int64?
        let permit = BackgroundProcessingPermit(threadCount: 2)
        do {
            try await receive(.ready)
            try await withTaskCancellationHandler {
                try await BackgroundProcessingContext.$permit.withValue(permit) {
                    for await packet in input {
                        try Task.checkCancellation()
                        guard packet.source == .system, packet.sampleRate == 16_000, packet.channels == 1,
                              let source = packet.sampleIdentity, source.isValid,
                              packet.audioData.count == source.sampleCount * 2 else { throw VoiceRecognitionError.invalidInput }
                        if let identity, identity.recordingGeneration != source.recordingGeneration ||
                           identity.continuityID != source.continuityID || identity.approximateOrigin != source.approximateOrigin ||
                           expected != source.startSample { throw VoiceRecognitionError.discontinuity }
                        identity = source
                        expected = source.startSample + source.sampleCount
                        var frame = 0
                        while frame < source.sampleCount {
                            if pcm.isEmpty {
                                first = packet
                                firstOffset = Int64(frame)
                            }
                            let take = min(windowFrames - pcm.count / 2, Int(source.sampleCount) - frame)
                            let offset = packet.audioData.startIndex + frame * 2
                            pcm.append(packet.audioData[offset..<(offset + take * 2)])
                            frame += take
                            if pcm.count == windowFrames * 2, let first {
                                if pcm.contains(where: { $0 != 0 }) {
                                    try await self.publish(pcm, first: first, offset: firstOffset, receive: receive)
                                }
                                pcm.removeAll(keepingCapacity: true)
                            }
                        }
                    }
                    try Task.checkCancellation()
                    if !pcm.isEmpty, let first, pcm.contains(where: { $0 != 0 }) {
                        try await self.publish(pcm, first: first, offset: firstOffset, receive: receive)
                    }
                }
            } onCancel: { permit.cancellation.cancel() }
            await service.cleanup()
        } catch {
            await service.cleanup()
            throw error
        }
    }

    private func publish(_ pcm: Data, first: CapturedAudio, offset: Int64,
                         receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        guard let source = first.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
        let appended = AudioCaptureClock.nowNanos()
        let result = try await service.transcribeWithTimestamps(pcm, wordLevel: false, initialPrompt: nil, languageHint: "en")
        let returned = AudioCaptureClock.nowNanos()
        try Task.checkCancellation()
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let anchor = first.clockAnchor?.advanced(byFrames: offset, sampleRate: source.sampleRate)
        let start = source.startSample + offset
        let timing = LivePreviewRecognitionTiming(tapContinuousNanos: anchor?.sampleContinuousNanos,
            callbackContinuousNanos: anchor?.callbackContinuousNanos, appendContinuousNanos: appended,
            partialContinuousNanos: returned, uncertaintyNanos: anchor?.uncertaintyNanos)
        // Window bounds describe the original media. This fallback never grants
        // token-level timing, speaker identity, spoken actions or saved coverage.
        try await receive(.update(.init(source: source, startSample: start, endSample: start + Int64(pcm.count / 2),
            text: text, tokens: [], isFinal: false, timing: timing)))
    }
}
