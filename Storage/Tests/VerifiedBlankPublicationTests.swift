import CryptoKit
import Database
import Foundation
import Shared
import XCTest
@testable import Storage

final class VerifiedBlankPublicationTests: XCTestCase {
    func testNewBlankRetainsIndependentPlayablePathsAndCrashRecoveryKeepsOneTimelineMarker() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let generation = UUID(), continuity = UUID(), origin = Date(timeIntervalSince1970: 1_800_000_000)
        let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2))
        let boot = UUID(), firstInstant: UInt64 = 301_000_000_000
        let count = Int64(240_000), bytes = Data(count: Int(count) * 2)
        let writer = AudioSegmentWriter(storageRoot: root)
        func capture(_ start: Int64, enabled: Double) async throws -> ProspectiveBlankRecording? {
            let samples = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: start,
                sampleCount: count, sampleRate: 16000, approximateOrigin: origin)
            let proof = OriginalZeroAudioCoverage(track: .system, samples: samples, originalFormat: format)
            return try await writer.prepareProspectiveBlank(audio: bytes, source: .system,
                start: origin.addingTimeInterval(Double(start)/16000), end: origin.addingTimeInterval(Double(start+count)/16000),
                proof: proof, ranges: [.init(source: samples, batchStartSample: 0)], enabledSince: enabled,
                privacySampleMap: .init(boot: boot, packets: [.init(frame: 0, count: count, nanos: firstInstant + UInt64(start) * 62_500, uncertainty: 0)]))
        }
        let old = try await capture(0, enabled: origin.timeIntervalSince1970 + 1)
        XCTAssertNil(old)
        let db = DatabaseManager(databasePath: root.appendingPathComponent("fixture.db").path)
        try await db.initialize()
        let pointer = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let one = try await capture(0, enabled: origin.timeIntervalSince1970)
        let a = try XCTUnwrap(one)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(a.relativePath).path))
        let id = try await queries.commitProspectiveBlank(a)
        try await writer.publishRegisteredBlank(a)
        let before = try await queries.getContextEntry(id: id)
        XCTAssertEqual(before?.qualityFlags, AudioPreparationMetadata.verifiedBlank)
        XCTAssertEqual(before?.audioPath, a.relativePath)
        let initial = try await writer.finishProspectiveBlank(a)
        XCTAssertFalse(initial.sharedExtents)
        XCTAssertEqual(initial.stagingAllocatedBytes, 0)
        let two = try await capture(160_000, enabled: origin.timeIntervalSince1970)
        let b = try XCTUnwrap(two)
        let click = AudioPrivacyInstant(boot: boot, nanos: firstInstant + 312_000_000_000, date: origin.addingTimeInterval(312))
        do {
            try await writer.erasePendingBlankIntervals(from: click.date.addingTimeInterval(-300), to: click.date, clock: click)
            XCTFail("A cutoff that intersects an unpublished staged recording must remain pending.")
        } catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: VerifiedBlankAudioStore(root: root).media(b.id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(b.relativePath).path))
        let secondID = try await queries.commitProspectiveBlank(b)
        let resumed = AudioSegmentWriter(storageRoot: root)
        let remaining = await resumed.pendingBlankRecordings()
        XCTAssertEqual(remaining.map(\.id), [b.id])
        let retryID = try await queries.commitProspectiveBlank(try XCTUnwrap(remaining.first))
        XCTAssertEqual(secondID, retryID)
        XCTAssertNotEqual(id, retryID)
        XCTAssertNotEqual(a.relativePath, b.relativePath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(b.relativePath).path))
        try await resumed.publishRegisteredBlank(b)
        try await resumed.publishRegisteredBlank(b)
        let result = try await resumed.finishProspectiveBlank(b)
        try await queries.noteBlankRetirement(b, receipt: result)
        let savedReceipt = try await queries.blankStorageReceipt(rowID: retryID, relativePath: b.relativePath, digest: b.sha256)
        XCTAssertEqual(savedReceipt,result)
        let aURL = root.appendingPathComponent(a.relativePath), bURL = root.appendingPathComponent(b.relativePath)
        let first = try Data(contentsOf: aURL), second = try Data(contentsOf: bURL)
        XCTAssertTrue(try ExactAudioDecoder.hasDigitalZeroPCM(first, expectedFrames: count))
        XCTAssertTrue(try ExactAudioDecoder.hasDigitalZeroPCM(second, expectedFrames: count))
        var left = stat(), right = stat(), volume = statfs()
        XCTAssertEqual(lstat(aURL.path, &left), 0); XCTAssertEqual(lstat(bURL.path, &right), 0)
        XCTAssertNotEqual(left.st_ino, right.st_ino)
        XCTAssertEqual(statfs(root.path, &volume), 0)
        let filesystem = withUnsafeBytes(of: volume.f_fstypename) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
        if first == second && filesystem == "apfs" {
            XCTAssertTrue(result.sharedExtents)
            XCTAssertGreaterThan(result.stagingAllocatedBytes, 0)
            XCTAssertNotNil(result.observedVolumeFreeChange)
        }
        // Changing an authored public fixture does not propagate to the other recording.
        try Data("unrelated fixture bytes".utf8).write(to: aURL)
        XCTAssertEqual(try Data(contentsOf: bURL), second)
        let done = await resumed.pendingBlankRecordings()
        XCTAssertTrue(done.isEmpty)
        print("Synthetic blank APFS comparison: exactBytes=\(first == second) filesystem=\(filesystem) sharedExtents=\(result.sharedExtents) stagingAllocatedBytes=\(result.stagingAllocatedBytes) observedFreeChange=\(String(describing: result.observedVolumeFreeChange))")
        try await db.close()
    }
}
