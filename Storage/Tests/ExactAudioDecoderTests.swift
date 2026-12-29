import AVFoundation
import AudioToolbox
import Foundation
import Shared
import XCTest
@testable import Storage

final class ExactAudioDecoderTests: XCTestCase {
    func testNativeAACPreservesNonPacketAlignedSampleCountAndRejectsIncorrectIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let count = 32_003
        let samples = (0..<count).map { Int16(sin(Double($0) * 2 * .pi * 440 / 16_000) * 10_000) }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let saved = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(audioData: pcm,
            timestamp: Date(timeIntervalSince1970: 1_800_000_000), source: .microphone)
        let aac = try Data(contentsOf: root.appendingPathComponent(saved.filePath))
        let decoded = try ExactAudioDecoder.decode(aac: aac, expectedFrames: Int64(count))
        XCTAssertEqual(decoded.count, pcm.count)
        let energy = decoded.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).reduce(0.0) { $0 + pow(Double($1), 2) }
        }
        XCTAssertGreaterThan(energy / Double(count), 10_000_000)
        XCTAssertThrowsError(try ExactAudioDecoder.decode(aac: aac, expectedFrames: Int64(count + 1))) {
            XCTAssertEqual($0 as? ExactAudioDecodeError, .frameCountMismatch)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ExactAudioDecoder.decode(aac: aac, expectedFrames: Int64(count))
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled decode must not open native resources") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testIndependentAACDecodesMatchNativeFilePlaybackAcrossConcurrentTasks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let count = 32_003
        let samples = (0..<count).map { Int16(sin(Double($0) * 2 * .pi * 440 / 16_000) * 10_000) }
        let receipt = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(audioData: samples.withUnsafeBytes { Data($0) },
            timestamp: Date(timeIntervalSince1970: 1_800_000_000), source: .microphone)
        let url = root.appendingPathComponent(receipt.filePath), bytes = try Data(contentsOf: url)
        // Decode through an independent file URL with matching PCM layout and native read sizes.
        let reference: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "retrace.test.independent-file-decode", qos: .utility).async {
                continuation.resume(with: Result {
                    try NativeURLPCMReference.read(url, format: .pcmFormatInt16, expectedFrames: Int64(count))
                })
            }
        }
        try await withThrowingTaskGroup(of: Data.self) { group in
            for priority in [TaskPriority.high, .medium, .low, .background] {
                for _ in 0..<3 { group.addTask(priority: priority) { try ExactAudioDecoder.decode(aac: bytes, expectedFrames: Int64(count)) } }
            }
            for try await pcm in group { XCTAssertTrue(pcm == reference, "Every independently decoded sample must match") }
        }
    }

    func testInvalidContainersAndUnboundedRequestsFailClosed() {
        XCTAssertThrowsError(try ExactAudioDecoder.decode(aac: Data(), expectedFrames: 1))
        XCTAssertThrowsError(try ExactAudioDecoder.decode(aac: Data("not AAC".utf8), expectedFrames: 1))
        XCTAssertThrowsError(try ExactAudioDecoder.decode(aac: Data([0]), expectedFrames: 1_920_001))
    }
}

/// A direct native file reader independent of the immutable-byte callback path. The same PCM layout
/// and request size keep the codec conversion comparable across the two native entry points.
enum NativeURLPCMReference {
    static func read(_ url: URL, format: AVAudioCommonFormat, expectedFrames: Int64) throws -> Data {
        var opened: ExtAudioFileRef?
        try check(ExtAudioFileOpenURL(url as CFURL, &opened))
        let file = try XCTUnwrap(opened)
        defer { ExtAudioFileDispose(file) }

        let client = try XCTUnwrap(AVAudioFormat(commonFormat: format, sampleRate: 16_000, channels: 1, interleaved: true))
        let description = client.streamDescription
        let bytesPerFrame = Int(description.pointee.mBytesPerFrame)
        var length: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &length))
        guard length == expectedFrames else { throw ExactAudioDecodeError.frameCountMismatch }
        try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), description))

        let chunkFrames: UInt32 = 8_192
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: client, frameCapacity: chunkFrames))
        let expectedBytes = Int(expectedFrames) * bytesPerFrame
        var result = Data()
        result.reserveCapacity(expectedBytes)
        while true {
            buffer.frameLength = chunkFrames
            var frames = chunkFrames
            let buffers = buffer.mutableAudioBufferList
            try check(ExtAudioFileRead(file, &frames, buffers))
            if frames == 0 { break }
            let byteCount = Int(frames) * bytesPerFrame
            guard frames <= chunkFrames, result.count + byteCount <= expectedBytes else {
                throw ExactAudioDecodeError.frameCountMismatch
            }
            result.append(Data(bytes: try XCTUnwrap(buffers.pointee.mBuffers.mData), count: byteCount))
        }
        guard result.count == expectedBytes else { throw ExactAudioDecodeError.frameCountMismatch }
        return result
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

extension ExactAudioDecoderTests {
    func testBlankAuditFullyDecodesRealAACAndRejectsFaintSignalAndIncorrectFrameCount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = AudioSegmentWriter(storageRoot: root)
        let count = 32_003
        for amplitude in [0.0, 60.0] { // about -55 dBFS peak on the nonzero fixture
            let samples = (0..<count).map { Int16(amplitude * sin(Double($0) * 2 * .pi * 330 / 16_000)) }
            let saved = try await writer.writeFullBatch(audioData: samples.withUnsafeBytes { Data($0) },
                timestamp: Date(timeIntervalSince1970: 1_800_000_000), source: .system)
            let bytes = try Data(contentsOf: root.appendingPathComponent(saved.filePath))
            XCTAssertEqual(try ExactAudioDecoder.hasDigitalZeroPCM(bytes, expectedFrames: Int64(count)), amplitude == 0)
            XCTAssertThrowsError(try ExactAudioDecoder.hasDigitalZeroPCM(bytes, expectedFrames: Int64(count - 1)))
        }
    }
}
