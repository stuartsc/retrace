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

    private enum ReplayError: Error { case wrongCorpus }

    func testShortAndFullReadingsOnPinnedPublicAudio() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["RETRACE_PUBLIC_REPLAY_PCM"] else {
            throw XCTSkip("Opt in with the verified public Australian speech fixture")
        }
        let clips = try Self.clips(at: URL(fileURLWithPath: path))
        let previewPath = try XCTUnwrap(env["RETRACE_PUBLIC_REPLAY_PREVIEW"])
        let qualityPath = try XCTUnwrap(env["RETRACE_PUBLIC_REPLAY_QUALITY"])
        let preview = WhisperCppTranscriptionService(modelPath: previewPath, livePreview: true)
        let original = WhisperCppTranscriptionService(modelPath: previewPath)
        let reviewer = WhisperCppTranscriptionService(modelPath: qualityPath, samplingStrategy: .beamSearch(beamSize: 5))
        try await BackgroundProcessingContext.$permit.withValue(.init(threadCount: 1)) {
            try await preview.initialize()
            try await original.initialize()
            try await reviewer.initialize()
            for (index, pcm) in clips.enumerated() {
                let start = ContinuousClock.now
                let draft = try await preview.transcribeWithTimestamps(
                    pcm, wordLevel: false, initialPrompt: nil, languageHint: "en")
                let read = ContinuousClock.now
                let baseline = try await original.transcribeWithTimestamps(
                    pcm, wordLevel: false, initialPrompt: nil, languageHint: "en")
                let review = ContinuousClock.now
                let duration = Double(pcm.count) / 32_000
                let decision = try await LocalAudioRefinementDecode.run(
                    .init(data: pcm, sampleRate: 16_000, duration: duration), service: reviewer, prompt: nil)
                let finish = ContinuousClock.now
                let result = decision.transcription
                let sentences = SentenceSegmenter.segment(
                    words: result.words, fullText: result.text, fallbackDuration: duration,
                    wordTimingCoverage: result.wordTimingCoverage)
                let candidate = decision.shouldStoreText ? sentences.map(\.text).joined(separator: " ") : ""
                let gate = TranscriptRevisionQuality.evaluate(
                    stage: .quality, saved: draft.text, candidate: candidate,
                    confidence: LocalAudioRefinementDecode.revisionConfidence(result.words),
                    candidateIsClean: decision.status == .transcribed,
                    wordEvidence: result.words.map { ($0.word, $0.confidence) })
                let changesWords = LocalAudioRefinementDecode.comparableText(candidate)
                    != LocalAudioRefinementDecode.comparableText(draft.text)
                let report: [String: Any] = [
                    "corpus": Self.corpusDigest, "index": index, "samples": pcm.count / 2,
                    "baseline": baseline.text, "draft": draft.text, "quality": candidate,
                    "selected": gate.accept && changesWords ? candidate : draft.text,
                    "decision": gate.diagnostic,
                    "baseline_ms": read.duration(to: review) / .milliseconds(1),
                    "draft_ms": start.duration(to: read) / .milliseconds(1),
                    "quality_ms": review.duration(to: finish) / .milliseconds(1)
                ]
                let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
                // XCTest and the C decoder both log to stderr. Buffered print
                // can split one receipt at 4 KiB and splice native diagnostics
                // inside JSON when both streams are redirected to one file.
                var line = Data("PUBLIC_REPLAY ".utf8)
                line.append(json)
                line.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: line)
            }
        }
        await preview.cleanup()
        await original.cleanup()
        await reviewer.cleanup()
    }
}
