import AudioToolbox
import Foundation
import Shared
import XCTest
@testable import Storage

final class RegisteredAACEncoderTests: XCTestCase {
    func testShortOddFrameCountMatchesExistingWriter() async throws {
        try await assertParity(tone(frames: 513, onset: 0, amplitude: 8_192))
    }

    func testSilenceMatchesExistingWriter() async throws {
        try await assertParity(Data(repeating: 0, count: 2_051 * 2))
    }

    func testFullCaptureWindowMatchesExistingWriter() async throws {
        let samples = tone(frames: 15 * 16_000, onset: 1_127, amplitude: 4_096)
        try await assertParity(samples)
    }

    func testFaintToneWithKnownOnsetMatchesExistingWriter() async throws {
        let onset = 371
        let samples = tone(frames: 16_013, onset: onset, amplitude: 160)
        // Canonical PCM may be a slice whose address is unaligned for Int16.
        let unalignedSamples = (Data([0x7f]) + samples).dropFirst()
        XCTAssertEqual(unalignedSamples, samples)
        let decoded = try await assertParity(unalignedSamples)
        XCTAssertFalse(decoded.allSatisfy { $0 == 0 })
    }

    func testRejectsEmptyPartialAndOversizedPCMWithoutConsultingNativeEncoder() throws {
        for malformed in [Data(), Data([0x12]), Data([0, 0, 0x12]),
                          Data(count: (Int(RecoveryRecording.registeredAACMaximumFrames) + 1) * 2)] {
            XCTAssertThrowsError(try RegisteredAACEncoder.encode(malformed)) { error in
                XCTAssertEqual(error as? RegisteredAACEncoder.Failure, .invalidPCM)
            }
        }
    }

    @discardableResult
    private func assertParity(_ pcm: Data) async throws -> Data {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("registered-aac-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let frames = Int64(pcm.count / 2)
        let writer = AudioSegmentWriter(storageRoot: root)
        let result = try await writer.writeFullBatch(audioData: pcm,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000.125), source: .microphone)
        let referenceURL = root.appendingPathComponent(result.filePath)
        let reference = try Data(contentsOf: referenceURL)
        XCTAssertEqual(Int64(reference.count), result.fileSize)
        if AudioRecoveryPath.isRecording(result.filePath) {
            let recovered = try RecordingPCM.decode(reference, expectedFrames: frames)
            guard recovered == pcm else {
                XCTFail("The existing writer's recovery WAV must preserve every sample")
                return Data()
            }
            // A path or filesystem failure cannot justify skipping AAC parity.
            do {
                _ = try RegisteredAACEncoder.encode(pcm)
                XCTFail("The memory encoder succeeded when the reference rejected the native format")
            } catch let error as NSError {
                guard error.domain == NSOSStatusErrorDomain,
                      error.code == Int(kAudioConverterErr_FormatNotSupported) else { throw error }
                throw XCTSkip("Native AAC format unavailable; verified exact WAV recovery and native refusal")
            }
            return Data()
        }
        XCTAssertEqual(referenceURL.pathExtension, "m4a")

        let inMemory = try RegisteredAACEncoder.encode(pcm)
        let candidateURL = root.appendingPathComponent("candidate.m4a")
        try inMemory.write(to: candidateURL, options: .withoutOverwriting)
        let candidatePackets = try packetSnapshot(candidateURL)
        XCTAssertEqual(candidatePackets, try packetSnapshot(referenceURL))
        XCTAssertEqual(candidatePackets.validFrames, frames)

        let decoded = try ExactAudioDecoder.decodeRegisteredAAC(inMemory, expectedFrames: frames)
        let referencePCM = try ExactAudioDecoder.decodeRegisteredAAC(reference, expectedFrames: frames)
        XCTAssertEqual(decoded.count, pcm.count)
        XCTAssertEqual(decoded, referencePCM)
        return decoded
    }

    private func tone(frames: Int, onset: Int, amplitude: Double) -> Data {
        var samples = Data(capacity: frames * 2)
        for frame in 0..<frames {
            let phase = Double(frame - onset) * 2 * Double.pi * 440 / 16_000
            let signal = frame < onset ? 0 : Int16((sin(phase) * amplitude).rounded())
            withUnsafeBytes(of: signal.littleEndian) { samples.append(contentsOf: $0) }
        }
        return samples
    }

    private struct PacketSnapshot: Equatable {
        let payload: Data
        let packetSizes: [UInt32]
        let packetFrames: [UInt32]
        let cookie: Data
        let validFrames: Int64
        let primingFrames: Int32
        let remainderFrames: Int32
    }

    private func packetSnapshot(_ url: URL) throws -> PacketSnapshot {
        var handle: AudioFileID?
        try requireSuccess(AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileM4AType, &handle))
        let file = try XCTUnwrap(handle)
        defer { _ = AudioFileClose(file) }

        var timing = AudioFilePacketTableInfo()
        var propertySize = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        try requireSuccess(AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &propertySize, &timing))
        var packetCount: UInt64 = 0
        var payloadSize: UInt64 = 0
        propertySize = UInt32(MemoryLayout<UInt64>.size)
        try requireSuccess(AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &propertySize, &packetCount))
        propertySize = UInt32(MemoryLayout<UInt64>.size)
        try requireSuccess(AudioFileGetProperty(file, kAudioFilePropertyAudioDataByteCount, &propertySize, &payloadSize))
        // 15 seconds of AAC-LC at 16 kHz needs 235 packets before
        // priming. Validate the exact packet table before allocating.
        guard (1...240_000).contains(timing.mNumberValidFrames),
              (0...4_096).contains(timing.mPrimingFrames), (0..<1_024).contains(timing.mRemainderFrames),
              (1...240).contains(packetCount), payloadSize > 0, payloadSize <= packetCount * 768,
              timing.mNumberValidFrames + Int64(timing.mPrimingFrames) + Int64(timing.mRemainderFrames)
                == Int64(packetCount) * 1_024 else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var cookieSize: UInt32 = 0
        try requireSuccess(AudioFileGetPropertyInfo(file, kAudioFilePropertyMagicCookieData, &cookieSize, nil))
        guard cookieSize > 0, cookieSize <= 4_096 else { throw CocoaError(.fileReadCorruptFile) }
        var cookie = Data(count: Int(cookieSize))
        try cookie.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let address = try XCTUnwrap(bytes.baseAddress)
            try requireSuccess(AudioFileGetProperty(file, kAudioFilePropertyMagicCookieData, &cookieSize, address))
        }

        var packetSizes = [AudioStreamPacketDescription](repeating: .init(), count: Int(packetCount))
        var payload = Data(count: Int(payloadSize))
        var bytesRead = UInt32(payloadSize)
        var packetsRead = UInt32(packetCount)
        try payload.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let address = try XCTUnwrap(bytes.baseAddress)
            try packetSizes.withUnsafeMutableBufferPointer { descriptions in
                try requireSuccess(AudioFileReadPacketData(file, false, &bytesRead, descriptions.baseAddress,
                                                           0, &packetsRead, address))
            }
        }
        XCTAssertEqual(UInt64(bytesRead), payloadSize)
        XCTAssertEqual(UInt64(packetsRead), packetCount)
        return PacketSnapshot(payload: payload, packetSizes: packetSizes.map(\.mDataByteSize),
            packetFrames: packetSizes.map(\.mVariableFramesInPacket), cookie: cookie,
            validFrames: timing.mNumberValidFrames, primingFrames: timing.mPrimingFrames,
            remainderFrames: timing.mRemainderFrames)
    }

    private func requireSuccess(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
