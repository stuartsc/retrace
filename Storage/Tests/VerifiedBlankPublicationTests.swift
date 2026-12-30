import CryptoKit
import Database
import Foundation
import Shared
import XCTest
@testable import Storage

final class VerifiedBlankPublicationTests: XCTestCase {
    func testFailedEncodeRetiresOnlyItsOwnUnpublishedIntentAndNoLongerBlocksErasure() async throws {
        let root = try blankFixtureRoot()
        let store = VerifiedBlankAudioStore(root: root)
        let first = try beginBlankFixture(store, basename: "batch_failed.m4a")
        let second = try beginBlankFixture(store, basename: "batch_neighbour.m4a")
        let partial = store.media(second.id)
        try Data([0x00, 0x01]).write(to: partial)

        try store.discardFailedEncoding(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.media(first.id).deletingLastPathComponent().path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        try store.discardFailedEncoding(second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.deletingLastPathComponent().path))

        let end = Date(timeIntervalSince1970: 1_800_000_100)
        try await store.erasePending(from: end.addingTimeInterval(-300), to: end, clock: nil, interval: nil, reconcile: nil)
    }

    func testFailedEncodeKeepsStagingIfTheJournalChangedOrThereIsAPublicFileOrLink() throws {
        let root = try blankFixtureRoot()
        let store = VerifiedBlankAudioStore(root: root)
        let begun = try beginBlankFixture(store, basename: "batch_held.m4a")
        let capture = store.media(begun.id)
        let journal = capture.deletingLastPathComponent().appendingPathComponent("intent.json")
        let publicFile = root.appendingPathComponent(begun.relativePath)
        let authored = Data([0x00, 0x01])
        let files = FileManager.default

        let unrelated = root.appendingPathComponent("retained.bin")
        try authored.write(to: unrelated)
        try files.createSymbolicLink(at: capture, withDestinationURL: unrelated)
        XCTAssertThrowsError(try store.discardFailedEncoding(begun))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: capture.path), unrelated.path)
        XCTAssertEqual(try Data(contentsOf: unrelated), authored)
        try files.removeItem(at: capture)

        try authored.write(to: publicFile)
        XCTAssertThrowsError(try store.discardFailedEncoding(begun), "An independent public file is still a conflict")
        XCTAssertEqual(try Data(contentsOf: publicFile), authored)
        try files.removeItem(at: publicFile)

        try files.linkItem(at: unrelated, to: capture)
        XCTAssertThrowsError(try store.discardFailedEncoding(begun))
        XCTAssertEqual(try Data(contentsOf: capture), authored)
        try files.removeItem(at: capture)

        let original = try Data(contentsOf: journal)
        var staged = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        staged["encodedSize"] = 2
        let handle = try FileHandle(forWritingTo: journal)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: JSONSerialization.data(withJSONObject: staged))
        XCTAssertThrowsError(try store.discardFailedEncoding(begun), "A recorded encoded size marks a staged attempt")
        XCTAssertTrue(files.fileExists(atPath: journal.path))

        try original.write(to: journal, options: .atomic)
        XCTAssertThrowsError(try store.discardFailedEncoding(begun), "A replacement journal does not belong to the failed encode")
        XCTAssertTrue(files.fileExists(atPath: journal.path))
    }

    private func blankFixtureRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("audio/2027/01/15"),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func beginBlankFixture(_ store: VerifiedBlankAudioStore, basename: String) throws -> VerifiedBlankAudioStore.Begun {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 1))
        let samples = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: start)
        let proof = OriginalZeroAudioCoverage(track: .microphone, samples: samples, originalFormat: format)
        return try store.begin(relativePath: "audio/2027/01/15/" + basename,
            start: start, end: start.addingTimeInterval(1), proof: proof, privacySampleMap: nil)
    }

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
