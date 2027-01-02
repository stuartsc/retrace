import Foundation
import AVFoundation
import Darwin
import Shared
import CWhisper

/// Independent unprompted recognition of one bounded recording interval.
public struct ConversationSegmentRecognition: Sendable {
    public let text: String
    public let hasConfidentSpeech: Bool

    public let words: [TranscriptionWord]

    public init(text: String, hasConfidentSpeech: Bool, words: [TranscriptionWord] = []) {
        self.text = text
        self.hasConfidentSpeech = hasConfidentSpeech
        self.words = words
    }
}

/// Whisper.cpp-based local transcription service
/// Uses whisper.cpp C library for on-device speech-to-text
/// Owner: PROCESSING agent
public actor WhisperCppTranscriptionService: TranscriptionProtocol {
    internal static let defaultUseGPU = false
    internal static let recallFirstNoSpeechThreshold: Float = 1.0
    internal static let recallFirstLogprobThreshold: Float = -10.0
    internal static let recallFirstTemperatureIncrement: Float = 0.2
    internal static let recallFirstMaxInitialTimestamp: Float = 1.0
    private static let metalBackendAvailable = WhisperCppTranscriptionService.probeMetalBackend()
    private static let metalUnavailableMessage = "Whisper Metal backend is unavailable. Restart Retrace to retry Metal."

    /// Controls whisper.cpp decoding strategy
    public enum SamplingStrategy: Sendable {
        case greedy
        case beamSearch(beamSize: Int)
    }

    /// Controls whether model weights remain resident between transcription jobs.
    public enum ModelResidency: Sendable {
        case resident
        case onDemand(idleTimeout: Duration)
    }

    private var whisperContext: OpaquePointer?
    public nonisolated let modelPath: String
    private let coreMLModelPath: String?
    private let samplingStrategy: SamplingStrategy
    private let modelResidency: ModelResidency
    private let livePreview: Bool
    /// The direct trial is reserved for controlled comparison harnesses.
    /// App scheduling can choose only stock or verified single-thread Turbo.
    public enum ReviewEncoder: Sendable { case stock, measuredTurbo, trial }
    private let reviewEncoder: ReviewEncoder
    private var verifiedReviewModel = false
    internal nonisolated let useGPU: Bool
    private var isInitialized = false
    private var idleUnloadTask: Task<Void, Never>?

    #if DEBUG
    private var reviewEncoderReuseProbeForTesting: (@Sendable (Bool) -> Void)?
    func setReviewEncoderReuseProbeForTesting(_ callback: (@Sendable (Bool) -> Void)?) {
        reviewEncoderReuseProbeForTesting = callback
    }

    private var nativeInferenceStartedForTesting: (@Sendable () -> Void)?
    private var probeMetalBackendForTesting: (@Sendable () -> Bool)?
    func setNativeInferenceStartedForTesting(_ callback: (@Sendable () -> Void)?) {
        nativeInferenceStartedForTesting = callback
    }

    func setMetalBackendProbeForTesting(_ probe: @escaping @Sendable () -> Bool) {
        probeMetalBackendForTesting = probe
    }
    #endif

    public init(
        modelPath: String,
        coreMLModelPath: String? = nil,
        samplingStrategy: SamplingStrategy = .greedy,
        useGPU: Bool = false,
        modelResidency: ModelResidency = .resident,
        livePreview: Bool = false,
        reviewEncoder: ReviewEncoder = .stock
    ) {
        self.modelPath = modelPath
        self.coreMLModelPath = coreMLModelPath
        self.samplingStrategy = samplingStrategy
        self.useGPU = useGPU
        self.modelResidency = modelResidency
        self.livePreview = livePreview
        self.reviewEncoder = reviewEncoder
    }

    // MARK: - Initialization

    /// Failure returned when the native Metal backend cannot be prepared.
    public nonisolated static var metalUnavailable: TranscriptionError {
        .modelLoadFailed(Self.metalUnavailableMessage)
    }

    /// Distinguishes an unavailable accelerator from a problem with the model file.
    public nonisolated static func isMetalUnavailable(_ error: TranscriptionError) -> Bool {
        guard case .modelLoadFailed(let message) = error else { return false }
        return message == Self.metalUnavailableMessage
    }

    /// Initialize whisper.cpp with the specified model
    public func initialize() async throws {
        try BackgroundProcessingContext.checkCancellation()
        cancelScheduledUnload()
        guard !isInitialized else { return }

        if useGPU {
            #if DEBUG
            let metalAvailable = probeMetalBackendForTesting?() ?? Self.metalBackendAvailable
            #else
            let metalAvailable = Self.metalBackendAvailable
            #endif
            try BackgroundProcessingContext.checkCancellation()
            guard metalAvailable else { throw Self.metalUnavailable }
        }

        let expandedPath = NSString(string: modelPath).expandingTildeInPath

        var params = whisper_context_default_params()
        params.use_gpu = useGPU

        // Validate the bytes consumed by this context, once per load. A
        // non-matching model keeps ordinary decoding for the whole residency.
        verifiedReviewModel = false
        if reviewEncoder == .measuredTurbo, LocalAudioRefinementDecode.scheduledReviewOwnsPermit,
           BackgroundProcessingContext.permit?.threadCount == 1, !livePreview, !useGPU, coreMLModelPath == nil,
           case .beamSearch(beamSize: 5) = samplingStrategy, Self.reviewDecode != nil {
            let loaded = ReviewModelLoader.load(path: expandedPath, params: params)
            whisperContext = loaded.context
            verifiedReviewModel = loaded.verified
        }
        if whisperContext == nil {
            try BackgroundProcessingContext.checkCancellation()
            whisperContext = whisper_init_from_file_with_params(expandedPath, params)
        }
        do {
            try BackgroundProcessingContext.checkCancellation()
        } catch {
            unloadModel()
            throw error
        }

        guard whisperContext != nil else {
            throw TranscriptionError.modelLoadFailed("Failed to load model at: \(expandedPath)")
        }

        isInitialized = true
        Log.info(
            "[WhisperCppTranscriptionService] Initialized with model: \(expandedPath), requestedBackend=\(useGPU ? "gpu" : "cpu")",
            category: .processing
        )
    }

    private typealias NativeDecode = @convention(c) (
        OpaquePointer?, whisper_full_params, UnsafePointer<Float>?, Int32
    ) -> Int32

    // Never load a plugin or a second Whisper image. Older bundled versions
    // do not have the review-only entry point and retain the stock path.
    private static let reviewDecode: NativeDecode? = {
        guard let loaded = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(loaded) }
        guard let candidate = dlsym(loaded, "retrace_whisper_full_review") else { return nil }
        let linked = unsafeBitCast(whisper_full as NativeDecode, to: UnsafeRawPointer.self)
        var stock = Dl_info()
        var review = Dl_info()
        guard dladdr(linked, &stock) != 0, dladdr(candidate, &review) != 0,
              stock.dli_fbase != nil, stock.dli_fbase == review.dli_fbase else { return nil }
        return unsafeBitCast(candidate, to: NativeDecode.self)
    }()

    private static func probeMetalBackend() -> Bool {
        // Loading a model on Metal before ggml has compiled its shaders can leave
        // GPU tensors in a CPU fallback graph and abort the process. Initialize
        // the same backend with no model first. The shared device keeps its library.
        // Look up the public ggml APIs in Whisper's already loaded dependencies.
        typealias InitializeBackend = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>?) -> OpaquePointer?
        typealias FreeBackend = @convention(c) (OpaquePointer) -> Void
        guard let loadedImages = dlopen(nil, RTLD_LAZY) else { return false }
        defer { dlclose(loadedImages) }
        guard let initializeAddress = dlsym(loadedImages, "ggml_backend_init_by_name"),
              let freeAddress = dlsym(loadedImages, "ggml_backend_free") else { return false }
        let initialize = unsafeBitCast(initializeAddress, to: InitializeBackend.self)
        let freeBackend = unsafeBitCast(freeAddress, to: FreeBackend.self)
        guard let backend = "Metal".withCString({ initialize($0, nil) }) else { return false }
        freeBackend(backend)
        return true
    }

    /// Cleanup
    public func cleanup() {
        cancelScheduledUnload()
        unloadModel()
    }

    private func unloadModel() {
        verifiedReviewModel = false
        if let ctx = whisperContext {
            whisper_free(ctx)
            whisperContext = nil
        }
        isInitialized = false
    }

    // MARK: - Transcription

    /// Transcribe audio data (must be 16kHz mono Float32 or PCM Int16)
    public func transcribe(_ audioData: Data) async throws -> TranscriptionResult {
        let ctx = try await prepareForTranscription()
        defer { scheduleIdleUnloadIfNeeded() }

        // Convert PCM Int16 to Float32 for whisper.cpp
        let samples = convertToFloat32(audioData)

        // Call whisper.cpp with configured sampling strategy
        var params = makeWhisperParams()
        Self.configureRecallFirstDecoding(&params)
        params.suppress_blank = true
        params.suppress_nst = false
        let result = try await runWhisper(ctx: ctx, params: &params, samples: samples, initialPrompt: nil, languageHint: nil)

        guard result == 0 else {
            throw TranscriptionError.transcriptionFailed
        }

        // Get transcription text
        let numSegments = whisper_full_n_segments(ctx)
        var fullText = ""

        for i in 0..<numSegments {
            if let segmentText = whisper_full_get_segment_text(ctx, i) {
                fullText += String(cString: segmentText)
            }
        }

        // Get detected language
        let langId = whisper_full_lang_id(ctx)
        let language = String(cString: whisper_lang_str(langId))

        return TranscriptionResult(
            text: Self.stripControlTokens(fullText),
            confidence: 0.0,  // whisper.cpp doesn't provide overall confidence
            language: language,
            duration: Double(samples.count) / 16000.0
        )
    }

    /// Whisper has one encoder position per 320 samples. A CPU preview
    /// otherwise re-encodes thirty seconds for every short cumulative draft.
    /// Keep the same 7.04 s context as an utterance grows. Shortening it on
    /// the first callback changed opening words. The full 30 s encoder fell
    /// behind the two paced feeds. Other models and timed reads stay full.
    static func previewAudioContext(sampleCount: Int, modelContext: Int32,
                                    audioLayers: Int32, audioWidth: Int32) -> Int32 {
        guard (1...80_000).contains(sampleCount), modelContext == 1_500,
              audioLayers == 4, audioWidth == 384 else { return 0 }
        return 352
    }

    /// A high-temperature retry can block several fresher updates. Limit
    /// cumulative Tiny preview to one temperature, including the last prefix
    /// that can become a saved draft. Independent reads of the original
    /// recording and timestamped recognition keep their normal retries.
    static func configurePreview(_ params: inout whisper_full_params, sampleCount: Int,
                                 modelContext: Int32, audioLayers: Int32, audioWidth: Int32) {
        let size = previewAudioContext(sampleCount: sampleCount, modelContext: modelContext,
                                       audioLayers: audioLayers, audioWidth: audioWidth)
        guard size > 0 else { return }
        params.audio_ctx = size
        params.temperature_inc = 0
    }

    /// Transcribe with word-level timestamps
    public func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool = false, initialPrompt: String? = nil) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(
            audioData,
            wordLevel: wordLevel,
            initialPrompt: initialPrompt,
            languageHint: nil
        )
    }

    /// Transcribe with word-level timestamps and an optional language hint.
    /// nil / "auto" uses multilingual auto-detection explicitly.
    public func transcribeWithTimestamps(
        _ audioData: Data,
        wordLevel: Bool = false,
        initialPrompt: String? = nil,
        languageHint: String?
    ) async throws -> DetailedTranscriptionResult {
        let ctx = try await prepareForTranscription()
        defer { scheduleIdleUnloadIfNeeded() }

        let samples = convertToFloat32(audioData)

        // Configure whisper.cpp for word-level timestamps
        var params = makeWhisperParams()
        Self.configureRecallFirstDecoding(&params)
        params.print_timestamps = wordLevel
        params.token_timestamps = wordLevel
        if livePreview, !useGPU, !wordLevel, case .greedy = samplingStrategy {
            Self.configurePreview(&params, sampleCount: samples.count,
                modelContext: whisper_model_n_audio_ctx(ctx), audioLayers: whisper_model_n_audio_layer(ctx),
                audioWidth: whisper_model_n_audio_state(ctx))
        }
        params.max_len = 0  // Don't limit segment length
        // Keep suppress_blank (prevents blank token spam) but disable suppress_nst
        // which was dropping valid short words in fast speech.
        params.suppress_blank = true
        params.suppress_nst = false

        // Run transcription — helper keeps prompt/language C strings alive during whisper_full.
        let result = try await runWhisper(
            ctx: ctx,
            params: &params,
            samples: samples,
            initialPrompt: initialPrompt,
            languageHint: languageHint
        )

        guard result == 0 else {
            throw TranscriptionError.transcriptionFailed
        }

        return Self.readResult(
            ctx, sampleCount: samples.count, wordLevel: wordLevel,
            checkSmallSpeech: !livePreview && initialPrompt == nil && Self.normalizedLanguageHint(languageHint) == "en"
        )
    }

    /// Read timing and wording from the same completed native call. In
    /// particular the overlap check must never start an additional decode.
    private static func readResult(
        _ ctx: OpaquePointer, sampleCount: Int, wordLevel: Bool, checkSmallSpeech: Bool = false
    ) -> DetailedTranscriptionResult {
        var words: [TranscriptionWord] = []
        var fullText = ""
        var allSegmentTextAvailable = true
        var withheldTiming = false
        var previousSegmentEnd: Int64 = 0
        let timestampLimit = Int64(sampleCount / 160) // native centiseconds at 16 kHz
        let endOfText = whisper_token_eot(ctx)
        let segmentCount = whisper_full_n_segments(ctx)
        for segment in 0..<segmentCount {
            guard let nativeText = whisper_full_get_segment_text(ctx, segment) else {
                allSegmentTextAvailable = false
                continue
            }
            let text = String(cString: nativeText)
            fullText += text
            guard wordLevel else { continue }
            let cleaned = Self.stripControlTokens(text)
            guard !cleaned.isEmpty else { continue }

            let start = whisper_full_get_segment_t0(ctx, segment)
            let end = whisper_full_get_segment_t1(ctx, segment)
            var missingTokenText = false
            let tokens = (0..<whisper_full_n_tokens(ctx, segment)).compactMap { index -> WordToken? in
                let data = whisper_full_get_token_data(ctx, segment, index)
                guard data.id < endOfText else { return nil }
                guard let value = whisper_full_get_token_text(ctx, segment, index) else {
                    missingTokenText = true
                    return nil
                }
                return WordToken(text: String(cString: value), start: data.t0, end: data.t1, confidence: Double(data.p))
            }
            let finalSampleCount = segment == segmentCount - 1 ? sampleCount : nil
            if let timed = Self.timedWords(text: cleaned, tokens: tokens, start: start, end: end,
                                         after: previousSegmentEnd, limit: timestampLimit,
                                         finalSampleCount: finalSampleCount) {
                words.append(contentsOf: timed)
                previousSegmentEnd = end
            } else {
                if !withheldTiming, !missingTokenText, let prefix = Self.timedPrefixAtPaddedFinalFrame(
                    text: cleaned, tokens: tokens, start: start, end: end, after: previousSegmentEnd,
                    limit: timestampLimit, finalSampleCount: finalSampleCount,
                    earlierWords: words, fullText: Self.stripControlTokens(fullText)
                ) {
                    words.append(contentsOf: prefix)
                }
                withheldTiming = true
            }
        }

        // Get detected language
        let langId = whisper_full_lang_id(ctx)
        let nativeLanguage: UnsafePointer<CChar>? = whisper_lang_str(langId)
        let language = nativeLanguage.map { String(cString: $0) }

        let cleaned = Self.stripControlTokens(fullText)
        let coverage = TranscriptionWordTimingCoverage.comparing(cleaned, with: words)
        let architecture: WhisperModelArchitecture?
        switch (whisper_model_n_audio_layer(ctx), whisper_model_n_text_layer(ctx)) {
        case (12, 12): architecture = .small
        case (32, 4): architecture = .largeV3Turbo
        default: architecture = nil
        }
        // The existing architecture label only checks layer counts. This receipt also
        // requires both Small widths and inspects the text before captions are stripped.
        let hasUnpromptedSmallSpeech = checkSmallSpeech && allSegmentTextAvailable && architecture == .small
            && whisper_model_n_audio_state(ctx) == 768 && whisper_model_n_text_state(ctx) == 768
            && hasPlainEnglishSpeech(text: fullText, language: language, segmentCount: segmentCount) {
                whisper_full_get_segment_no_speech_prob(ctx, $0)
            }
        return DetailedTranscriptionResult(
            text: cleaned,
            words: words,
            language: language,
            duration: Double(sampleCount) / 16000.0,
            wordTimingCoverage: withheldTiming && coverage == .complete ? .partial : coverage,
            whisperArchitecture: architecture,
            hasUnpromptedSmallSpeech: hasUnpromptedSmallSpeech
        )
    }

    static func hasPlainEnglishSpeech(
        text: String, language: String?, segmentCount: Int32, noSpeechProbability: (Int32) -> Float?
    ) -> Bool {
        guard language == "en", segmentCount > 0, text.contains(where: \.isLetter),
              !text.contains(where: { "[]()*♪♫".contains($0) }),
              AudioTranscriptQualityPolicy.canReviewRetainedWords(text, flags: []) else { return false }
        return (0..<segmentCount).allSatisfy { segment in
            guard let probability = noSpeechProbability(segment) else { return false }
            return (0..<Float(0.6)).contains(probability)
        }
    }

    /// Check this installed decoder and retain it only for its normal idle lifetime.
    public func prepareConversationModel() async throws {
        _ = try await prepareForTranscription()
        scheduleIdleUnloadIfNeeded()
    }

    /// Accept a decoder vocabulary code, never a phrase from a saved transcript.
    public nonisolated static func conversationLanguage(_ value: String?) -> String? {
        guard let language = normalizedLanguageHint(value), (2...3).contains(language.utf8.count),
              language.utf8.allSatisfy({ (97...122).contains($0) }),
              language.withCString({ whisper_lang_id($0) }) >= 0 else { return nil }
        return language
    }

    /// Corroborates an existing reading without ever passing its words as a prompt.
    public func recogniseConversationSegment(_ pcm: Data, languageHint: String? = nil,
                                             locatingWords: Bool = false) async throws -> ConversationSegmentRecognition {
        // A mixed, timed-to-Live join checks each original uncut so a
        // repeated phrase split by the overlap boundary remains audible.
        let maximumBytes = 16 * 16_000 * MemoryLayout<Int16>.size
        guard (2...maximumBytes).contains(pcm.count), pcm.count.isMultiple(of: 2) else {
            throw TranscriptionError.transcriptionFailed
        }
        let context = try await prepareForTranscription()
        defer { scheduleIdleUnloadIfNeeded() }
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.no_context = true
        params.token_timestamps = locatingWords
        params.no_speech_thold = 0.6
        params.suppress_blank = true
        params.suppress_nst = true
        params.temperature_inc = 0
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        let result = try await runWhisper(ctx: context, params: &params, samples: convertToFloat32(pcm),
                                          initialPrompt: nil, languageHint: Self.conversationLanguage(languageHint))
        guard result == 0 else { throw TranscriptionError.transcriptionFailed }
        if locatingWords {
            let reading = Self.readResult(context, sampleCount: pcm.count / 2, wordLevel: true)
            let segments = 0..<whisper_full_n_segments(context)
            let audible = !segments.isEmpty && segments.allSatisfy {
                whisper_full_get_segment_no_speech_prob(context, $0) < 0.6
            }
            return .init(text: reading.text, hasConfidentSpeech: audible, words: reading.words)
        }
        var text = ""
        var confident = false
        let endOfText = whisper_token_eot(context)
        for segment in 0..<whisper_full_n_segments(context) {
            guard let native = whisper_full_get_segment_text(context, segment) else { continue }
            text += String(cString: native)
            var probability: Float = 0
            var count: Float = 0
            for token in 0..<whisper_full_n_tokens(context, segment) {
                let data = whisper_full_get_token_data(context, segment, token)
                guard data.id < endOfText else { continue }
                probability += data.p
                count += 1
            }
            if count > 0, probability / count >= 0.45,
               whisper_full_get_segment_no_speech_prob(context, segment) < 0.6 {
                confident = true
            }
        }
        return .init(text: Self.stripControlTokens(text), hasConfidentSpeech: confident)
    }

    /// Transcribe with word-level timestamps and contextual initial prompt
    /// The initial prompt conditions the decoder on surrounding context, improving coherence
    public func transcribeWithContext(
        _ audioData: Data,
        wordLevel: Bool = true,
        initialPrompt: String
    ) async throws -> DetailedTranscriptionResult {
        // Preserve this entry point's prefix-based prompt limit while sharing
        // decoding, word extraction and model cleanup with the timestamp API.
        try await transcribeWithTimestamps(
            audioData,
            wordLevel: wordLevel,
            initialPrompt: String(initialPrompt.prefix(800)),
            languageHint: nil
        )
    }

    // MARK: - Helper Methods

    struct WordToken {
        let text: String
        let start, end: Int64
        let confidence: Double
    }

    /// Native times are absolute centiseconds within this recording. If any
    /// lexical token conflicts with its segment, retain the segment as untimed.
    static func timedWords(text: String, tokens: [WordToken], start: Int64, end: Int64,
                           after previousSegmentEnd: Int64, limit: Int64,
                           finalSampleCount: Int? = nil) -> [TranscriptionWord]? {
        guard start >= 0, start >= previousSegmentEnd, end > start, start < limit else { return nil }
        if end > limit {
            // The last segment can end at the next 20 ms decoder boundary.
            // Every lexical token must still fit within the recorded samples.
            guard isRoundedFinalSegmentEnd(end, limit: limit, sampleCount: finalSampleCount) else { return nil }
        }
        let tokenLimit = min(end, limit)
        var result: [TranscriptionWord] = []
        var nativeWords: [String] = []
        var word = ""
        var wordStart = start
        var lastStart = start, lastEnd = start
        var previousWordEnd = start
        var confidence: Double?
        var missingScore = false
        func finishWord() -> Bool {
            guard !word.isEmpty else { return true }
            nativeWords.append(word)
            if lastEnd > wordStart, !word.contains(where: \.isWhitespace) {
                guard wordStart >= previousWordEnd else { return false }
                result.append(TranscriptionWord(word: word, start: Double(wordStart) / 100,
                                                end: Double(lastEnd) / 100, confidence: missingScore ? nil : confidence))
                previousWordEnd = lastEnd
            }
            word = ""
            confidence = nil
            missingScore = false
            return true
        }
        for token in tokens {
            if token.text.first?.isWhitespace == true, !finishWord() { return nil }
            let piece = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            guard token.start >= lastStart, token.end >= token.start, token.end >= lastEnd,
                  token.end <= tokenLimit else { return nil }
            if word.isEmpty { wordStart = token.start }
            word += piece
            lastStart = token.start
            lastEnd = token.end
            // Whisper emits subwords and punctuation as separate tokens.
            // A confident suffix or full stop cannot vouch for the word.
            if piece.contains(where: { $0.isLetter || $0.isNumber }) {
                if (0...1).contains(token.confidence) {
                    confidence = min(confidence ?? 1, token.confidence)
                } else {
                    missingScore = true
                }
            }
        }
        guard finishWord(), !nativeWords.isEmpty, nativeWords.joined(separator: " ") == text else { return nil }
        return result
    }

    /// Keep only independently supported words when the final decoder token
    /// extends to the next 20 ms boundary. Validate the entire alignment there
    /// before withholding the terminal word, including any attached punctuation.
    static func timedPrefixAtPaddedFinalFrame(text: String, tokens: [WordToken], start: Int64, end: Int64,
                                             after previousSegmentEnd: Int64, limit: Int64,
                                             finalSampleCount: Int?, earlierWords: [TranscriptionWord] = [],
                                             fullText: String? = nil) -> [TranscriptionWord]? {
        guard end > limit, isRoundedFinalSegmentEnd(end, limit: limit, sampleCount: finalSampleCount),
              let edge = tokens.last, edge.start < limit, edge.end == end,
              tokens.allSatisfy({ token in token.text.contains { !$0.isWhitespace } }),
              zip(tokens, tokens.dropFirst()).allSatisfy({ $0.end <= $1.start }) else { return nil }

        // Verify the native fragments as well as the strict validator's word
        // grouping. Trimming each fragment can otherwise hide word boundaries.
        let nativeText = tokens.map(\.text).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard nativeText.utf8.elementsEqual(text.utf8),
              let placed = timedWords(text: text, tokens: tokens, start: start, end: end,
                                      after: previousSegmentEnd, limit: end),
              placed.count > 1, let last = placed.last,
              TranscriptionWordTimingCoverage.comparing(text, with: placed) == .complete,
              // The native decoder can split a word across two segments.
              // A local match alone does not prove a standalone word.
              TranscriptionWordTimingCoverage.comparing(fullText ?? text, with: earlierWords + placed) == .complete
        else { return nil }

        func lexicalLabel(_ word: String) -> String {
            word.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let finalLabel = lexicalLabel(last.word)
        let prefix = placed.dropLast()
        guard !finalLabel.isEmpty,
              !prefix.contains(where: { lexicalLabel($0.word) == finalLabel }),
              !earlierWords.contains(where: { lexicalLabel($0.word) == finalLabel }) else { return nil }
        return Array(prefix)
    }

    private static func isRoundedFinalSegmentEnd(_ end: Int64, limit: Int64, sampleCount: Int?) -> Bool {
        guard let sampleCount, sampleCount > 0 else { return false }
        return Int64(sampleCount / 160) == limit && !sampleCount.isMultiple(of: 320)
            && end == 2 * (Int64(sampleCount / 320) + 1)
    }

    /// Strip whisper.cpp control tokens like [_BEG_], [BLANK_AUDIO], [_TT_500], [no audio] etc.
    private static func stripControlTokens(_ text: String) -> String {
        let stripped = text.replacingOccurrences(
            of: "\\[.*?\\]",
            with: "",
            options: .regularExpression
        )
        // Collapse multiple spaces and trim
        let collapsed = stripped.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: .regularExpression
        )
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Create whisper params based on the configured sampling strategy
    private func makeWhisperParams() -> whisper_full_params {
        switch samplingStrategy {
        case .greedy:
            return whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        case .beamSearch(let beamSize):
            var params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
            params.beam_search.beam_size = Int32(beamSize)
            return params
        }
    }

    private func prepareForTranscription() async throws -> OpaquePointer {
        try BackgroundProcessingContext.checkCancellation()
        cancelScheduledUnload()

        if !isInitialized {
            switch modelResidency {
            case .resident:
                throw TranscriptionError.notInitialized
            case .onDemand:
                try await initialize()
            }
        }

        guard let whisperContext else {
            throw TranscriptionError.notInitialized
        }
        return whisperContext
    }

    private func cancelScheduledUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnloadIfNeeded() {
        guard case .onDemand(let idleTimeout) = modelResidency else { return }

        cancelScheduledUnload()
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: idleTimeout, clock: .continuous)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.unloadAfterIdle()
        }
    }

    private func unloadAfterIdle() {
        idleUnloadTask = nil
        guard isInitialized else { return }
        unloadModel()
        Log.info(
            "[WhisperCppTranscriptionService] Released on-demand model after inference became idle",
            category: .processing
        )
    }

    /// The outer audio pipeline decides whether a batch is silence after decoding.
    /// Keep whisper.cpp from internally skipping quiet/foreign speech before we can inspect it.
    internal static func configureRecallFirstDecoding(_ params: inout whisper_full_params) {
        params.no_context = true
        params.no_speech_thold = recallFirstNoSpeechThreshold
        params.logprob_thold = recallFirstLogprobThreshold
        // Keep whisper.cpp's native repetition check. It rejects readings BELOW
        // the threshold, using at most 32 tokens (maximum entropy ln(32)).
        // An unreachable threshold forces even fluent speech into random retries.
        params.temperature_inc = recallFirstTemperatureIncrement
        params.max_initial_ts = recallFirstMaxInitialTimestamp
    }

    private func runWhisper(
        ctx: OpaquePointer,
        params: inout whisper_full_params,
        samples: [Float],
        initialPrompt: String?,
        languageHint: String?
    ) async throws -> Int32 {
        try BackgroundProcessingContext.checkCancellation()
        let cancellation = BackgroundProcessingContext.permit?.cancellation ?? BackgroundProcessingCancellation()
        params.n_threads = Int32(BackgroundProcessingContext.permit?.threadCount ??
            (ProcessInfo.processInfo.isLowPowerModeEnabled ? 2 : 4))
        // The stack retains this token until whisper_full has returned. Neither
        // callback reaches an actor, the UI thread, or an unowned task pointer.
        params.abort_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        params.abort_callback = { pointer in
            guard let pointer else { return true }
            return Unmanaged<BackgroundProcessingCancellation>.fromOpaque(pointer).takeUnretainedValue().isCancelled
        }
        params.encoder_begin_callback_user_data = params.abort_callback_user_data
        params.encoder_begin_callback = { _, _, pointer in
            guard let pointer else { return false }
            return !Unmanaged<BackgroundProcessingCancellation>.fromOpaque(pointer).takeUnretainedValue().isCancelled
        }
        let result = try await withTaskCancellationHandler {
            let language = Self.normalizedLanguageHint(languageHint)
            let measured = verifiedReviewModel && params.n_threads == 1 && ctx == whisperContext
            let eligible = (reviewEncoder == .trial || measured) && !useGPU && !livePreview
                && params.token_timestamps && language == nil
            let candidate = eligible ? Self.reviewDecode : nil
            // Even a target-only confirmation may be bound to an earlier
            // comparison. Check it after model warm-up before spending the turn.
            try LocalAudioRefinementDecode.checkPromptSource()
            let automatic = try LocalAudioRefinementDecode.willSubmitNativeReview()
            let review = automatic ? candidate : nil
            #if DEBUG
            // In the opt-in parity tests count native encoder runs as well as
            // recording which entry point Swift requested. Never log audio or words.
            let measure = reviewEncoderReuseProbeForTesting != nil
            if measure {
                whisper_reset_timings(ctx)
                let tag = "RETRACE_ENCODER_TEST reuse=\(review != nil) prompt=\(initialPrompt != nil)\n"
                FileHandle.standardError.write(Data(tag.utf8))
            }
            defer { if measure { whisper_print_timings(ctx) } }
            reviewEncoderReuseProbeForTesting?(review != nil)
            nativeInferenceStartedForTesting?()
            #endif
            return runWhisperSynchronously(ctx: ctx, params: &params, samples: samples,
                initialPrompt: initialPrompt, language: language, decode: review ?? whisper_full)
        } onCancel: { cancellation.cancel() }
        if cancellation.isCancelled { throw CancellationError() }
        try BackgroundProcessingContext.checkCancellation()
        return result
    }

    private func runWhisperSynchronously(
        ctx: OpaquePointer,
        params: inout whisper_full_params,
        samples: [Float],
        initialPrompt: String?,
        language: String?,
        decode: NativeDecode
    ) -> Int32 {
        params.detect_language = false
        params.translate = false

        func runWithPrompt() -> Int32 {
            if let initialPrompt, !initialPrompt.isEmpty {
                let truncated = String(initialPrompt.suffix(800))
                return truncated.withCString { promptCStr in
                    params.initial_prompt = promptCStr
                    params.carry_initial_prompt = false
                    return samples.withUnsafeBufferPointer { samplesPtr in
                        decode(ctx, params, samplesPtr.baseAddress, Int32(samples.count))
                    }
                }
            }

            return samples.withUnsafeBufferPointer { samplesPtr in
                decode(ctx, params, samplesPtr.baseAddress, Int32(samples.count))
            }
        }

        guard let language else {
            params.language = nil
            return runWithPrompt()
        }

        return language.withCString { languageCStr in
            params.language = languageCStr
            return runWithPrompt()
        }
    }

    /// nil tells whisper.cpp to auto-select the language while still transcribing.
    /// Do not set `detect_language` for normal transcription; that mode can return language only.
    internal static func normalizedLanguageHint(_ languageHint: String?) -> String? {
        let trimmed = languageHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let trimmed, !trimmed.isEmpty, trimmed != "auto" else {
            return nil
        }
        return trimmed
    }

    /// Convert PCM Int16 to Float32 for whisper.cpp
    private func convertToFloat32(_ audioData: Data) -> [Float] {
        SpeechPCM16.normalisedFloats(audioData)
    }
}
