import AudioToolbox
import Foundation
import Shared
import XCTest
@testable import Storage

final class AudioEncoderRecoveryTests: XCTestCase {
    private let stamp = 1_780_123_456_789
    private let day = "2026/08/01"
    private let rejected = NSError(domain: "com.apple.coreaudio.avfaudio",
                                   code: Int(kAudioConverterErr_FormatNotSupported))

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("audio/" + day),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func speech() throws -> Data {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/fixtures/live-preview-onset/conversation.wav")
        let wav = try Data(contentsOf: fixture)
        XCTAssertEqual(wav.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(wav[22..<28], Data([2, 0, 0x80, 0x3e, 0, 0]))
        XCTAssertEqual(wav[36..<40], Data("data".utf8))
        var pcm = Data()
        for offset in stride(from: 44, to: wav.count - 1, by: 4) {
            pcm.append(wav[offset..<(offset + 2)])
        }
        return pcm
    }

    func testRealEncoderOrLosslessRecoveryAlwaysReturnsReadableMediaForTheOriginal() async throws {
        let root = try folder(), pcm = try speech()
        let writer = AudioSegmentWriter(storageRoot: root, compactContainerPadding: true)
        let result = try await writer.writeFullBatch(audioData: pcm, timestamp: Date(), source: .microphone)
        let file = root.appendingPathComponent(result.filePath)
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(Int64(bytes.count), result.fileSize)
        let read = try ExactAudioDecoder.decodeRecording(bytes, expectedFrames: Int64(pcm.count / 2))
        XCTAssertEqual(read.count, pcm.count)
        if AudioRecoveryPath.isRecording(result.filePath) {
            XCTAssertEqual(read, pcm)
        } else {
            XCTAssertEqual(file.pathExtension, "m4a")
            XCTAssertFalse(read.allSatisfy { $0 == 0 })
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path),
                       [file.lastPathComponent])
    }

    func testFormatFailureSavesOnePrivateExactRecordingPerSource() async throws {
        let root = try folder(), pcm = try speech()
        let writer = AudioSegmentWriter(storageRoot: root)
        var names: Set<String> = []
        for source in [AudioSource.microphone, .system] {
            let result = try await writer.recoverUnsupportedAAC(rejected, pcm: pcm, sampleRate: 16_000,
                channels: 1, source: source, timestampMs: stamp, day: day)
            let file = root.appendingPathComponent(result.filePath)
            XCTAssertTrue(AudioRecoveryPath.isRecording(result.filePath))
            XCTAssertTrue(AudioRecoveryPath.isRecording(file.lastPathComponent))
            XCTAssertFalse(AudioRecoveryPath.isRecording("../" + result.filePath))
            XCTAssertFalse(AudioRecoveryPath.isRecording("audio/../01/02/" + file.lastPathComponent))
            XCTAssertFalse(AudioRecoveryPath.isRecording(result.filePath.replacingOccurrences(of: source.rawValue, with: "zoom")))
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let bytes = try Data(contentsOf: file)
            XCTAssertEqual(Int64(bytes.count), result.fileSize)
            XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: file).data, pcm)
            XCTAssertEqual(try AudioFileDecoder.decodeVerified(bytes, expectedFrames: Int64(pcm.count / 2)).data, pcm)
            XCTAssertThrowsError(try ExactAudioDecoder.decodeRegisteredAAC(bytes, expectedFrames: Int64(pcm.count / 2)))
            names.insert(file.lastPathComponent)
        }
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("audio/" + day).path)),
                       names)
    }

    func testDiskFailureMalformedAudioAndOtherSourcesCannotBecomeRecoveryFiles() async throws {
        let root = try folder(), pcm = try speech()
        let writer = AudioSegmentWriter(storageRoot: root)
        let cases: [(NSError, AudioSource, Int, Int, Data)] = [
            (NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), .microphone, 16_000, 1, pcm),
            (NSError(domain: "unknown", code: rejected.code), .microphone, 16_000, 1, pcm),
            (rejected, .zoom, 16_000, 1, pcm), (rejected, .system, 48_000, 1, pcm),
            (rejected, .system, 16_000, 2, pcm), (rejected, .microphone, 16_000, 1, Data([1]))
        ]
        for (failure, source, rate, channels, data) in cases {
            do {
                _ = try await writer.recoverUnsupportedAAC(failure, pcm: data, sampleRate: rate,
                    channels: channels, source: source, timestampMs: stamp, day: day)
                XCTFail("Only valid native mono snapshots with a rejected AAC format qualify")
            } catch {}
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("audio/" + day).path).isEmpty)
    }
}
