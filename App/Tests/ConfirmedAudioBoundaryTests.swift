import Database
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App

final class ConfirmedAudioBoundaryTests: XCTestCase {
    func testRealAACCutAndJoinedGenerationsAcrossOverlappingFilesKeepEarlierSampleAnchor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UUID(), generation = UUID(), continuity = UUID(), boot = UUID()
        let click = AudioPrivacyInstant(boot: boot,nanos: 900_000_000_000,date: Date(timeIntervalSince1970: 1_800_000_000))
        let db = DatabaseManager(databasePath: "file:\(UUID())?mode=memory&cache=shared")
        try await db.initialize()
        let pointer = await db.getConnection()
        let query = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
            output: AudioPrivacyOutput(), check: { try await db.requireAudioPrivacyAccess(to: $0) })
        let writer = AudioSegmentWriter(storageRoot: root)
        let start = click.date.addingTimeInterval(-303)
        var originals: [AudioMediaManifest] = []
        for (offset, frames) in [(0, 96_000), (24_000, 72_000)] {
            let samples = (0..<frames).map { Int16(8_000 * sin(Double($0 + offset) * 0.04)) }
            let bytes = samples.withUnsafeBytes { Data($0) }
            let stamp = start.addingTimeInterval(Double(offset)/16_000)
            let saved = try await writer.writeFullBatch(audioData: bytes,timestamp: stamp,source: .microphone)
            // A fully-contained sentence can reference a file that also holds an earlier word.
            let row = try await query.insertTranscription(sessionID: "fixture", text: "purged", startTime: click.date.addingTimeInterval(-299),
                endTime: click.date.addingTimeInterval(-298),source: .microphone,confidence: nil,words: [],audioPath: saved.filePath)
            let source = LiveAudioSampleIdentity(recordingGeneration: generation,continuityID: continuity,startSample: Int64(offset),
                sampleCount: Int64(frames),sampleRate: 16_000,approximateOrigin: start)
            let timing = AudioPrivacySampleMap(boot: boot,packets: [.init(frame: 0,count: Int64(frames),
                nanos: 597_000_000_000 + UInt64(offset)*62_500,uncertainty: 0)])
            let manifest = try await media.register(.init(rawBatchID: row,relativePath: saved.filePath,
                fileURL: root.appendingPathComponent(saved.filePath),fileSize: saved.fileSize,frameCount: Int64(frames),sampleRate: 16_000,
                channels: 1,source: .microphone,startTimestamp: stamp,endTimestamp: stamp.addingTimeInterval(Double(frames)/16_000),
                sourceRanges: [.init(source: source,batchStartSample: 0)],privacySampleMap: timing))
            originals.append(manifest)
        }
        // A manually anchored word two seconds before the cutoff can be opened at its same exact sample range.
        let retained = NativeAudioSampleRange(nativeStoreID: store, identity: .init(recordingGeneration: generation,
            continuityID: continuity,startSample: 16_000,sampleCount: 1_600,sampleRate: 16_000,approximateOrigin: start))
        let removed = NativeAudioSampleRange(nativeStoreID: store, identity: .init(recordingGeneration: generation,
            continuityID: continuity,startSample: 64_000,sampleCount: 1_600,sampleRate: 16_000,approximateOrigin: start))
        let reference = try await media.resolvePCM(retained)
        let id = UUID()
        _ = try await db.holdFiveMinutesOfAudio(id: id,clickedAt: click.date,clock: click)
        _ = try await db.prepareAudioPrivacyMedia(id: id)
        _ = try await db.confirmAudioErasure(id: id,peer: nil)
        let files = try await db.pendingPrivacyMedia(id,after: nil)
        XCTAssertEqual(files.count,2)
        for file in files { try await media.reconcilePrivacyFile(file,interval: id,click: click,database: db) }
        for old in originals { XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(old.relativePath).path)) }
        let actual = try await media.resolvePCM(retained)
        // Different AAC files encode their shared overlap independently; each ALAC must exactly
        // reproduce its own retained input. Select the first file deterministically for this compare.
        let first = try XCTUnwrap(originals.first)
        let matched = try XCTUnwrap(files.first(where: { $0.original == first.relativePath }))
        let newPath = (first.relativePath as NSString).deletingLastPathComponent + "/" + matched.newID.uuidString.lowercased() + ".m4a"
        let after = try await markers.audioManifest(relativePath: newPath)
        XCTAssertEqual(after?.frameCount,48_000)
        XCTAssertEqual(actual.count, reference.count)
        let differences = actual.withUnsafeBytes { a in reference.withUnsafeBytes { b in
            zip(a.bindMemory(to: Int16.self), b.bindMemory(to: Int16.self)).map { abs(Int($0) - Int($1)) }
        }}
        XCTAssertLessThanOrEqual(differences.max() ?? Int.max, 1)
        do { _ = try await media.resolvePCM(removed); XCTFail("purged word still played") } catch {}
        let remaining = try await db.pendingPrivacyMedia(id,after: nil)
        XCTAssertTrue(remaining.isEmpty)
        try await markers.close(); try await db.close()
    }
}
