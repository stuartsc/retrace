import XCTest
import Shared
@testable import Processing

final class AudioSpeechActivityPolicyTests: XCTestCase {
    private static let savedSampleRate = 16_000
    private static let savedSampleCount = 15 * savedSampleRate

    func testWhisperPreparationKeepsEveryPCM16ValueIncludingAnUnalignedTail() {
        let values = (0...Int(UInt16.max)).map { Int16(truncatingIfNeeded: $0) }
        let expected = values.map { Float($0) / 32768 }
        let data = values.withUnsafeBytes { Data($0) }
        var shifted = Data([0])
        shifted.append(data)
        shifted.append(0xff)
        for input in [data, shifted.dropFirst(), shifted.dropFirst().dropLast()] {
            let actual = SpeechPCM16.normalisedFloats(input)
            XCTAssertEqual(actual.count, values.count)
            XCTAssertTrue(actual.elementsEqual(expected, by: { $0.bitPattern == $1.bitPattern }))
        }
        XCTAssertEqual(SpeechPCM16.normalisedFloats(Data()), [])
        XCTAssertEqual(SpeechPCM16.normalisedFloats(Data([0xff])), [])
    }

    func testAcceleratedWindowsEqualTheScalarPolicyAtThresholdsAcrossTilesAndTails() {
        func check(_ values: [Int16], rate: Int, channels: Int) {
            var input = Data([123])
            input.append(values.withUnsafeBytes { Data($0) })
            input.append(0xff)
            let result = AudioSpeechActivityPolicy.evaluate(input.dropFirst(), sampleRate: rate, channels: channels)
            let perWindow = rate * channels / 4
            var total = 0.0, peak = 0.0, active = 0
            for start in stride(from: 0, to: values.count, by: perWindow) {
                let window = values[start..<min(start + perWindow, values.count)]
                let power = window.reduce(0.0) { sum, value in
                    let scalar = Double(value) / 32768.0
                    return sum + scalar * scalar
                }
                let rms = (power / Double(window.count)).squareRoot()
                total += power
                peak = max(peak, rms)
                if rms >= 0.004 { active += window.count }
            }
            let global = (total / Double(values.count)).squareRoot()
            XCTAssertEqual(result.fullBatchRMS.bitPattern, global.bitPattern)
            XCTAssertEqual(result.activeWindowRMS.bitPattern, peak.bitPattern)
            XCTAssertEqual(result.activeDuration, Double(active) / Double(rate) / Double(channels))
            XCTAssertEqual(result.isProbablySilence, global < 0.003 && peak < 0.004)
        }
        for level: Int16 in [0, 98, -99, 131, -132, .min, .max] {
            check(Array(repeating: level, count: 4_031), rate: 16_000, channels: 1)
        }
        let sweep = (0..<240_001).map { Int16(truncatingIfNeeded: $0 &* 277) }
        check(sweep, rate: 16_000, channels: 1)
        check(sweep, rate: 44_100, channels: 2)
        check(sweep, rate: 48_000, channels: 1)
    }

    func testAllowsQuietBatchWhenItContainsSpeechLikeActiveWindow() {
        let audio = Self.pcmWithBurst(
            duration: 30,
            sampleRate: 16_000,
            baselineAmplitude: 0.0012,
            burstAmplitude: 0.012,
            burstStart: 14,
            burstDuration: 1.2
        )

        let result = AudioSpeechActivityPolicy.evaluate(
            audio,
            sampleRate: 16_000,
            channels: 1
        )

        XCTAssertTrue(result.shouldTranscribe)
        XCTAssertLessThan(result.fullBatchRMS, 0.003)
        XCTAssertGreaterThan(result.activeWindowRMS, 0.004)
    }

    func testStillTranscribesContinuousLowLevelRoomNoiseButClassifiesItAsProbableSilence() {
        let audio = Self.pcmNoise(
            duration: 30,
            sampleRate: 16_000,
            amplitude: 0.0012
        )

        let result = AudioSpeechActivityPolicy.evaluate(
            audio,
            sampleRate: 16_000,
            channels: 1
        )

        XCTAssertTrue(result.shouldTranscribe)
        XCTAssertTrue(result.isProbablySilence)
        XCTAssertLessThan(result.fullBatchRMS, 0.003)
        XCTAssertLessThan(result.activeWindowRMS, 0.004)
    }

    func testEmptyAudioIsTheOnlyNonTranscribableInput() {
        let result = AudioSpeechActivityPolicy.evaluate(
            Data(),
            sampleRate: 16_000,
            channels: 1
        )

        XCTAssertFalse(result.shouldTranscribe)
        XCTAssertTrue(result.isProbablySilence)
    }

    func testBriefSpeechAtPartialBatchTailKeepsPriority() {
        let audio = Self.pcmWithBurst(duration: 15.1, sampleRate: 16_000,
            baselineAmplitude: 0.0001, burstAmplitude: 0.012,
            burstStart: 15, burstDuration: 0.1)
        let result = AudioSpeechActivityPolicy.evaluate(audio, sampleRate: 16_000, channels: 1)
        XCTAssertTrue(result.shouldTranscribe)
        XCTAssertFalse(result.isProbablySilence)
        XCTAssertLessThan(result.fullBatchRMS, 0.003)
        XCTAssertLessThan(result.activeDuration, 0.4)
        XCTAssertEqual(result.activeDuration, 0.1, accuracy: 0.001)
    }

    func testIsolatedShortWordInsideQuietBatchKeepsPriority() {
        let audio = Self.pcmWithBurst(duration: 15, sampleRate: 16_000,
            baselineAmplitude: 0.0001, burstAmplitude: 0.02,
            burstStart: 8, burstDuration: 0.1)
        let result = AudioSpeechActivityPolicy.evaluate(audio, sampleRate: 16_000, channels: 1)
        XCTAssertTrue(result.shouldTranscribe)
        XCTAssertFalse(result.isProbablySilence)
        XCTAssertLessThan(result.fullBatchRMS, 0.003)
        XCTAssertTrue(AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(
            audio, sampleRate: Self.savedSampleRate, channels: 1
        ))
    }

    func testSavedSpeechHintPrioritisesFaintBurstsWithoutChangingSilenceClassification() {
        for firstBurstStart in [400, 16_000, 112_208, 232_000] {
            let audio = Self.savedBurstPair(start: firstBurstStart, secondFrequency: 185)
            let activity = AudioSpeechActivityPolicy.evaluate(
                audio, sampleRate: Self.savedSampleRate, channels: 1
            )
            let position = "First burst starts at sample \(firstBurstStart)"
            XCTAssertTrue(activity.shouldTranscribe, position)
            XCTAssertTrue(activity.isProbablySilence, position)
            XCTAssertTrue(AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(
                audio, sampleRate: Self.savedSampleRate, channels: 1
            ), position)
        }
    }

    func testFaintVoiceSurvivesThePacketThatCrossesTheWindowEnd() async throws {
        let buffer = AudioBufferManager(maxBufferDuration: 15)
        let packetSamples = 1_024
        let packetDuration = Double(packetSamples) / Double(Self.savedSampleRate)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var audio = Self.savedBurstPair(start: 224_000, secondFrequency: 185)
        audio.append(Data(count: (235 * packetSamples - Self.savedSampleCount) * 2))
        var batch: AudioBatch?
        for packet in 0..<235 {
            let offset = packet * packetSamples * 2
            batch = await buffer.addSample(.init(
                timestamp: start.addingTimeInterval(Double(packet) * packetDuration),
                audioData: audio.subdata(in: offset..<(offset + packetSamples * 2)),
                duration: packetDuration, source: .microphone
            ))
        }
        let saved = try XCTUnwrap(batch)
        XCTAssertEqual(saved.audioData.count, 481_280)
        XCTAssertTrue(AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(
            saved.audioData, sampleRate: saved.sampleRate, channels: saved.channels
        ))
        audio.append(Data(count: 512_002 - audio.count))
        XCTAssertFalse(AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(
            audio, sampleRate: Self.savedSampleRate, channels: 1
        ))
    }

    func testSavedSpeechHintDoesNotPrioritiseFaintNonSpeech() {
        let hum = Self.pcmNoise(duration: 15, sampleRate: Self.savedSampleRate, amplitude: 0.003)
        let varyingVolumeTone = Self.savedPCM { index in
            let amplitude = 55 + 50 * Self.wave(3, at: index)
            return Int16(amplitude * Self.wave(145, at: index))
        }
        let beeps = Self.savedBurstPair(start: 16_000, secondFrequency: 145, pureTone: true)
        let chime = Self.savedBurstPair(start: 16_000, secondFrequency: 185, pureTone: true)
        let clicks = Self.savedPCM { $0.isMultiple(of: 3_200) ? 1_500 : 0 }
        let silence = Self.savedPCM { _ in 0 }

        for (name, audio) in [
            ("steady fan hum", hum),
            ("amplitude-modulated steady tone", varyingVolumeTone),
            ("repeated fixed-frequency beeps", beeps),
            ("two-note chime", chime),
            ("impulses", clicks),
            ("digital silence", silence)
        ] {
            let activity = AudioSpeechActivityPolicy.evaluate(
                audio, sampleRate: Self.savedSampleRate, channels: 1
            )
            XCTAssertTrue(activity.isProbablySilence, name)
            XCTAssertFalse(AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(
                audio, sampleRate: Self.savedSampleRate, channels: 1
            ), name)
        }
    }

    func testSavedSpeechHintRejectsUnsupportedPCM() {
        let audio = Self.savedBurstPair(start: 0, secondFrequency: 185)
        var partialSample = audio
        partialSample.append(0)
        let shortFaintAudio = Data(audio.prefix(6_240 * MemoryLayout<Int16>.size))

        for (name, data, sampleRate, channels) in [
            ("empty", Data(), Self.savedSampleRate, 1),
            ("partial sample", partialSample, Self.savedSampleRate, 1),
            ("0.39 seconds of faint audio", shortFaintAudio, Self.savedSampleRate, 1),
            ("other sample rate", audio, 48_000, 1),
            ("stereo", audio, Self.savedSampleRate, 2)
        ] {
            XCTAssertFalse(AudioSpeechActivityPolicy.shouldPrioritiseSavedSpeech(
                data, sampleRate: sampleRate, channels: channels
            ), name)
        }
    }

    private static func savedBurstPair(start: Int, secondFrequency: Double, pureTone: Bool = false) -> Data {
        savedPCM { sample in
            let offset = sample - start
            let texture = pureTone ? 0 : 25 * wave(510, at: offset)
            switch offset {
            case 0..<2_400:
                return Int16(95 * wave(145, at: offset) + texture)
            case 4_800..<8_000:
                return Int16(102 * wave(secondFrequency, at: offset - 4_800) + texture)
            default:
                return 0
            }
        }
    }

    private static func savedPCM(_ sample: (Int) -> Int16) -> Data {
        let samples = (0..<savedSampleCount).map { sample($0).littleEndian }
        return samples.withUnsafeBytes { Data($0) }
    }

    private static func wave(_ frequency: Double, at sample: Int) -> Double {
        sin(2 * .pi * frequency * Double(sample) / Double(savedSampleRate))
    }

    private static func pcmWithBurst(
        duration: TimeInterval,
        sampleRate: Int,
        baselineAmplitude: Double,
        burstAmplitude: Double,
        burstStart: TimeInterval,
        burstDuration: TimeInterval
    ) -> Data {
        var samples: [Int16] = []
        let totalSamples = Int(duration * Double(sampleRate))
        let burstStartSample = Int(burstStart * Double(sampleRate))
        let burstEndSample = Int((burstStart + burstDuration) * Double(sampleRate))

        for index in 0..<totalSamples {
            let amplitude = (burstStartSample..<burstEndSample).contains(index)
                ? burstAmplitude
                : baselineAmplitude
            let wave = sin(2.0 * Double.pi * 220.0 * Double(index) / Double(sampleRate))
            samples.append(Int16(max(-1.0, min(1.0, wave * amplitude)) * 32767.0))
        }

        return Data(bytes: samples, count: samples.count * MemoryLayout<Int16>.size)
    }

    private static func pcmNoise(duration: TimeInterval, sampleRate: Int, amplitude: Double) -> Data {
        var samples: [Int16] = []
        let totalSamples = Int(duration * Double(sampleRate))

        for index in 0..<totalSamples {
            let wave = sin(2.0 * Double.pi * 90.0 * Double(index) / Double(sampleRate))
            samples.append(Int16(max(-1.0, min(1.0, wave * amplitude)) * 32767.0))
        }

        return Data(bytes: samples, count: samples.count * MemoryLayout<Int16>.size)
    }
}
