import AVFoundation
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
        // Obtain the reference on a separate native queue from the callback reader, using AVAudioFile and the file URL.
        let reference: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "retrace.test.independent-file-decode", qos: .utility).async {
                continuation.resume(with: Result {
                    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
                    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length)))
                    try file.read(into: buffer)
                    return Data(bytes: try XCTUnwrap(buffer.int16ChannelData)[0], count: Int(buffer.frameLength) * 2)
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
