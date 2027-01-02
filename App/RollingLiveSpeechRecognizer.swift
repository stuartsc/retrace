import Foundation
import Shared

extension VoiceRecognitionUpdate {
    // A sound label may withdraw only the exact provisional range. A native
    // recogniser also sends explicit empty revisions before finalisation.
    func cueWithdraws(_ prior: VoiceRecognitionUpdate, windowed: Bool = false) -> Bool {
        (isFinal || (!windowed && text.isEmpty)) && !prior.isFinal &&
        prior.startSample == startSample && prior.endSample == endSample &&
        prior.source.recordingGeneration == source.recordingGeneration &&
        prior.source.continuityID == source.continuityID
    }

    func isCueOverlappingProtectedWords(in spans: [VoiceRecognitionUpdate]) -> Bool {
        guard TranscriptDisplayText.spokenWords(text) == nil else { return false }
        return spans.contains {
            $0.startSample < endSample && startSample < $0.endSample &&
            !cueWithdraws($0) && TranscriptDisplayText.spokenWords($0.text) != nil
        }
    }
}

/// Microphone and Mac audio share this single overlap slot. A rejected warm-up
/// keeps the primary running and cannot reserve the slot after its task exits.
final class LiveSpeechWarmupGate: @unchecked Sendable {
    private let lock = NSLock()
    private var owner: UUID?
    func acquire() -> UUID? {
        lock.withLock {
            guard owner == nil else { return nil }
            let id = UUID()
            owner = id
            return id
        }
    }
    func release(_ id: UUID) { lock.withLock { if owner == id { owner = nil } } }
}

/// Both analyzers receive the same sample clock. Publication changes hands only
/// after both have finalised a common boundary and no published word crosses it.
actor RollingLiveSpeechRecognizer: VoiceRecognitionProtocol {
    private final class Engine {
        let id = UUID()
        let native: any VoiceRecognitionProtocol
        let inlet = LiveSpeechInbox()
        var task: Task<Void, Never>?
        var ready = false
        var through: Int64?
        var visibleEnd: Int64 = 0
        var publishFrom: Int64?
        var markNextRollover = false
        var held: [VoiceRecognitionUpdate] = []
        var requestTask: Task<Void, Never>?
        init(_ native: any VoiceRecognitionProtocol) {
            self.native = native
        }
    }

    private let factory: @Sendable () throws -> any VoiceRecognitionProtocol
    private let warmup: LiveSpeechWarmupGate
    private let interval: Int64
    private let grace: Int64
    private var current: Engine?
    private var warming: Engine?
    private var retiring: [UUID: Engine] = [:]
    private var warmLease: UUID?
    private var history = LiveDraftLookback()
    private var last: LiveAudioSampleIdentity?
    private var nextWarm: Int64?
    private var target: Int64?
    private var targetSource: LiveAudioSampleIdentity?
    private var inputEnded = false
    // The native task may take time to join. Keep the rejected boundary, not
    // the arrival time of the last packet when cancellation eventually ends.
    private(set) var overflowedAt: LiveAudioSampleIdentity?
    private let forwarded: (@Sendable (Int64) -> Void)?
    private var output: AsyncThrowingStream<VoiceRecognitionEvent, Error>.Continuation?

    init(warmup: LiveSpeechWarmupGate, intervalFrames: Int64 = 50 * 60 * 16_000, graceFrames: Int64 = 12 * 16_000,
         forwarded: (@Sendable (Int64) -> Void)? = nil,
         makeRecognizer: @escaping @Sendable () throws -> any VoiceRecognitionProtocol) {
        self.forwarded = forwarded
        self.warmup = warmup
        self.interval = max(1, intervalFrames)
        self.grace = max(1, graceFrames)
        self.factory = makeRecognizer
    }

    func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) async throws {
        guard let native = current?.native else { throw VoiceRecognitionError.unavailable }
        try await native.requestFinalization(source: source, throughSample: throughSample)
    }

    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        guard output == nil else { throw VoiceRecognitionError.alreadyRunning }
        let events = AsyncThrowingStream<VoiceRecognitionEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        overflowedAt = nil
        let primary = try launch()
        current = primary
        inputEnded = false
        output = events.continuation
        let pump = Task {
            for await packet in input {
                guard !Task.isCancelled else { break }
                do { try self.forward(packet) }
                catch { events.continuation.finish(throwing: error); break }
            }
            self.inputEnded = true
            self.current?.inlet.finish()
            if let warming = self.warming { self.abandon(warming) }
        }
        var failure: Error?
        do {
            try await withTaskCancellationHandler {
                for try await event in events.stream {
                    try Task.checkCancellation()
                    try await receive(event)
                }
                try Task.checkCancellation()
            } onCancel: { events.continuation.finish(throwing: CancellationError()) }
        } catch { failure = error }

        output = nil
        pump.cancel()
        let engines = Array(retiring.values) + [current, warming].compactMap { $0 }
        current = nil
        warming = nil
        for engine in engines {
            engine.inlet.finish(discard: true)
            engine.task?.cancel()
            engine.requestTask?.cancel()
        }
        await pump.value
        for engine in engines {
            await engine.task?.value
            await engine.requestTask?.value
        }
        retiring.removeAll()
        releaseWarmSlot()
        history = .init()
        last = nil
        nextWarm = nil
        target = nil
        targetSource = nil
        if let failure { throw failure }
    }

    private func launch() throws -> Engine {
        let native = try factory()
        let engine = Engine(native)
        let input = engine.inlet.stream()
        let id = engine.id
        engine.task = Task { [weak self] in
            var failure: Error?
            do {
                try await native.run(input: input) { [weak self] event in
                    guard let self else { throw CancellationError() }
                    try await self.receive(event, id: id)
                }
            } catch { failure = error }
            await self?.ended(id, failure: failure)
        }
        return engine
    }

    private func forward(_ packet: CapturedAudio) throws {
        guard let primary = current, let source = packet.sampleIdentity, source.isValid,
              packet.sampleRate == 16_000, packet.channels == 1, source.sampleCount <= 16_000,
              source.sampleCount * 2 == packet.audioData.count else {
            throw VoiceRecognitionError.invalidInput
        }
        if let previous = last,
           previous.continuityID != source.continuityID || previous.recordingGeneration != source.recordingGeneration ||
           previous.approximateOrigin != source.approximateOrigin || previous.startSample + previous.sampleCount != source.startSample {
            throw VoiceRecognitionError.discontinuity
        }
        last = source
        let end = source.startSample + source.sampleCount
        if nextWarm == nil { nextWarm = Self.advance(source.startSample, interval) }
        if !primary.inlet.offer(packet, frames: source.sampleCount) {
            overflowedAt = source
            Log.warning("[LiveDraft] Preview overflow phase=recogniser packetFrames=\(source.sampleCount)", category: .processing)
            throw VoiceRecognitionError.droppedInput
        }
        forwarded?(end)
        history.append(packet)
        if let candidate = warming {
            if !candidate.inlet.offer(packet, frames: source.sampleCount) { abandon(candidate); return }
            if let target, end - target > grace { abandon(candidate) }
        } else if retiring.isEmpty, end >= (nextWarm ?? .max), primary.ready {
            if let lease = warmup.acquire() {
                do {
                    let candidate = try launch()
                    warmLease = lease
                    warming = candidate
                    target = end
                    targetSource = source
                    if let prefix = history.packet(), let range = prefix.sampleIdentity {
                        _ = candidate.inlet.offer(prefix, frames: range.sampleCount)
                    }
                } catch {
                    warmup.release(lease)
                    nextWarm = Self.advance(end, 30 * 16_000)
                }
            }
        }
    }

    private func receive(_ event: VoiceRecognitionEvent, id: UUID) throws {
        try Task.checkCancellation()
        guard output != nil else { throw CancellationError() }
        let pending = warming?.id == id
        guard let engine = pending ? warming : current, engine.id == id else { throw CancellationError() }
        switch event {
        case .ready:
            engine.ready = true
            if pending { requestBoundary() } else { try emit(event) }
        case .discontinuity:
            throw VoiceRecognitionError.discontinuity
        case .finalized(let generation, let continuity, let through):
            guard let last, generation == last.recordingGeneration, continuity == last.continuityID,
                  through >= 0, through <= last.startSample + last.sampleCount else { throw VoiceRecognitionError.invalidInput }
            engine.through = max(engine.through ?? through, through)
            if !pending, through >= (engine.publishFrom ?? 0) { try emit(event) }
            try promoteIfSafe()
        case .update(let update):
            if pending {
                guard !update.isCueOverlappingProtectedWords(in: engine.held) else { return }
                engine.held.removeAll { $0.startSample < update.endSample && update.startSample < $0.endSample }
                engine.held.append(update)
                if engine.held.count > 32 { abandon(engine) }
            } else if let update = try Self.suffix(update, from: engine.publishFrom) {
                try publish(update, from: engine)
            }
        }
    }

    private func requestBoundary() {
        guard let primary = current, let candidate = warming, let source = targetSource, let sample = target else { return }
        for engine in [primary, candidate] {
            engine.requestTask?.cancel()
            let native = engine.native
            engine.requestTask = Task {
                // Preparation may announce ready before the analyzer drains the
                // already enqueued overlap. Retry only while this handoff is live.
                for _ in 0..<12 {
                    do { try await native.requestFinalization(source: source, throughSample: sample); return }
                    catch VoiceRecognitionError.inputPending {
                        do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                    } catch { return }
                }
            }
        }
    }

    private func promoteIfSafe() throws {
        guard let primary = current, let candidate = warming, candidate.ready, let target,
              let oldEnd = primary.through, let newEnd = candidate.through else { return }
        let boundary = min(oldEnd, newEnd)
        guard boundary >= target, boundary >= primary.visibleEnd else { return }
        let ready: [VoiceRecognitionUpdate]
        do { ready = try candidate.held.compactMap { try Self.suffix($0, from: boundary) } }
        catch { return } // An untimed or split word still straddles this boundary.
        candidate.publishFrom = boundary
        candidate.markNextRollover = true
        candidate.held.removeAll()
        warming = nil
        current = candidate
        self.target = nil
        nextWarm = Self.advance(boundary, interval)
        retire(primary)
        for update in ready.sorted(by: { $0.startSample < $1.startSample }) {
            try publish(update, from: candidate)
        }
        if let last, newEnd > oldEnd {
            try emit(.finalized(recordingGeneration: last.recordingGeneration, continuityID: last.continuityID, throughSample: newEnd))
        }
    }

    private func publish(_ value: VoiceRecognitionUpdate, from engine: Engine) throws {
        var update = value
        if engine.markNextRollover, TranscriptDisplayText.spokenWords(update.text) != nil {
            update.afterRollover = true
            engine.markNextRollover = false
        }
        engine.visibleEnd = max(engine.visibleEnd, update.endSample)
        try emit(.update(update))
    }

    /// A sealed prefix can be cut only between fully timed lexical runs. The
    /// established primary remains authoritative when a safe cut is unavailable.
    static func suffix(_ update: VoiceRecognitionUpdate, from boundary: Int64?) throws -> VoiceRecognitionUpdate? {
        guard let boundary, update.startSample < boundary else { return update }
        guard update.endSample > boundary else { return nil }
        guard !update.tokens.isEmpty, update.tokens.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) ==
                update.text.trimmingCharacters(in: .whitespacesAndNewlines),
              update.tokens.allSatisfy({ $0.hasStartBoundary && $0.hasEndBoundary &&
                  $0.startSample >= update.startSample && $0.endSample <= update.endSample && $0.endSample > $0.startSample &&
                  ($0.endSample <= boundary || $0.startSample >= boundary) }) else {
            throw VoiceRecognitionError.discontinuity
        }
        let tokens = update.tokens.filter { $0.startSample >= boundary }
        guard let first = tokens.first, let last = tokens.last else { return nil }
        // The native first-word timing belonged to the removed prefix.
        return .init(source: update.source, startSample: first.startSample, endSample: last.endSample,
                     text: tokens.map(\.text).joined(), tokens: tokens, isFinal: update.isFinal)
    }

    private func abandon(_ candidate: Engine) {
        guard warming?.id == candidate.id else { return }
        warming = nil
        target = nil
        if let last { nextWarm = Self.advance(last.startSample + last.sampleCount, 30 * 16_000) }
        retire(candidate)
    }

    private func retire(_ engine: Engine) {
        retiring[engine.id] = engine
        engine.inlet.finish(discard: true)
        engine.task?.cancel()
        engine.requestTask?.cancel()
    }

    private func ended(_ id: UUID, failure: Error?) async {
        if let retired = retiring.removeValue(forKey: id) {
            await retired.requestTask?.value
            releaseWarmSlot()
        } else if let candidate = warming, candidate.id == id {
            warming = nil
            target = nil
            candidate.requestTask?.cancel()
            await candidate.requestTask?.value
            if let last { nextWarm = Self.advance(last.startSample + last.sampleCount, 30 * 16_000) }
            releaseWarmSlot()
        } else if current?.id == id {
            if let failure { output?.finish(throwing: failure) }
            else if inputEnded { output?.finish() }
            else { output?.finish(throwing: VoiceRecognitionError.discontinuity) }
        }
    }

    private func releaseWarmSlot() {
        if let warmLease { warmup.release(warmLease) }
        warmLease = nil
    }
    private func emit(_ event: VoiceRecognitionEvent) throws {
        guard let output else { throw CancellationError() }
        switch output.yield(event) {
        case .enqueued: break
        case .terminated: throw CancellationError()
        default: throw VoiceRecognitionError.droppedInput
        }
    }
    private static func advance(_ sample: Int64, _ frames: Int64) -> Int64 {
        let (end, overflow) = sample.addingReportingOverflow(frames)
        return overflow ? .max : end
    }
}
