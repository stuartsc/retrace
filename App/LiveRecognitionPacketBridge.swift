import Foundation
import Shared

/// Capture hands off recognition before any echo analysis or native inference.
/// Each track has its own capacity. Eligible packets retain capture arrival order.
final class LiveRecognitionPacketBridge: @unchecked Sendable {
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
        lock.withLock { finished = true }
        signal.continuation.finish()
    }
}
