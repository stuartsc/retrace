import Foundation
import Shared

/// Batch of accumulated audio for transcription
public struct AudioBatch: Sendable {
    /// Combined PCM Int16 audio data
    public let audioData: Data
    /// Audio source (microphone or system)
    public let source: AudioSource
    /// Timestamp of the first sample in the batch
    public let startTimestamp: Date
    /// Timestamp of the last sample in the batch
    public let endTimestamp: Date
    /// Total duration in seconds
    public let duration: TimeInterval
    /// Sample rate
    public let sampleRate: Int
    /// Number of channels
    public let channels: Int
    /// Exact native input slices within this track; gaps and legacy packets remain unproven.
    public let sourceRanges: [AudioBatchSourceRange]
    /// Provenance was omitted because of malformed PCM/identity or the metadata bound.
    public let sourceMappingIncomplete: Bool
    public let privacySampleMap: AudioPrivacySampleMap?
    /// Already delivered tap clocks, retained only through this write. A failed
    /// encoder must be able to register safe audio after an earlier erasure.
    let recoverySampleMap: AudioPrivacySampleMap?
    public let originalZeroCoverage: OriginalZeroAudioCoverage?

    public init(audioData: Data, source: AudioSource, startTimestamp: Date, endTimestamp: Date,
                duration: TimeInterval, sampleRate: Int, channels: Int,
                sourceRanges: [AudioBatchSourceRange] = [], sourceMappingIncomplete: Bool = false,
                originalZeroCoverage: OriginalZeroAudioCoverage? = nil, privacySampleMap: AudioPrivacySampleMap? = nil,
                recoverySampleMap: AudioPrivacySampleMap? = nil) {
        self.privacySampleMap = privacySampleMap
        self.recoverySampleMap = recoverySampleMap ?? privacySampleMap
        self.originalZeroCoverage = originalZeroCoverage
        self.audioData = audioData; self.source = source
        self.startTimestamp = startTimestamp; self.endTimestamp = endTimestamp
        self.duration = duration; self.sampleRate = sampleRate; self.channels = channels
        self.sourceRanges = sourceRanges
        self.sourceMappingIncomplete = sourceMappingIncomplete
    }
}

/// Accumulates CapturedAudio samples into time-windowed batches per source
/// Returns a batch when the buffer reaches maxBufferDuration worth of PCM data.
/// Keeps an overlap of audio between batches so sentences aren't cut at boundaries.
public actor AudioBufferManager {

    private let maxBufferDuration: TimeInterval
    static let maximumSourceRanges = 256
    private var microphone = Track()
    private var system = Track()

    private struct SourceByteRange {
        let source: LiveAudioSampleIdentity
        let startByte: Int
        var endByte: Int { startByte + Int(source.sampleCount) * 2 }
    }

    public init(maxBufferDuration: TimeInterval = 30.0) {
        self.maxBufferDuration = maxBufferDuration
    }

    public func addSample(_ audio: CapturedAudio) -> AudioBatch? {
        if audio.source == .microphone {
            return microphone.append(audio, source: .microphone, window: maxBufferDuration)
        }
        return system.append(audio, source: .system, window: maxBufferDuration)
    }

    /// A carried overlap on its own has already been saved.
    public func flush() -> [AudioBatch] {
        let batches = [microphone.take(source: .microphone), system.take(source: .system)].compactMap { $0 }
        microphone = Track()
        system = Track()
        return batches
    }

    private struct Track {
        var data = Data()
        var start: Date?
        var end: Date?
        var duration: TimeInterval = 0
        var rate = 16_000
        var channels = 1
        var dirty = false
        var ranges: [SourceByteRange] = []
        var collectPrivacyClock = false
        var privacyPackets: [AudioPrivacySampleMap.Packet] = []
        var invalidThrough = 0
        var omittedThrough = 0
        var unverifiedZeroThrough = 0
        var lastZeroFormat: OriginalZeroPCMFormat?

        mutating func append(_ audio: CapturedAudio, source: AudioSource, window: TimeInterval) -> AudioBatch? {
            if !dirty {
                collectPrivacyClock = UserDefaults(suiteName: "io.retrace.app")?.bool(forKey: "audioPrivacyReviewEnabled") == true
            }
            let endByte = data.count + audio.audioData.count
            let canonical = audio.sampleRate == 16_000 && audio.channels == 1 && audio.audioData.count.isMultiple(of: 2)
            if !canonical { invalidThrough = endByte }
            if let format = audio.originalZeroFormat, format.isValid, canonical, audio.sampleIdentity?.isValid == true {
                if lastZeroFormat != format { unverifiedZeroThrough = data.count }
                lastZeroFormat = format
            } else {
                lastZeroFormat = nil
                unverifiedZeroThrough = endByte
            }
            if let identity = audio.sampleIdentity {
                if canonical, identity.isValid, identity.sampleCount == Int64(audio.audioData.count / 2),
                   audio.source == source {
                    if let anchor = audio.clockAnchor, let first = anchor.sampleContinuousNanos,
                       let uncertainty = anchor.uncertaintyNanos, privacyPackets.count < 4096 {
                        privacyPackets.append(.init(frame: Int64(data.count / 2), count: identity.sampleCount,
                                                    nanos: first, uncertainty: uncertainty))
                    }
                    appendRange(SourceByteRange(source: identity, startByte: data.count))
                } else {
                    omittedThrough = endByte
                }
            }
            dirty = true
            data.append(audio.audioData)
            if start == nil { start = audio.timestamp }
            end = audio.timestamp.addingTimeInterval(audio.duration)
            // Adding 1,500 ten-millisecond packets can leave the sum just
            // below 15 s. A fully mapped native track has an exact frame
            // clock, including its retained overlap. Never split a packet
            // or infer continuous timing across an unknown range.
            if canonical, invalidThrough == 0, omittedThrough == 0,
               ranges.count == 1, let span = ranges.first, span.startByte == 0,
               span.source.sampleCount == Int64(data.count / 2) {
                duration = Double(span.source.sampleCount) / Double(span.source.sampleRate)
            } else {
                duration += audio.duration
            }
            rate = audio.sampleRate
            channels = audio.channels
            return duration >= window ? take(source: source) : nil
        }

        mutating func take(source: AudioSource) -> AudioBatch? {
            guard dirty, !data.isEmpty, let start else { return nil }
            let mapped: [AudioBatchSourceRange] = invalidThrough == 0 ? ranges.compactMap { range in
                guard range.startByte.isMultiple(of: 2) else { return nil }
                return .init(source: range.source, batchStartSample: Int64(range.startByte / 2))
            } : []
            var zero: OriginalZeroAudioCoverage?
            if unverifiedZeroThrough == 0, invalidThrough == 0, omittedThrough == 0, let format = lastZeroFormat,
               mapped.count == 1, let range = mapped.first, range.batchStartSample == 0, range.source.sampleCount == Int64(data.count / 2) {
                zero = OriginalZeroAudioCoverage(track: source, samples: range.source, originalFormat: format)
            }
            let clock = privacyPackets.isEmpty ? nil : AudioPrivacyInstant.bootID.map { AudioPrivacySampleMap(boot: $0, packets: privacyPackets) }
            let batch = AudioBatch(audioData: data, source: source, startTimestamp: start, endTimestamp: end ?? start,
                duration: duration, sampleRate: rate, channels: channels, sourceRanges: mapped,
                sourceMappingIncomplete: invalidThrough > 0 || omittedThrough > 0 || mapped.count != ranges.count,
                originalZeroCoverage: zero, privacySampleMap: collectPrivacyClock ? clock : nil, recoverySampleMap: clock)

            let (bytesPerSecond, overflow) = rate.multipliedReportingOverflow(by: channels)
            let (overlapBytes, overlapOverflow) = bytesPerSecond.multipliedReportingOverflow(by: 10) // five seconds of Int16 PCM
            guard !overflow, !overlapOverflow, overlapBytes > 0, data.count > overlapBytes else {
                self = Track()
                return batch
            }
            let first = data.count - overlapBytes
            // Retain positions, including unknown gaps. Never compact a missing packet into apparent coverage.
            privacyPackets = privacyPackets.compactMap { p in
                let lower = max(Int64(first / 2), p.frame), upper = min(Int64(data.count / 2), p.frame + p.count)
                guard lower < upper else { return nil }
                let advance = UInt64(lower - p.frame) * 62_500
                guard p.nanos <= UInt64.max - advance else { return nil }
                return .init(frame: lower - Int64(first / 2), count: upper - lower, nanos: p.nanos + advance, uncertainty: p.uncertainty)
            }
            ranges = AudioBufferManager.retainedRanges(ranges, from: first, through: data.count)
            unverifiedZeroThrough = max(0, unverifiedZeroThrough - first)
            invalidThrough = max(0, invalidThrough - first)
            omittedThrough = max(0, omittedThrough - first)
            data = Data(data.suffix(overlapBytes))
            self.start = end?.addingTimeInterval(-5)
            duration = 5
            dirty = false
            return batch
        }

        private mutating func appendRange(_ range: SourceByteRange) {
            if let previous = ranges.last,
               previous.source.recordingGeneration == range.source.recordingGeneration,
               previous.source.continuityID == range.source.continuityID,
               previous.source.sampleRate == range.source.sampleRate,
               previous.source.approximateOrigin == range.source.approximateOrigin,
               previous.source.startSample + previous.source.sampleCount == range.source.startSample,
               previous.endByte == range.startByte {
                let merged = LiveAudioSampleIdentity(recordingGeneration: previous.source.recordingGeneration,
                    continuityID: previous.source.continuityID, startSample: previous.source.startSample,
                    sampleCount: previous.source.sampleCount + range.source.sampleCount,
                    sampleRate: previous.source.sampleRate, approximateOrigin: previous.source.approximateOrigin)
                if merged.isValid {
                    ranges[ranges.count - 1] = SourceByteRange(source: merged, startByte: previous.startByte)
                    return
                }
            }
            if ranges.count == AudioBufferManager.maximumSourceRanges {
                let omitted = ranges.removeFirst()
                omittedThrough = max(omittedThrough, omitted.endByte)
            }
            ranges.append(range)
        }

    }

    private static func retainedRanges(_ ranges: [SourceByteRange], from first: Int,
                                       through end: Int) -> [SourceByteRange] {
        ranges.compactMap { range in
            let start = max(first, range.startByte)
            let stop = min(end, range.endByte)
            guard start < stop, (start - range.startByte) % 2 == 0, (stop - start) % 2 == 0 else { return nil }
            let source = LiveAudioSampleIdentity(recordingGeneration: range.source.recordingGeneration,
                continuityID: range.source.continuityID,
                startSample: range.source.startSample + Int64((start - range.startByte) / 2),
                sampleCount: Int64((stop - start) / 2), sampleRate: range.source.sampleRate,
                approximateOrigin: range.source.approximateOrigin)
            return SourceByteRange(source: source, startByte: start - first)
        }
    }
}
