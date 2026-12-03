import Darwin
import Foundation

/// All Live latency stamps use the same clock, including time spent asleep.
public enum AudioCaptureClock {
    private static let timebase: mach_timebase_info_data_t = {
        var value = mach_timebase_info_data_t()
        mach_timebase_info(&value)
        return value
    }()

    public static func nowNanos() -> UInt64 {
        let product = mach_continuous_time().multipliedFullWidth(by: UInt64(timebase.numer))
        return UInt64(timebase.denom).dividingFullWidth(product).quotient
    }
}

public enum AudioCaptureBoundary: String, Codable, Sendable {
    case started, nativeGap, formatChanged, clockReset, sleepWake, invalidPacket, policyChanged, routeChanged
}

/// Content-free observation from the native packet that released these converted
/// samples. sampleContinuousNanos refers to the first *converted* sample. It
/// remains absent when the native source clock cannot be mapped to host time.
public struct AudioCaptureClockAnchor: Equatable, Sendable {
    public let sampleContinuousNanos: UInt64?
    public let callbackContinuousNanos: UInt64
    public let uncertaintyNanos: UInt64?
    public let nativePresentationValue: Int64
    public let nativePresentationTimescale: Int32
    public let nativeSampleRate: Double
    public let nativeFrameCount: Int
    public let boundary: AudioCaptureBoundary?
    public let missingNativeFramesBefore: Int64?

    public init(sampleContinuousNanos: UInt64?, callbackContinuousNanos: UInt64,
                uncertaintyNanos: UInt64?, nativePresentationValue: Int64,
                nativePresentationTimescale: Int32, nativeSampleRate: Double, nativeFrameCount: Int,
                boundary: AudioCaptureBoundary? = nil, missingNativeFramesBefore: Int64? = nil) {
        self.sampleContinuousNanos = sampleContinuousNanos
        self.callbackContinuousNanos = callbackContinuousNanos
        self.uncertaintyNanos = uncertaintyNanos
        self.nativePresentationValue = nativePresentationValue
        self.nativePresentationTimescale = nativePresentationTimescale
        self.nativeSampleRate = nativeSampleRate
        self.nativeFrameCount = nativeFrameCount
        self.boundary = boundary
        self.missingNativeFramesBefore = missingNativeFramesBefore
    }

    /// Slice a packet for preview while retaining its native input observation.
    public func advanced(byFrames frames: Int64, sampleRate: Int) -> Self? {
        guard frames >= 0, frames <= Int64.max / 1_000_000_000, sampleRate > 0 else { return nil }
        guard frames != 0 else { return self }
        let offset = UInt64(frames * 1_000_000_000 / Int64(sampleRate))
        let advanced = sampleContinuousNanos?.addingReportingOverflow(offset)
        guard advanced?.overflow != true else { return nil }
        return Self(sampleContinuousNanos: advanced?.partialValue, callbackContinuousNanos: callbackContinuousNanos,
                    uncertaintyNanos: uncertaintyNanos, nativePresentationValue: nativePresentationValue,
                    nativePresentationTimescale: nativePresentationTimescale, nativeSampleRate: nativeSampleRate,
                    nativeFrameCount: nativeFrameCount)
    }
}

public enum AudioCaptureLossStage: String, Sendable {
    case sourceQueue, combinedQueue, recognitionQueue
}

public struct AudioCaptureDroppedRange: Sendable {
    public let stage: AudioCaptureLossStage
    public let source: AudioSource
    public let observedContinuousNanos: UInt64
    public let evictedSamples: LiveAudioSampleIdentity?

    public init(stage: AudioCaptureLossStage, source: AudioSource,
                observedContinuousNanos: UInt64, evictedSamples: LiveAudioSampleIdentity?) {
        self.stage = stage
        self.source = source
        self.observedContinuousNanos = observedContinuousNanos
        self.evictedSamples = evictedSamples
    }
}
