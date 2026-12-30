import CryptoKit
import Database
import Foundation
import Shared
@testable import Storage
import XCTest
@testable import Processing

final class RecoverySuccessorFirstPassTests: XCTestCase {
    func testVerifiedSuccessorDecodesOnlySurvivingFramesAndFencesCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = "audio/2026/12/22"
        let directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let pcm = Data(repeating: 3, count: 6_400) + Data(repeating: 7, count: 3_200)
        let wave = try RecordingPCM.encode(pcm)
        let fileID = UUID()
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: Int64(pcm.count / 2), sampleRate: 16_000, approximateOrigin: start)
        let original = AudioMediaManifest(id: fileID, nativeStoreID: UUID(),
            relativePath: folder + "/batch_1800000000000_microphone_\(fileID.uuidString.lowercased())_recovery.wav",
            sha256: digest(wave), frameCount: identity.sampleCount,
            sourceRanges: [.init(source: identity, batchStartSample: 0)])
        let successorID = UUID()
        let cut: Range<Int64> = 0..<3_200
        let receipt = try AudioMediaReplacementWriter.stage(original: wave, manifest: original, removing: cut,
            newMediaID: successorID, directory: directory)
        let path = folder + "/" + receipt.fileURL.lastPathComponent
        let manifest = AudioMediaManifest(id: receipt.newMediaID, nativeStoreID: receipt.nativeStoreID,
            relativePath: path, sha256: receipt.sha256, frameCount: receipt.frameCount,
            sourceRanges: receipt.sourceRanges, recoveryPCMSuccessor: true)
        let pending = UntranscribedBatch(id: 1, startTime: start.addingTimeInterval(0.2),
            endTime: start.addingTimeInterval(0.3), source: .microphone, audioPath: path, audioSize: 0)
        XCTAssertTrue(pending.requiresVerifiedRecoveryMedia)
        XCTAssertNil(pending.windowedExcerpt)

        let bytes = try Data(contentsOf: receipt.fileURL)
        let firstFence = NativeMutationFence()
        let reader = WindowedExcerptQualityReader(privacyPermit: { firstFence }) { selection in
            XCTAssertEqual(selection.id, pending.id)
            return (manifest, bytes)
        }
        let (audio, media) = try await reader.decode(pending, at: receipt.fileURL)
        XCTAssertEqual(audio.data, Data(pcm.suffix(3_200)))
        XCTAssertEqual(audio.sampleRate, 16_000)
        XCTAssertEqual(audio.duration, 0.1)
        XCTAssertEqual(media.rowID, pending.id)
        XCTAssertEqual(media.manifest, manifest)
        XCTAssertTrue(media.privacyFence === firstFence)
        XCTAssertTrue(media.isCurrent())
        firstFence.closeAdmission()
        XCTAssertFalse(media.isCurrent())

        let nextFence = NativeMutationFence()
        let nextReader = WindowedExcerptQualityReader(privacyPermit: { nextFence }) { _ in (manifest, bytes) }
        let (_, newMedia) = try await nextReader.decode(pending, at: receipt.fileURL)
        try bytes.write(to: receipt.fileURL, options: .atomic)
        XCTAssertFalse(newMedia.isCurrent(), "Even identical bytes under a new inode invalidate the original read")
    }

    func testSuccessorCannotUseLegacyCodecsOrAnUnfencedRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let pcm = Data(repeating: 7, count: 32_000)
        let wave = try RecordingPCM.encode(pcm)
        let written = try await AudioSegmentWriter(storageRoot: root).writeFullBatch(audioData: pcm,
            timestamp: start, source: .microphone)
        let aac = try Data(contentsOf: root.appendingPathComponent(written.filePath))
        XCTAssertEqual(try AudioFileDecoder.decodeVerified(wave, expectedFrames: 16_000).data, pcm)
        XCTAssertThrowsError(try AudioFileDecoder.decodeVerifiedALAC(aac, expectedFrames: 16_000)) {
            XCTAssertEqual($0 as? ExactAudioDecodeError, .unsupportedFormat)
        }

        let id = UUID(), name = id.uuidString.lowercased() + ".m4a"
        let path = "audio/2026/12/22/" + name
        let url = root.appendingPathComponent(name)
        try wave.write(to: url)
        let pending = UntranscribedBatch(id: 1, startTime: start, endTime: start.addingTimeInterval(1),
            source: .microphone, audioPath: path, audioSize: 0)
        let manifest = AudioMediaManifest(id: id, nativeStoreID: UUID(), relativePath: path,
            sha256: digest(wave), frameCount: 16_000, sourceRanges: [], recoveryPCMSuccessor: true)
        let verified = WindowedExcerptQualityReader(privacyPermit: { NativeMutationFence() }) { _ in (manifest, wave) }
        do {
            _ = try await verified.decode(pending, at: url)
            XCTFail("A tagged WAVE renamed as a privacy successor must not decode")
        } catch is ExactAudioDecodeError { }

        let unfenced = WindowedExcerptQualityReader { _ in
            XCTFail("The registered reader must not be called without a privacy fence")
            return (manifest, wave)
        }
        do {
            _ = try await unfenced.decode(pending, at: url)
            XCTFail("A successor cannot start an unfenced read")
        } catch { }
    }

    func testOriginalPendingWAVERejectsSameSizeSubstitutionAndWrongFrameCount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let id = UUID(), store = UUID()
        let name = "batch_1800000000000_microphone_\(id.uuidString.lowercased())_recovery.wav"
        let path = "audio/2026/12/22/" + name
        let url = root.appendingPathComponent(name)
        let frameCount: Int64 = 1_600
        let original = Data(repeating: 7, count: Int(frameCount) * 2)
        let replacement = Data(repeating: 3, count: original.count)
        let wave = try RecordingPCM.encode(original)
        let replacementWAVE = try RecordingPCM.encode(replacement)
        try wave.write(to: url)

        let manifest = AudioMediaManifest(id: id, nativeStoreID: store, relativePath: path,
            sha256: digest(wave), frameCount: frameCount, sourceRanges: [])
        let pending = UntranscribedBatch(id: 1, startTime: start, endTime: start.addingTimeInterval(0.1),
            source: .microphone, audioPath: path, audioSize: Int64(wave.count), requiresVerifiedRecoveryPCM: true)
        XCTAssertTrue(pending.requiresRegisteredFirstPassMedia)
        XCTAssertFalse(pending.requiresVerifiedRecoveryMedia)
        let fence = NativeMutationFence()
        let reader = WindowedExcerptQualityReader(privacyPermit: { fence }) { _ in
            (manifest, try Data(contentsOf: url))
        }
        let (audio, media) = try await reader.decode(pending, at: url)
        XCTAssertEqual(audio.data, original)
        XCTAssertTrue(media.isCurrent())

        XCTAssertEqual(replacementWAVE.count, wave.count)
        XCTAssertEqual(try AudioFileDecoder.decodeRecoveryPCM(replacementWAVE).data, replacement)
        try replacementWAVE.write(to: url, options: .atomic)
        XCTAssertFalse(media.isCurrent())
        do {
            _ = try await reader.decode(pending, at: url)
            XCTFail("A valid WAVE of the same length cannot replace the committed original")
        } catch { }

        try wave.write(to: url, options: .atomic)
        let badFrames = AudioMediaManifest(id: id, nativeStoreID: store, relativePath: path,
            sha256: manifest.sha256, frameCount: frameCount - 1, sourceRanges: [])
        let wrongGeometry = WindowedExcerptQualityReader(privacyPermit: { fence }) { _ in (badFrames, wave) }
        do {
            _ = try await wrongGeometry.decode(pending, at: url)
            XCTFail("The WAVE must match the registered frame count")
        } catch {
            XCTAssertEqual(error as? ExactAudioDecodeError, .frameCountMismatch)
        }
    }

    private func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
