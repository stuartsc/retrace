import Foundation
import Shared

/// The converter can delay or combine packets. Keep separate sample ranges for
/// hardware capture and actual Apple Speech input submission. Stores no PCM or text.
final class LiveSpeechTimingLedger: @unchecked Sendable {
    private struct Stamp {
        let range: Range<Int64>
        let sample: UInt64?
        let callback: UInt64?
        let uncertainty: UInt64?
        let append: UInt64?
    }
    private struct Ring {
        var storage = [Stamp?](repeating: nil, count: 2_048)
        var next = 0
        mutating func add(_ stamp: Stamp) {
            storage[next] = stamp
            next = (next + 1) % storage.count
        }
        func find(_ offset: Int64) -> Stamp? {
            for step in 1...storage.count {
                let index = (next + storage.count - step) % storage.count
                guard let stamp = storage[index] else { return nil }
                if stamp.range.contains(offset) { return stamp }
                if stamp.range.upperBound <= offset { return nil }
            }
            return nil
        }
    }
    private let lock = NSLock()
    private var captured = Ring()
    private var appended = Ring()

    func captured(_ packet: CapturedAudio) {
        guard let identity = packet.sampleIdentity, identity.isValid, let anchor = packet.clockAnchor else { return }
        let range = identity.startSample..<(identity.startSample + identity.sampleCount)
        lock.withLock {
            captured.add(Stamp(range: range, sample: anchor.sampleContinuousNanos, callback: anchor.callbackContinuousNanos,
                               uncertainty: anchor.uncertaintyNanos, append: nil))
        }
    }

    func appended(_ range: Range<Int64>, at nanos: UInt64) {
        guard !range.isEmpty else { return }
        lock.withLock { appended.add(Stamp(range: range, sample: nil, callback: nil, uncertainty: nil, append: nanos)) }
    }

    func result(startSample: Int64, receivedAt nanos: UInt64) -> LivePreviewRecognitionTiming {
        lock.withLock {
            let packet = captured.find(startSample)
            let tap = packet.flatMap { stamp -> UInt64? in
                guard let start = stamp.sample else { return nil }
                let delta = UInt64(startSample - stamp.range.lowerBound) * 62_500 // 16 kHz PCM
                let sum = start.addingReportingOverflow(delta)
                return sum.overflow ? nil : sum.partialValue
            }
            return LivePreviewRecognitionTiming(tapContinuousNanos: tap, callbackContinuousNanos: packet?.callback,
                appendContinuousNanos: appended.find(startSample)?.append, partialContinuousNanos: nanos,
                uncertaintyNanos: packet?.uncertainty)
        }
    }
}
