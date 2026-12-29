import AVFAudio
import CryptoKit
import Foundation
import Processing
import Shared
import XCTest
@testable import App

final class SustainedLivePreviewTests: XCTestCase {
    /// Uses only authored, file-rendered Australian speech. The model is supplied
    /// explicitly so ordinary tests never read recordings, request an asset or open a device.
    private func pinnedModel() throws -> LocalWindowedPreviewModel {
        guard let modelPath = ProcessInfo.processInfo.environment["RETRACE_SUSTAINED_PREVIEW_MODEL"] else {
            throw XCTSkip("Supply the pinned local tiny model for the paced two-track sentence replay")
        }
        let modelURL = URL(fileURLWithPath: modelPath)
        let digest = SHA256.hash(data: try Data(contentsOf: modelURL, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
        guard digest == "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b" else {
            throw VoiceRecognitionError.invalidInput
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "io.retrace.test.\(UUID())"))
        let selected = LivePreviewDecoderSelection.read(from: defaults, configuredPath: modelPath, includedModel: modelURL)
        guard selected.modelURL == modelURL, selected.requestsMetal else { throw VoiceRecognitionError.invalidInput }
        return LocalWindowedPreviewModel(selection: { selected })
    }

    /// Exercise the normal selected decoder, startup checks and governed CPU
    /// retry with speech independent of permission to use macOS speech synthesis.
    private func warm(_ model: LocalWindowedPreviewModel, governor: BackgroundProcessingGovernor) async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/audio_worker/readiness.wav")
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == 16_000,
              file.length == 48_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000) else {
            throw VoiceRecognitionError.invalidInput
        }
        try file.read(into: buffer)
        let pcm = Data(bytes: try XCTUnwrap(buffer.int16ChannelData?[0]), count: Int(buffer.frameLength) * 2)
        let started = ContinuousClock.now
        _ = try await model.withTurn(for: .microphone) {
            try await BackgroundProcessingContext.run(governor: governor, kind: .livePreview) {
                let result = try await model.transcribe(pcm, admission: nil)
                let words = Set(result.text.lowercased().split { !$0.isLetter }.map(String.init))
                let hits = words.intersection(["blue", "proposal", "draft"]).count
                let status = await model.status
                print("PREVIEW_STARTUP requests_metal=\(status?.requestsMetal == true) required_words=\(hits)/3 elapsed=\(started.duration(to: .now))")
                XCTAssertEqual(status?.state, .decoded)
                XCTAssertEqual(hits, 3)
            }
            return nil
        }
    }

    func testProductionStartupWithAuthoredPCM() async throws {
        let model = try pinnedModel()
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        try await model.acquire()
        do { try await warm(model, governor: governor) }
        catch { await model.release(); await governor.close(); throw error }
        await model.release()
        await governor.close()
    }

    func testWarmedOnDeviceFallbackKeepsSentenceInteriorsAndEndingsOnBothTracks() async throws {
        let model = try pinnedModel()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-sustained-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let references: [AudioSource: String] = [
            .microphone: "On Thursday the courier counted twelve green folders before returning to the railway station.",
            .system: "Please move the copper lantern to the northern balcony before the evening concert begins."
        ]
        var tracks = [AudioSource: [Int16]]()
        for (source, text) in references {
            let name = "\(source.rawValue).wav"
            if let fixtures = ProcessInfo.processInfo.environment["RETRACE_SUSTAINED_PREVIEW_FIXTURES"] {
                let url = URL(fileURLWithPath: fixtures, isDirectory: true).appendingPathComponent(name)
                let expected = source == .microphone
                    ? "be77a37682c223cbb00023fc4795e1936a56e46eccdb590cfec401193960687c"
                    : "9ecbe1542c305ed65439804e76921a50241596e691e555700fe04bae884f5351"
                let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
                guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                      (1...640_000).contains(properties.fileSize ?? 0),
                      SHA256.hash(data: try Data(contentsOf: url)).map({ String(format: "%02x", $0) }).joined() == expected else {
                    throw VoiceRecognitionError.invalidInput
                }
                tracks[source] = try readSpeech(url)
            } else {
                tracks[source] = try render(text, to: folder.appendingPathComponent(name))
            }
        }
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        try await model.acquire()
        do { try await warm(model, governor: governor) }
        catch { await model.release(); await governor.close(); throw error }
        let microphone = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .microphone)
        let mac = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .system)
        let controller = LiveTranscriptionController(changed: {}, makeSystemRecognizer: { UnavailableSentenceStream() },
            makeWindowedRecognizer: { mac }, makeMicrophoneWindowedRecognizer: { microphone },
            nativeSpeechAssetsInstalled: { false }, makeRecognizer: { UnavailableSentenceStream() })
        await controller.setSystemAudioEnabled(true)
        await controller.setEnabled(true)
        await controller.setRecording(true)
        do {
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            while !(await controller.snapshot().sources.values.allSatisfy { $0.state == .windowedPreview }) {
                if ContinuousClock.now >= limit { throw VoiceRecognitionError.unavailable }
                try await Task.sleep(for: .milliseconds(10))
            }
            let generation = UUID(), micContinuity = UUID(), macContinuity = UUID(), origin = Date()
            let output = NativeMutationFence()
            let clock = ContinuousClock.now
            let authoredStart = AudioCaptureClock.nowNanos()
            let length = try XCTUnwrap(tracks.values.map(\.count).max())
            var firstWords = [AudioSource: Duration]()
            var latestFeedDelay: UInt64 = 0
            for offset in stride(from: 0, to: length, by: 480) {
                try await Task.sleep(until: clock.advanced(by: .nanoseconds(min(offset + 480, length) * 62_500)), clock: .continuous)
                for (source, samples) in tracks where offset < samples.count {
                    let end = min(offset + 480, samples.count), count = end - offset
                    let data = samples[offset..<end].withUnsafeBytes { Data($0) }
                    let callback = AudioCaptureClock.nowNanos()
                    let due = authoredStart + UInt64(end) * 62_500
                    if firstWords[source] == nil, callback > due {
                        latestFeedDelay = max(latestFeedDelay, callback - due)
                    }
                    controller.input.offer(.init(timestamp: origin.addingTimeInterval(Double(offset) / 16_000),
                        audioData: data, duration: Double(count) / 16_000, source: source,
                        sampleIdentity: .init(recordingGeneration: generation, continuityID: source == .microphone ? micContinuity : macContinuity,
                            startSample: Int64(offset), sampleCount: Int64(count), sampleRate: 16_000, approximateOrigin: origin),
                        clockAnchor: .init(sampleContinuousNanos: authoredStart + UInt64(offset) * 62_500,
                            callbackContinuousNanos: callback, uncertaintyNanos: nil,
                            nativePresentationValue: Int64(offset), nativePresentationTimescale: 16_000,
                            nativeSampleRate: 16_000, nativeFrameCount: count),
                        systemAudioAdmission: source == .system ? output : nil))
                }
                let snapshot = await controller.snapshot()
                for (source, lane) in snapshot.sources where firstWords[source] == nil && !lane.spans.isEmpty {
                    firstWords[source] = clock.duration(to: .now)
                }
            }
            let snapshot = await controller.snapshot()
            let traces = await controller.measuredTraces()
            for (source, reference) in references {
                let trace = try XCTUnwrap(traces.first { $0.source == source })
                let timing = try XCTUnwrap(trace.timing)
                let append = try XCTUnwrap(timing.appendContinuousNanos)
                XCTAssertNil(trace.drawContinuousNanos, "A headless test cannot claim visible UI timing")
                XCTAssertEqual(timing.tapContinuousNanos, authoredStart)
                XCTAssertGreaterThanOrEqual(append, authoredStart)
                XCTAssertGreaterThanOrEqual(timing.partialContinuousNanos, append)
                print("AUTHORED_TIMING source=\(source.rawValue) append_ms=\((append &- authoredStart) / 1_000_000) inference_ms=\((timing.partialContinuousNanos &- append) / 1_000_000) max_feed_late_ms=\(latestFeedDelay / 1_000_000)")
                let spans = try XCTUnwrap(snapshot.sources[source]?.spans)
                let words = spans.map(\.text).joined(separator: " ").lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
                let expected = reference.lowercased().split { !$0.isLetter }.map(String.init)
                let canonical = words.map { $0 == "12" ? "twelve" : $0 }
                let recall = Self.inOrderMatches(canonical, expected) / Double(expected.count)
                print("PREVIEW_REPLAY source=\(source.rawValue) expected=\(expected.count) recall=\(recall) ending=\(canonical.last == expected.last) first_controller=\(String(describing: firstWords[source]))")
                XCTAssertGreaterThanOrEqual(recall, 0.75, "\(source.rawValue) sentence word recall: \(recall)")
                XCTAssertEqual(canonical.last, expected.last, "The end of the authored sentence must survive")
                XCTAssertLessThan(try XCTUnwrap(firstWords[source]), .seconds(2), "Warmed onset to Live controller, including leading fixture silence")
            }
        } catch {
            await controller.close()
            await model.release()
            await governor.close()
            throw error
        }
        await controller.close()
        await model.release()
        await governor.close()
    }

    private func render(_ text: String, to url: URL) throws -> [Int16] {
        let synth = Process()
        synth.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        synth.arguments = ["-v", "Karen", "-r", "152", "--file-format=WAVE", "--data-format=LEI16@16000", "-o", url.path, text]
        try synth.run()
        synth.waitUntilExit()
        guard synth.terminationStatus == 0 else { throw VoiceRecognitionError.unavailable }
        return try readSpeech(url)
    }

    private func readSpeech(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == 16_000,
              file.length > 0, file.length < 320_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw VoiceRecognitionError.invalidInput
        }
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.int16ChannelData?[0])
        guard UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)).contains(where: { $0 != 0 }) else {
            XCTFail("macOS rendered digital silence. The sustained preview test did not run.")
            throw VoiceRecognitionError.invalidInput
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))) + Array(repeating: 0, count: 32_000)
    }

    private static func inOrderMatches(_ words: [String], _ reference: [String]) -> Double {
        var prior = [Int](repeating: 0, count: reference.count + 1)
        for word in words {
            var row = prior
            for (i, wanted) in reference.enumerated() {
                row[i + 1] = word == wanted ? prior[i] + 1 : max(prior[i + 1], row[i])
            }
            prior = row
        }
        return Double(prior[reference.count])
    }
}

private actor UnavailableSentenceStream: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        throw VoiceRecognitionError.missingAssets
    }
}
