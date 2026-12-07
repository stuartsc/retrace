import AVFoundation
import Foundation
import Processing
import Shared
import Storage
import XCTest

/// Re-encodes private fixture copies. The original AAC is always the comparison point.
final class RoomToneCodecBenchmarkTests: XCTestCase {
    private let rate = 16_000

    func testCompareFaintVoicesRoomToneAndOriginalAAC() async throws {
        guard ProcessInfo.processInfo.environment["RETRACE_CODEC_EVALUATION"] == "1",
              let modelPath = ProcessInfo.processInfo.environment["RETRACE_CODEC_TEST_MODEL"],
              FileManager.default.isReadableFile(atPath: modelPath) else {
            throw XCTSkip("Opt-in authored re-transcription needs an existing local Whisper model")
        }
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let old = project.appendingPathComponent("docs/fixtures/responsiveness/2026-09-28/authored-codec-output/existing-quality-based.m4a")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codec-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let speechFixture = project.appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords/authored.wav")
        let original = samples(try AudioFileDecoder.decodeToPCM(fileURL: speechFixture).data)
        let writer = AudioSegmentWriter(storageRoot: directory)
        let whisper = WhisperCppTranscriptionService(modelPath: modelPath, useGPU: false)
        // The second and third cases are scaled synthetic Australian speech, not human whispers.
        let targets = ["retainedAAC", "voiceMinus45", "voiceMinus55", "roomTone"]
        do {
            try await whisper.initialize()
            for (i, label) in targets.enumerated() {
                let baseline: URL
                if i == 0 { baseline = old }
                else {
                    let sample: [Int16]
                    if i == 3 { sample = roomNoise() }
                    else { sample = scaled(original, target: pow(10, Double(i == 1 ? -45 : -55) / 20)) }
                    let out = try await writer.writeAudioSegment(audioData: bytes(sample), startTime: 0,
                        endTime: Double(sample.count) / Double(rate), timestamp: Date(timeIntervalSince1970: Double(1_700_000_000 + i * 60)),
                        source: .microphone)
                    baseline = directory.appendingPathComponent(out.filePath)
                }
                let input = samples(try AudioFileDecoder.decodeToPCM(fileURL: baseline).data)
                let baseSize = try baseline.resourceValues(forKeys: [.fileSizeKey]).fileSize!
                let reference = i == 0 ? nil : (i == 3 ? "" : try String(contentsOf: speechFixture.deletingLastPathComponent().appendingPathComponent("reference.txt"), encoding: .utf8))
                try await report(baseline, caseName: label, codec: "baselineAAC", baselineBytes: baseSize,
                                 reference: reference, original: input, recognizer: whisper)
                for (name, codec, ext) in [("opus", kAudioFormatOpus, "caf"), ("heAAC", kAudioFormatMPEG4AAC_HE, "m4a")] {
                    let url = directory.appendingPathComponent("\(label)-\(name).\(ext)")
                    do {
                        let supported = try encode(input, codec: codec, url: url)
                        try await report(url, caseName: label, codec: name, baselineBytes: baseSize, reference: reference,
                                         original: input, recognizer: whisper, requestedRate: supported)
                    } catch {
                        try emit(["fixture": label, "codec": name, "status": "unsupportedEncodeOrDecode",
                                  "error_domain": (error as NSError).domain, "error_code": (error as NSError).code])
                    }
                }
            }
            await whisper.cleanup()
        } catch { await whisper.cleanup(); throw error }
    }

    private func encode(_ values: [Int16], codec: AudioFormatID, url: URL) throws -> Int {
        let input = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        // HE-AAC commonly advertises only higher output sample rates. Let afconvert resample in that case.
        for outputRate in (codec == kAudioFormatOpus ? [16_000] : [16_000, 24_000, 32_000, 48_000]) {
            let settings: [String: Any] = [AVFormatIDKey: codec, AVSampleRateKey: outputRate, AVNumberOfChannelsKey: 1]
            guard let format = AVAudioFormat(settings: settings), let encoder = AVAudioConverter(from: input, to: format) else { continue }
            let rates = (encoder.applicableEncodeBitRates ?? []).map(\.intValue).filter { $0 > 0 }
            let bitRate: Int
            if codec == kAudioFormatOpus { guard rates.isEmpty || rates.contains(16_000) else { continue }; bitRate = 16_000 }
            else { guard let chosen = rates.filter({ (12_000...32_000).contains($0) }).min(by: { abs($0 - 16_000) < abs($1 - 16_000) }) else { continue }; bitRate = chosen }
            let wav = url.deletingPathExtension().appendingPathExtension("wav")
            try writePCM(values, to: wav)
            defer { try? FileManager.default.removeItem(at: wav) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            p.arguments = [wav.path, url.path, "-f", codec == kAudioFormatOpus ? "caff" : "m4af",
                           "-d", (codec == kAudioFormatOpus ? "opus" : "aach") + "@\(outputRate)", "-b", String(bitRate), "-c", "1"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus == 0 { return bitRate }
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        throw CodecTrialFailure.unsupported
    }

    private func writePCM(_ values: [Int16], to url: URL) throws {
        let f = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f, frameCapacity: UInt32(values.count)))
        buffer.frameLength = buffer.frameCapacity
        values.withUnsafeBufferPointer { p in buffer.int16ChannelData![0].update(from: p.baseAddress!, count: p.count) }
        try AVAudioFile(forWriting: url, settings: f.settings, commonFormat: .pcmFormatInt16, interleaved: true).write(from: buffer)
    }

    private func report(_ url: URL, caseName: String, codec: String, baselineBytes: Int, reference: String?,
                        original: [Int16], recognizer: WhisperCppTranscriptionService, requestedRate: Int = 0) async throws {
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: url)
        let signal = samples(decoded.data)
        guard !signal.isEmpty else { throw CodecTrialFailure.empty }
        let gain = min(8, max(1, 0.06 / max(rms(signal), 0.000001)))
        let analysis = signal.map { Int16(clamping: Int((Double($0)*gain).rounded())) }
        let result = try await recognizer.transcribeWithTimestamps(bytes(analysis), wordLevel: false, initialPrompt: nil, languageHint: "en")
        let hypothesis = words(result.text)
        var timings: [Double] = []
        // Reopen for each seek, include file construction and decoding the first 100 ms.
        for fraction in [0.75, 0.1, 0.5, 0.25, 0.85] {
            let start = ProcessInfo.processInfo.systemUptime
            let f = try AVAudioFile(forReading: url)
            f.framePosition = Int64(Double(f.length) * fraction)
            let count = UInt32(f.processingFormat.sampleRate * 0.1)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: count) else { throw CodecTrialFailure.empty }
            try f.read(into: buffer, frameCount: count)
            guard buffer.frameLength > 0 else { throw CodecTrialFailure.empty }
            timings.append(1000*(ProcessInfo.processInfo.systemUptime-start))
        }
        let count = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        var row: [String: Any] = ["fixture": caseName, "codec": codec, "requested_bps": requestedRate, "status": "decoded",
            "bytes": count, "savings_fraction": 1-Double(count)/Double(baselineBytes), "frames_at_16khz": signal.count,
            "frame_delta": signal.count-original.count, "max_of_five_seek_ms": timings.max()!,
            "decoded_rms_dbfs": 20*log10(max(rms(signal),0.0000001)), "hypothesis_words": hypothesis.count]
        if let reference {
            let expected = words(reference)
            var costs = Array(0...hypothesis.count)
            for w in expected {
                var next = [costs[0]+1]
                for (j,v) in hypothesis.enumerated() { next.append(min(next[j]+1, costs[j+1]+1, costs[j] + (w == v ? 0 : 1))) }
                costs = next
            }
            row["asr_reference_words"] = expected.count
            row["asr_word_errors"] = costs.last!
            row["critical_terms_recalled"] = ["approve","payment","yesterday","amount"].filter { hypothesis.contains(Substring($0)) }.count
        }
        try emit(row)
    }

    private func emit(_ row: [String: Any]) throws {
        print("ROOM_TONE_CODEC " + String(decoding: try JSONSerialization.data(withJSONObject: row, options: .sortedKeys), as: UTF8.self))
    }
    private func words(_ value: String) -> [Substring] { value.lowercased().split { !$0.isLetter && !$0.isNumber } }
    private func bytes(_ values: [Int16]) -> Data { values.withUnsafeBytes { Data($0) } }
    private func samples(_ d: Data) -> [Int16] { d.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) } }
    private func rms(_ s: [Int16]) -> Double { sqrt(s.reduce(0.0) { $0+Double($1)*Double($1) } / Double(max(1,s.count)))/32768 }
    private func scaled(_ s: [Int16], target: Double) -> [Int16] {
        let gain = target / max(rms(s), 0.000001)
        return s.map { Int16(clamping: Int((Double($0)*gain).rounded())) }
    }
    private func roomNoise() -> [Int16] {
        var state: UInt32 = 7
        return (0..<(15*rate)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int16(Int(state >> 24) - 128)
        }
    }
    private enum CodecTrialFailure: Error { case unsupported, empty }
}
