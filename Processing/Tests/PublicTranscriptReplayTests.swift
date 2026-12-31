import CryptoKit
import Foundation
import Shared
@testable import Processing
@testable import Storage
import XCTest

/// Offline, explicitly selected public speech only. The pin covers the ordered
/// PCM and all lengths. Never print hypotheses from an arbitrary file or store.
final class PublicTranscriptReplayTests: XCTestCase {
    private static let corpusDigest = "e0dd61f0d59fc52f3a83ec466dae7a66123c88820a5d210acecf317096331b06"
    private static let previewModelDigest = "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b"
    private static let qualityModelDigest = "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"

    private static func fileDigest(at url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func write(_ prefix: String, _ fields: [String: Any]) throws {
        let json = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        // Write each receipt in one call to avoid splicing native diagnostics
        // into buffered stdout when both streams are redirected to one file.
        var line = Data(prefix.utf8)
        line.append(json)
        line.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: line)
    }

    private static func clips(at url: URL) throws -> [Data] {
        let expectedBytes = 4_469_118
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == expectedBytes else {
            throw ReplayError.wrongCorpus
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == corpusDigest else { throw ReplayError.wrongCorpus }
        var offset = 0
        var clips: [Data] = []
        while offset < data.count {
            guard offset + 4 <= data.count else { throw ReplayError.wrongCorpus }
            let samples = data.withUnsafeBytes {
                Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            offset += 4
            guard (1...480_000).contains(samples), offset + samples * 2 <= data.count else {
                throw ReplayError.wrongCorpus
            }
            clips.append(data.subdata(in: offset..<(offset + samples * 2)))
            offset += samples * 2
        }
        guard clips.count == 31 else { throw ReplayError.wrongCorpus }
        return clips
    }

    private enum ReplayError: Error { case wrongCorpus, wrongPreviewModel, wrongQualityModel, wrongBackend }

    private static func reading(_ decision: AudioTranscriptionDecision, duration: Double, saved: String,
                                stage: TranscriptRevisionQuality.Stage) -> (String, TranscriptRevisionQuality) {
        let result = decision.transcription
        let sentences = SentenceSegmenter.segment(
            words: result.words, fullText: result.text, fallbackDuration: duration,
            wordTimingCoverage: result.wordTimingCoverage)
        let candidate = decision.shouldStoreText ? sentences.map(\.text).joined(separator: " ") : ""
        let gate = TranscriptRevisionQuality.evaluateRecording(
            stage: stage, saved: saved, candidate: candidate, result: result,
            candidateIsClean: decision.status == .transcribed, verifiedExcerptDuration: nil)
        return (candidate, gate)
    }

    func testShortAndFullReadingsOnPinnedPublicAudio() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["RETRACE_PUBLIC_REPLAY_PCM"] else {
            throw XCTSkip("Opt in with the verified public Australian speech fixture")
        }
        let clips = try Self.clips(at: URL(fileURLWithPath: path))
        let measureContext = env["RETRACE_PUBLIC_REPLAY_CONTEXT"] == "1"
        let previewPath = try XCTUnwrap(env["RETRACE_PUBLIC_REPLAY_PREVIEW"]) as NSString
        let qualityPath = try XCTUnwrap(env["RETRACE_PUBLIC_REPLAY_QUALITY"]) as NSString
        let previewURL = URL(fileURLWithPath: previewPath.expandingTildeInPath).resolvingSymlinksInPath()
        let qualityURL = URL(fileURLWithPath: qualityPath.expandingTildeInPath).resolvingSymlinksInPath()
        let previewDigest = try Self.fileDigest(at: previewURL)
        let qualityDigest = try Self.fileDigest(at: qualityURL)
        guard previewDigest == Self.previewModelDigest else { throw ReplayError.wrongPreviewModel }
        guard qualityDigest == Self.qualityModelDigest else { throw ReplayError.wrongQualityModel }
        let executable = try XCTUnwrap(Bundle(for: Self.self).executableURL)
        let executableDigest = try Self.fileDigest(at: executable)
        let preview = WhisperCppTranscriptionService(modelPath: previewURL.path, useGPU: false, livePreview: true)
        let original = WhisperCppTranscriptionService(modelPath: previewURL.path, useGPU: false)
        let reviewer = WhisperCppTranscriptionService(
            modelPath: qualityURL.path, samplingStrategy: .beamSearch(beamSize: 5), useGPU: false)
        let useGPU = preview.useGPU || original.useGPU || reviewer.useGPU
        guard !useGPU else { throw ReplayError.wrongBackend }
        let permit = BackgroundProcessingPermit(threadCount: 1)
        try await BackgroundProcessingContext.$permit.withValue(permit) {
            try await preview.initialize()
            try await original.initialize()
            try await reviewer.initialize()
            try Self.write("PUBLIC_REPLAY_RECEIPT ", [
                "version": measureContext ? 2 : 1, "corpus_sha256": Self.corpusDigest,
                "preview_model_sha256": previewDigest, "quality_model_sha256": qualityDigest,
                "test_executable_sha256": executableDigest, "use_gpu": useGPU,
                "threads": permit.threadCount
            ])
            var confirmedPrior = ""
            for (index, pcm) in clips.enumerated() {
                let start = ContinuousClock.now
                let draft = try await preview.transcribeWithTimestamps(
                    pcm, wordLevel: false, initialPrompt: nil, languageHint: "en")
                let read = ContinuousClock.now
                let baseline = try await original.transcribeWithTimestamps(
                    pcm, wordLevel: false, initialPrompt: nil, languageHint: "en")
                let review = ContinuousClock.now
                let duration = Double(pcm.count) / 32_000
                var qualityDispatch = AutomaticReviewDispatch.noRequest
                let decision = try await LocalAudioRefinementDecode.run(
                    .init(data: pcm, sampleRate: 16_000, duration: duration), service: reviewer, prompt: nil,
                    dispatch: &qualityDispatch)
                XCTAssertEqual(qualityDispatch, .submitted)
                let finish = ContinuousClock.now
                let (candidate, gate) = Self.reading(decision, duration: duration, saved: draft.text, stage: .quality)
                let changesWords = LocalAudioRefinementDecode.comparableText(candidate)
                    != LocalAudioRefinementDecode.comparableText(draft.text)
                let selected = gate.accept && changesWords ? candidate : draft.text
                var report: [String: Any] = [
                    "corpus": Self.corpusDigest, "index": index, "samples": pcm.count / 2,
                    "baseline": baseline.text, "draft": draft.text, "quality": candidate,
                    "selected": selected,
                    "decision": gate.diagnostic, "changes_words": changesWords,
                    "baseline_ms": read.duration(to: review) / .milliseconds(1),
                    "draft_ms": start.duration(to: read) / .milliseconds(1),
                    "quality_ms": review.duration(to: finish) / .milliseconds(1)
                ]
                if measureContext {
                    report["context"] = NSNull()
                    // The pinned inventory groups two speakers at 0–10 and
                    // 11–22. Use a single, clean synthetic neighbour bounded
                    // like a nearby database row. No oracle or quiet copy.
                    let hasNeighbour = (1...10).contains(index) || (12...22).contains(index)
                    let prompt = hasNeighbour
                        ? AudioContextualRefinementManager.independentContext(confirmedPrior, saved: selected) : ""
                    let hasPrompt = !gate.accept && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    report["independent_prompt"] = hasPrompt
                    var confirmed = gate.accept ? selected : ""
                    if hasPrompt {
                        let contextStart = ContinuousClock.now
                        var contextDispatch = AutomaticReviewDispatch.noRequest
                        let context = try await LocalAudioRefinementDecode.run(
                            .init(data: pcm, sampleRate: 16_000, duration: duration), service: reviewer, prompt: prompt,
                            dispatch: &contextDispatch)
                        XCTAssertEqual(contextDispatch, .submitted)
                        let contextMS = contextStart.duration(to: .now) / .milliseconds(1)
                        let (revised, verdict) = Self.reading(context, duration: duration, saved: selected, stage: .context)
                        let safe = AudioContextualRefinementManager.acceptsContextualRevision(
                            saved: selected, candidate: revised, prompt: prompt)
                        if verdict.accept && safe { confirmed = revised }
                        report["context"] = [
                            "prior_index": index - 1, "text": revised, "decision": verdict.diagnostic,
                            "prompt_safe": safe, "context_ms": contextMS,
                            "selected": verdict.accept && safe ? revised : selected
                        ] as [String: Any]
                    }
                    confirmedPrior = ["[silence]", "[hallucination]", "[decode_error]"].contains(confirmed)
                        ? "" : String(confirmed.suffix(240))
                }
                try Self.write("PUBLIC_REPLAY ", report)
            }
        }
        await preview.cleanup()
        await original.cleanup()
        await reviewer.cleanup()
    }
}
