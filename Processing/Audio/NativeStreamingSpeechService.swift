import AVFoundation
import CoreMedia
import Foundation
import Shared
import Speech

/// One on-device recognizer for a shared microphone subscription. No microphone,
/// model download, file write or recording iterator is created here.
@available(macOS 26.0, *)
public actor NativeStreamingSpeechService: VoiceRecognitionProtocol {
    private let localeIdentifier: String
    private let audioSource: AudioSource
    private var running = false
    private var session: (id: UUID, analyzer: SpeechAnalyzer, identity: VoiceStreamIdentity)?
    private var finalizationTask: Task<Void, Never>?
    private var requestedThrough: Int64?

    /// Coalesces requests while capture keeps feeding the independent input task.
    /// The ordered result consumer, never this return, acknowledges coverage.
    public func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) async throws {
        try Task.checkCancellation()
        guard let session else { throw VoiceRecognitionError.unavailable }
        try session.identity.requireInput(source, through: throughSample)
        requestedThrough = max(requestedThrough ?? throughSample, throughSample)
        guard finalizationTask == nil else { return }
        let id = session.id
        finalizationTask = Task { await self.finalizeRequested(id: id) }
    }

    private func finalizeRequested(id: UUID) async {
        while !Task.isCancelled, let session, session.id == id, let through = requestedThrough {
            requestedThrough = nil
            do { try await session.analyzer.finalize(through: CMTime(value: through, timescale: 16_000)) }
            catch {
                // A failed analyser request is distinct from a successful one
                // whose ordered result has not yet reached the saved window.
                if !Task.isCancelled, !(error is CancellationError) {
                    NativeDraftReceipt.finalisationFailed(source: audioSource)
                }
                break
            }
        }
        if session?.id == id { finalizationTask = nil; requestedThrough = nil }
    }

    private func joinFinalization(id: UUID) async {
        guard session?.id == id else { return }
        let task = finalizationTask
        task?.cancel()
        await task?.value
        if session?.id == id { session = nil; finalizationTask = nil; requestedThrough = nil }
    }
    public init(localeIdentifier: String = "en-AU", source: AudioSource = .microphone) {
        self.localeIdentifier = localeIdentifier
        self.audioSource = source
    }

    #if DEBUG
    // The faster reporting mode can change the recognised words. The control
    // and comparison use the same converter, queue, timing and finalisation.
    // No preference or launch flag can select this in the recorded pipeline.
    private var comparisonModule: SpeechTranscriber?
    init(authoredComparison module: SpeechTranscriber) {
        localeIdentifier = "en-AU"
        audioSource = .microphone
        comparisonModule = module
    }
    #endif

    private static func exactLocale(_ identifier: String) async -> Locale? {
        let requested = Locale(identifier: identifier)
        return await SpeechTranscriber.supportedLocales.first {
            $0.identifier(.bcp47).caseInsensitiveCompare(requested.identifier(.bcp47)) == .orderedSame
        }
    }

    /// Read-only readiness for the timed streaming configuration used by both capture tracks.
    public static func hasInstalledAssets(localeIdentifier: String = "en-AU") async -> Bool {
        guard SpeechTranscriber.isAvailable, let locale = await exactLocale(localeIdentifier) else { return false }
        return await AssetInventory.status(forModules: [makeTranscriber(locale)]) == .installed
    }

    /// Explicit Settings action only. Recognition never initiates a download.
    public static func prepareAssets(localeIdentifier: String = "en-AU") async throws {
        try Task.checkCancellation()
        guard SpeechTranscriber.isAvailable,
              let locale = await exactLocale(localeIdentifier) else {
            throw VoiceRecognitionError.unavailable
        }
        _ = try await AssetInventory.reserve(locale: locale)
        let transcriber = makeTranscriber(locale)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        try Task.checkCancellation()
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw VoiceRecognitionError.missingAssets
        }
    }

    static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    public func run(input: AsyncStream<CapturedAudio>,
                    receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard !running else { throw VoiceRecognitionError.alreadyRunning }
        running = true
        defer { running = false }
        guard SpeechTranscriber.isAvailable,
              let locale = await Self.exactLocale(localeIdentifier) else {
            throw VoiceRecognitionError.unavailable
        }
        #if DEBUG
        let transcriber = comparisonModule ?? Self.makeTranscriber(locale)
        #else
        let transcriber = Self.makeTranscriber(locale)
        #endif
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw VoiceRecognitionError.missingAssets
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw VoiceRecognitionError.unavailable
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .utility, modelRetention: .whileInUse))
        let (events, eventContinuation) = AsyncThrowingStream<VoiceRecognitionEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let identity = VoiceStreamIdentity()
        let timing = LiveSpeechTimingLedger()
        let nativeInput = LiveSpeechAnalyzerInput(input: input, format: format, audioSource: audioSource,
                                                  identity: identity, timing: timing)
        let sessionID = UUID()
        session = (sessionID, analyzer, identity)
        // Finalization is read from the same ordered result consumer below.
        // Analyzer callbacks can race that consumer and must never confirm text.
        do {
            try await analyzer.prepareToAnalyze(in: format)
            try Task.checkCancellation()
            try await receive(.ready)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await event in events { try await receive(event) }
                }
                group.addTask {
                    do {
                        for try await result in transcriber.results {
                            try Task.checkCancellation()
                            guard let source = identity.get() else { throw VoiceRecognitionError.invalidInput }
                            let partialNanos = AudioCaptureClock.nowNanos()
                            var update = try Self.convertResult(result, source: source)
                            update.timing = timing.result(startSample: update.startSample, receivedAt: partialNanos)
                            if case .dropped = eventContinuation.yield(.update(update)) {
                                throw VoiceRecognitionError.droppedInput
                            }
                            if result.resultsFinalizationTime.isNumeric {
                                let through = CMTimeConvertScale(result.resultsFinalizationTime,
                                    timescale: 16_000, method: .roundTowardZero).value
                                guard through <= (identity.lastEnd() ?? -1) else { throw VoiceRecognitionError.invalidInput }
                                if through >= source.startSample, case .dropped = eventContinuation.yield(.finalized(
                                    recordingGeneration: source.recordingGeneration,
                                    continuityID: source.continuityID, throughSample: through)) {
                                    throw VoiceRecognitionError.droppedInput
                                }
                            }
                        }
                        eventContinuation.finish()
                    } catch {
                        eventContinuation.finish(throwing: error)
                        throw error
                    }
                }
                group.addTask {
                    do {
                        let last = try await analyzer.analyzeSequence(nativeInput)
                        try Task.checkCancellation()
                        if let last {
                            try await analyzer.finalizeAndFinish(through: last)
                            if last.isNumeric, let end = identity.lastEnd() {
                                identity.setCompletedThrough(min(end, CMTimeConvertScale(last,
                                    timescale: 16_000, method: .roundTowardZero).value))
                            }
                        }
                        else { await analyzer.cancelAndFinishNow() }
                    } catch {
                        await analyzer.cancelAndFinishNow()
                        throw error
                    }
                }
                do { while try await group.next() != nil {} }
                catch {
                    eventContinuation.finish(throwing: error)
                    group.cancelAll()
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
            }
            await joinFinalization(id: sessionID)
            try Task.checkCancellation()
            // Only successful, joined analyzer completion may settle the tail.
            // Result-stream termination alone can also follow native failure.
            if let source = identity.get(), let through = identity.completedThrough(), through >= source.startSample {
                try await receive(.finalized(recordingGeneration: source.recordingGeneration,
                    continuityID: source.continuityID, throughSample: through))
            }
        } catch {
            eventContinuation.finish(throwing: error)
            await analyzer.cancelAndFinishNow()
            await joinFinalization(id: sessionID)
            if Task.isCancelled { throw CancellationError() }
            let nsError = error as NSError
            if nsError.domain == SFSpeechErrorDomain, nsError.code == SFSpeechError.Code.insufficientResources.rawValue {
                throw VoiceRecognitionError.insufficientResources
            }
            throw error
        }
    }

    private static func convertResult(_ result: SpeechTranscriber.Result,
                                      source: LiveAudioSampleIdentity) throws -> VoiceRecognitionUpdate {
        try convertTranscript(result.text, range: result.range, source: source, isFinal: result.isFinal)
    }

    static func convertTranscript(_ transcript: AttributedString, range: CMTimeRange,
                                  source: LiveAudioSampleIdentity, isFinal: Bool) throws -> VoiceRecognitionUpdate {
        func sample(_ time: CMTime) throws -> Int64 {
            guard time.isNumeric, time.timescale > 0 else { throw VoiceRecognitionError.invalidInput }
            let value = CMTimeConvertScale(time, timescale: 16_000, method: .roundHalfAwayFromZero).value
            guard value >= 0 else { throw VoiceRecognitionError.invalidInput }
            return value
        }
        let start = try sample(range.start)
        let end = try sample(CMTimeRangeGetEnd(range))
        var transcriptRuns = NativeSpeechRuns(start: start, end: end)
        for run in transcript.runs {
            let text = String(transcript[run.range].characters)
            if !text.allSatisfy({ $0.isWhitespace }), let time = run.audioTimeRange {
                try transcriptRuns.append(text, start: sample(time.start), end: sample(CMTimeRangeGetEnd(time)))
            } else {
                transcriptRuns.append(text)
            }
        }
        return .init(source: source, startSample: start, endSample: end,
            text: String(transcript.characters), tokens: transcriptRuns.tokens, isFinal: isFinal)
    }
}

/// Preserve the native text separately from its timing. A change in a Speech
/// attribute need not indicate a new word or provide a new sample boundary.
struct NativeSpeechRuns {
    private let start: Int64
    private let end: Int64
    private struct Piece {
        var text: String
        var bounds: Range<Int64>?
    }

    private var pieces: [Piece] = []
    private var spacing = ""

    init(start: Int64, end: Int64) {
        self.start = start
        self.end = end
    }

    mutating func append(_ text: String, start lower: Int64? = nil, end upper: Int64? = nil) {
        // Spaces can have a separate (even untimed) attribute run. Keep the
        // original UTF-16 offsets without inventing a sample for a space.
        if text.allSatisfy({ $0.isWhitespace }) {
            spacing += text
            return
        }
        var bounds: Range<Int64>?
        if let lower, let upper, lower >= start, lower < upper, upper <= end {
            bounds = lower..<upper
        }
        if let last = pieces.indices.last, spacing.isEmpty,
           pieces[last].text.last?.isWhitespace == false, text.first?.isWhitespace == false {
            // An attribute split inside a word must never allow that word's
            // tail to become a standalone marker or a new recording's text.
            // Equal ranges can represent two attributes on the same word.
            let previous = pieces[last].bounds
            if let previous, let bounds,
               previous.upperBound <= bounds.lowerBound || previous == bounds {
                pieces[last].bounds = previous.lowerBound..<bounds.upperBound
            } else {
                pieces[last].bounds = nil
            }
            pieces[last].text += text
        } else {
            pieces.append(Piece(text: spacing + text, bounds: bounds))
            spacing = ""
        }
    }

    var tokens: [VoiceTimedToken] {
        pieces.indices.map { i in
            let piece = pieces[i]
            let text = i == pieces.count - 1 ? piece.text + spacing : piece.text
            // Untimed speech has only enclosing utterance timing. It cannot
            // supply a precise edge even when its text matches a trigger.
            return VoiceTimedToken(text: text, startSample: piece.bounds?.lowerBound ?? start,
                endSample: piece.bounds?.upperBound ?? end,
                hasStartBoundary: piece.bounds != nil, hasEndBoundary: piece.bounds != nil)
        }
    }
}

final class VoiceStreamIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var source: LiveAudioSampleIdentity?
    private var end: Int64?
    private var completed: Int64?
    /// Read identity and progress together. Late delivery is recoverable.
    /// A different recording, clock or route must never authorise a request.
    func requireInput(_ request: LiveAudioSampleIdentity, through sample: Int64) throws {
        guard request.isValid, sample > request.startSample else { throw VoiceRecognitionError.invalidInput }
        lock.lock()
        defer { lock.unlock() }
        guard let source else { throw VoiceRecognitionError.inputPending }
        guard source.recordingGeneration == request.recordingGeneration,
              source.continuityID == request.continuityID, source.sampleRate == request.sampleRate,
              source.approximateOrigin == request.approximateOrigin else { throw VoiceRecognitionError.invalidInput }
        guard let end, sample <= end else { throw VoiceRecognitionError.inputPending }
    }

    func completedThrough() -> Int64? { lock.lock(); defer { lock.unlock() }; return completed }
    func setCompletedThrough(_ value: Int64) { lock.lock(); completed = value; lock.unlock() }
    func get() -> LiveAudioSampleIdentity? { lock.lock(); defer { lock.unlock() }; return source }
    func set(_ value: LiveAudioSampleIdentity) { lock.lock(); source = value; lock.unlock() }
    func lastEnd() -> Int64? { lock.lock(); defer { lock.unlock() }; return end }
    func setEnd(_ value: Int64) { lock.lock(); end = value; lock.unlock() }
}

/// Let the analyzer pull from the bounded capture subscription. Only one packet
/// is converted at a time, so a queued startup burst cannot overflow a second FIFO.
@available(macOS 26.0, *)
struct LiveSpeechAnalyzerInput: AsyncSequence, Sendable {
    let input: AsyncStream<CapturedAudio>
    let format: AVAudioFormat
    let audioSource: AudioSource
    let identity: VoiceStreamIdentity
    let timing: LiveSpeechTimingLedger

    func makeAsyncIterator() -> Iterator {
        Iterator(input: input.makeAsyncIterator(), format: format, audioSource: audioSource,
                 identity: identity, timing: timing)
    }

    struct Iterator: AsyncIteratorProtocol {
        var input: AsyncStream<CapturedAudio>.Iterator
        let format: AVAudioFormat
        let audioSource: AudioSource
        let identity: VoiceStreamIdentity
        let timing: LiveSpeechTimingLedger
        private var converter: LiveSpeechPCMConverter?
        private var pending: ArraySlice<AnalyzerInput> = []
        private var finished = false

        fileprivate init(input: AsyncStream<CapturedAudio>.Iterator, format: AVAudioFormat, audioSource: AudioSource,
                         identity: VoiceStreamIdentity, timing: LiveSpeechTimingLedger) {
            self.input = input
            self.format = format
            self.audioSource = audioSource
            self.identity = identity
            self.timing = timing
        }

        mutating func next() async throws -> AnalyzerInput? {
            try Task.checkCancellation()
            let converter = try self.converter ?? LiveSpeechPCMConverter(format: format)
            self.converter = converter
            while pending.isEmpty {
                guard !finished else { return nil }
                let audio = await input.next()
                try Task.checkCancellation()
                guard let audio else {
                    finished = true
                    pending = try converter.finish()[...]
                    continue
                }
                let source = try validate(audio)
                timing.captured(audio)
                identity.setEnd(source.startSample + source.sampleCount)
                pending = try converter.append(audio.audioData, sourceStart: source.startSample)[...]
            }
            let input = pending.removeFirst()
            guard let start = input.bufferStartTime, start.isNumeric else { throw VoiceRecognitionError.invalidInput }
            let length = CMTime(value: Int64(input.buffer.frameLength), timescale: CMTimeScale(input.buffer.format.sampleRate))
            let first = CMTimeConvertScale(start, timescale: 16_000, method: .roundHalfAwayFromZero).value
            let last = CMTimeConvertScale(CMTimeAdd(start, length), timescale: 16_000, method: .roundHalfAwayFromZero).value
            timing.appended(first..<last, at: AudioCaptureClock.nowNanos())
            return input
        }

        private func validate(_ audio: CapturedAudio) throws -> LiveAudioSampleIdentity {
            guard audio.source == audioSource, let source = audio.sampleIdentity, source.isValid,
                  audio.sampleRate == 16_000, audio.channels == 1,
                  source.sampleCount * 2 == audio.audioData.count else {
                throw VoiceRecognitionError.invalidInput
            }
            if let original = identity.get() {
                guard original.recordingGeneration == source.recordingGeneration,
                      original.continuityID == source.continuityID,
                      original.approximateOrigin == source.approximateOrigin,
                      identity.lastEnd() == source.startSample else { throw VoiceRecognitionError.discontinuity }
            } else { identity.set(source) }
            return source
        }
    }
}

/// A single stateful native converter survives all packets in one continuity.
/// Output offsets use produced frame counts, avoiding packet-rounding drift.
@available(macOS 26.0, *)
final class LiveSpeechPCMConverter {
    private let format: AVAudioFormat
    private let converter: AVAudioConverter
    private var sourceStart: Int64?
    private var produced: Int64 = 0
    init(format: AVAudioFormat) throws {
        guard let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: format) else { throw VoiceRecognitionError.invalidInput }
        self.format = format; self.converter = converter
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter.primeMethod = .none
    }
    func append(_ data: Data, sourceStart: Int64) throws -> [AnalyzerInput] {
        if self.sourceStart == nil { self.sourceStart = sourceStart }
        return try convert(try NativeSpeechPCMConverter.makeBuffer(data), final: false)
    }
    func finish() throws -> [AnalyzerInput] { try convert(nil, final: true) }
    private func convert(_ buffer: AVAudioPCMBuffer?, final: Bool) throws -> [AnalyzerInput] {
        guard let sourceStart else { return [] }
        var delivered = false
        var values: [AnalyzerInput] = []
        // A capture packet is bounded at 60 seconds; 64K output frames per turn
        // bounds native allocation while preserving converter state and tails.
        for _ in 0..<512 {
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else {
                throw VoiceRecognitionError.invalidInput
            }
            var error: NSError?
            let result = converter.convert(to: output, error: &error) { _, status in
                if !delivered, let buffer { delivered = true; status.pointee = .haveData; return buffer }
                status.pointee = final ? .endOfStream : .noDataNow
                return nil
            }
            guard result != .error, error == nil else { throw VoiceRecognitionError.invalidInput }
            if output.frameLength > 0 {
                let offset = CMTimeAdd(CMTime(value: sourceStart, timescale: 16_000),
                    CMTime(value: produced, timescale: CMTimeScale(format.sampleRate)))
                values.append(AnalyzerInput(buffer: output, bufferStartTime: offset))
                produced += Int64(output.frameLength)
            }
            if result == .inputRanDry || result == .endOfStream { return values }
            guard output.frameLength > 0 else { throw VoiceRecognitionError.invalidInput }
        }
        throw VoiceRecognitionError.invalidInput
    }
}
