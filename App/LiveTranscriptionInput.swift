import Foundation
import Shared

/// The live reader never waits for native inference. Each permitted source has
/// its own bounded queue; a stalled playback preview cannot drop microphone PCM.
public final class LiveTranscriptionInput: Sendable {
    let microphone = LiveDraftPacketQueue(source: .microphone)
    let system = LiveDraftPacketQueue(source: .system)
    var needsPackets: Bool { microphone.needsPackets || system.needsPackets }
    public func offer(_ audio: CapturedAudio) {
        switch audio.source {
        case .microphone: microphone.offer(audio)
        case .system: system.offer(audio)
        default: break
        }
    }
}

/// A native analyser may prepare for longer than 128 ten-millisecond callbacks.
/// Bound its pending audio by sample duration and packet count. The reader pulls
/// immediately when ready and retains the capture clock and admission of each packet.
final class LiveSpeechInbox: @unchecked Sendable {
    static let frameLimit: Int64 = 3 * 16_000
    private static let packetLimit = 384
    private let lock = NSLock()
    private var packets = [(audio: CapturedAudio, frames: Int64)?](repeating: nil, count: packetLimit)
    private var first = 0
    private var count = 0
    private var frames: Int64 = 0
    private var finished = false
    private var reader: CheckedContinuation<CapturedAudio?, Never>?

    func stream() -> AsyncStream<CapturedAudio> {
        AsyncStream(unfolding: { await self.next() })
    }

    /// Returns false only on a capacity breach. The owner must end coverage
    /// instead of trying to concatenate audio across the missing sample range.
    func offer(_ packet: CapturedAudio, frames added: Int64) -> Bool {
        lock.withLock {
            if finished { return true }
            if let reader {
                self.reader = nil
                reader.resume(returning: packet)
                return true
            }
            guard count < packets.count, added <= Self.frameLimit - frames else { return false }
            packets[(first + count) % packets.count] = (packet, added)
            count += 1
            frames += added
            return true
        }
    }

    func finish(discard: Bool = false) {
        lock.withLock {
            if discard {
                for i in 0..<count { packets[(first + i) % packets.count] = nil }
                count = 0
                frames = 0
            }
            finished = true
            reader?.resume(returning: nil)
            reader = nil
        }
    }

    private func next() async -> CapturedAudio? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { reader in
                lock.withLock {
                    if Task.isCancelled { reader.resume(returning: nil) }
                    else if let packet = packets[first] {
                        packets[first] = nil
                        first = (first + 1) % packets.count
                        count -= 1
                        frames -= packet.frames
                        reader.resume(returning: packet.audio)
                    } else if finished { reader.resume(returning: nil) }
                    else { self.reader = reader }
                }
            }
        } onCancel: { finish(discard: true) }
    }
}

/// Used while a permitted source wakes or an overlapping recogniser warms.
/// A single contiguous 400 ms tail can be replayed once per new subscription.
struct LiveDraftLookback {
    static let frameLimit: Int64 = 6_400
    private var packets: [CapturedAudio] = []
    private var first = 0
    private var frames: Int64 = 0

    mutating func append(_ packet: CapturedAudio) {
        guard let incoming = packet.sampleIdentity else { return }
        if packet.source == .system, packets.last?.systemAudioAdmission !== packet.systemAudioAdmission { self = Self() }
        if let last = packets.last?.sampleIdentity,
           last.recordingGeneration != incoming.recordingGeneration || last.continuityID != incoming.continuityID ||
           last.approximateOrigin != incoming.approximateOrigin || last.startSample + last.sampleCount != incoming.startSample {
            self = Self()
        }
        packets.append(packet)
        frames += incoming.sampleCount
        while let count = packets[first].sampleIdentity?.sampleCount, frames - count >= Self.frameLimit {
            frames -= count
            first += 1
        }
        if first > 64, first * 2 >= packets.count {
            packets.removeFirst(first)
            first = 0
        }
    }

    func packet() -> CapturedAudio? {
        guard let base = packets.indices.contains(first) ? packets[first] : nil, let identity = base.sampleIdentity else { return nil }
        if base.source == .system, (try? base.systemAudioAdmission?.withAdmission { true }) != true { return nil }
        let kept = min(frames, Self.frameLimit), trimmed = frames - kept
        var pcm = Data(capacity: Int(kept) * 2)
        pcm.append(base.audioData.dropFirst(Int(trimmed) * 2))
        for piece in packets.dropFirst(first + 1) { pcm.append(piece.audioData) }
        let clipped = LiveAudioSampleIdentity(recordingGeneration: identity.recordingGeneration,
            continuityID: identity.continuityID, startSample: identity.startSample + trimmed, sampleCount: kept,
            sampleRate: identity.sampleRate, approximateOrigin: identity.approximateOrigin)
        return CapturedAudio(timestamp: base.timestamp.addingTimeInterval(Double(trimmed) / 16_000),
            audioData: pcm, duration: Double(kept) / 16_000, source: base.source, sampleIdentity: clipped,
            clockAnchor: base.clockAnchor?.advanced(byFrames: trimmed, sampleRate: identity.sampleRate),
            systemAudioAdmission: base.systemAudioAdmission)
    }
}

final class LiveDraftPacketQueue: @unchecked Sendable {
    // A 10 ms packet stream exhausted 32 slots before even one 400 ms
    // lookback could drain. Leave headroom for a short scheduling stall.
    // Enqueue immediately, never wait for the buffer to fill. At the maximum
    // allowed packet size this is bounded to 4,096,000 bytes of PCM per FIFO.
    static let packetLimit = 128
    private let lock = NSLock()
    private let source: AudioSource
    private var continuation: AsyncStream<CapturedAudio>.Continuation?
    private var watching = false
    private var lookback = LiveDraftLookback()
    private var dropped = false
    private var packetSerial: UInt64 = 0
    private var packetTime: ContinuousClock.Instant?
    private var outputAdmission: (UUID, UUID, NativeMutationFence)?
    private var wake: (@Sendable () -> Void)?
    private var savesWindows = false
    private var windowStream: (first: LiveAudioSampleIdentity, end: Int64, fence: NativeMutationFence, output: NativeMutationFence?)?

    /// Changing routes, dropping a packet, stopping or replacing the subscription
    /// synchronously revokes every excerpt borrowed from that contiguous input.
    private func observeWindowPacket(_ packet: CapturedAudio) {
        guard savesWindows, let identity = packet.sampleIdentity else { return }
        if let prior = windowStream, WindowedRecordingExcerpts.sameStream(prior.first, identity),
           prior.end == identity.startSample, prior.output === packet.systemAudioAdmission {
            windowStream?.end = identity.startSample + identity.sampleCount
        } else {
            windowStream?.fence.invalidate()
            windowStream = (identity, identity.startSample + identity.sampleCount,
                            NativeMutationFence(), packet.systemAudioAdmission)
        }
    }

    /// Enabling starts proof at the next packet. An in-flight hypothesis from
    /// before the user's choice has no authority in the new interval.
    func setSavesWindows(_ enabled: Bool) {
        lock.withLock {
            guard savesWindows != enabled else { return }
            windowStream?.fence.invalidate()
            windowStream = nil
            savesWindows = enabled
        }
    }

    func windowAdmission(_ identity: LiveAudioSampleIdentity, samples: Range<Int64>, output: NativeMutationFence?) -> NativeMutationFence? {
        lock.withLock {
            guard !dropped, let current = windowStream, current.output === output,
                  WindowedRecordingExcerpts.sameStream(current.first, identity),
                  samples.lowerBound >= current.first.startSample, samples.upperBound <= current.end else { return nil }
            return current.fence
        }
    }

    init(source: AudioSource) { self.source = source }
    var packetActivity: (serial: UInt64, time: ContinuousClock.Instant?) {
        lock.withLock { (packetSerial, packetTime) }
    }
    var didDrop: Bool { lock.withLock { dropped } }
    var needsPackets: Bool { lock.withLock { watching || continuation != nil } }

    func mayPublish(generation: UUID, continuity: UUID) -> Bool {
        guard source == .system else { return true }
        let proof = lock.withLock { outputAdmission }
        guard let proof, proof.0 == generation, proof.1 == continuity else { return false }
        return (try? proof.2.withAdmission { true }) == true
    }

    func offer(_ audio: CapturedAudio) {
        guard audio.source == source else { return }
        if source == .system, (try? audio.systemAudioAdmission?.withAdmission { true }) != true { return }
        let notify: (@Sendable () -> Void)? = lock.withLock {
            guard watching || continuation != nil else { return nil }
            guard let identity = audio.sampleIdentity, identity.isValid, audio.sampleRate == 16_000, audio.channels == 1,
                  audio.audioData.count <= 32_000, audio.audioData.count == identity.sampleCount * 2 else {
                dropped = true
                windowStream?.fence.invalidate()
                windowStream = nil
                lookback = .init()
                continuation?.finish()
                continuation = nil
                return nil
            }
            observeWindowPacket(audio)
            packetSerial &+= 1
            packetTime = .now
            if let fence = audio.systemAudioAdmission {
                outputAdmission = (identity.recordingGeneration, identity.continuityID, fence)
            }
            lookback.append(audio)
            guard let continuation else {
                let callback = wake
                wake = nil
                return callback
            }
            if case .dropped = continuation.yield(audio) {
                dropped = true
                windowStream?.fence.invalidate()
                windowStream = nil
                self.continuation = nil
                continuation.finish()
            }
            return nil
        }
        notify?()
    }

    /// Preserve recently captured permitted PCM while waiting for the first live subscriber.
    func watch() { lock.withLock { watching = true } }
    func wakeAfter(_ serial: UInt64, _ callback: @escaping @Sendable () -> Void) {
        let alreadyArrived = lock.withLock {
            guard watching, continuation == nil else { return false }
            if packetSerial != serial { return true }
            wake = callback
            return false
        }
        if alreadyArrived { callback() }
    }
    func install(savesWindows: Bool = false) -> AsyncStream<CapturedAudio> {
        lock.withLock {
            windowStream?.fence.invalidate()
            windowStream = nil
            self.savesWindows = savesWindows
            watching = true
            wake = nil
            continuation?.finish()
            dropped = false
            let pair = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(Self.packetLimit))
            // Keep the bounded tail available for a successor if this recogniser
            // refuses before its first callback. Each subscription gets it only once.
            if let prefix = lookback.packet() {
                observeWindowPacket(prefix)
                pair.continuation.yield(prefix)
            }
            continuation = pair.continuation
            return pair.stream
        }
    }
    /// Capture the handoff position while detaching. A packet offered before
    /// wakeAfter is armed must count as new input for the next subscription.
    @discardableResult
    func stop(watch: Bool = false) -> UInt64 {
        lock.withLock {
            windowStream?.fence.invalidate()
            windowStream = nil
            savesWindows = false
            continuation?.finish()
            continuation = nil
            watching = watch
            wake = nil
            if !watch {
                lookback = .init()
                packetTime = nil
                outputAdmission = nil
            }
            return packetSerial
        }
    }
}
