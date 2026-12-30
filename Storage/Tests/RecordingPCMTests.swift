import Foundation
import XCTest
@testable import Storage

final class RecordingPCMTests: XCTestCase {
    private let pcm = Data([0, 0x80, 0xff, 0xff, 0, 0, 1, 0, 0xff, 0x7f])
    private let frameCount: Int64 = 5

    func testPlaybackWavePadsOdd24BitSelectionsWithoutSynthesisingASample() throws {
        let pcm24 = Data(1...15)
        for range: Range<Int64> in [0..<5, 1..<4, 3..<5] {
            let wav = try RecordingPCM.playbackWave(pcm24, bytesPerSample: 3, frames: 5, range: range)
            let dataSize = range.count * 3
            let riffSize = 36 + dataSize + dataSize % 2
            XCTAssertEqual(wav.count, riffSize + 8)
            XCTAssertEqual(Array(wav[4..<8]), [UInt8(riffSize), 0, 0, 0])
            XCTAssertEqual(Array(wav[40..<44]), [UInt8(dataSize), 0, 0, 0])
            XCTAssertEqual(wav[44..<(44 + dataSize)], pcm24.dropFirst(Int(range.lowerBound) * 3).prefix(dataSize))
            if !dataSize.isMultiple(of: 2) { XCTAssertEqual(wav.last, 0) }
        }
    }

    func testTaggedWavePreservesSignedSamplesInAllRecordingDecoders() throws {
        let wave = try RecordingPCM.encode(pcm)
        let header = Data([
            0x52, 0x49, 0x46, 0x46, 54, 0, 0, 0, // RIFF
            0x57, 0x41, 0x56, 0x45, 0x66, 0x6d, 0x74, 0x20, // WAVEfmt
            16, 0, 0, 0, 1, 0, 1, 0, // PCM, mono
            0x80, 0x3e, 0, 0, 0, 0x7d, 0, 0, 2, 0, 16, 0, // 16 kHz, 16-bit
            0x52, 0x54, 0x70, 0x31, 0, 0, 0, 0, // RTp1
            0x64, 0x61, 0x74, 0x61, 10, 0, 0, 0, // data
        ])
        XCTAssertEqual(wave, header + pcm)
        XCTAssertEqual(try RecordingPCM.decode(wave, expectedFrames: frameCount), pcm)
        let embedded = Data([99]) + wave
        XCTAssertEqual(try RecordingPCM.decode(embedded.dropFirst(), expectedFrames: frameCount), pcm)
        XCTAssertEqual(try ExactAudioDecoder.decode(aac: wave, expectedFrames: frameCount), pcm)
        XCTAssertEqual(try ExactAudioDecoder.decodeRecording(wave, expectedFrames: frameCount), pcm)
        let verified = try AudioFileDecoder.decodeVerified(wave, expectedFrames: frameCount)
        let standalone = try AudioFileDecoder.decodeRecoveryPCM(wave)
        for decoded in [verified, standalone] {
            XCTAssertEqual(decoded.data, pcm)
            XCTAssertEqual(decoded.sampleRate, 16_000)
            XCTAssertEqual(decoded.duration, Double(frameCount) / 16_000)
        }
        XCTAssertEqual(try ExactAudioDecoder.canonical24(wave, expectedFrames: frameCount), Data([
            0, 0, 0x80, 0, 0xff, 0xff, 0, 0, 0, 0, 1, 0, 0, 0xff, 0x7f,
        ]))
    }

    func testRejectsDifferentFormatAndMalformedContainer() throws {
        let wave = try RecordingPCM.encode(pcm)
        XCTAssertThrowsError(try RecordingPCM.decode(wave, expectedFrames: frameCount - 1)) {
            XCTAssertEqual($0 as? ExactAudioDecodeError, .frameCountMismatch)
        }
        for offset in [0, 4, 8, 12, 16, 20, 22, 24, 28, 32, 34, 36, 40, 44, 48] {
            var corrupt = wave
            corrupt[offset] ^= 1
            XCTAssertThrowsError(try AudioFileDecoder.decodeRecoveryPCM(corrupt), "Changed header at byte \(offset)")
        }
        XCTAssertThrowsError(try RecordingPCM.decode(wave.dropLast(1)))
        XCTAssertThrowsError(try RecordingPCM.decode(wave + Data([0, 0])))

        var untagged = wave
        untagged.removeSubrange(36..<44)
        untagged[4] -= 8
        XCTAssertThrowsError(try ExactAudioDecoder.decode(aac: untagged, expectedFrames: frameCount))
        XCTAssertThrowsError(try ExactAudioDecoder.canonical24(untagged, expectedFrames: frameCount))
        XCTAssertThrowsError(try ExactAudioDecoder.decodeRecording(untagged, expectedFrames: frameCount))
        XCTAssertThrowsError(try AudioFileDecoder.decodeRecoveryPCM(untagged))
    }

    func testRecordingFallbackNeverQualifiesAsStrictAACLosslessReplacementOrVerifiedBlank() throws {
        let silence = try RecordingPCM.encode(Data(count: Int(frameCount) * 2))
        XCTAssertThrowsError(try ExactAudioDecoder.decodeRegisteredAAC(silence, expectedFrames: frameCount))
        XCTAssertThrowsError(try ExactAudioDecoder.decodeLegacyAAC(silence))
        XCTAssertThrowsError(try ExactAudioDecoder.canonical24(silence, expectedFrames: frameCount, requireALAC: true))
        XCTAssertThrowsError(try ExactAudioDecoder.hasDigitalZeroPCM(silence, expectedFrames: frameCount))
    }

    func testRecoveryFilenameUsesExactDecoderAndRejectsMalformedMediaAndSymlinks() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let recording = root.appendingPathComponent("batch_1800000000000_microphone_\(UUID().uuidString.lowercased())_recovery.wav")
        let link = root.appendingPathComponent("batch_1800000000000_system_\(UUID().uuidString.lowercased())_recovery.wav")
        let wave = try RecordingPCM.encode(pcm)
        try wave.write(to: recording)
        XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: recording).data, pcm)

        try files.createSymbolicLink(at: link, withDestinationURL: recording)
        XCTAssertThrowsError(try AudioFileDecoder.decodeToPCM(fileURL: link))

        var untagged = wave
        untagged.removeSubrange(36..<44)
        untagged[4] -= 8
        try untagged.write(to: recording)
        XCTAssertThrowsError(try AudioFileDecoder.decodeToPCM(fileURL: recording))
    }

    func testRejectsEmptyPartialAndOverLimitFrames() throws {
        XCTAssertThrowsError(try RecordingPCM.encode(Data()))
        XCTAssertThrowsError(try RecordingPCM.encode(Data([0])))
        let maximum = Data(count: 960_000 * 2)
        XCTAssertEqual(try RecordingPCM.decode(RecordingPCM.encode(maximum), expectedFrames: 960_000), maximum)
        XCTAssertThrowsError(try RecordingPCM.encode(maximum + Data([0, 0])))
    }
}
