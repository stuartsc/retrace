import XCTest
@testable import Processing

final class AudioEnhancementPolicyTests: XCTestCase {
    func testEnhancementVariantsKeepRawFirst() {
        let variants = AudioEnhancementVariant.retryOrder

        XCTAssertEqual(variants.first, .raw)
        XCTAssertTrue(variants.contains(.normalized))
        XCTAssertTrue(variants.contains(.boostedLimiter))
        XCTAssertTrue(variants.contains(.aggressiveBoostedLimiter))
        XCTAssertTrue(variants.contains(.highPassBoosted))
    }

    func testPreviewNeverClipsOrPartlyAmplifiesTheLiveOriginal() {
        let quiet = [Int16(-8_192), 0, 10, 8_191].withUnsafeBytes { Data($0) }
        let raised = [Int16.min, 0, 40, 32_764].withUnsafeBytes { Data($0) }
        XCTAssertEqual(AudioEnhancer.quietPreviewCopy(quiet), raised)
        for peak in [Int16(-8_193), 8_192, Int16.min, Int16.max] {
            let data = quiet + [peak].withUnsafeBytes { Data($0) }
            XCTAssertEqual(AudioEnhancer.quietPreviewCopy(data), data)
        }
        XCTAssertEqual(AudioEnhancer.quietPreviewCopy(quiet), raised)
    }

    func testQuietRetryRaisesTheVoiceEvenWithAnIsolatedClick() {
        XCTAssertFalse(AudioEnhancementVariant.retryOrder.contains(.quietVoice))
        let samples: [Int16] = [30_000, 0, 1, -5, 7, -30_000, 0]
        let raw = samples.withUnsafeBytes { Data($0) }
        let raised = AudioEnhancer.enhance(raw, variant: .quietVoice, sampleRate: 16_000, channels: 1)
        let output = raised.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(output, [Int16.max, 0, 4, -20, 28, Int16.min, 0])
    }

    func testNormalizationRaisesQuietSpeechWithoutChangingDuration() {
        let audio = Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.01)

        let enhanced = AudioEnhancer.enhance(
            audio,
            variant: .normalized,
            sampleRate: 16_000,
            channels: 1
        )

        XCTAssertEqual(enhanced.count, audio.count)
        XCTAssertGreaterThan(AudioEnhancer.rms(enhanced), AudioEnhancer.rms(audio))
        XCTAssertLessThanOrEqual(AudioEnhancer.peak(enhanced), 0.981)
    }

    func testBoostedLimiterPreventsClipping() {
        let audio = Self.pcmSine(duration: 1.0, sampleRate: 16_000, amplitude: 0.95)

        let enhanced = AudioEnhancer.enhance(
            audio,
            variant: .boostedLimiter,
            sampleRate: 16_000,
            channels: 1
        )

        XCTAssertEqual(enhanced.count, audio.count)
        XCTAssertLessThanOrEqual(AudioEnhancer.peak(enhanced), 0.981)
    }

    private static func pcmSine(duration: TimeInterval, sampleRate: Int, amplitude: Double) -> Data {
        let totalSamples = Int(duration * Double(sampleRate))
        var samples: [Int16] = []
        samples.reserveCapacity(totalSamples)

        for index in 0..<totalSamples {
            let wave = sin(2.0 * Double.pi * 220.0 * Double(index) / Double(sampleRate))
            samples.append(Int16(max(-1.0, min(1.0, wave * amplitude)) * 32767.0))
        }

        return Data(bytes: samples, count: samples.count * MemoryLayout<Int16>.size)
    }
}
