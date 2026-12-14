import Foundation
import Shared

/// Input diagnostics only. Never used to discard audio or to prove a recording is blank.
/// Keep only positions and a timestamp. A silent room generally has non-zero floor noise.
final class MicrophoneSignalMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var previous: LiveAudioSampleIdentity?
    private var firstZero: Int64 = 0
    private var lastPacket: ContinuousClock.Instant?

    var isFlat: Bool { isFlat(at: .now) }

    func isFlat(at now: ContinuousClock.Instant) -> Bool {
        lock.withLock {
            guard let previous, let lastPacket, now >= lastPacket,
                  now - lastPacket < .seconds(2) else { return false }
            return previous.startSample + previous.sampleCount - firstZero >= Int64(previous.sampleRate) * 3
        }
    }

    func observe(_ packet: CapturedAudio, at now: ContinuousClock.Instant = .now) {
        guard packet.source == .microphone else { return }
        guard let id = packet.sampleIdentity, id.isValid,
              packet.channels == 1, packet.sampleRate == id.sampleRate,
              packet.audioData.count == Int(id.sampleCount) * MemoryLayout<Int16>.size,
              packet.audioData.withUnsafeBytes({ (bytes: UnsafeRawBufferPointer) in
                  !bytes.contains(where: { $0 != 0 })
              }) else {
            reset()
            return
        }
        lock.withLock {
            if previous?.recordingGeneration != id.recordingGeneration ||
                previous?.continuityID != id.continuityID ||
                previous.map({ $0.startSample + $0.sampleCount }) != id.startSample ||
                lastPacket.map({ now < $0 || now - $0 >= .seconds(2) }) != false {
                firstZero = id.startSample
            }
            previous = id
            lastPacket = now
        }
    }

    func reset() {
        lock.withLock {
            previous = nil
            lastPacket = nil
        }
    }
}

/// Capture hands off recognition before any echo analysis or native inference.
/// Each track has its own capacity. Eligible packets retain capture arrival order.
final class LiveRecognitionPacketBridge: @unchecked Sendable {
    let microphoneSignal = MicrophoneSignalMonitor()
    enum Event {
        case reset
        case audio(CapturedAudio)
    }

    private let lock = NSLock()
    private let limit: Int
    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var packets: [CapturedAudio] = []
    private var counts: [AudioSource: Int] = [:]
    private var drops: [AudioSource: Int] = [:]
    private var ranges: [AudioCaptureDroppedRange] = []
    private var needsReset = false
    private var finished = false

    init(perSourceLimit: Int = 32) {
        precondition(perSourceLimit > 0)
        limit = perSourceLimit
        packets.reserveCapacity(limit * 2)
    }

    var arrivals: AsyncStream<Void> { signal.stream }
    var losses: (counts: [AudioSource: Int], recent: [AudioCaptureDroppedRange]) {
        lock.withLock { (drops, ranges) }
    }

    func offer(_ audio: CapturedAudio) {
        guard audio.source == .microphone || audio.source == .system else { return }
        let wake = lock.withLock {
            guard !finished else { return false }
            let wasEmpty = packets.isEmpty
            if counts[audio.source] == limit, let i = packets.firstIndex(where: { $0.source == audio.source }) {
                let evicted = packets.remove(at: i)
                drops[audio.source, default: 0] += 1
                if ranges.count == 32 { ranges.removeFirst() }
                ranges.append(.init(stage: .recognitionQueue, source: evicted.source,
                    observedContinuousNanos: AudioCaptureClock.nowNanos(), evictedSamples: evicted.sampleIdentity))
            } else {
                counts[audio.source, default: 0] += 1
            }
            packets.append(audio)
            return wasEmpty
        }
        if wake { signal.continuation.yield(()) }
    }

    func invalidate() {
        lock.withLock {
            packets.removeAll(keepingCapacity: true)
            counts.removeAll(keepingCapacity: true)
            needsReset = true
        }
        signal.continuation.yield(())
    }

    func next() -> Event? {
        lock.withLock {
            if needsReset { needsReset = false; return .reset }
            guard !packets.isEmpty else { return nil }
            let next = packets.removeFirst()
            counts[next.source, default: 1] -= 1
            return .audio(next)
        }
    }

    func finish() {
        microphoneSignal.reset()
        lock.withLock { finished = true }
        signal.continuation.finish()
    }
}
