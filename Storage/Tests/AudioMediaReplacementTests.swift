import AudioToolbox
import AVFAudio
import CryptoKit
import Foundation
import Shared
import XCTest
@testable import Storage

final class AudioMediaReplacementTests: XCTestCase {
    func testAuthoredCorrectionTwoSecondsBeforeCutAndPostCutSamplesSurviveUnderNewGeneration() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cut: Range<Int64> = 40_000..<70_017
        let correction: Range<Int64> = 8_000..<14_400  // Authored "Approve" begins at frame 8,000.
        XCTAssertEqual(cut.lowerBound - correction.lowerBound, 2 * 16_000)
        let generation = UUID()
        let result = try AudioMediaReplacementWriter.stage(original: fixture.bytes, manifest: fixture.manifest,
            removing: cut, newMediaID: generation, directory: fixture.root)
        XCTAssertEqual(result.newMediaID, generation)
        XCTAssertNotEqual(result.newMediaID, result.originalMediaID)
        XCTAssertEqual(result.source, .microphone)
        var original: AudioFileID?
        XCTAssertEqual(AudioFileOpenURL(fixture.originalURL as CFURL, .readPermission, 0, &original), noErr)
        let file = try XCTUnwrap(original)
        defer { AudioFileClose(file) }
        var table = AudioFilePacketTableInfo(), size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
        XCTAssertEqual(AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &size, &table), noErr)
        XCTAssertEqual(table.mNumberValidFrames, fixture.manifest.frameCount)
        XCTAssertGreaterThan(table.mPrimingFrames, 0)
        XCTAssertGreaterThan(table.mRemainderFrames, 0)
        XCTAssertEqual(result.translatedFrames(from: fixture.manifest.id, frames: correction), correction)
        XCTAssertNil(result.translatedFrames(from: UUID(), frames: correction))
        XCTAssertNil(result.translatedFrames(from: fixture.manifest.id, frames: 39_999..<40_001))
        XCTAssertNil(result.translatedFrames(from: fixture.manifest.id, frames: cut))
        let suffix = try XCTUnwrap(result.translatedFrames(from: fixture.manifest.id, frames: cut.upperBound..<(cut.upperBound + 1_001)))
        XCTAssertEqual(suffix, 40_000..<41_001)
        XCTAssertEqual(result.sourceRanges.map(\.source.startSample), [fixture.sourceStart, fixture.sourceStart + cut.upperBound])
        XCTAssertEqual(result.sourceRanges.map(\.batchStartSample), [0, cut.lowerBound])

        // Read the AAC directly from its URL at the same Float32 layout and buffer geometry as the callback decoder.
        let originalPCM = try NativeURLPCMReference.read(fixture.originalURL, format: .pcmFormatFloat32,
            expectedFrames: fixture.manifest.frameCount)
        let old = originalPCM.withUnsafeBytes { $0.bindMemory(to: Float.self).map(canonical24) }
        let new = try canonicalSamples(result.fileURL)
        XCTAssertEqual(old.count, Int(fixture.manifest.frameCount))
        XCTAssertEqual(new.count, Int(result.frameCount))
        XCTAssertTrue(new == Array(old[..<Int(cut.lowerBound)]) + old[Int(cut.upperBound)...])
        XCTAssertTrue(new[Int(correction.lowerBound)..<Int(correction.upperBound)] == old[Int(correction.lowerBound)..<Int(correction.upperBound)])
        let bytes = try Data(contentsOf: result.fileURL)
        let playback = try ExactAudioDecoder.decode(aac: bytes, expectedFrames: result.frameCount)
        XCTAssertEqual(playback.count, new.count * 2)
        let originalPlayback = try ExactAudioDecoder.decode(aac: fixture.bytes, expectedFrames: fixture.manifest.frameCount)
        let word = Int(correction.lowerBound)..<Int(correction.upperBound)
        let maximumChange = playback.withUnsafeBytes { newPCM in originalPlayback.withUnsafeBytes { oldPCM in
            let lhs = newPCM.bindMemory(to: Int16.self), rhs = oldPCM.bindMemory(to: Int16.self)
            return word.map { abs(Int(lhs[$0]) - Int(rhs[$0])) }.max() ?? 0
        } }
        XCTAssertLessThanOrEqual(maximumChange, 1, "16-bit playback retains the saved word at its original sample offsets")
        XCTAssertEqual(try Data(contentsOf: fixture.originalURL), fixture.bytes)
    }

    func testDeniedWriteAndGenerationCollisionKeepOriginalAndExistingFileIntact() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = UUID(), path = fixture.root.appendingPathComponent(id.uuidString.lowercased() + ".m4a")
        let existing = Data("owned by an earlier generation".utf8)
        try existing.write(to: path)
        let before = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).sorted()
        XCTAssertThrowsError(try AudioMediaReplacementWriter.stage(original: fixture.bytes, manifest: fixture.manifest,
            removing: 3..<4096, newMediaID: id, directory: fixture.root)) {
            XCTAssertEqual($0 as? AudioMediaReplacementError, .generationExists)
        }
        XCTAssertEqual(try Data(contentsOf: path), existing)
        XCTAssertThrowsError(try AudioMediaReplacementWriter.stage(original: fixture.bytes, manifest: fixture.manifest,
            removing: 3..<4096, newMediaID: UUID(), directory: path)) {
            XCTAssertEqual($0 as? AudioMediaReplacementError, .writeFailed)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: fixture.originalURL), fixture.bytes)
    }

    func testIncompleteSourceCoverageAndReplacedOriginalCannotCreateNewMedia() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let before = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        let source = try XCTUnwrap(fixture.manifest.sourceRanges.first?.source)
        let incomplete = AudioMediaManifest(nativeStoreID: fixture.manifest.nativeStoreID, source: .microphone,
            relativePath: fixture.manifest.relativePath, sha256: fixture.manifest.sha256, frameCount: fixture.manifest.frameCount,
            sourceRanges: [.init(source: source, batchStartSample: 1)])
        XCTAssertThrowsError(try AudioMediaReplacementWriter.stage(original: fixture.bytes, manifest: incomplete,
            removing: 200..<300, newMediaID: UUID(), directory: fixture.root)) {
            XCTAssertEqual($0 as? AudioMediaReplacementError, .incompleteMapping)
        }
        var changed = fixture.bytes
        changed[changed.startIndex] ^= 1
        XCTAssertThrowsError(try AudioMediaReplacementWriter.stage(original: changed, manifest: fixture.manifest,
            removing: 200..<300, newMediaID: UUID(), directory: fixture.root)) {
            XCTAssertEqual($0 as? AudioMediaReplacementError, .originalMismatch)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), before)
    }

    private func canonicalSamples(_ url: URL) throws -> [Int32] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)).map(canonical24)
    }

    // All signed 24-bit integers are representable exactly as scaled Float32 samples.
    private func canonical24(_ sample: Float) -> Int32 {
        Int32(max(-8_388_608, min(8_388_607, (Double(sample) * 8_388_608).rounded(.toNearestOrEven))))
    }

    private func makeFixture() async throws -> (root: URL, originalURL: URL, bytes: Data, manifest: AudioMediaManifest, sourceStart: Int64) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let authored = try AVAudioFile(forReading: project.appendingPathComponent("docs/fixtures/live-preview-onset/conversation.wav"),
                commonFormat: .pcmFormatInt16, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: authored.processingFormat, frameCapacity: UInt32(authored.length)))
            try authored.read(into: buffer)
            let mic = try XCTUnwrap(buffer.int16ChannelData?[0]), count = Int64(buffer.frameLength)
            guard count == 125_113 else { throw ExactAudioDecodeError.frameCountMismatch }
            let pcm = Data(bytes: mic, count: Int(count) * 2)
            let origin = Date(timeIntervalSince1970: 1_800_000_000)
            let saved = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(audioData: pcm, timestamp: origin, source: .microphone)
            let url = root.appendingPathComponent(saved.filePath), bytes = try Data(contentsOf: url)
            let sourceStart: Int64 = 300_009
            let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: sourceStart,
                sampleCount: count, sampleRate: 16_000, approximateOrigin: origin)
            let manifest = AudioMediaManifest(nativeStoreID: UUID(), source: .microphone, relativePath: saved.filePath,
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), frameCount: count,
                sourceRanges: [.init(source: identity, batchStartSample: 0)])
            return (root, url, bytes, manifest, sourceStart)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }
}
