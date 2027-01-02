import Foundation
import Processing
import Shared

/// Counters for one source's fallback session. No words or audio leave the recogniser.
public struct LocalWindowedPreviewMetrics: Encodable, Sendable {
    public fileprivate(set) var quietWindows = 0
    public fileprivate(set) var speechLikeWindows = 0
    public fileprivate(set) var onsetPreviews = 0
    public fileprivate(set) var supersededPendingWindows = 0
    public fileprivate(set) var admissionDeferred = 0
    public fileprivate(set) var inferenceStarted = 0
    public fileprivate(set) var inferenceCompleted = 0
    public fileprivate(set) var blankResults = 0
    public fileprivate(set) var rejectedDecoderLoops = 0
    public fileprivate(set) var submittedResults = 0
    public fileprivate(set) var governorCancelled = 0
    public fileprivate(set) var privacyRevoked = 0
    public fileprivate(set) var pausedFrames: Int64 = 0
    public fileprivate(set) var maximumInferenceMilliseconds: Double?
}

/// Both fallback lanes borrow one native model while they are active. The last
/// lane joins cleanup. A new run waits for that cleanup before starting inference.
actor LocalWindowedPreviewModel {
    private struct WaitingTurn {
        let id: UUID
        let source: AudioSource
        let continuation: CheckedContinuation<Bool, Never>
    }

    typealias MakeDecoder = @Sendable (URL, Bool) -> any TranscriptionProtocol
    private struct Choice {
        let decoder: any TranscriptionProtocol
        let status: LivePreviewDecoderRuntime?
        var useCPU: (@Sendable () -> Choice)?
        var useConfigured: (@Sendable () -> Choice)?

        static func selected(_ url: URL, metal: Bool, replacing: URL?, make: @escaping MakeDecoder) -> Choice {
            var choice = Choice(decoder: make(url, metal), status: .init(modelURL: url,
                requestsMetal: metal, replacedModelURL: replacing, state: .selected))
            if metal {
                choice.useCPU = { .selected(url, metal: false, replacing: replacing, make: make) }
            }
            return choice
        }
    }
    private let spellingHints: LiveSpellingHints?
    private let initialChoice: @Sendable () throws -> Choice
    private var current: Choice?
    private(set) var status: LivePreviewDecoderRuntime?
    private var subscribers = 0
    private var retiring: (id: UUID, task: Task<Void, Never>)?
    private var activeTurn: UUID?
    private var waiting: [WaitingTurn] = []

    var waitingSources: [AudioSource] { waiting.map(\.source) }

    init(modelURL: URL? = nil, spellingHints: LiveSpellingHints? = nil, selection: @escaping @Sendable () -> LivePreviewDecoderSelection = { .current() },
         makeDecoder: @escaping MakeDecoder = { url, metal in
             WhisperCppTranscriptionService(modelPath: url.path, useGPU: metal,
                 modelResidency: .onDemand(idleTimeout: .seconds(15)), livePreview: true)
         }) {
        self.spellingHints = spellingHints
        initialChoice = {
            // An explicit fixture URL is strict and never falls back to a personal model.
            if let modelURL {
                let metal = UserDefaults.standard.bool(forKey: LivePreviewDecoderSelection.metalTrialKey)
                guard FileManager.default.isReadableFile(atPath: modelURL.path) else { throw VoiceRecognitionError.missingAssets }
                return .selected(modelURL, metal: metal, replacing: nil, make: makeDecoder)
            }
            let choice = selection()
            guard choice.modelIsReadable else { throw VoiceRecognitionError.missingAssets }
            let requested = choice.modelURL, metal = choice.requestsMetal
            var primary = Choice.selected(requested, metal: metal,
                replacing: choice.selectedFileUnavailable ? choice.selectedURL : nil, make: makeDecoder)
            let configured = choice.configuredURL
            if requested.standardizedFileURL != configured.standardizedFileURL {
                primary.useConfigured = {
                    .selected(configured, metal: metal, replacing: requested, make: makeDecoder)
                }
            }
            return primary
        }
    }

    init(spellingHints: LiveSpellingHints? = nil, makeService: @escaping @Sendable () throws -> any TranscriptionProtocol) {
        self.spellingHints = spellingHints
        initialChoice = { Choice(decoder: try makeService(), status: nil) }
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if current == nil {
            status = nil
            let choice = try initialChoice()
            current = choice
            status = choice.status
        }
        subscribers += 1
        await retiring?.task.value
    }

    /// Callers already own the shared turn and a governor permit. A load failure can
    /// happen after an idle unload. Switch once for both tracks, before any decode.
    func transcribe(_ pcm: Data, admission: NativeMutationFence?,
                    keepDecoder: Bool = false) async throws -> DetailedTranscriptionResult {
        guard var choice = current else { throw VoiceRecognitionError.missingAssets }
        while true {
            try BackgroundProcessingContext.checkCancellation()
            try admission?.withAdmission {}
            do {
                let lease = spellingHints?.snapshot()
                let result = try await choice.decoder.transcribeWithTimestamps(pcm, wordLevel: false,
                    initialPrompt: lease?.whisperPrompt, languageHint: "en")
                if let lease, spellingHints?.admits(lease) != true { throw CancellationError() }
                try BackgroundProcessingContext.checkCancellation()
                try admission?.withAdmission {}
                status?.state = .decoded
                return result
            } catch let error as TranscriptionError {
                guard case .modelLoadFailed = error else { throw error }
                try BackgroundProcessingContext.checkCancellation()
                // A backend outage affects every model. Keep the small selected
                // model and the original CPU budget. Never retry an inference.
                // A short foreground slot cannot initialise a different, potentially large decoder.
                // Clear qualification and retry on the ordinary serial path on the next input.
                if keepDecoder { throw CancellationError() }
                let backendFailed = WhisperCppTranscriptionService.isMetalUnavailable(error)
                let retry = backendFailed ? choice.useCPU : choice.useConfigured
                guard let fallback = retry, !backendFailed || BackgroundProcessingContext.permit != nil else {
                    status?.state = .unavailable
                    throw error
                }
                await choice.decoder.cleanup()
                try BackgroundProcessingContext.checkCancellation()
                try admission?.withAdmission {}
                choice = fallback()
                current = choice
                status = choice.status
            }
        }
    }

    func release() async {
        precondition(subscribers > 0)
        subscribers -= 1
        guard subscribers == 0, let choice = current else { return }
        current = nil
        let id = UUID()
        let task = Task { await choice.decoder.cleanup() }
        retiring = (id, task)
        await task.value
        if retiring?.id == id { retiring = nil }
    }

    /// A sibling's in-flight preview should not consume the short admission
    /// budget for external system pressure. Give each source one waiting turn.
    func withTurn(for source: AudioSource, onlyIfIdle: Bool = false,
                  decode: @Sendable () async throws -> VoiceRecognitionUpdate?) async throws -> VoiceRecognitionUpdate? {
        try Task.checkCancellation()
        let id = UUID()
        if activeTurn == nil {
            activeTurn = id
        } else {
            guard !onlyIfIdle else { return nil }
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if let older = waiting.firstIndex(where: { $0.source == source }) {
                        waiting.remove(at: older).continuation.resume(returning: false)
                    }
                    waiting.append(WaitingTurn(id: id, source: source, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaitingTurn(id) }
            }
            guard admitted else { try Task.checkCancellation(); return nil }
        }
        defer { finishTurn(id) }
        try Task.checkCancellation()
        return try await decode()
    }

    private func cancelWaitingTurn(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(returning: false)
    }

    private func finishTurn(_ id: UUID) {
        precondition(activeTurn == id)
        if waiting.isEmpty {
            activeTurn = nil
        } else {
            let next = waiting.removeFirst()
            activeTurn = next.id
            next.continuation.resume(returning: true)
        }
    }
}

/// A short local preview used when Apple's stream is unavailable. Every
/// expensive window owns a real, time-bounded governor permit. Capture and
/// durable history keep their separate copies, including quiet or deferred PCM.
actor LocalWindowedPreviewRecognizer: VoiceRecognitionProtocol {
    private let model: LocalWindowedPreviewModel
    private let includedPreviewModel: URL?
    private let source: AudioSource
    private let governor: any BackgroundProcessingProtocol
    private let windowFrames: Int
    private let admissionTimeout: Duration
    typealias WindowObserver = @Sendable (LiveAudioSampleIdentity, Range<Int64>, Data, NativeMutationFence?) -> WindowedRecordingExcerpts.Completion?
    typealias WindowGrant = @Sendable (LiveAudioSampleIdentity, NativeMutationFence?) -> NativeMutationFence?
    private var windowObserver: WindowObserver?
    private var windowGrant: WindowGrant?
    private var pendingWindows: PendingWindows?
    private var pressureRevision = 0
    private var pausedForPressure = false
    private var activePermit: BackgroundProcessingPermit?
    // Warm only after a measured fast decode on this exact track. Both
    // callers still share the model’s single FIFO turn. No audio is retained.
    private var warmPreview: (route: NativeMutationFence, at: ContinuousClock.Instant)?

    private func closeWarmPreview() {
        warmPreview?.route.closeAdmission()
        warmPreview = nil
    }

    private func currentWarmRoute() -> NativeMutationFence? {
        guard let warmPreview else { return nil }
        guard warmPreview.at.duration(to: .now) < .seconds(3) else {
            closeWarmPreview()
            return nil
        }
        return warmPreview.route
    }

    private func isBundledCPU(_ status: LivePreviewDecoderRuntime?) -> Bool {
        guard let status, let includedPreviewModel else { return false }
        return status.state == .decoded && !status.requestsMetal && status.replacedModelURL == nil &&
            status.modelURL.standardizedFileURL == includedPreviewModel.standardizedFileURL
    }
    func observeWindows(grant: WindowGrant? = nil, _ observer: WindowObserver?) {
        windowGrant = grant
        windowObserver = observer
    }
    private(set) var metrics = LocalWindowedPreviewMetrics()

    func setResourcePressure(_ pressured: Bool) {
        guard pausedForPressure != pressured else { return }
        pausedForPressure = pressured
        pressureRevision &+= 1
        closeWarmPreview()
        if pressured {
            pendingWindows?.clear()
            activePermit?.cancellation.cancel()
        }
    }

    init(model: LocalWindowedPreviewModel, governor: any BackgroundProcessingProtocol, source: AudioSource,
         windowFrames: Int = 19_200, admissionTimeout: Duration = .milliseconds(200),
         includedPreviewModel: URL? = LivePreviewDecoderSelection.includedModelURL) {
        self.includedPreviewModel = includedPreviewModel
        self.model = model
        self.governor = governor
        self.source = source
        self.windowFrames = max(1, min(32_000, windowFrames))
        self.admissionTimeout = admissionTimeout
    }
    init(service: any TranscriptionProtocol, governor: any BackgroundProcessingProtocol, source: AudioSource = .system,
         windowFrames: Int = 19_200, admissionTimeout: Duration = .milliseconds(200)) {
        self.init(model: LocalWindowedPreviewModel { service }, governor: governor, source: source,
                  windowFrames: windowFrames, admissionTimeout: admissionTimeout)
    }

    static func installed(governor: any BackgroundProcessingProtocol, source: AudioSource = .system,
                          model: LocalWindowedPreviewModel = LocalWindowedPreviewModel()) throws -> LocalWindowedPreviewRecognizer {
        guard source.isNativeCaptureTrack else { throw VoiceRecognitionError.invalidInput }
        return LocalWindowedPreviewRecognizer(model: model, governor: governor, source: source)
    }

    // Any five-second passage fits completely in at least one of the recorder's
    // fifteen-second files, even when it crosses the ten-second write stride.
    static let maximumPassageSamples = 80_000

    private struct Position {
        let packet: CapturedAudio
        let identity: LiveAudioSampleIdentity
        let offset: Int
        var sample: Int64 { identity.startSample + Int64(offset) }
    }

    private struct Window: Sendable {
        var pcm: Data
        let first: CapturedAudio
        let identity: LiveAudioSampleIdentity
        let offset: Int64
        var completion: WindowedRecordingExcerpts.Completion?
        var excerptLane: NativeMutationFence?
        var quietOnly = false
        var onlyIfIdle = false

        /// Assembly only appends to a continuous, single-source passage. Keep a
        /// new lookback, privacy grant or recording distinct even at equal offsets.
        func withdrawIfCovered(by next: Window) -> Bool {
            guard next.start == start, next.end > end, next.identity == identity,
                  next.first.source == first.source, next.excerptLane === excerptLane,
                  next.first.systemAudioAdmission === first.systemAudioAdmission,
                  next.first.microphoneRouteAdmission === first.microphoneRouteAdmission else { return false }
            guard let completion else { return true }
            guard completion.grant == next.completion?.grant else { return false }
            if let withdraw = completion.withdrawIfUnclaimed { return withdraw() }
            completion(nil)
            return true
        }

        var frames: Int { pcm.count / 2 }
        var start: Int64 { identity.startSample + offset }
        var end: Int64 { start + Int64(frames) }
    }

    /// Keep the original packet anchors only for the current activity block.
    /// Splitting at a pause keeps the hardware clock of each resulting onset.
    private struct Block {
        private static let maximumSoftEndingFrames = 3_200 // 200 ms at 16 kHz
        var pcm = Data()
        var positions: [Position] = []
        private var probedFrames = 0
        private(set) var detectedSpeech = false
        private var openingLocated = false
        private(set) var onsetThreshold = 9_600
        var frames: Int { pcm.count / 2 }

        mutating func append(_ packet: CapturedAudio, identity: LiveAudioSampleIdentity, from offset: Int, frames: Int) {
            positions.append(Position(packet: packet, identity: identity, offset: offset))
            let first = packet.audioData.startIndex + offset * 2
            pcm.append(packet.audioData[first..<(first + frames * 2)])
        }

        mutating func detectSpeech(probeFrames: Int) -> Bool {
            guard !detectedSpeech else { return false }
            while frames - probedFrames >= probeFrames {
                let end = probedFrames + probeFrames
                let probe = pcm.subdata(in: (probedFrames * 2)..<(end * 2))
                probedFrames = end
                let activity = AudioSpeechActivityPolicy.evaluate(probe, sampleRate: 16_000, channels: 1)
                if activity.activeDuration > 0 {
                    detectedSpeech = true
                    return true
                }
            }
            return false
        }

        /// The wall clock can reach a full cadence with only the first
        /// syllable present. Start that cadence at the rise, retaining the
        /// microphone or Mac-audio prefix on its own original sample clock.
        mutating func locateOpening(lookback: inout Window?, cadence: Int) -> Int {
            guard !openingLocated, frames >= 9_600 else { return 0 }
            let step = 320  // 20 ms at 16 kHz
            var lead = 0
            var quietRun = 0, longestQuiet = 0
            while lead + step <= frames {
                let level = power(lead..<(lead + step))
                // An isolated low tick is neither a reliable onset nor a
                // reason to throw away the earlier quiet audio.
                if level >= 180 * 180 { break }
                if level >= 98 * 98, lead + 2 * step <= frames,
                   power((lead + step)..<(lead + 2 * step)) >= 98 * 98 { break }
                quietRun = level > 40 * 40 ? 0 : quietRun + step
                longestQuiet = max(longestQuiet, quietRun)
                lead += step
            }
            guard lead + step <= frames else { return 0 }
            // A quiet tail can cross the energy floor solely because we
            // shortened its denominator. Keep it on the original clock
            // until the full input is active. The normal quiet-voice path
            // still gets every sample, including the lookback.
            if lead > 0, !detectedSpeech,
               AudioSpeechActivityPolicy.evaluate(pcm, sampleRate: 16_000, channels: 1).isProbablySilence {
                return 0
            }
            let tail = pcm.subdata(in: (lead * 2)..<pcm.endIndex)
            guard !AudioSpeechActivityPolicy.evaluate(tail, sampleRate: 16_000, channels: 1).isProbablySilence
            else { return 0 }
            openingLocated = true
            guard lead > 0 else { return 0 }
            // A brief breath is part of the conversation. Wait for enough
            // speech to preview it, but keep the fixed cadence and sample
            // ranges of normal reads. With a noisy lead, still wait if a
            // full block would contain less than 550 ms of the new phrase.
            let ready = lead + 8_800
            let keep = Int(LiveDraftLookback.frameLimit)
            // Retaining an earlier quiet tail is not itself a new pause.
            // Shifting by every 20 ms of soft onset accumulates over a
            // conversation and changes later word boundaries.
            guard (lookback != nil && lead >= keep) || longestQuiet > keep || ready > cadence else {
                onsetThreshold = max(onsetThreshold, ready)
                return 0
            }
            let next = positions[0].sample + Int64(lead)
            guard let index = positions.lastIndex(where: { $0.sample <= next }) else { return 0 }
            // Save the entire contiguous prefix when any earlier part may
            // be a faint syllable. Never overwrite an uncertain old tail.
            if lead >= keep, !(lookback.map { Self.hasSignal($0.pcm, frames: $0.frames) } ?? false),
               !Self.hasSignal(pcm, frames: lead - keep) {
                lookback = slice((lead - keep)..<lead)
            } else if lookback != nil {
                lookback?.pcm.append(pcm.prefix(lead * 2))
            } else {
                lookback = slice(0..<lead)
            }
            let first = positions[index]
            positions.removeFirst(index)
            positions[0] = Position(packet: first.packet, identity: first.identity,
                                    offset: Int(next - first.identity.startSample))
            pcm = tail
            probedFrames = 0
            return lead
        }

        private static func hasSignal(_ data: Data, frames: Int) -> Bool {
            // Same per-frame floor as the quiet-voice detector. Test every
            // short region separately so a long pause cannot dilute a word.
            for start in stride(from: 0, to: frames, by: 320) {
                if power(data, start..<min(start + 320, frames)) > 40 * 40 { return true }
            }
            return false
        }

        func quietLookback(after ending: Int) -> Window? {
            let lookbackFrames = Int(LiveDraftLookback.frameLimit)
            let usualStart = max(ending, frames - lookbackFrames)
            guard usualStart < frames else { return nil }
            let earliest = max(ending, usualStart - lookbackFrames)
            let step = 320 // 20 ms at 16 kHz
            let sustained = 4 * step
            let minimumPower = Double(98 * 98)

            // A quiet activity block can still contain one syllable split
            // across its RMS bins. Keep a sustained rise as context for
            // later speech without admitting this block for recognition.
            for candidate in stride(from: earliest, through: usualStart, by: step) {
                let prior = max(ending, candidate - sustained)
                guard prior < candidate, candidate + sustained <= frames,
                      power(candidate..<(candidate + step)) >= minimumPower else { continue }
                let threshold = max(minimumPower, 4 * power(prior..<candidate))
                let rise = stride(from: candidate, to: candidate + sustained, by: step)
                guard rise.allSatisfy({ power($0..<($0 + step)) >= threshold }),
                      hasVaryingSignal(candidate..<(candidate + sustained)) else { continue }
                // A rise on the seam can begin part-way through the
                // previous hop. Only extend into it if it contains signal.
                let start = max(earliest, candidate - step)
                if candidate < usualStart || (start < candidate && power(start..<candidate) > 40 * 40) {
                    return slice(start..<frames)
                }
            }
            return slice(usualStart..<frames)
        }

        // On a possible extension only, check for variation after removing
        // DC and alternating-sample interference. Never filter decoder input.
        private func hasVaryingSignal(_ range: Range<Int>) -> Bool {
            pcm.withUnsafeBytes { bytes in
                let samples = bytes.bindMemory(to: Int16.self)
                var sum = 0.0, squares = 0.0
                for i in stride(from: range.lowerBound, to: range.upperBound - 1, by: 2) {
                    let value = (Double(samples[i]) + Double(samples[i + 1])) / 2
                    sum += value
                    squares += value * value
                }
                let count = Double(range.count / 2)
                return squares - sum * sum / count > count * 40 * 40
            }
        }

        func slice(_ range: Range<Int>) -> Window {
            let first = positions[0]
            let sample = first.sample + Int64(range.lowerBound)
            let position = positions.last { $0.sample <= sample } ?? first
            return Window(pcm: pcm.subdata(in: (range.lowerBound * 2)..<(range.upperBound * 2)),
                          first: position.packet, identity: position.identity, offset: sample - position.identity.startSample)
        }

        // An audible run can fade into a trough at the very end of a
        // cadence. There is no right shoulder in this block to prove a
        // pause. Publish through the fade now, holding just its last 50 ms
        // until we can distinguish an ending from the next word.
        private func power(_ range: Range<Int>) -> Double { Self.power(pcm, range) }

        private static func power(_ pcm: Data, _ range: Range<Int>) -> Double {
            pcm.withUnsafeBytes { bytes in
                let samples = bytes.bindMemory(to: Int16.self)
                var sum = 0.0
                for i in range {
                    let value = Double(samples[i])
                    sum += value * value
                }
                return sum / Double(range.count)
            }
        }

        func fadingLead(untilLimit: Int) -> Window? {
            guard (1_920...Self.maximumSoftEndingFrames).contains(untilLimit),
                  frames >= 3_200 else { return nil }
            let floor = power((frames - 480)..<frames)
            guard floor <= 180 * 180 else { return nil }
            let shoulder = power((frames - 1_920)..<(frames - 480))
            let crest = power((frames - 3_200)..<(frames - 1_920))
            guard crest >= 180 * 180, crest >= 4 * shoulder, shoulder > 9 * floor else { return nil }
            return slice((frames - 800)..<frames)
        }

        func sustainedRise(through limit: Int) -> Bool {
            guard limit >= 1_920, frames >= limit else { return false }
            // A brief sound that finishes before the cap still belongs to
            // the opening. Require a rise sustained across the remaining
            // 120–200 ms, independent of callback size. A strong consonant
            // can lift the last third even when it ends well before the cap.
            guard power((limit - 320)..<limit) >= 180 * 180 else { return false }
            let step = limit / 3
            return power(0..<step) >= 180 * 180 &&
                power(step..<(step * 2)) >= 180 * 180 &&
                power((step * 2)..<limit) >= 180 * 180
        }

        /// Cut between words when a measured pause is available near the bound.
        /// A short ending with no proven pause runs to the hard limit. For a
        /// longer block, the quietest interval is still the fallback split.
        func cut(remaining: Int, cadence: Int) -> Int? {
            let upper = min(remaining, frames)
            guard upper > 0 else { return 0 }
            let lower = max(0, remaining - cadence / 2)
            guard lower < upper else { return remaining <= frames ? upper : nil }
            let step = 160 // 10 ms at 16 kHz
            var best = upper
            var energy = Double.greatestFiniteMagnitude
            var pause: Int?
            pcm.withUnsafeBytes { bytes in
                let samples = bytes.bindMemory(to: Int16.self)
                // Scan backwards as before. Prefer a sustained dip between two
                // audible runs over a single, quieter dropout within a word.
                // All positions are inside the same unpublished prefix.
                var end = upper
                var right = 0, quiet = 0, longest = 0, left = 0
                var quietEnd = upper, ramp = 0
                while end >= lower + step {
                    let region = (end - step)..<end
                    let value = region.reduce(0.0) { sum, index in
                        let sample = Double(samples[index])
                        return sum + sample * sample
                    } / Double(step)
                    if value < energy {
                        energy = value
                        best = end - step / 2
                    }
                    if value >= 640 * 640 {
                        if ramp > 0 && quiet == 0 { right = 0 }
                        ramp = 0
                        if quiet > 0 {
                            left += 1
                            if left == 3 {
                                if quiet >= 12, quiet > longest {
                                    longest = quiet
                                    pause = quietEnd - quiet * step / 2
                                }
                                right = left
                                quiet = 0
                            }
                        } else {
                            right += 1
                        }
                    } else if value <= 180 * 180 && right >= 3 && left == 0 && (quiet == 0 || ramp == 0) {
                        if quiet == 0 { quietEnd = end }
                        ramp = 0
                        quiet += 1
                    } else if value > 180 * 180 && right >= 3 && left == 0 && ramp < 2 {
                        // Allow up to 20 ms of fade on each shoulder. Neither
                        // shoulder contributes to the duration of the pause.
                        ramp += 1
                    } else {
                        right = 0
                        quiet = 0
                        ramp = 0
                    }
                    if quiet == 0 { left = 0 }
                    end -= step
                }
            }
            if let pause { return pause }
            // Before the hard limit only a proven pause can close the passage.
            guard remaining <= frames else { return nil }
            if remaining <= Self.maximumSoftEndingFrames {
                // The quietest 10 ms may still be speech. Keep a voiced
                // ending with its context. Split early only on a quiet lead
                // followed by a rise, using the same fixed prefix for both
                // the immediate reservation and the completed window.
                guard best < step, upper >= step * 4,
                      AudioSpeechActivityPolicy.evaluate(pcm.prefix(step * 2),
                          sampleRate: 16_000, channels: 1).isProbablySilence,
                      !AudioSpeechActivityPolicy.evaluate(pcm.prefix(upper * 2),
                          sampleRate: 16_000, channels: 1).isProbablySilence else { return upper }
            }
            // A new phrase can rise immediately past the last submitted
            // boundary. If the softest voiced hop is in the opening 40 ms
            // and the final 120 ms sustain a 3 dB rise, keep that whole
            // rise together. Do not decode the previous passage again for
            // a few extra samples or move a single dropout between words.
            let shoulder = 4 * step
            if lower == 0, upper > Self.maximumSoftEndingFrames,
               energy >= 640 * 640, best < shoulder,
               power((upper - 3 * shoulder)..<upper) >= 2 * power(0..<shoulder),
               (1...3).allSatisfy({ band in
                   let start = upper - band * shoulder
                   return power(start..<(start + shoulder)) >= 2 * energy
               }) {
                return 0
            }
            // A relative minimum within sustained speech is still speech.
            // Use the full passage when even its softest sample bin meets
            // the voiced shoulder threshold used by the pause detector.
            return energy < 640 * 640 && best < upper - step ? best : upper
        }

        /// A fading word can extend just beyond 4.8 s. Carry real samples
        /// through the 5 s boundary, without opening a new silent passage.
        func softEnding(remaining: Int) -> Int? {
            guard remaining > 0, remaining <= Self.maximumSoftEndingFrames else { return nil }
            // There is no next passage to carry a rise in a quiet block.
            // An early reservation must wait if an audible continuation
            // could give that same prefix to the next passage instead.
            let count = min(remaining, frames)
            guard count > 0, pcm.prefix(count * 2).contains(where: { $0 != 0 }) else { return nil }
            return count
        }
    }

    /// One pending revision per passage. A newer cumulative hypothesis covers
    /// the older one's samples. It cannot evict a different completed passage
    /// merely because the decoder is still returning a previous revision.
    private final class PendingWindows {
        let id = UUID()
        var windows: [Window] = []
        // As before, one reserved turn plus two queued passages per source.
        // Keep the wider revision eligible for its own permit if this wait expires.
        private(set) var selected: Window?
        var failed = false
        let wake = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))

        func reserve() {
            selected = windows.removeFirst()
        }

        /// Only take the longer revision once admission succeeds. After this
        /// point selected and its completion belong to the actual native call.
        func takeWiderRevision() -> Bool {
            guard let next = windows.first, selected?.withdrawIfCovered(by: next) == true else { return false }
            selected = windows.removeFirst()
            return true
        }

        func finish(_ update: VoiceRecognitionUpdate? = nil) {
            let completion = selected?.completion
            selected = nil
            completion?(update)
        }

        func put(_ window: Window) -> Bool {
            let displaced: Bool
            if let previous = windows.last, previous.withdrawIfCovered(by: window) {
                windows.removeLast()
                displaced = true
            } else {
                displaced = windows.count == 2
                if displaced {
                    // Spare-capacity probes must never displace an audible passage.
                    if window.quietOnly, windows.first?.quietOnly != true {
                        window.completion?(nil)
                        return false
                    }
                    windows.removeFirst().completion?(nil)
                }
            }
            windows.append(window)
            wake.continuation.yield(())
            return displaced
        }

        func discard() {
            failed = true
            clear()
        }

        func clear() {
            finish()
            for window in windows { window.completion?(nil) }
            windows.removeAll()
        }
    }

    func run(input: AsyncStream<CapturedAudio>,
             receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try await model.acquire()
        let work = PendingWindows()
        pendingWindows = work
        defer { closeWarmPreview(); pendingWindows = nil }
        let signal = work.wake.continuation
        let assembly = Task {
            do {
                try await assemble(input, into: work)
                signal.finish()
            } catch {
                work.discard()
                signal.finish(throwing: error)
            }
        }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await receive(.ready)
                for try await _ in work.wake.stream {
                    while !work.windows.isEmpty {
                        try Task.checkCancellation()
                        work.reserve()
                        try await process(pending: work, receive: receive)
                    }
                }
                try Task.checkCancellation()
            } onCancel: {
                assembly.cancel()
                signal.finish(throwing: CancellationError())
            }
        } catch {
            assembly.cancel()
            work.discard()
            signal.finish()
            await assembly.value
            await model.release()
            throw error
        }
        await assembly.value
        await model.release()
    }

    private func assemble(_ input: AsyncStream<CapturedAudio>, into work: PendingWindows) async throws {
        let scheduler = governor as? any LivePreviewSpeechScheduling
        // Match the speech activity policy's 250 ms RMS window. Give an
        // automatic saved decoder time to return its permit while PCM builds.
        let probeFrames = min(windowFrames, 4_000)
        var block = Block()
        var passage: Window?
        var quietTail: Window?
        var fadingLead: Window?
        var submittedThrough: Int64?
        var previous: LiveAudioSampleIdentity?
        var priorAdmission: NativeMutationFence?
        var priorWindowGrant: NativeMutationFence?
        var assemblyRevision = pressureRevision
        var pressureTail = LiveDraftLookback()

        func resetPassage() {
            block = Block()
            passage = nil
            quietTail = nil
            fadingLead = nil
            submittedThrough = nil
        }

        func submitPassage(_ complete: Window? = nil) {
            guard assemblyRevision == pressureRevision, !pausedForPressure,
                  var output = complete ?? passage, output.end != submittedThrough, !work.failed else { return }
            submittedThrough = output.end
            metrics.speechLikeWindows += 1
            output.excerptLane = priorWindowGrant
            output.completion = windowObserver?(output.identity, output.start..<output.end, output.pcm,
                                                output.first.systemAudioAdmission)
            if work.put(output) { metrics.supersededPendingWindows += 1 }
        }

        func append(_ window: Window, quiet: Bool) {
            let quietOnly = quiet && (passage?.quietOnly ?? true)
            if passage == nil { passage = window } else { passage?.pcm.append(window.pcm) }
            passage?.quietOnly = quietOnly
        }

        // Once the hard limit is present, cut() reads only that immutable
        // prefix. A file can commit before the rest of this block arrives.
        // Submit the exact input now if even a silent remainder would open
        // the normal activity gate. No padding ever reaches the decoder.
        func offerCompleteEnding(previousFrames: Int) async {
            guard block.frames < windowFrames, var output = passage,
                  assemblyRevision == pressureRevision, !pausedForPressure, !Task.isCancelled,
                  !work.failed else { return }
            let remaining = Self.maximumPassageSamples - output.frames
            guard previousFrames < remaining, remaining <= block.frames,
                  let cut = block.cut(remaining: remaining, cadence: windowFrames), cut > 0 else { return }
            var floor = block.pcm
            floor.append(Data(count: 2 * (windowFrames - block.frames)))
            if AudioSpeechActivityPolicy.evaluate(floor, sampleRate: 16_000, channels: 1).isProbablySilence {
                guard block.softEnding(remaining: remaining) == cut else { return }
            } else {
                output.quietOnly = false
                if !block.detectedSpeech { await notifyScheduler(block) }
            }
            output.pcm.append(block.pcm.prefix(cut * 2))
            // Leave assembly intact for the next onset. submittedThrough
            // suppresses the identical input when consume() closes the block.
            submitPassage(output)
        }

        func notifyScheduler(_ block: Block) async {
            guard let scheduler, assemblyRevision == pressureRevision, !pausedForPressure,
                  !Task.isCancelled, !work.failed else { return }
            guard let packet = block.positions.first?.packet else { return }
            do { _ = try admission(for: packet) } catch { return }
            if let local = scheduler as? BackgroundProcessingGovernor, let route = currentWarmRoute() {
                await local.localPreviewSpeechWindowArrived(requiring: route, source: source)
            } else {
                await scheduler.livePreviewSpeechWindowArrived()
            }
        }

        // At most one speculative read on a new passage. Keep the untouched
        // activity block for the normal cumulative revision and its saving
        // grant. A speculative read never evicts work or supplies saved text.
        func offerOnset(previousFrames: Int) {
            // A brief lead can put this optional read closer to the next
            // cadence. Take that turn only when the decoder is idle.
            let delayed = passage == nil && block.onsetThreshold > 9_600
            guard windowFrames - block.frames >= (delayed ? 3_200 : 6_400), block.detectedSpeech,
                  assemblyRevision == pressureRevision, !pausedForPressure, !Task.isCancelled,
                  work.windows.isEmpty, !work.failed else { return }
            // A five-second cut can leave almost a full window of speech.
            // Its first normal revision otherwise waits an entire extra block.
            // Cross the ordinary context threshold once, with evidence that
            // speech continues and enough time left to help before the next tick.
            let threshold: Int
            if let passage {
                guard passage.frames < windowFrames, submittedThrough == passage.start,
                      !passage.quietOnly, work.selected == nil else { return }
                threshold = max(probeFrames, windowFrames - passage.frames)
            } else {
                threshold = block.onsetThreshold
            }
            guard previousFrames < threshold, block.frames >= threshold,
                  !AudioSpeechActivityPolicy.evaluate(block.pcm, sampleRate: 16_000, channels: 1).isProbablySilence
            else { return }
            if let passage {
                // The previous block may only have been loud BEFORE the cut.
                // Check the carried samples themselves and require a sustained
                // continuation. A single click cannot open this extra turn.
                guard !AudioSpeechActivityPolicy.evaluate(passage.pcm, sampleRate: 16_000, channels: 1).isProbablySilence,
                      block.sustainedRise(through: probeFrames) else { return }
            }
            var onset: Window
            if var prefix = passage ?? quietTail {
                prefix.pcm.append(block.pcm)
                onset = prefix
            } else {
                onset = block.slice(0..<block.frames)
            }
            onset.onlyIfIdle = passage != nil || delayed
            onset.excerptLane = priorWindowGrant
            metrics.onsetPreviews += 1
            _ = work.put(onset)
        }

        func consume(_ block: Block) async {
            // An EOF or permission change before the cap can only extend
            // the old revision. Never carry a lead across a new grant.
            fadingLead = nil
            let activity = AudioSpeechActivityPolicy.evaluate(block.pcm, sampleRate: 16_000, channels: 1)
            // Detect on the original samples. Do not pad a short probe or
            // feed the lookback twice.
            if activity.isProbablySilence && !AudioSpeechActivityPolicy.hasQuietVoicePattern(
                block.pcm, sampleRate: 16_000, channels: 1, activity: activity) {
                metrics.quietWindows += 1
                let remaining = Self.maximumPassageSamples - (passage?.frames ?? 0)
                let ending = block.softEnding(remaining: remaining) ?? 0
                if ending > 0 { append(block.slice(0..<ending), quiet: true) }
                submitPassage()
                passage = nil
                quietTail = block.quietLookback(after: ending)
                return
            }
            if !block.detectedSpeech && !activity.isProbablySilence {
                // A short final block can become audible before a full probe.
                await notifyScheduler(block)
            }
            if let prefix = quietTail { append(prefix, quiet: true); quietTail = nil }
            let remaining = Self.maximumPassageSamples - (passage?.frames ?? 0)
            if let cut = block.cut(remaining: remaining, cadence: windowFrames) {
                if cut > 0 { append(block.slice(0..<cut), quiet: activity.isProbablySilence) }
                submitPassage()
                passage = nil
                if cut < block.frames {
                    // All the signal may have belonged to the completed
                    // passage. Never ask the model for words from digital
                    // zeros. Keep the usual lookback if speech resumes.
                    if block.pcm.suffix((block.frames - cut) * 2).contains(where: { $0 != 0 }) {
                        append(block.slice(cut..<block.frames), quiet: activity.isProbablySilence)
                    } else {
                        let start = max(cut, block.frames - Int(LiveDraftLookback.frameLimit))
                        quietTail = block.slice(start..<block.frames)
                    }
                }
            } else {
                append(block.slice(0..<block.frames), quiet: activity.isProbablySilence)
                if block.frames == windowFrames, var opening = passage,
                   let lead = block.fadingLead(untilLimit: remaining - block.frames) {
                    opening.pcm.removeLast(lead.pcm.count)
                    submitPassage(opening)
                    fadingLead = lead
                    return
                }
            }
            if let passage, passage.frames >= windowFrames { submitPassage() }
        }

        for await packet in input {
            try Task.checkCancellation()
            guard packet.source == self.source, self.source.isNativeCaptureTrack,
                  packet.sampleRate == 16_000, packet.channels == 1,
                  let source = packet.sampleIdentity, source.isValid,
                  packet.audioData.count == source.sampleCount * 2 else { throw VoiceRecognitionError.invalidInput }
            let fence = try admission(for: packet)
            if previous != nil, priorAdmission !== fence { throw VoiceRecognitionError.discontinuity }
            priorAdmission = fence
            if let previous, previous.recordingGeneration != source.recordingGeneration ||
               previous.continuityID != source.continuityID || previous.approximateOrigin != source.approximateOrigin ||
               previous.startSample + previous.sampleCount != source.startSample { throw VoiceRecognitionError.discontinuity }
            // Opting in starts permission at the next captured packet. Finish the
            // earlier Live passage and start a fresh one, including its lookback.
            // Reinstalling the observer with the same capture grant has no effect.
            // The excerpt queue tracks microphone hardware separately. Its
            // output parameter is exclusively the Mac playback permission.
            let currentWindowGrant = windowGrant?(source, packet.systemAudioAdmission)
            if assemblyRevision != pressureRevision {
                resetPassage()
                assemblyRevision = pressureRevision
            }
            if previous != nil, currentWindowGrant !== priorWindowGrant {
                closeWarmPreview()
                if block.frames > 0 { await consume(block) }
                submitPassage()
                resetPassage()
                pressureTail = LiveDraftLookback()
            }
            priorWindowGrant = currentWindowGrant
            previous = source
            if pausedForPressure {
                pressureTail.append(packet)
                metrics.pausedFrames += source.sampleCount
                continue
            }
            // Replay the last 400 ms once, on the still-authorised capture
            // clock. Paused middle audio remains in the original recording.
            if let prefix = pressureTail.packet(), let identity = prefix.sampleIdentity {
                let count = min(Int(identity.sampleCount), windowFrames - 1)
                if count > 0 {
                    block.append(prefix, identity: identity, from: Int(identity.sampleCount) - count, frames: count)
                }
                pressureTail = LiveDraftLookback()
            }
            var frame = 0
            while frame < source.sampleCount, assemblyRevision == pressureRevision, !pausedForPressure {
                // A large producer callback can span the entire speculative
                // turn. Visit the threshold before appending the remainder.
                let alignOpening = passage == nil && windowFrames >= 16_000 && scheduler != nil
                let limit = alignOpening && quietTail != nil && block.frames < 9_600 ? 9_600 : windowFrames
                let take = min(limit - block.frames, Int(source.sampleCount) - frame)
                block.append(packet, identity: source, from: frame, frames: take)
                frame += take
                var previousFrames = block.frames - take
                if alignOpening,
                   (previousFrames < 9_600 && block.frames >= 9_600) || block.frames == windowFrames {
                    let shifted = block.locateOpening(lookback: &quietTail, cadence: windowFrames)
                    previousFrames = max(0, previousFrames - shifted)
                }
                if scheduler != nil, block.detectSpeech(probeFrames: probeFrames) {
                    await notifyScheduler(block)
                }
                if let lead = fadingLead, let opening = passage {
                    let limit = Self.maximumPassageSamples - opening.frames
                    if block.frames >= limit {
                        fadingLead = nil
                        if block.sustainedRise(through: limit) {
                            // The prefix has already been submitted. Move the
                            // unsubmitted samples and their original clock.
                            passage = lead
                            passage?.quietOnly = true
                        }
                    }
                }
                await offerCompleteEnding(previousFrames: previousFrames)
                offerOnset(previousFrames: previousFrames)
                if block.frames == windowFrames {
                    await consume(block)
                    block = Block()
                }
            }
        }
        try Task.checkCancellation()
        if block.frames > 0 { await consume(block) }
        submitPassage()
    }

    private func admission(for packet: CapturedAudio) throws -> NativeMutationFence? {
        if source == .system {
            guard let fence = packet.systemAudioAdmission else { throw CancellationError() }
            try fence.withAdmission {}
            return fence
        }
        guard packet.systemAudioAdmission == nil else { throw VoiceRecognitionError.invalidInput }
        try packet.microphoneRouteAdmission?.withAdmission {}
        return packet.microphoneRouteAdmission
    }

    private func process(pending: PendingWindows,
                         receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        defer { pending.finish() }
        let revision = pressureRevision, runID = pending.id
        let update = try await model.withTurn(for: source, onlyIfIdle: pending.selected?.onlyIfIdle == true) {
            try await self.infer(runID: runID, revision: revision)
        }
        try Task.checkCancellation()
        guard revision == pressureRevision, !pausedForPressure, let update,
              pending === pendingWindows, let audible = pending.selected, !pending.failed else { return }
        do { _ = try admission(for: audible.first) } catch {
            metrics.privacyRevoked += 1
            return
        }
        pending.finish(update)
        try await receive(.update(update))
        metrics.submittedResults += 1
    }

    private func infer(runID: UUID, revision: Int) async throws -> VoiceRecognitionUpdate? {
        guard revision == pressureRevision, !pausedForPressure, let work = pendingWindows,
              work.id == runID, let first = work.selected?.first else { return nil }
        let fence: NativeMutationFence?
        do { fence = try admission(for: first) } catch {
            metrics.privacyRevoked += 1
            return nil
        }
        let permit: BackgroundProcessingPermit?
        let foreground: Bool
        if work.selected?.quietOnly == true || work.selected?.onlyIfIdle == true {
            foreground = false
            permit = try await (governor as? any LivePreviewSpeechScheduling)?.tryAcquireQuietPreview()
        } else if let local = governor as? BackgroundProcessingGovernor,
                  let route = currentWarmRoute(), isBundledCPU(await model.status),
                  let turn = try await local.tryAcquireForegroundPreview(requiring: route, source: source) {
            foreground = true
            permit = turn
        } else {
            foreground = false
            permit = try await acquireForPreview()
        }
        guard let permit else { metrics.admissionDeferred += 1; return nil }
        guard revision == pressureRevision, !pausedForPressure, work === pendingWindows,
              !work.failed else {
            await governor.release(permit)
            return nil
        }
        if work.takeWiderRevision() { metrics.supersededPendingWindows += 1 }
        guard let audible = work.selected else {
            await governor.release(permit)
            return nil
        }
        activePermit = permit
        defer { activePermit = nil }
        metrics.inferenceStarted += 1
        let began = AudioCaptureClock.nowNanos()
        let update: VoiceRecognitionUpdate?
        do {
            update = try await withTaskCancellationHandler {
                try await BackgroundProcessingContext.$permit.withValue(permit) {
                    try BackgroundProcessingContext.checkCancellation()
                    try fence?.withAdmission {}
                    let value = try await self.recognize(audible, admission: fence, keepDecoder: foreground)
                    try BackgroundProcessingContext.checkCancellation()
                    return value
                }
            } onCancel: { permit.cancellation.cancel() }
        } catch {
            await governor.release(permit)
            try Task.checkCancellation()
            closeWarmPreview()
            if let fence, (try? fence.withAdmission { true }) != true {
                metrics.privacyRevoked += 1
                return nil
            }
            if error is CancellationError { metrics.governorCancelled += 1; return nil }
            throw error
        }
        await governor.release(permit)
        try Task.checkCancellation()
        metrics.inferenceCompleted += 1
        let milliseconds = Double(AudioCaptureClock.nowNanos() - began) / 1_000_000
        metrics.maximumInferenceMilliseconds = max(milliseconds, metrics.maximumInferenceMilliseconds ?? 0)
        if let fence, !audible.quietOnly, milliseconds < 250, includedPreviewModel != nil,
           isBundledCPU(await model.status), revision == pressureRevision, !pausedForPressure,
           work === pendingWindows, !work.failed, (try? fence.withAdmission { true }) == true {
            warmPreview = (currentWarmRoute() ?? NativeMutationFence(requiring: fence), .now)
        } else if !audible.quietOnly {
            closeWarmPreview()
        }
        guard let update else { metrics.blankResults += 1; return nil }
        if Self.isDecoderLoop(update.text, frames: audible.pcm.count / 2, sampleRate: audible.identity.sampleRate) {
            metrics.rejectedDecoderLoops += 1
            return nil
        }
        return update
    }

    /// Reject only a physically implausible burst from ONE decode. Normal rates,
    /// short stutters, and repeated words from distinct windows never qualify.
    /// Keep the existing Live prefix and leave the original available for review.
    static func isDecoderLoop(_ text: String, frames: Int, sampleRate: Int) -> Bool {
        guard frames > 0, sampleRate > 0 else { return false }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count >= 16, Double(words.count) * Double(sampleRate) > 10 * Double(frames) else { return false }
        let tokens = words.map { word -> String in
            let token = word.lowercased().trimmingCharacters(in: .punctuationCharacters)
            return token.rangeOfCharacter(from: .alphanumerics) != nil ? token : ""
        }
        // Punctuation-only tokens can break a phrase, but cannot raise the speech rate.
        let spoken = tokens.reduce(0) { $0 + ($1.isEmpty ? 0 : 1) }
        guard spoken >= 16, Double(spoken) * Double(sampleRate) > 10 * Double(frames) else { return false }
        for period in 1...8 {
            var matched = 0
            for i in period..<tokens.count {
                guard !tokens[i].isEmpty, tokens[i] == tokens[i - period] else { matched = 0; continue }
                matched += 1
                // The initial phrase plus at least three exact consecutive copies.
                if matched + period >= max(16, 4 * period) { return true }
            }
        }
        return false
    }

    private func acquireForPreview() async throws -> BackgroundProcessingPermit? {
        let governor = self.governor, timeout = admissionTimeout
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let acquire = Task { try await governor.acquire(.livePreview) }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            acquire.cancel()
        }
        do {
            let permit = try await withTaskCancellationHandler {
                try await acquire.value
            } onCancel: { acquire.cancel() }
            timer.cancel()
            await timer.value
            guard !Task.isCancelled, !permit.cancellation.isCancelled, ContinuousClock.now < deadline else {
                await governor.release(permit)
                try Task.checkCancellation()
                return nil
            }
            return permit
        } catch {
            timer.cancel()
            await timer.value
            try Task.checkCancellation()
            if error is CancellationError || error is BackgroundProcessingAdmissionError { return nil }
            throw error
        }
    }

    private func recognize(_ window: Window, admission: NativeMutationFence?, keepDecoder: Bool) async throws -> VoiceRecognitionUpdate? {
        let source = window.identity
        // Very short raised previews sometimes return no words. Leave
        // the opening alone. After 2.4 s use the same single model call
        // with a gentle lift only on consistently quiet passages.
        let analysis = window.quietOnly && window.frames >= 38_400
            ? AudioEnhancer.quietPreviewCopy(window.pcm) : window.pcm
        let appended = AudioCaptureClock.nowNanos()
        let result = try await model.transcribe(analysis, admission: admission, keepDecoder: keepDecoder)
        let returned = AudioCaptureClock.nowNanos()
        try Task.checkCancellation()
        // Decide before the update reaches Live, captions, or the excerpt ledger.
        // Publishing a hidden cue would otherwise displace the visible prefix.
        guard let text = TranscriptDisplayText.spokenWords(result.text) else { return nil }
        let anchor = window.first.clockAnchor?.advanced(byFrames: window.offset, sampleRate: source.sampleRate)
        let start = source.startSample + window.offset
        let timing = LivePreviewRecognitionTiming(tapContinuousNanos: anchor?.sampleContinuousNanos,
            callbackContinuousNanos: anchor?.callbackContinuousNanos, appendContinuousNanos: appended,
            partialContinuousNanos: returned, uncertaintyNanos: anchor?.uncertaintyNanos)
        // This range describes the submitted original media, never token-level
        // timing, a spoken action or complete first-pass coverage.
        return .init(source: source, startSample: start, endSample: start + Int64(window.pcm.count / 2),
                     text: text, tokens: [], isFinal: false, timing: timing, excerptGrant: window.completion?.grant)
    }
}
