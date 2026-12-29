import Accelerate
import Foundation
import Shared

/// Used by the single audio bridge for its recognition copies. The retained
/// reference comes only from the admitted Mac track, never from the microphone.
struct RecognitionEchoFilter {
    private static let sampleRate = 16_000
    private static let nanosPerFrame: Int64 = 62_500
    private static let maximumDelay = 4_800       // 300 ms
    private static let maximumPacket = 4_096
    private static let coarseStride = 4

    private struct Alignment {
        let delay: Int
        let gain: Float
        let confirmedFrames: Int
        let buffers: Int
        let observed: UInt64
    }

    private var reference: [Float] = []
    private var referenceFence: NativeMutationFence?
    private var lastReference: LiveAudioSampleIdentity?
    private var referenceTime: UInt64 = 0
    private var lastMicrophone: LiveAudioSampleIdentity?
    private var alignment: Alignment?
    private var lastSearch: UInt64?

    mutating func reset() { self = Self() }

    /// Always preserve packet length and source lineage. Ambiguous attribution
    /// returns the original PCM, including when a local whisper accompanies output.
    mutating func recognitionPacket(_ audio: CapturedAudio) -> CapturedAudio {
        guard audio.source == .microphone || audio.source == .system else { return audio }
        guard let (identity, time) = Self.location(audio) else {
            if audio.source == .system { reset() }
            else { lastMicrophone = nil; alignment = nil; lastSearch = nil }
            return audio
        }
        if audio.source == .system {
            retainOutput(audio, identity: identity, time: time)
            return audio
        }

        if let previous = lastMicrophone,
           !Self.contiguous(previous, identity) || audio.clockAnchor?.boundary != nil {
            // The relationship between output and a new microphone route is unknown.
            reset()
        }
        lastMicrophone = identity
        guard let fence = referenceFence, let lastReference, !reference.isEmpty,
              (try? fence.withAdmission { true }) == true else {
            if referenceFence != nil { reset() }
            return audio
        }
        // Map both sources on every packet. Independent device clocks can
        // drift over hours; source sample counts cannot be subtracted directly.
        let apart = time >= referenceTime ? time - referenceTime : referenceTime - time
        guard apart < 1_000_000_000 else { reset(); return audio }
        let displacement = Int((Double(apart) / Double(Self.nanosPerFrame)).rounded())
        let zeroDelay = reference.count - Int(lastReference.sampleCount) + (time >= referenceTime ? displacement : -displacement)
        let frames = Int(identity.sampleCount)
        let lo = max(0, zeroDelay - Self.maximumDelay)
        let hi = min(zeroDelay, reference.count - frames)
        guard lo <= hi, frames >= 64 else { return audio }

        let mic = Self.samples(audio.audioData)
        let power = mic.withUnsafeBufferPointer { Self.power($0.baseAddress!, frames) }
        guard power >= Float(frames) * 32 * 32 else { return audio }

        // Follow previously proven acoustic delay with a narrow fine search.
        // Reacquisition across 300 ms is bounded to ten searches per second.
        var match: (index: Int, gain: Float)?
        if let previous = alignment, time >= previous.observed, time - previous.observed < 350_000_000 {
            let centre = zeroDelay - previous.delay
            match = fineMatch(mic, power: power, lo: max(lo, centre - 8), hi: min(hi, centre + 8))
        } else {
            alignment = nil
        }
        if match == nil, frames >= 128,
           lastSearch.map({ time < $0 || time - $0 >= 100_000_000 }) ?? true {
            lastSearch = time
            if let centre = coarseMatch(mic, lo: lo, hi: hi) {
                match = fineMatch(mic, power: power, lo: max(lo, centre - Self.coarseStride),
                                  hi: min(hi, centre + Self.coarseStride))
            }
        }
        guard let match else { return audio }
        let delay = zeroDelay - match.index
        let previous = alignment
        let agrees = previous.map {
            time >= $0.observed && time - $0.observed < 100_000_000 &&
                abs($0.delay - delay) <= 16 && $0.gain * match.gain > 0 &&
                abs(match.gain - $0.gain) <= abs($0.gain) * 0.25
        } ?? false
        let framesMatched = min(16_000, frames + (agrees ? previous?.confirmedFrames ?? 0 : 0))
        let matches = min(2, 1 + (agrees ? previous?.buffers ?? 0 : 0))
        alignment = Alignment(delay: delay, gain: match.gain, confirmedFrames: framesMatched,
                              buffers: matches, observed: time)
        guard matches >= 2, framesMatched >= 320 else { return audio }

        // Recheck revocation at publication. A matched microphone interval
        // also vetoes marker recognition even if a recogniser hallucinates on silence.
        return (try? fence.withAdmission {
            CapturedAudio(id: audio.id, timestamp: audio.timestamp,
                audioData: Data(count: audio.audioData.count), duration: audio.duration, source: audio.source,
                sampleRate: audio.sampleRate, channels: audio.channels, sampleIdentity: audio.sampleIdentity,
                voiceMarkerPlaybackAdmission: audio.voiceMarkerPlaybackAdmission,
                clockAnchor: audio.clockAnchor, microphoneRouteAdmission: audio.microphoneRouteAdmission,
                confirmedPlaybackEcho: true)
        }) ?? audio
    }

    private mutating func retainOutput(_ audio: CapturedAudio, identity: LiveAudioSampleIdentity, time: UInt64) {
        guard let fence = audio.systemAudioAdmission, (try? fence.withAdmission { true }) == true else {
            reset()
            return
        }
        if referenceFence !== fence || audio.clockAnchor?.boundary != nil ||
            lastReference.map({ !Self.contiguous($0, identity) || time <= referenceTime }) == true {
            reset()
        }
        referenceFence = fence
        lastReference = identity
        referenceTime = time
        reference.append(contentsOf: Self.samples(audio.audioData))
        // Trim in blocks instead of shifting a buffer on every capture callback.
        if reference.count > 16_384 { reference.removeFirst(reference.count - 12_288) }
    }

    private static func location(_ audio: CapturedAudio) -> (LiveAudioSampleIdentity, UInt64)? {
        guard audio.sampleRate == sampleRate, audio.channels == 1,
              let identity = audio.sampleIdentity, identity.isValid, identity.sampleCount <= maximumPacket,
              audio.audioData.count == Int(identity.sampleCount) * 2,
              let anchor = audio.clockAnchor, let time = anchor.sampleContinuousNanos,
              let uncertainty = anchor.uncertaintyNanos, uncertainty <= 2_000_000 else { return nil }
        return (identity, time)
    }

    private static func contiguous(_ before: LiveAudioSampleIdentity, _ after: LiveAudioSampleIdentity) -> Bool {
        before.recordingGeneration == after.recordingGeneration && before.continuityID == after.continuityID &&
            before.startSample + before.sampleCount == after.startSample
    }

    private static func samples(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { bytes in
            (0..<(bytes.count / 2)).map { i in
                Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)))
            }
        }
    }

    private static func power(_ values: UnsafePointer<Float>, _ count: Int) -> Float {
        var result: Float = 0
        vDSP_svesq(values, 1, &result, vDSP_Length(count))
        return result
    }

    /// Coarse zero-mean normalised correlation on band-averaged 4 kHz analysis
    /// copies. Repeating tones with several equally good lags remain ambiguous.
    private func coarseMatch(_ mic: [Float], lo: Int, hi: Int) -> Int? {
        let stride = Self.coarseStride
        let bins = min(mic.count, 640) / stride
        let skip = (mic.count - bins * stride) / 2
        let offsets = (hi - lo) / stride + 1
        let query = Self.binMeans(mic, start: skip, bins: bins)
        let output = Self.binMeans(reference, start: lo + skip, bins: bins + offsets - 1)
        var products = [Float](repeating: 0, count: offsets)
        vDSP_conv(output, 1, query, 1, &products, 1, vDSP_Length(offsets), vDSP_Length(bins))
        let n = Float(bins)
        let querySum = query.reduce(0, +)
        let queryEnergy = query.withUnsafeBufferPointer { Self.power($0.baseAddress!, bins) } - querySum * querySum / n
        guard queryEnergy > n * 16 * 16 else { return nil }
        var sum = output.prefix(bins).reduce(0, +)
        var squares = output.withUnsafeBufferPointer { Self.power($0.baseAddress!, bins) }
        var best = 0
        for offset in 0..<offsets {
            let energy = squares - sum * sum / n
            let cross = products[offset] - sum * querySum / n
            products[offset] = energy > n * 32 * 32 ? cross * cross / (energy * queryEnergy) : 0
            if products[offset] > products[best] { best = offset }
            if offset + 1 < offsets {
                let next = output[offset + bins], old = output[offset]
                sum += next - old
                squares += next * next - old * old
            }
        }
        let score = products[best]
        guard score > 0.36 else { return nil }
        if products.indices.contains(where: { abs($0 - best) > 3 && products[$0] >= max(0.75, score * 0.96) }) { return nil }
        return lo + best * stride
    }

    private static func binMeans(_ values: [Float], start: Int, bins: Int) -> [Float] {
        (0..<bins).map { i in
            let k = start + i * coarseStride
            return (values[k] + values[k + 1] + values[k + 2] + values[k + 3]) * 0.25
        }
    }

    /// A correlation peak alone is insufficient. Fit the gain against every
    /// unmodified 16 kHz sample and reject residuals that could contain even
    /// faint local speech, including a brief interruption inside the packet.
    private func fineMatch(_ mic: [Float], power: Float, lo: Int, hi: Int) -> (index: Int, gain: Float)? {
        guard lo <= hi else { return nil }
        return reference.withUnsafeBufferPointer { ref in
            mic.withUnsafeBufferPointer { input -> (Int, Float)? in
                guard let signal = input.baseAddress, let base = ref.baseAddress else { return nil }
                var best: Float = 0, gain: Float = 0, index = lo
                let count = input.count
                for candidate in lo...hi {
                    let output = base + candidate
                    let outputEnergy = Self.power(output, count)
                    guard outputEnergy > Float(count) * 64 * 64 else { continue }
                    var dot: Float = 0
                    vDSP_dotpr(signal, 1, output, 1, &dot, vDSP_Length(count))
                    let score = dot * dot / (power * outputEnergy)
                    if score > best { best = score; gain = dot / outputEnergy; index = candidate }
                }
                guard best >= 0.996, abs(gain) >= 0.003, abs(gain) <= 4 else { return nil }
                var residualEnergy: Float = 0
                let output = base + index
                for i in 0..<count {
                    guard abs(signal[i]) < 32_760, abs(output[i]) < 32_760 else { return nil }
                    let residual = signal[i] - gain * output[i]
                    // 28 PCM16 units is below a -60 dBFS peak.
                    guard abs(residual) <= 28 else { return nil }
                    residualEnergy += residual * residual
                }
                guard residualEnergy <= min(Float(count) * 64, power * 0.002) else { return nil }
                return (index, gain)
            }
        }
    }
}
