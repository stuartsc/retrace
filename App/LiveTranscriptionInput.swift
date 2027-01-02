import Foundation
import Shared

/// The live reader never waits for native inference. Each permitted source has
/// its own bounded queue; a stalled playback preview cannot drop microphone PCM.
public final class LiveTranscriptionInput: Sendable {
    let microphone: LiveDraftPacketQueue
    let system: LiveDraftPacketQueue
    init(sourceIdleTimeout: Duration = .seconds(5)) {
        microphone = LiveDraftPacketQueue(source: .microphone, sourceIdleTimeout: sourceIdleTimeout)
        system = LiveDraftPacketQueue(source: .system, sourceIdleTimeout: sourceIdleTimeout)
    }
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

private extension CapturedAudio {
    // A missing pre-conversion observation, a non-zero sample (even one bit)
    // or an echo-suppressed copy must take the normal recognition path.
    var canHoldAtLiveStart: Bool {
        originalZeroFormat?.isValid == true && !confirmedPlaybackEcho &&
            audioData.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                !bytes.contains { $0 != 0 }
            }
    }
}

/// Used while a permitted source wakes or an overlapping recogniser warms.
/// A single contiguous 400 ms tail can be replayed once per new subscription.
struct LiveDraftLookback {
    static let frameLimit: Int64 = 6_400
    private var packets: [CapturedAudio] = []
    private var first = 0
    private var frames: Int64 = 0

    var hasOnlyInitialSilence: Bool {
        packets.dropFirst(first).allSatisfy(\.canHoldAtLiveStart)
    }

    var hasPermittedTail: Bool {
        guard let last = packets.last else { return false }
        if last.source == .system, (try? last.systemAudioAdmission?.withAdmission { true }) != true { return false }
        if let route = last.microphoneRouteAdmission, (try? route.withAdmission { true }) != true { return false }
        return true
    }

    func hasNewerPacket(than rejected: LiveAudioSampleIdentity) -> Bool {
        guard let last = packets.last?.sampleIdentity else { return false }
        return !WindowedRecordingExcerpts.sameStream(last, rejected) ||
            last.startSample + last.sampleCount > rejected.startSample + rejected.sampleCount
    }

    func tail(before next: CapturedAudio) -> CapturedAudio? {
        guard let previous = packets.last, let last = previous.sampleIdentity, let incoming = next.sampleIdentity,
              previous.source == next.source, previous.systemAudioAdmission === next.systemAudioAdmission,
              previous.microphoneRouteAdmission === next.microphoneRouteAdmission,
              WindowedRecordingExcerpts.sameStream(last, incoming),
              last.startSample + last.sampleCount == incoming.startSample else { return nil }
        return packet()
    }

    mutating func append(_ packet: CapturedAudio) {
        guard let incoming = packet.sampleIdentity else { return }
        if packet.source == .system, packets.last?.systemAudioAdmission !== packet.systemAudioAdmission { self = Self() }
        if packet.source == .microphone, packets.last?.microphoneRouteAdmission !== packet.microphoneRouteAdmission { self = Self() }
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
        if let route = base.microphoneRouteAdmission, (try? route.withAdmission { true }) != true { return nil }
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
            systemAudioAdmission: base.systemAudioAdmission, microphoneRouteAdmission: base.microphoneRouteAdmission)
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
    private let sourceIdleTimeout: Duration
    private var continuation: AsyncStream<CapturedAudio>.Continuation?
    private var watching = false
    private var lookback = LiveDraftLookback()
    private var waitingForInitialSignal = false
    private var dropped = false
    private var packetSerial: UInt64 = 0
    private var restartAfterSerial: UInt64?
    private var packetTime: ContinuousClock.Instant?
    private var routeAdmission: (UUID, UUID, NativeMutationFence)?
    private var firstPassInput: (first: LiveAudioSampleIdentity, end: Int64, fence: NativeMutationFence, route: NativeMutationFence?)?
    private var retiredFences: [NativeMutationFence] = []
    private var wake: (@Sendable () -> Void)?
    private var savesWindows = false
    private var windowStream: (first: LiveAudioSampleIdentity, end: Int64, fence: NativeMutationFence, route: NativeMutationFence?)?

    /// Changing routes, dropping a packet, stopping or replacing the subscription
    /// synchronously revokes every excerpt borrowed from that contiguous input.
    private func observeWindowPacket(_ packet: CapturedAudio) {
        guard savesWindows, let identity = packet.sampleIdentity else { return }
        let route = source == .system ? packet.systemAudioAdmission : packet.microphoneRouteAdmission
        if let prior = windowStream, WindowedRecordingExcerpts.sameStream(prior.first, identity),
           prior.end == identity.startSample, prior.route === route {
            windowStream?.end = identity.startSample + identity.sampleCount
        } else {
            retireWindowFence()
            windowStream = (identity, identity.startSample + identity.sampleCount,
                            NativeMutationFence(requiring: packet.microphoneRouteAdmission), route)
        }
    }

    /// Enabling starts proof at the next packet. An in-flight hypothesis from
    /// before the user's choice has no authority in the new interval.
    func setSavesWindows(_ enabled: Bool) {
        let retired = lock.withLock { () -> [NativeMutationFence] in
            if savesWindows != enabled {
                retireWindowFence()
                savesWindows = enabled
            }
            return retiredFences
        }
        joinRetired(retired)
    }

    func windowAdmission(_ identity: LiveAudioSampleIdentity, samples: Range<Int64>, output: NativeMutationFence?) -> NativeMutationFence? {
        lock.withLock {
            guard !dropped, let current = windowStream,
                  (source == .system ? current.route === output : output == nil),
                  (try? current.fence.withAdmission { true }) == true,
                  WindowedRecordingExcerpts.sameStream(current.first, identity),
                  samples.lowerBound >= current.first.startSample, samples.upperBound <= current.end else { return nil }
            return current.fence
        }
    }

    init(source: AudioSource, sourceIdleTimeout: Duration = .seconds(5)) {
        self.source = source
        self.sourceIdleTimeout = sourceIdleTimeout
    }
    var packetActivity: (serial: UInt64, time: ContinuousClock.Instant?) {
        lock.withLock { (packetSerial, packetTime) }
    }
    var didDrop: Bool { lock.withLock { dropped } }
    var needsPackets: Bool { lock.withLock { watching || continuation != nil } }

    func firstPassAdmission(for range: LiveAudioSampleIdentity) -> NativeMutationFence? {
        lock.withLock {
            guard !dropped, range.isValid, let input = firstPassInput,
                  WindowedRecordingExcerpts.sameStream(input.first, range),
                  range.startSample >= input.first.startSample,
                  range.startSample + range.sampleCount <= input.end else { return nil }
            if let route = input.route, (try? route.withAdmission { true }) != true { return nil }
            return input.fence
        }
    }

    /// A microphone or permitted playback route can disappear before its successor arrives.
    /// Keep both the packet range and the producing native route on the grant.
    func authorisedFirstPassText(_ text: NativeFirstPassText, using fence: NativeMutationFence,
                                  until deadline: ContinuousClock.Instant) -> NativeFirstPassText? {
        lock.withLock {
            guard !dropped, let input = firstPassInput, input.fence === fence else { return nil }
            if let route = input.route, (try? route.withAdmission { true }) != true { return nil }
            return text.admitted(by: fence, until: deadline)
        }
    }

    func revokeFirstPassAdmission(_ expected: NativeMutationFence? = nil, discardLookback: Bool = false) {
        let retired = lock.withLock {
            if expected == nil || firstPassInput?.fence === expected {
                if discardLookback { lookback = .init() }
                retireFirstPassFence()
            }
            return retiredFences.filter { expected == nil || $0 === expected }
        }
        joinRetired(retired)
    }

    /// The caller holds the packet lock. Packet delivery only closes admissions.
    /// An explicit stop joins any commits that reserved admission before it closed.
    private func retire(_ fence: NativeMutationFence?) {
        retiredFences.removeAll { !$0.hasJoinedOperations }
        guard let fence else { return }
        fence.closeAdmission()
        if fence.hasJoinedOperations { retiredFences.append(fence) }
    }

    private func retireFirstPassFence() {
        retire(firstPassInput?.fence)
        firstPassInput = nil
    }

    private func retireWindowFence() {
        retire(windowStream?.fence)
        windowStream = nil
    }

    private func joinRetired(_ retired: [NativeMutationFence]) {
        guard !retired.isEmpty else { return }
        for fence in retired { fence.invalidate() }
        // Keep outstanding fences visible to other concurrent lifecycle stops.
        lock.withLock { retiredFences.removeAll { !$0.hasJoinedOperations } }
    }

    func mayPublish(generation: UUID, continuity: UUID) -> Bool {
        guard let proof = lock.withLock({ routeAdmission }) else { return source == .microphone }
        guard proof.0 == generation, proof.1 == continuity else { return false }
        return (try? proof.2.withAdmission { true }) == true
    }

    /// Called under the queue lock, before either a subscriber or the next
    /// packet can reuse the old sample origin. Neither waits for a timer tick.
    private func expireIdleInput(at now: ContinuousClock.Instant) {
        guard let last = packetTime, now - last >= sourceIdleTimeout else { return }
        retireFirstPassFence()
        lookback = .init()
        packetTime = nil
        routeAdmission = nil
        retireWindowFence()
        if let current = continuation {
            // Native results carry the first packet's sample origin.
            // The successor must start from the new bounded lookback.
            restartAfterSerial = packetSerial
            dropped = true
            continuation = nil
            current.finish()
        }
    }

    func offer(_ audio: CapturedAudio) {
        guard audio.source == source else { return }
        if source == .system, (try? audio.systemAudioAdmission?.withAdmission { true }) != true { return }
        if let route = audio.microphoneRouteAdmission, (try? route.withAdmission { true }) != true { return }
        let notify: (@Sendable () -> Void)? = lock.withLock {
            guard watching || continuation != nil else { return nil }
            guard let identity = audio.sampleIdentity, identity.isValid, audio.sampleRate == 16_000, audio.channels == 1,
                  audio.audioData.count <= 32_000, audio.audioData.count == identity.sampleCount * 2 else {
                dropped = true
                retireFirstPassFence()
                retireWindowFence()
                lookback = .init()
                continuation?.finish()
                continuation = nil
                return nil
            }
            let now = ContinuousClock.now
            expireIdleInput(at: now)
            let route = source == .system ? audio.systemAudioAdmission : audio.microphoneRouteAdmission
            if !dropped {
                let end = identity.startSample + identity.sampleCount
                if let input = firstPassInput, input.route === route,
                   WindowedRecordingExcerpts.sameStream(input.first, identity),
                   input.end == identity.startSample {
                    firstPassInput?.end = end
                } else {
                    retireFirstPassFence()
                    firstPassInput = (identity, end, NativeMutationFence(requiring: route), route)
                }
            }
            observeWindowPacket(audio)
            packetSerial &+= 1
            packetTime = now
            routeAdmission = route.map { (identity.recordingGeneration, identity.continuityID, $0) }
            // Only before the first native input. An active analyser still
            // receives *every* pause to preserve endpointing and sample time.
            // The capture, route, freshness and recording paths above continue
            // to see every packet, even if native preparation stalls.
            if let continuation, waitingForInitialSignal {
                if audio.canHoldAtLiveStart {
                    lookback.append(audio)
                    return nil
                }
                waitingForInitialSignal = false
                // No packets have been yielded to this subscription yet.
                if let prefix = lookback.tail(before: audio) { continuation.yield(prefix) }
            }
            lookback.append(audio)
            guard let continuation else {
                let callback = wake
                wake = nil
                return callback
            }
            if case .dropped = continuation.yield(audio) {
                restartAfterSerial = packetSerial
                dropped = true
                retireFirstPassFence()
                retireWindowFence()
                self.continuation = nil
                continuation.finish()
            }
            return nil
        }
        notify?()
    }

    /// Preserve recently captured permitted PCM while waiting for the first live subscriber.
    func watch() { lock.withLock { watching = true } }

    /// The route can close or the lookback expire while an analyser joins,
    /// or while a wake waits for resource measurements.
    private var hasCurrentInput: Bool {
        guard let packetTime, ContinuousClock.now - packetTime < sourceIdleTimeout else { return false }
        return lookback.hasPermittedTail
    }

    var waitForInputAfter: UInt64? {
        lock.withLock { hasCurrentInput ? nil : packetSerial }
    }

    func wakeAfter(_ serial: UInt64, overflowedAt: LiveAudioSampleIdentity? = nil,
                   _ callback: @escaping @Sendable () -> Void) {
        let alreadyArrived = lock.withLock {
            guard watching, continuation == nil else { return false }
            // A new packet already in the 400 ms lookback can be the entire
            // next utterance. Never restart on the rejected packet alone.
            if hasCurrentInput,
               packetSerial != serial || overflowedAt.map({ lookback.hasNewerPacket(than: $0) }) == true {
                return true
            }
            wake = callback
            return false
        }
        if alreadyArrived { callback() }
    }
    func install(savesWindows: Bool = false, nativeStreaming: Bool = true) -> AsyncStream<CapturedAudio> {
        lock.withLock {
            expireIdleInput(at: .now)
            retireWindowFence()
            self.savesWindows = savesWindows
            watching = true
            wake = nil
            continuation?.finish()
            dropped = false
            restartAfterSerial = nil
            let pair = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(Self.packetLimit))
            // Keep the bounded tail available for a successor if this recogniser
            // refuses before its first callback. Each subscription gets it only once.
            waitingForInitialSignal = nativeStreaming && !savesWindows && lookback.hasOnlyInitialSilence
            if !waitingForInitialSignal, let prefix = lookback.packet() {
                if let identity = prefix.sampleIdentity {
                    let route = source == .system ? prefix.systemAudioAdmission : prefix.microphoneRouteAdmission
                    let end = identity.startSample + identity.sampleCount
                    if let input = firstPassInput {
                        if input.route === route, input.end == end, identity.startSample < input.first.startSample,
                           WindowedRecordingExcerpts.sameStream(input.first, identity) {
                            firstPassInput?.first = identity
                        }
                    } else {
                        firstPassInput = (identity, end, NativeMutationFence(requiring: route), route)
                    }
                }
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
    func stop(watch: Bool = false, preservingFirstPass: Bool = false) -> UInt64 {
        let (serial, retired) = lock.withLock { () -> (UInt64, [NativeMutationFence]) in
            // The resumed packet may be the entire utterance. Wake the
            // successor even if the old analyser took time to acknowledge EOF.
            let restartAfter = restartAfterSerial ?? packetSerial
            restartAfterSerial = nil
            retireWindowFence()
            savesWindows = false
            continuation?.finish()
            continuation = nil
            watching = watch
            wake = nil
            if !watch {
                lookback = .init()
                packetTime = nil
                routeAdmission = nil
            }
            if !preservingFirstPass { retireFirstPassFence() }
            return (restartAfter, retiredFences)
        }
        joinRetired(retired)
        return serial
    }
}
