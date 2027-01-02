import AVFoundation
import CryptoKit
import Foundation
import Processing
import Shared
import Speech
import XCTest

/// Explicit, silent authored-PCM replay. No capture device, playback, UI, download or live store.
final class LiveTranscriptionNativeTests: XCTestCase {
    func testPacedAuthoredPCMReportsActualDraftLatency() async throws {
        guard ProcessInfo.processInfo.environment["RETRACE_LIVE_DRAFT_NATIVE_TEST"] == "1" else {
            throw XCTSkip("Opt-in authored on-device streaming comparison")
        }
        try await validateAuthoredPCM(requireContinuousCoverage: false)
    }

    func testNativeFinalizationCoversAuthoredPCMWhileInputRemainsOpen() async throws {
        guard ProcessInfo.processInfo.environment["RETRACE_NATIVE_FIRST_PASS_COVERAGE_TEST"] == "1" else {
            throw XCTSkip("Opt-in native continuous coverage gate; no automatic asset download")
        }
        try await validateAuthoredPCM(requireContinuousCoverage: true)
    }

    func testAuthoredVocabularyUsingProductionSpeech() async throws {
        try await compareSpelling(engine: .production)
    }

    func testAuthoredVocabularyUsingFastSpeech() async throws {
        try await compareSpelling(engine: .fastSpeech)
    }

    func testAuthoredVocabularyUsingDictationWithoutHints() async throws {
        try await compareSpelling(engine: .dictation)
    }

    func testAuthoredVocabularyUsingDictationWithHints() async throws {
        try await compareSpelling(engine: .hintedDictation)
    }

    private func compareSpelling(engine: SpellingBenchmarkEngine) async throws {
        guard ProcessInfo.processInfo.environment["RETRACE_SPELLING_COMPARISON"] == "1" else {
            throw XCTSkip("Authored vocabulary comparison is explicitly enabled")
        }
        try await validateAuthoredPCM(requireContinuousCoverage: false, engine: engine, comparison: true)
    }

    private func validateAuthoredPCM(requireContinuousCoverage: Bool, engine: SpellingBenchmarkEngine = .production,
                                    comparison: Bool = false) async throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("Requires macOS 26 speech modules") }
        let recognizer = try await engine.installedRecognizer()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = root.appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords/authored.wav")
        let bytes = try Data(contentsOf: fixture)
        XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            "271a49fc227c083978627f4ea436d4f5c155514542d9089390a6885182c3cd00")
        let file = try AVAudioFile(forReading: fixture, commonFormat: .pcmFormatInt16, interleaved: true)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        let pcm = Data(bytes: samples, count: Int(buffer.frameLength) * 2)
        let generation = UUID(), continuity = UUID()
        let (stream, continuation) = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let collector = DraftNativeReceipt()
        let recognition = Task {
            try await recognizer.run(input: stream) { try await collector.receive($0) }
        }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            continuation.finish(); recognition.cancel()
        }
        do {
            for _ in 0..<1_000 {
                if await collector.ready { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard await collector.ready else {
                continuation.finish(); recognition.cancel(); _ = await recognition.result
                deadline.cancel(); await deadline.value
                XCTFail("Native preparation did not become ready in ten seconds"); return
            }
            let started = ContinuousClock.now, origin = Date()
            await collector.begin(started)
            var sample = 0
            while sample < pcm.count / 2 {
                let count = min(1_600, pcm.count / 2 - sample)
                let identity = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                    startSample: Int64(sample), sampleCount: Int64(count), sampleRate: 16_000, approximateOrigin: origin)
                // The first sample's timestamp is earlier than the tap's delivery.
                // No complete packet is available until its last sample arrives.
                let packetEnd = started.advanced(by: .seconds(Double(sample + count) / 16_000))
                try await ContinuousClock().sleep(until: packetEnd, tolerance: .milliseconds(2))
                let result = continuation.yield(CapturedAudio(timestamp: origin.addingTimeInterval(Double(sample) / 16_000),
                    audioData: pcm.subdata(in: sample * 2..<(sample + count) * 2), duration: Double(count) / 16_000,
                    source: .microphone, sampleIdentity: identity))
                if case .dropped = result { throw VoiceRecognitionError.droppedInput }
                sample += count
            }
            if requireContinuousCoverage {
                let source = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                    startSample: 0, sampleCount: Int64(sample), sampleRate: 16_000, approximateOrigin: origin)
                // Packet delivery and finalization are independent native tasks.
                // Request readiness is not coverage and does not close input.
                let limit = ContinuousClock.now.advanced(by: .seconds(1))
                var requested = false
                while ContinuousClock.now < limit {
                    do {
                        try await recognizer.requestFinalization(source: source, throughSample: Int64(sample))
                        requested = true; break
                    } catch VoiceRecognitionError.inputPending {
                        try await Task.sleep(until: min(limit, ContinuousClock.now.advanced(by: .milliseconds(20))), clock: .continuous)
                    }
                }
                XCTAssertTrue(requested, "Native source must accept the exact durable-batch boundary")
                var covered: Int64 = -1
                while requested, ContinuousClock.now < limit {
                    let through = await collector.finalizedThrough
                    if through >= Int64(sample), ContinuousClock.now < limit {
                        covered = through
                        break
                    }
                    try await Task.sleep(until: min(limit, ContinuousClock.now.advanced(by: .milliseconds(20))), clock: .continuous)
                }
                XCTAssertGreaterThanOrEqual(covered, Int64(sample),
                    "Native reuse requires ordered full coverage within the worker's bounded wait, before stream end")
            }
            continuation.finish()
            try await recognition.value
            deadline.cancel(); await deadline.value
        } catch {
            continuation.finish(); recognition.cancel(); deadline.cancel()
            _ = await recognition.result; await deadline.value
            throw error
        }
        let reference = try String(contentsOf: fixture.deletingLastPathComponent().appendingPathComponent("reference.txt"), encoding: .utf8)
        let receipt = await collector.report(reference)
        // Numeric/categorical output only; do not log recognised content.
        let report = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        print("LIVE_DRAFT_NATIVE_AUTHORED " + engine.rawValue + " " + String(decoding: report, as: UTF8.self))
        XCTAssertGreaterThan(receipt["updates"] ?? 0, 0)
        XCTAssertGreaterThan(receipt["final_updates"] ?? 0, 0)
        XCTAssertGreaterThanOrEqual(receipt["first_update_seconds"] ?? -1, 0)
        if comparison { return } // Keep all measured arms, including those that miss promotion thresholds.
        // This clock stops at recognition. A faster result here is necessary
        // but cannot establish the separate microphone-to-draw p95 target.
        XCTAssertLessThan(receipt["first_update_seconds"] ?? .infinity, 2,
            "A first word that already takes two seconds to recognise cannot reach Live on time")
        XCTAssertEqual(receipt["critical_phrase_preserved"], 1,
            "Negation/payment phrase must survive before promoting this native candidate")
    }
}

final class DraftNativeReceiptTests: XCTestCase {
    func testPunctuationIsNotASpokenPreviewAndARepairedOpeningIsScoredTwice() async throws {
        let collector = DraftNativeReceipt()
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: Date())
        func words(_ text: String, final: Bool = false) -> VoiceRecognitionEvent {
            .update(.init(source: source, startSample: 0, endSample: 16_000, text: text, tokens: [], isFinal: final))
        }
        await collector.begin(.now)
        try await collector.receive(words(" … "))
        let reference = "The proposal. Do not approve the payment."
        let empty = await collector.report(reference)
        XCTAssertEqual(empty["first_update_seconds"], -1)
        try await collector.receive(words("A proposal"))
        try await collector.receive(words("The proposal. Do not approve the payments.", final: true))
        let receipt = await collector.report(reference)
        XCTAssertGreaterThanOrEqual(receipt["first_update_seconds"] ?? -1, 0)
        XCTAssertEqual(receipt["first_preview_word_preserved"], 0)
        XCTAssertEqual(receipt["first_word_preserved"], 1)
        XCTAssertEqual(receipt["word_errors"], 1)
        XCTAssertEqual(receipt["critical_phrase_preserved"], 0)
    }
}

private actor DraftNativeReceipt {
    var ready = false
    private var started: ContinuousClock.Instant?
    private var first: Double?
    private var firstPreviewWord: String?
    private var updates = 0
    private var finals = 0
    private var finalElapsed: Double?
    private var finalText = ""
    var finalizedThrough: Int64 = -1
    func begin(_ clock: ContinuousClock.Instant) { started = clock }
    func receive(_ event: VoiceRecognitionEvent) throws {
        switch event {
        case .ready: ready = true
        case .discontinuity: throw VoiceRecognitionError.discontinuity
        case .finalized(_, _, let through): finalizedThrough = max(finalizedThrough, through)
        case .update(let update):
            guard let started else { throw VoiceRecognitionError.invalidInput }
            let d = started.duration(to: .now)
            let elapsed = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
            updates += 1
            if first == nil, let word = update.text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first {
                first = elapsed
                firstPreviewWord = String(word)
            }
            if update.isFinal { finals += 1; finalElapsed = elapsed; finalText += " " + update.text }
        }
    }
    func report(_ reference: String) -> [String: Double] {
        let normal = finalText.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        let heard = normal.split(separator: " ")
        let expected = reference.lowercased().split { !$0.isLetter && !$0.isNumber }
        var row = Array(0...heard.count)
        for word in expected {
            var next = [row[0] + 1]
            for (index, actual) in heard.enumerated() {
                next.append(min(next[index] + 1, row[index+1] + 1, row[index] + (word == actual ? 0 : 1)))
            }
            row = next
        }
        let lexical = ["draft", "approve", "payment", "approved", "yesterday", "amount"]
        return ["word_errors": Double(row.last ?? 0), "reference_words": Double(expected.count),
            "critical_terms_recalled": Double(lexical.filter { heard.contains(Substring($0)) }.count), "critical_terms": Double(lexical.count),
            "first_word_preserved": !expected.isEmpty && heard.first == expected.first ? 1 : 0,
            "first_preview_word_preserved": !expected.isEmpty && firstPreviewWord == expected.first.map(String.init) ? 1 : 0,
            "updates": Double(updates), "final_updates": Double(finals),
            "first_update_seconds": first ?? -1, "last_final_seconds": finalElapsed ?? -1,
            "critical_phrase_preserved": (" " + normal + " ").contains(" do not approve the payment ") ? 1 : 0,
            "final_word_count": Double(normal.split(separator: " ").count), "audio_seconds": 10.7316875]
    }
}
