import Foundation
import Shared

/// Runs on the existing recognition packet bridge, after echo classification. It retains only
/// rule revisions and exact eligible sample ranges. The recorder never waits on SQLite or ASR.
struct VoiceMarkerCaptureCoverage {
    private var rules: [VoiceMarkerRuleStamp] = []
    private var enabledFrom: UInt64 = 0
    private var spans: [VoiceMarkerCaptureSpan] = []
    private var samePolicyAsLastSpan = false
    var enabled: Bool { !rules.isEmpty }

    mutating func configure(_ enabledRules: [KeywordRule], at time: UInt64, clearHistory: Bool) {
        if clearHistory { spans.removeAll(keepingCapacity: true) }
        let active = enabledRules.filter(\.enabled).map(VoiceMarkerRuleStamp.init)
        guard active != rules || clearHistory else { return }
        rules = active
        enabledFrom = time
        samePolicyAsLastSpan = false
    }

    mutating func append(_ packet: CapturedAudio, playback: VoiceMarkerPlaybackAdmission) {
        guard enabled, packet.source == .microphone, !packet.confirmedPlaybackEcho,
              !playback.suppressed, playback == packet.voiceMarkerPlaybackAdmission,
              packet.channels == 1, packet.sampleRate == 16_000,
              let source = packet.sampleIdentity, source.isValid, packet.audioData.count == source.sampleCount * 2,
              let clock = packet.clockAnchor, let start = clock.sampleContinuousNanos,
              let uncertainty = clock.uncertaintyNanos, uncertainty <= start,
              start - uncertainty >= enabledFrom else { return }
        if samePolicyAsLastSpan, let last = spans.last,
           last.source.recordingGeneration == source.recordingGeneration, last.source.continuityID == source.continuityID,
           last.source.approximateOrigin == source.approximateOrigin,
           last.source.startSample + last.source.sampleCount == source.startSample,
           last.source.sampleCount + source.sampleCount <= 16_000 * 15 {
            spans[spans.count - 1] = .init(source: .init(recordingGeneration: source.recordingGeneration,
                continuityID: source.continuityID, startSample: last.source.startSample, sampleCount: last.source.sampleCount + source.sampleCount,
                sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin), rules: last.rules)
        } else {
            if spans.count == 128 { spans.removeFirst() }
            spans.append(.init(source: source, rules: rules))
            samePolicyAsLastSpan = true
        }
    }

    func clipped(to mappings: [AudioBatchSourceRange]) -> [VoiceMarkerCaptureSpan] {
        guard mappings.count <= 256 else { return [] }
        var result: [VoiceMarkerCaptureSpan] = []
        for mapping in mappings where mapping.source.isValid {
            let source = mapping.source
            for span in spans where span.source.recordingGeneration == source.recordingGeneration &&
                    span.source.continuityID == source.continuityID && span.source.approximateOrigin == source.approximateOrigin {
                let start = max(source.startSample, span.source.startSample)
                let end = min(source.startSample + source.sampleCount, span.source.startSample + span.source.sampleCount)
                guard start < end else { continue }
                guard result.count < 128 else { return [] }
                result.append(.init(source: .init(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
                    startSample: start, sampleCount: end-start, sampleRate: source.sampleRate, approximateOrigin: source.approximateOrigin), rules: span.rules))
            }
        }
        return result
    }
}
