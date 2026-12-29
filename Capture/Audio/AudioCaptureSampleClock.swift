import AVFoundation
import CoreMedia
import Foundation
import Shared

/// Validated native sample interval, independent of callback queue delivery time.
struct AudioNativePacketTiming {
    let presentation: CMTime
    let end: CMTime
    let frameCount: Int
    let sampleRate: Double
    let format: CMFormatDescription

    init(_ sampleBuffer: CMSampleBuffer) throws {
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard CMSampleBufferDataIsReady(sampleBuffer), count > 0,
              presentation.isNumeric, presentation.timescale > 0,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              CMFormatDescriptionGetMediaType(format) == kCMMediaType_Audio,
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              description.mSampleRate.isFinite, description.mSampleRate > 0,
              description.mSampleRate <= 384_000,
              Double(count) <= description.mSampleRate * 60 else {
            throw AudioCaptureError.formatConversionFailed
        }
        self.frameCount = count
        self.presentation = presentation
        self.sampleRate = description.mSampleRate
        self.format = format
        self.end = CMTimeAdd(presentation,
            CMTime(seconds: Double(count) / description.mSampleRate, preferredTimescale: 1_000_000_000))
        guard end.isNumeric, CMTimeGetSeconds(presentation).isFinite, CMTimeGetSeconds(end).isFinite else {
            throw AudioCaptureError.formatConversionFailed
        }
    }
}

/// Two continuous-clock reads bracket the CoreMedia host-clock observation.
/// System uptime and continuous time have different origins after system sleep.
struct AudioHostObservation {
    let callback: UInt64
    let continuousBefore: UInt64
    let continuousAfter: UInt64
    let hostNow: UInt64?
    let presentationOnHost: UInt64?
    let sourceRateRelativeToHost: Double

    static func sample(_ buffer: CMSampleBuffer, clock: CMClock?, callback: UInt64) -> Self {
        let before = AudioCaptureClock.nowNanos()
        let host = CMClockGetHostTimeClock()
        let sampleTime = clock.map {
            CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(buffer), from: $0, to: host)
        }
        let rate = clock.map { CMSyncGetRelativeRate($0, relativeTo: host) } ?? 0
        let now = CMClockGetTime(host)
        let after = AudioCaptureClock.nowNanos()
        return Self(callback: callback, continuousBefore: before, continuousAfter: after,
                    hostNow: nanos(now), presentationOnHost: sampleTime.flatMap(nanos),
                    sourceRateRelativeToHost: rate)
    }

    private static func nanos(_ time: CMTime) -> UInt64? {
        guard time.isNumeric, time.epoch == 0 else { return nil }
        let scaled = CMTimeConvertScale(time, timescale: 1_000_000_000, method: .roundHalfAwayFromZero)
        guard scaled.isNumeric, scaled.value >= 0 else { return nil }
        return UInt64(scaled.value)
    }

    var midpoint: UInt64 { continuousBefore + (continuousAfter - continuousBefore) / 2 }
    var skew: Int64? {
        guard continuousBefore <= continuousAfter, let hostNow,
              let mid = Int64(exactly: midpoint), let host = Int64(exactly: hostNow) else { return nil }
        return mid - host
    }
    var uncertainty: UInt64 { (continuousAfter - continuousBefore) / 2 + 1 }
    var sampleNanos: UInt64? {
        guard let skew, let presentationOnHost, let timestamp = Int64(exactly: presentationOnHost),
              sourceRateRelativeToHost.isFinite, sourceRateRelativeToHost > 0 else { return nil }
        let sum = timestamp.addingReportingOverflow(skew)
        guard !sum.overflow else { return nil }
        return UInt64(exactly: sum.partialValue)
    }
}

/// Each callback owns the source PTS and its mapping. Converter delay is charged
/// to the first emitted frame in that source interval, including the final drain.
struct AudioCaptureSampleClock {
    private var nativeOrigin: CMTime?
    private var expectedNativeStart: CMTime?
    private var latest: (packet: AudioNativePacketTiming, host: AudioHostObservation?)?
    private var boundary: AudioCaptureBoundary?
    private var missingBefore: Int64?
    private(set) var wallOrigin: Date?
    private(set) var emittedFrames: Int64 = 0
    private(set) var continuityID: UUID?

    func discontinuity(_ packet: AudioNativePacketTiming, host: AudioHostObservation?) -> AudioCaptureBoundary? {
        guard let latest, let expectedNativeStart else { return boundary ?? .started }
        if let now = host, let was = latest.host, let currentSkew = now.skew, let oldSkew = was.skew {
            // Scheduling jitter widens the paired reading instead of looking like sleep.
            if abs(Double(currentSkew) - Double(oldSkew)) > 1_000_000 + Double(now.uncertainty) + Double(was.uncertainty) {
                return .sleepWake
            }
        }
        guard CMFormatDescriptionEqual(latest.packet.format, otherFormatDescription: packet.format) else { return .formatChanged }
        guard packet.presentation.epoch == expectedNativeStart.epoch else { return .clockReset }
        let delta = CMTimeGetSeconds(CMTimeSubtract(packet.presentation, expectedNativeStart))
        guard delta.isFinite, delta > -0.5 / packet.sampleRate else { return .clockReset }
        return delta < 0.5 / packet.sampleRate ? nil : .nativeGap
    }

    mutating func begin(_ packet: AudioNativePacketTiming, receivedAt: Date,
                        host: AudioHostObservation?, reason: AudioCaptureBoundary) {
        let origin: Date
        if let host, let sample = host.sampleNanos {
            origin = receivedAt.addingTimeInterval((Double(sample) - Double(host.callback)) / 1_000_000_000)
        } else if let nativeOrigin, let expectedNativeStart, let wallOrigin,
                  reason != .sleepWake, packet.presentation.epoch == nativeOrigin.epoch,
                  CMTimeCompare(packet.presentation, expectedNativeStart) >= 0 {
            origin = wallOrigin.addingTimeInterval(CMTimeGetSeconds(CMTimeSubtract(packet.presentation, nativeOrigin)))
        } else {
            origin = receivedAt
        }
        missingBefore = nil
        if reason == .nativeGap, let expectedNativeStart {
            let missing = CMTimeGetSeconds(CMTimeSubtract(packet.presentation, expectedNativeStart)) * packet.sampleRate
            if missing.isFinite, missing > 0 { missingBefore = Int64(exactly: missing.rounded()) }
        }
        nativeOrigin = packet.presentation
        self.expectedNativeStart = packet.presentation
        wallOrigin = origin
        emittedFrames = 0
        continuityID = UUID()
        boundary = reason
    }

    mutating func consumed(_ packet: AudioNativePacketTiming, host: AudioHostObservation?) {
        expectedNativeStart = packet.end
        latest = (packet, host)
    }

    mutating func output(_ count: Int, generation: UUID) -> (Date, LiveAudioSampleIdentity, AudioCaptureClockAnchor?)? {
        guard count > 0, let wallOrigin, let nativeOrigin, let continuityID, let latest else { return nil }
        let start = emittedFrames
        let seconds = Double(start) / 16_000
        let timestamp = wallOrigin.addingTimeInterval(seconds)
        let identity = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuityID,
            startSample: start, sampleCount: Int64(count), sampleRate: 16_000, approximateOrigin: wallOrigin)
        let packet = latest.packet
        let anchor = latest.host.map { host -> AudioCaptureClockAnchor in
            let nativeSeconds = CMTimeGetSeconds(CMTimeSubtract(packet.presentation, nativeOrigin))
            let delta = (seconds - nativeSeconds) / host.sourceRateRelativeToHost
            let sample = host.sampleNanos.flatMap { value -> UInt64? in
                guard delta.isFinite, let offset = Int64(exactly: (delta * 1_000_000_000).rounded()),
                      let original = Int64(exactly: value) else { return nil }
                let mapped = original.addingReportingOverflow(offset)
                return mapped.overflow ? nil : UInt64(exactly: mapped.partialValue)
            }
            // Include half a source PTS tick plus one output sample for resampling alignment.
            let error = host.uncertainty + UInt64(ceil(500_000_000 / Double(packet.presentation.timescale))) + 62_500
            return AudioCaptureClockAnchor(sampleContinuousNanos: sample, callbackContinuousNanos: host.callback,
                uncertaintyNanos: sample == nil ? nil : error, nativePresentationValue: packet.presentation.value,
                nativePresentationTimescale: packet.presentation.timescale, nativeSampleRate: packet.sampleRate,
                nativeFrameCount: packet.frameCount, boundary: boundary, missingNativeFramesBefore: missingBefore)
        }
        emittedFrames += Int64(count)
        boundary = nil
        missingBefore = nil
        return (timestamp, identity, anchor)
    }

    mutating func reset(after reason: AudioCaptureBoundary = .started) {
        self = AudioCaptureSampleClock()
        boundary = reason
    }
}

/// Called on each delegate's existing serial sample boundary. No asynchronous
/// work, device enumeration or extra audio copies are introduced on the tap.
final class ClockedAudioPacketConverter {
    private let source: AudioSource
    private let generation: UUID
    private let continuation: AsyncStream<CapturedAudio>.Continuation
    private let converter: AudioFormatConverter
    private var clock = AudioCaptureSampleClock()
    private let losses: AudioCaptureLossLog?
    var publicationFence: NativeMutationFence?
    private let microphoneRouteAdmission: NativeMutationFence?
    private var reportedFailure = false
    private var nativeFrames: Int64 = 0
    private var zeroRunStart: Int64?
    private var zeroFormat: OriginalZeroPCMFormat?

    private func resetZeroCoverage() {
        nativeFrames = 0; zeroRunStart = nil; zeroFormat = nil
    }

    private func zeroCoverage(_ samples: LiveAudioSampleIdentity, anchor: AudioCaptureClockAnchor?) -> OriginalZeroPCMFormat? {
        guard let first = zeroRunStart, let format = zeroFormat, let anchor,
              anchor.sampleContinuousNanos != nil, anchor.missingNativeFramesBefore == nil,
              anchor.boundary == nil || anchor.boundary == .started else { return nil }
        let rate = CMTimeScale(format.sampleRate)
        let firstOutput = CMTime(value: samples.startSample, timescale: CMTimeScale(samples.sampleRate))
        let lastOutput = CMTime(value: samples.startSample + samples.sampleCount, timescale: CMTimeScale(samples.sampleRate))
        guard CMTimeCompare(CMTime(value: first, timescale: rate), firstOutput) <= 0,
              CMTimeCompare(CMTime(value: nativeFrames, timescale: rate), lastOutput) >= 0 else { return nil }
        return format
    }

    init(source: AudioSource, generation: UUID = UUID(), converter: AudioFormatConverter,
         continuation: AsyncStream<CapturedAudio>.Continuation, losses: AudioCaptureLossLog? = nil,
         microphoneRouteAdmission: NativeMutationFence? = nil) {
        self.losses = losses
        self.microphoneRouteAdmission = microphoneRouteAdmission
        self.source = source
        self.generation = generation
        self.converter = converter
        self.continuation = continuation
    }

    func receive(_ buffer: CMSampleBuffer, receivedAt: Date, host: AudioHostObservation?) {
        let packet: AudioNativePacketTiming
        do { packet = try AudioNativePacketTiming(buffer) } catch {
            finish()
            failed()
            return
        }
        do {
            if let reason = clock.discontinuity(packet, host: host) {
                emit(try converter.finish())
                resetZeroCoverage()
                clock.begin(packet, receivedAt: receivedAt, host: host, reason: reason)
            }
            let converted = try converter.convertedPacket(buffer)
            if let format = converted.zeroFormat {
                if zeroFormat != format { zeroRunStart = nativeFrames }
                zeroFormat = format
            } else { zeroFormat = nil; zeroRunStart = nil }
            let end = nativeFrames.addingReportingOverflow(Int64(packet.frameCount))
            guard !end.overflow else { throw AudioCaptureError.formatConversionFailed }
            nativeFrames = end.partialValue
            clock.consumed(packet, host: host)
            emit(converted.pcm)
            reportedFailure = false
        } catch {
            failed()
        }
    }

    func finish() {
        do { emit(try converter.finish()) } catch { failed() }
    }

    func discard(after reason: AudioCaptureBoundary = .policyChanged) {
        converter.reset()
        resetZeroCoverage()
        clock.reset(after: reason)
    }

    private func failed() {
        converter.reset()
        resetZeroCoverage()
        clock.reset(after: .invalidPacket)
        if !reportedFailure {
            Log.warning("[AudioCapture] Invalid native \(source.rawValue) packet; ended sample continuity", category: .capture)
            reportedFailure = true
        }
    }

    private func emit(_ data: Data) {
        let frames = data.count / MemoryLayout<Int16>.size
        guard let (date, identity, anchor) = clock.output(frames, generation: generation) else { return }
        let packet = CapturedAudio(timestamp: date, audioData: data,
            duration: Double(frames) / 16_000, source: source, sampleIdentity: identity,
            voiceMarkerPlaybackAdmission: source == .microphone ? RetracePlaybackGate.shared.admission : nil,
            clockAnchor: anchor, systemAudioAdmission: source == .system ? publicationFence : nil,
            microphoneRouteAdmission: microphoneRouteAdmission,
            originalZeroFormat: zeroCoverage(identity, anchor: anchor))
        let result: AsyncStream<CapturedAudio>.Continuation.YieldResult?
        if let publicationFence {
            result = try? publicationFence.withAdmission { continuation.yield(packet) }
        } else {
            result = continuation.yield(packet)
        }
        if let result { losses?.record(result) }
    }
}

/// Bounded, content-free record of the *evicted* packet, including when the last
/// item is dropped shortly before shutdown and no subsequent gap can be inferred.
final class AudioCaptureLossLog: @unchecked Sendable {
    private let lock = NSLock()
    private let stage: AudioCaptureLossStage
    private var droppedPackets = 0
    private var recent: [AudioCaptureDroppedRange] = []

    init(stage: AudioCaptureLossStage) { self.stage = stage }

    func record(_ result: AsyncStream<CapturedAudio>.Continuation.YieldResult) {
        guard case .dropped(let evicted) = result else { return }
        let entry = AudioCaptureDroppedRange(stage: stage, source: evicted.source,
            observedContinuousNanos: AudioCaptureClock.nowNanos(), evictedSamples: evicted.sampleIdentity)
        lock.lock()
        droppedPackets += 1
        if recent.count == 32 { recent.removeFirst() }
        recent.append(entry)
        lock.unlock()
    }

    func snapshot() -> (droppedPackets: Int, recent: [AudioCaptureDroppedRange]) {
        lock.lock()
        defer { lock.unlock() }
        return (droppedPackets, recent)
    }

    func reset() {
        lock.lock()
        droppedPackets = 0
        recent.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}
