import Accelerate
import Foundation

/// PCM16 from saved recordings and the native preview tap share one scale.
/// An odd byte at the end is not a sample. Data slices need not be aligned.
enum SpeechPCM16 {
    static func withSamples<R>(_ pcm: Data, _ body: (UnsafeBufferPointer<Int16>) -> R) -> R {
        let count = pcm.count / MemoryLayout<Int16>.stride
        guard count > 0 else { return body(.init(start: nil, count: 0)) }
        return pcm.withUnsafeBytes { bytes in
            let complete = UnsafeRawBufferPointer(rebasing: bytes.prefix(count * MemoryLayout<Int16>.stride))
            if Int(bitPattern: complete.baseAddress) % MemoryLayout<Int16>.alignment == 0 {
                return body(complete.bindMemory(to: Int16.self))
            }
            return withUnsafeTemporaryAllocation(of: Int16.self, capacity: count) { aligned in
                UnsafeMutableRawBufferPointer(aligned).copyMemory(from: complete)
                return body(UnsafeBufferPointer(aligned))
            }
        }
    }

    static func normalisedFloats(_ pcm: Data) -> [Float] {
        withSamples(pcm) { samples in
            guard let source = samples.baseAddress, !samples.isEmpty else { return [] }
            return Array(unsafeUninitializedCapacity: samples.count) { buffer, written in
                let destination = buffer.baseAddress!
                let count = vDSP_Length(samples.count)
                var scale: Float = 1.0 / 32768.0
                vDSP_vflt16(source, 1, destination, 1, count)
                vDSP_vsmul(destination, 1, &scale, destination, 1, count)
                written = samples.count
            }
        }
    }
}

/// Cheap scheduling hint, never a permission to skip or discard a recording.
/// Even a brief active window makes a quiet batch uncertain rather than silent.
public struct AudioSpeechActivityPolicy: Sendable {
    public struct Evaluation: Sendable {
        public let shouldTranscribe: Bool
        public let isProbablySilence: Bool
        public let fullBatchRMS: Double
        public let activeWindowRMS: Double
        public let activeDuration: TimeInterval

        /// Room-noise level: above the silence floors but well below speech.
        public var isBackgroundNoiseLevel: Bool {
            fullBatchRMS < AudioSpeechActivityPolicy.noiseLevelFullBatchRMSCeiling
                && activeWindowRMS < AudioSpeechActivityPolicy.noiseLevelActiveWindowRMSCeiling
        }
    }

    private static let fullBatchRMSFloor = 0.003
    private static let activeWindowRMSFloor = 0.004
    private static let activeWindowDuration: TimeInterval = 0.25
    // Below both ceilings a blank needs another signal to warrant a retry.
    // Measured (same 0.25 s RMS): blank rows full p50 0.0039/p90 0.0072, max window p50 0.0066/p90 0.0158;
    // transcribed rows full p25 0.0081/p50 0.0142, max window p25 0.0188/p50 0.0359. 75% of blanks, 15% of spoken fall under both.
    static let noiseLevelFullBatchRMSCeiling = 0.006
    static let noiseLevelActiveWindowRMSCeiling = 0.012

    public static func evaluate(_ audioData: Data, sampleRate: Int, channels: Int) -> Evaluation {
        let active = activeWindowStats(audioData, sampleRate: sampleRate, channels: channels)
        let fullBatchRMS = active.fullRMS
        let isProbablySilence = fullBatchRMS < fullBatchRMSFloor && active.maxRMS < activeWindowRMSFloor
        let shouldTranscribe = audioData.count >= MemoryLayout<Int16>.size

        return Evaluation(
            shouldTranscribe: shouldTranscribe,
            isProbablySilence: isProbablySilence,
            fullBatchRMS: fullBatchRMS,
            activeWindowRMS: active.maxRMS,
            activeDuration: active.duration
        )
    }

    private static func activeWindowStats(
        _ audioData: Data,
        sampleRate: Int,
        channels: Int
    ) -> (maxRMS: Double, duration: TimeInterval, fullRMS: Double) {
        let safeSampleRate = max(sampleRate, 1)
        let safeChannels = max(channels, 1)
        let samplesPerWindow = max(Int(activeWindowDuration * Double(safeSampleRate * safeChannels)), 1)
        let int16Count = audioData.count / MemoryLayout<Int16>.size
        guard int16Count > 0 else { return (0, 0, 0) }
        var maxRMS = 0.0
        var activeSamples = 0
        var sumSquares = 0.0
        // One scan, no per-window Data allocation. Include the partial tail so
        // a brief word at a batch boundary keeps its scheduling priority.
        SpeechPCM16.withSamples(audioData) { samples in
            guard let source = samples.baseAddress else { return }
            let capacity = min(4096, samplesPerWindow, samples.count)
            withUnsafeTemporaryAllocation(of: Double.self, capacity: capacity) { scratch in
                let vector = scratch.baseAddress!
                var offset = 0
                while offset < int16Count {
                    let count = min(samplesPerWindow, int16Count - offset)
                    let end = offset + count
                    var windowSquares = 0.0
                    // Integer squares and their sum in each tile are exact in
                    // Double. Rescale by 2^30 once, before applying RMS floors.
                    while offset < end {
                        let length = min(capacity, end - offset)
                        vDSP_vflt16D(source + offset, 1, vector, 1, vDSP_Length(length))
                        var sum = 0.0
                        vDSP_svesqD(vector, 1, &sum, vDSP_Length(length))
                        windowSquares += sum
                        offset += length
                    }
                    windowSquares /= 1_073_741_824.0
                    let rms = (windowSquares / Double(count)).squareRoot()
                    maxRMS = max(maxRMS, rms)
                    if rms >= activeWindowRMSFloor { activeSamples += count }
                    sumSquares += windowSquares
                }
            }
        }
        return (maxRMS, Double(activeSamples) / Double(safeSampleRate) / Double(safeChannels),
                (sumSquares / Double(int16Count)).squareRoot())
    }
}

extension AudioSpeechActivityPolicy {
    /// A positive hint can raise saved work in the queue. It never changes
    /// the RMS assessment or suppresses a recording or a Live preview.
    static func shouldPrioritiseSavedSpeech(_ data: Data, sampleRate: Int, channels: Int) -> Bool {
        let activity = evaluate(data, sampleRate: sampleRate, channels: channels)
        return !activity.isProbablySilence ||
            hasQuietVoicePattern(data, sampleRate: sampleRate, channels: channels, activity: activity)
    }

    /// Use only the original, contiguous block currently under consideration.
    /// This can admit a quiet preview or a single check after a blank reading.
    package static func hasQuietVoicePattern(_ data: Data, sampleRate: Int, channels: Int, activity: Evaluation) -> Bool {
        // The buffer keeps the packet that crosses 15 seconds. Allow up to
        // one extra second, keeping the pitch analysis bounded for long imports.
        guard sampleRate == 16_000, channels == 1, data.count.isMultiple(of: 2),
              (12_800...512_000).contains(data.count), activity.activeWindowRMS >= 0.0004 else { return false }
        return SpeechPCM16.withSamples(data) { samples in
            // A syllable can straddle the 40 ms analysis grid. A second
            // alignment uses the same samples and thresholds, without
            // retaining audio or stitching across blocks or consent changes.
            return hasVoicedBursts(samples) ||
                hasVoicedBursts(UnsafeBufferPointer(rebasing: samples.dropFirst(320)))
        }
    }

    /// Look for two short, internally stable voiced sounds with a dip between
    /// them and a modest change in pitch. An isolated click, periodic hum or
    /// repeated steady note should not interrupt another transcription.
    private static func hasVoicedBursts(_ samples: UnsafeBufferPointer<Int16>) -> Bool {
        // Non-overlapping 40 ms frames. Average each group of four for the
        // pitch check only, giving 160 samples per frame at 4 kHz.
        var signal = [Double](repeating: 0, count: 160)
        var power = [Double](repeating: 0, count: samples.count / 640)
        var earlier: [(frame: Int, power: Double, lag: Int)] = []
        var previousLag = 0
        for frame in power.indices {
            var mean = 0.0
            for j in signal.indices {
                let k = frame * 640 + j * 4
                let sum = Int(samples[k]) + Int(samples[k + 1]) + Int(samples[k + 2]) + Int(samples[k + 3])
                signal[j] = Double(sum) / 4
                mean += signal[j]
            }
            mean /= Double(signal.count)
            var energy = 0.0
            for j in signal.indices {
                signal[j] -= mean
                energy += signal[j] * signal[j]
            }
            power[frame] = energy
            let lag = pitchLag(signal, energy: energy)
            defer { previousLag = lag }
            guard lag > 0, previousLag > 0, abs(lag - previousLag) * 4 <= lag else { continue }
            let pitch = min(lag, previousLag)
            let level = min(energy, power[frame - 1])
            for old in earlier.reversed() {
                // Compare pairs 200 ms to 1.2 seconds apart.
                if frame - old.frame > 30 { break }
                let change = abs(old.lag - pitch)
                guard frame - old.frame >= 5, change >= 2, change * 2 <= min(old.lag, pitch) else { continue }
                let gap = power[(old.frame + 1)..<(frame - 1)]
                if gap.contains(where: { $0 * 3 < min(level, old.power) }) { return true }
            }
            earlier.append((frame, level, pitch))
        }
        return false
    }

    /// A local peak of the normalised autocorrelation at about 80–333 Hz.
    /// Require a preceding trough so a slowly varying sound cannot match
    /// merely by being correlated at the edge of the pitch range.
    private static func pitchLag(_ signal: [Double], energy: Double) -> Int {
        // Minimum RMS of 40 signed 16-bit units, about -58 dBFS.
        guard energy > Double(signal.count) * 40 * 40 else { return 0 }
        var left = energy, right = energy
        var previous = 1.0
        var preceding = 1.0
        var peak = 0.0
        var sawTrough = false
        var rising = false
        var threshold = 0.62
        var best = 0
        for lag in 1...51 {
            left -= signal[signal.count - lag] * signal[signal.count - lag]
            right -= signal[lag - 1] * signal[lag - 1]
            var correlation = 0.0
            for j in lag..<signal.count { correlation += signal[j] * signal[j - lag] }
            let score = 2 * correlation / (left + right)
            if score < 0.1 { sawTrough = true }
            if sawTrough, lag > 12, rising, score < previous, previous > threshold {
                best = lag - 1
                // Interpolate between lags so pure tones can be recognised
                // even when their period is not an integer sample count.
                let difference = preceding - score
                peak = previous + difference * difference / (8 * (2 * previous - preceding - score))
                // Prefer the first strong peak over a near-identical harmonic.
                threshold = previous + 0.05
            }
            rising = score > previous
            preceding = previous
            previous = score
        }
        // A near-perfect repeated waveform is consistent with a chime.
        return peak > 0.995 ? 0 : best
    }
}
