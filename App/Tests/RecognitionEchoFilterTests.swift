import AVFoundation
import Foundation
import Shared
import XCTest
@testable import App

final class RecognitionEchoFilterTests: XCTestCase {
    private let frames = 320
    private let zero: UInt64 = 2_000_000_000

    private struct Track {
        let generation = UUID()
        var continuity = UUID()
    }

    private func makeSignal(_ count: Int) -> [Int16] {
        // Deterministic broad-band, varying-amplitude output. A single tone
        // cannot establish acoustic delay unambiguously.
        var state = UInt32(1_987_227_312)
        var previous = 0.0
        return (0..<count).map { i in
            state = state &* 1_664_525 &+ 1_013_904_223
            let noise = Double(Int32(bitPattern: state)) / Double(Int32.max)
            previous = 0.65 * previous + 0.35 * noise
            return Int16(previous * (11_000 + 3_500 * sin(Double(i) / 149)))
        }
    }

    private func packet(_ source: AudioSource, start: Int, pcm: [Int16], track: Track,
                        fence: NativeMutationFence? = nil, clockShift: Int64 = 0,
                        uncertainty: UInt64? = 30_000, boundary: AudioCaptureBoundary? = nil,
                        microphoneRouteAdmission: NativeMutationFence? = nil) -> CapturedAudio {
        let time = UInt64(Int64(zero) + Int64(start) * 62_500 + clockShift)
        let anchor = AudioCaptureClockAnchor(sampleContinuousNanos: time, callbackContinuousNanos: time + 2_000_000,
            uncertaintyNanos: uncertainty, nativePresentationValue: Int64(start), nativePresentationTimescale: 16_000,
            nativeSampleRate: 16_000, nativeFrameCount: pcm.count, boundary: boundary)
        let identity = LiveAudioSampleIdentity(recordingGeneration: track.generation, continuityID: track.continuity,
            startSample: Int64(start), sampleCount: Int64(pcm.count), sampleRate: 16_000,
            approximateOrigin: Date(timeIntervalSince1970: 1_800_000_000))
        return CapturedAudio(timestamp: identity.approximateOrigin.addingTimeInterval(Double(start) / 16_000),
            audioData: pcm.withUnsafeBytes { Data($0) }, duration: Double(pcm.count) / 16_000, source: source,
            sampleIdentity: identity, voiceMarkerPlaybackAdmission: source == .microphone ? .init(revision: 7, suppressed: false) : nil,
            clockAnchor: anchor, systemAudioAdmission: fence, microphoneRouteAdmission: microphoneRouteAdmission)
    }

    private func echoed(_ signal: [Int16], start: Int, delay: Int) -> [Int16] {
        (start..<start + frames).map { index in index < delay ? 0 : signal[index - delay] / 3 }
    }

    func testDelayedPermittedOutputSuppressesOnlyConfirmedRecognitionCopyAndVetoesMarker() {
        let signal = makeSignal(20_000), fence = NativeMutationFence()
        let microphoneRouteAdmission = NativeMutationFence()
        let mic = Track(), mac = Track(), delay = 4_707   // 294.2 ms, between coarse bins
        var filter = RecognitionEchoFilter(), suppressed = 0
        for start in stride(from: 0, to: 19_840, by: frames) {
            let output = packet(.system, start: start, pcm: Array(signal[start..<start + frames]), track: mac, fence: fence)
            XCTAssertEqual(filter.recognitionPacket(output).audioData, output.audioData)
            let input = packet(.microphone, start: start, pcm: echoed(signal, start: start, delay: delay), track: mic,
                microphoneRouteAdmission: microphoneRouteAdmission)
            let original = input.audioData
            let result = filter.recognitionPacket(input)
            if result.confirmedPlaybackEcho {
                suppressed += 1
                XCTAssertGreaterThanOrEqual(start, delay)
                XCTAssertEqual(result.audioData, Data(count: frames * 2))
                XCTAssertEqual(result.voiceMarkerPlaybackAdmission?.revision, 7)
                XCTAssertEqual(result.sampleIdentity, input.sampleIdentity)
                XCTAssertEqual(result.clockAnchor, input.clockAnchor)
                XCTAssertTrue(result.microphoneRouteAdmission === microphoneRouteAdmission)
                XCTAssertEqual(result.id, input.id)
                XCTAssertNotEqual(result.audioData, original)
            }
            XCTAssertEqual(input.audioData, original)
        }
        XCTAssertGreaterThan(suppressed, 34)
    }

    func testAuthoredSpeechWithDelayedAcousticCopyAndDistinctOriginalTracks() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = package.appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords/authored.wav")
        let file = try AVAudioFile(forReading: fixture, commonFormat: .pcmFormatInt16, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.int16ChannelData?[0])
        let signal = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        let mac = Track(), mic = Track(), fence = NativeMutationFence()
        var filter = RecognitionEchoFilter(), signalPackets = 0, suppressed = 0
        let delay = 2_217
        for start in stride(from: 0, through: signal.count - frames, by: frames) {
            let output = packet(.system, start: start, pcm: Array(signal[start..<start + frames]), track: mac, fence: fence)
            _ = filter.recognitionPacket(output)
            let echo = echoed(signal, start: start, delay: delay)
            let input = packet(.microphone, start: start, pcm: echo, track: mic)
            let copy = filter.recognitionPacket(input)
            if echo.contains(where: { abs(Int($0)) > 280 }) {
                signalPackets += 1
                if copy.confirmedPlaybackEcho { suppressed += 1 }
            }
        }
        XCTAssertGreaterThan(signalPackets, 30)
        XCTAssertGreaterThan(suppressed, signalPackets / 3, "Only confidently attributed synthetic echo can be suppressed.")
    }

    func testDriftTracksWithoutErasingSimultaneousQuietLocalSpeechOrAPauseBoundary() {
        let signal = makeSignal(32_000), fence = NativeMutationFence()
        let mac = Track(), mic = Track()
        var filter = RecognitionEchoFilter(), matchedAfterDrift = 0
        for pass in 0..<90 {
            let start = pass * frames
            let delay = 1_093 + pass / 6
            let output = packet(.system, start: start, pcm: Array(signal[start..<start + frames]), track: mac, fence: fence)
            _ = filter.recognitionPacket(output)
            var echo = echoed(signal, start: start, delay: delay)
            let hasLocalSpeech = (40...46).contains(pass)
            if hasLocalSpeech {
                // A -55 dBFS local vowel appears for only six ms inside the echo.
                let phaseStep = 2.0 * Double.pi * 260.0 / 16_000.0
                for i in 140..<236 { echo[i] += Int16(85.0 * sin(phaseStep * Double(i))) }
            }
            let input = packet(.microphone, start: start, pcm: echo, track: mic,
                               clockShift: Int64(pass * 25), boundary: pass == 60 ? .sleepWake : nil)
            let result = filter.recognitionPacket(input)
            if hasLocalSpeech || pass == 60 {
                XCTAssertEqual(result.audioData, input.audioData)
                XCTAssertFalse(result.confirmedPlaybackEcho)
            } else if pass > 63, result.confirmedPlaybackEcho {
                matchedAfterDrift += 1
            }
        }
        XCTAssertGreaterThan(matchedAfterDrift, 15)
    }

    func testRevocationMissingAuthorityAndUnmappedClocksPreserveMicrophone() {
        let signal = makeSignal(19_200), fence = NativeMutationFence(), replacementFence = NativeMutationFence()
        let mac = Track(), mic = Track()
        var filter = RecognitionEchoFilter(), beforeRevoke = 0
        for step in 0..<60 {
            let start = step * frames
            if step == 24 { fence.invalidate() }
            if step != 24 {
                _ = filter.recognitionPacket(packet(.system, start: start, pcm: Array(signal[start..<start + frames]),
                    track: mac, fence: step < 30 ? fence : step >= 40 ? replacementFence : nil))
            }
            let audio = packet(.microphone, start: start, pcm: echoed(signal, start: start, delay: 995), track: mic,
                               uncertainty: step >= 40 ? nil : 30_000)
            let result = filter.recognitionPacket(audio)
            if step >= 24 {
                XCTAssertEqual(result.audioData, audio.audioData)
                XCTAssertFalse(result.confirmedPlaybackEcho)
            } else if result.confirmedPlaybackEcho { beforeRevoke += 1 }
        }
        XCTAssertGreaterThan(beforeRevoke, 10)
    }

    func testRepeatingToneAndOutsideDelayRangeAreAmbiguous() {
        let signal = makeSignal(19_200)
        let phaseStep = 2.0 * Double.pi * 250.0 / 16_000.0
        let tone: [Int16] = (0..<19_200).map { Int16(9_000.0 * sin(phaseStep * Double($0))) }
        let cases: [([Int16], Int)] = [(signal, 5_900), (tone, 1_100)]
        for (source, delay) in cases {
            let mac = Track(), mic = Track(), fence = NativeMutationFence()
            var filter = RecognitionEchoFilter()
            for start in stride(from: 0, to: source.count, by: frames) {
                _ = filter.recognitionPacket(packet(.system, start: start, pcm: Array(source[start..<start + frames]),
                    track: mac, fence: fence))
                let input = packet(.microphone, start: start, pcm: echoed(source, start: start, delay: delay), track: mic)
                let result = filter.recognitionPacket(input)
                XCTAssertEqual(result.audioData, input.audioData)
                XCTAssertFalse(result.confirmedPlaybackEcho)
            }
        }
    }
}
