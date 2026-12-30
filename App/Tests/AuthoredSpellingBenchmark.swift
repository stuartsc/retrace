import AVFoundation
import CoreMedia
import Shared
import Speech
import XCTest
@testable import Processing

/// Test-only comparisons of the same paced, authored PCM.
enum SpellingBenchmarkEngine: String {
    case production, fastSpeech, dictation, hintedDictation

    @available(macOS 26.0, *)
    func installedRecognizer() async throws -> any VoiceRecognitionProtocol {
        let locale = Locale(identifier: "en-AU")
        if self == .production {
            guard await NativeStreamingSpeechService.hasInstalledAssets(localeIdentifier: "en-AU") else {
                throw XCTSkip("Production en-AU timing/word assets are unavailable under this identity")
            }
            return NativeStreamingSpeechService()
        }
        if self == .fastSpeech {
            #if DEBUG
            guard SpeechTranscriber.isAvailable,
                  let match = await SpeechTranscriber.supportedLocales.first(where: {
                      $0.identifier(.bcp47).caseInsensitiveCompare("en-AU") == .orderedSame
                  }) else { throw XCTSkip("The fast en-AU comparison is unavailable under this identity") }
            let fast = SpeechTranscriber(locale: match, transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
            guard await AssetInventory.status(forModules: [fast]) == .installed else {
                throw XCTSkip("Fast en-AU timing/word assets are unavailable under this identity")
            }
            return NativeStreamingSpeechService(authoredComparison: fast)
            #else
            throw XCTSkip("The fast reporting comparison is only compiled into debug tests")
            #endif
        }
        let module = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [],
            reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        guard await DictationTranscriber.supportedLocales.contains(where: { $0.identifier(.bcp47) == "en-AU" }),
              await AssetInventory.status(forModules: [module]) == .installed else {
            throw XCTSkip("Dictation en-AU timing/word assets are unavailable under this identity")
        }
        // The three fictional vocabulary hints are fixed before recognition. One is absent from the WAV.
        return AuthoredDictationRecognizer(module: module, terms: self == .hintedDictation ? ["proposal", "payment", "Hawthorn"] : [])
    }
}

@available(macOS 26.0, *)
private actor AuthoredDictationRecognizer: VoiceRecognitionProtocol {
    let module: DictationTranscriber
    let terms: [String]
    private var source: LiveAudioSampleIdentity?

    init(module: DictationTranscriber, terms: [String]) {
        self.module = module
        self.terms = terms
    }

    private func accept(_ packet: CapturedAudio) throws -> LiveAudioSampleIdentity {
        guard let id = packet.sampleIdentity, id.isValid else { throw VoiceRecognitionError.invalidInput }
        if source == nil { source = id }
        return id
    }

    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw VoiceRecognitionError.unavailable
        }
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .utility, modelRetention: .whileInUse))
        if !terms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = terms
            try await analyzer.setContext(context)
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(16))
        try await analyzer.prepareToAnalyze(in: format)
        try await receive(.ready)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [module] in
                    for try await result in module.results {
                        try Task.checkCancellation()
                        guard let id = await self.source else { throw VoiceRecognitionError.invalidInput }
                        let start = CMTimeConvertScale(result.range.start, timescale: 16_000, method: .roundTowardZero).value
                        let end = CMTimeConvertScale(result.range.end, timescale: 16_000, method: .roundTowardZero).value
                        try await receive(.update(.init(source: id, startSample: start, endSample: end,
                            text: String(result.text.characters), tokens: [], isFinal: result.isFinal)))
                    }
                }
                group.addTask {
                    do {
                        if let last = try await analyzer.analyzeSequence(stream) { try await analyzer.finalizeAndFinish(through: last) }
                        else { await analyzer.cancelAndFinishNow() }
                    } catch {
                        await analyzer.cancelAndFinishNow()
                        throw error
                    }
                }
                group.addTask {
                    defer { continuation.finish() }
                    let converter = try LiveSpeechPCMConverter(format: format)
                    func send(_ values: [AnalyzerInput]) throws {
                        for value in values {
                            guard case .enqueued = continuation.yield(value) else { throw VoiceRecognitionError.droppedInput }
                        }
                    }
                    for await packet in input {
                        try Task.checkCancellation()
                        let id = try await self.accept(packet)
                        try send(converter.append(packet.audioData, sourceStart: id.startSample))
                    }
                    try send(converter.finish())
                }
                do { while try await group.next() != nil {} }
                catch { group.cancelAll(); continuation.finish(); await analyzer.cancelAndFinishNow(); throw error }
            }
        } catch {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}
