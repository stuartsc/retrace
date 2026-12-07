import Darwin
import Foundation
import Processing
import SQLCipher
import Shared
import XCTest
@testable import App
@testable import Database
@testable import Storage

final class StagedBlankErasureTests: XCTestCase {
    private enum CutAfterNativeCommit: Error { case interrupted }

    func testInterruptedPrivateAACAndOverlappingClonesKeepBothBoundariesAndOriginalAnchors() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        #if DEBUG
        let db = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("fixture.db").path)
        #else
        let db = DatabaseManager()
        #endif
        try await db.initialize()
        let store = try await db.activityStoreID()
        let connection = await db.getConnection()
        let sql = try XCTUnwrap(connection)
        let queries = AudioTranscriptionQueries(db: sql)
        func readers() -> (TimelineMarkerService, MarkerAudioMediaService) {
            let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
            return (markers, MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
                output: AudioPrivacyOutput(), check: { try await db.requireAudioPrivacyAccess(to: $0) },
                registerClock: { try await db.registerAudioPrivacyClock($0) }))
        }
        let (markers, media) = readers()
        let click = AudioPrivacyInstant(boot: UUID(), nanos: 900_000_000_000, date: Date(timeIntervalSince1970: 1_800_000_000))
        let start = click.date.addingTimeInterval(-300)
        let sourceOrigin = click.date.addingTimeInterval(-330)
        let generation = UUID(), continuity = UUID(), frames: Int64 = 240_000
        let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2))
        let pcm = Data(count: Int(frames) * 2)
        let writer = AudioSegmentWriter(storageRoot: root)
        let staging = root.appendingPathComponent(".retrace-blank-staging", isDirectory: true)
        func directory(_ value: ProspectiveBlankRecording) -> URL { staging.appendingPathComponent(value.id.uuidString, isDirectory: true) }
        func capture(_ offset: Int64, source: AudioSource = .system) async throws -> ProspectiveBlankRecording {
            let stamp = click.date.addingTimeInterval(Double(offset))
            let identity = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: (offset+330)*16_000,
                sampleCount: frames, sampleRate: 16_000, approximateOrigin: sourceOrigin)
            let prepared = try await writer.prepareProspectiveBlank(audio: pcm, source: source, start: stamp, end: stamp.addingTimeInterval(15),
                proof: .init(track: source, samples: identity, originalFormat: format), ranges: [.init(source: identity, batchStartSample: 0)],
                enabledSince: sourceOrigin.timeIntervalSince1970,
                privacySampleMap: .init(boot: click.boot, packets: [.init(frame: 0, count: frames, nanos: UInt64(900+offset)*1_000_000_000, uncertainty: 0)]))
            return try XCTUnwrap(prepared)
        }
        let baseline = try await capture(-330)
        _ = try await queries.commitProspectiveBlank(baseline)
        try await writer.publishRegisteredBlank(baseline)
        _ = try await writer.finishProspectiveBlank(baseline)
        let baselineURL = root.appendingPathComponent(baseline.relativePath)
        let baselineBytes = try Data(contentsOf: baselineURL)

        // The two system windows overlap by five seconds. The mic crosses the other boundary.
        let left = try await capture(-311), overlap = try await capture(-301)
        let right = try await capture(-11, source: .microphone), whole = try await capture(-100)
        let laterOverlap = try await capture(-1, source: .microphone)
        // A third crash interrupted ordinary retirement after both private names were removed.
        let savedRow = try await queries.commitProspectiveBlank(laterOverlap)
        try await writer.publishRegisteredBlank(laterOverlap)
        _ = try await media.register(.init(rawBatchID: savedRow, relativePath: laterOverlap.relativePath,
            fileURL: root.appendingPathComponent(laterOverlap.relativePath), fileSize: laterOverlap.bytes, frameCount: frames,
            sampleRate: 16_000, channels: 1, source: .microphone, startTimestamp: laterOverlap.start, endTimestamp: laterOverlap.end,
            sourceRanges: [.init(source: laterOverlap.proof.samples, batchStartSample: 0)], originalZeroCoverage: laterOverlap.proof,
            privacySampleMap: laterOverlap.privacySampleMap))
        for name in ["capture.m4a", "clone.m4a"] {
            let file = directory(laterOverlap).appendingPathComponent(name)
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        }
        let blockedByForeignLink = root.appendingPathComponent("synthetic-independent-link")
        try fm.linkItem(at: directory(left).appendingPathComponent("capture.m4a"), to: blockedByForeignLink)
        // An unrelated owner could have the same bytes under a conflicting name. Only this
        // recording's actually published inode authorises retiring the public name.
        let collision = root.appendingPathComponent(whole.relativePath)
        try fm.copyItem(at: directory(whole).appendingPathComponent("capture.m4a"), to: collision)
        var fs = statfs()
        XCTAssertEqual(statfs(root.path, &fs), 0)
        let fsName = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if fsName == "apfs" {
            // Exercise a private CoW clone even if the AAC encoder embeds a different creation stamp.
            let original = directory(overlap).appendingPathComponent("capture.m4a")
            let clone = directory(overlap).appendingPathComponent("clone.m4a")
            if !fm.fileExists(atPath: clone.path) { XCTAssertEqual(clonefile(original.path, clone.path, 0), 0) }
            XCTAssertEqual(try Data(contentsOf: clone), try Data(contentsOf: original))
        }
        // This crash occurred after the raw row and public link, before manifest registration.
        _ = try await queries.commitProspectiveBlank(overlap)
        try await writer.publishRegisteredBlank(overlap)
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(overlap.relativePath).path))
        // A second died after AAC encoding, before the digest and length were journalled.
        let journal = directory(right).appendingPathComponent("intent.json")
        var entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        entry.removeValue(forKey: "sha256"); entry.removeValue(forKey: "encodedSize")
        try JSONSerialization.data(withJSONObject: entry).write(to: journal, options: .atomic)
        let id = UUID()
        _ = try await db.holdFiveMinutesOfAudio(id: id, clickedAt: click.date, clock: click)
        _ = try await db.prepareAudioPrivacyMedia(id: id)
        _ = try await db.confirmAudioErasure(id: id, peer: nil)
        do {
            try await AudioSegmentWriter(storageRoot: root).erasePendingBlankIntervals(from: start, to: click.date, clock: click, interval: id) { file in
                try await media.reconcileStagedBlank(file, interval: id, click: click, database: db)
                if file.recording.id == right.id { throw CutAfterNativeCommit.interrupted }
            }
            XCTFail("An unknown hardlink and an interrupted final journal acknowledgement both keep cleanup pending")
        } catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
        XCTAssertTrue(fm.fileExists(atPath: blockedByForeignLink.path))
        XCTAssertTrue(fm.fileExists(atPath: directory(left).appendingPathComponent("capture.m4a").path))
        XCTAssertTrue(fm.fileExists(atPath: journal.path))
        XCTAssertFalse(fm.fileExists(atPath: directory(right).appendingPathComponent("capture.m4a").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(overlap.relativePath).path))
        XCTAssertTrue(fm.fileExists(atPath: collision.path))
        XCTAssertTrue(fm.fileExists(atPath: directory(whole).appendingPathComponent("capture.m4a").path))
        try fm.removeItem(at: collision)
        try fm.removeItem(at: blockedByForeignLink)
        try await markers.close()
        #if DEBUG
        try await db.close()
        try await db.initialize()
        #endif
        let (reopenedMarkers, reopenedMedia) = readers()
        let freshConnection = await db.getConnection()
        let freshSQL = try XCTUnwrap(freshConnection)
        let freshQueries = AudioTranscriptionQueries(db: freshSQL)
        let recovered = AudioSegmentWriter(storageRoot: root)
        let publicationQueue = await recovered.pendingBlankRecordings()
        XCTAssertTrue(publicationQueue.isEmpty, "The ordinary publication retry must never put the original back")
        for _ in 0..<2 {
            try await recovered.erasePendingBlankIntervals(from: start, to: click.date, clock: click, interval: id) { file in
                try await reopenedMedia.reconcileStagedBlank(file, interval: id, click: click, database: db)
            }
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: staging.path), [])
        XCTAssertEqual(try Data(contentsOf: baselineURL), baselineBytes)
        for item in [left, overlap, right, laterOverlap, whole] {
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(item.relativePath).path))
        }
        let rows = try PipelineSQL.query(freshSQL, """
            SELECT old_path,new_path,row_id,frames FROM retrace_audio_erasure_playback WHERE interval_id=?
            """, [.text(id.uuidString)]) { s in
            (String(cString: sqlite3_column_text(s,0)),String(cString: sqlite3_column_text(s,1)),sqlite3_column_int64(s,2),sqlite3_column_int64(s,3))
        }
        XCTAssertEqual(rows.count, 4, "A wholly erased recording needs no playable replacement")
        for (recording, retained) in [(left, Int64(0)..<176_000), (overlap, Int64(0)..<16_000), (right, Int64(176_000)..<240_000),
                                      (laterOverlap, Int64(16_000)..<240_000)] {
            let record = try XCTUnwrap(rows.first { $0.0 == recording.relativePath })
            XCTAssertEqual(record.3, Int64(retained.count))
            let current = try await reopenedMarkers.audioManifest(relativePath: record.1)
            let manifest = try XCTUnwrap(current)
            XCTAssertNotEqual(manifest.id, MarkerAudioMediaService.manifestID(storeID: store, path: recording.relativePath, hash: recording.sha256))
            XCTAssertEqual(manifest.originalZeroCoverage?.samples.startSample, recording.proof.samples.startSample + retained.lowerBound)
            let stored = try Data(contentsOf: root.appendingPathComponent(record.1))
            XCTAssertTrue(try ExactAudioDecoder.canonical24(stored, expectedFrames: record.3, requireALAC: true) == Data(count: Int(record.3) * 3))
            let envelope = try await freshQueries.getContextEntry(id: record.2)
            XCTAssertEqual(envelope?.qualityFlags, AudioPreparationMetadata.verifiedBlank)
            let playable = try await db.privacyPlaybackSpan(rowID: record.2, path: record.1)
            XCTAssertEqual(playable?.digest, manifest.sha256)
            let sourceAnchor = NativeAudioSampleRange(nativeStoreID: store, source: recording.proof.track, identity:
                .init(recordingGeneration: generation, continuityID: continuity, startSample: recording.proof.samples.startSample + retained.lowerBound + 320,
                      sampleCount: 32, sampleRate: 16_000, approximateOrigin: sourceOrigin))
            let actual = try await reopenedMedia.resolvePCM(sourceAnchor)
            XCTAssertEqual(actual, Data(count: 64))
        }
        let deleted = try await db.erasedSourceSamples(id)
        XCTAssertEqual(deleted.count, 5)
        for (_, range) in deleted {
            let wasBeforeClick = range.identity.startSample + range.identity.sampleCount <= 330*16_000
            XCTAssertTrue(range.identity.startSample >= 30*16_000 && wasBeforeClick)
            do { _ = try await reopenedMedia.resolvePCM(range); XCTFail("An erased sample range must not play") } catch {}
        }
        let pending = try await db.pendingPrivacyMedia(id, after: nil)
        XCTAssertTrue(pending.isEmpty)
        try await reopenedMarkers.close()
        try await db.close()
    }

    func testNoClockProofNeverSignsOffUnknownPrivateCaptureByCivilDateAlone() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let click = AudioPrivacyInstant(boot: UUID(), nanos: 900_000_000_000, date: Date(timeIntervalSince1970: 1_800_000_000))
        let oldCivil = click.date.addingTimeInterval(-86_400)
        let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2))
        let samples = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0, sampleCount: 240_000,
            sampleRate: 16_000, approximateOrigin: oldCivil)
        let writer = AudioSegmentWriter(storageRoot: root)
        let prepared = try await writer.prepareProspectiveBlank(audio: Data(count: 480_000), source: .microphone, start: oldCivil,
            end: oldCivil.addingTimeInterval(15), proof: .init(track: .microphone, samples: samples, originalFormat: format),
            ranges: [.init(source: samples, batchStartSample: 0)], enabledSince: oldCivil.timeIntervalSince1970)
        let recorded = try XCTUnwrap(prepared)
        do {
            try await writer.erasePendingBlankIntervals(from: click.date.addingTimeInterval(-300), to: click.date, clock: click, interval: UUID()) { _ in
                XCTFail("Unmapped audio cannot reach the sample cutter")
            }
            XCTFail("An unknown private capture must prevent completing staged cleanup")
        } catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
        let stored = try Data(contentsOf: VerifiedBlankAudioStore(root: root).media(recorded.id))
        XCTAssertTrue(try ExactAudioDecoder.hasDigitalZeroPCM(stored, expectedFrames: 240_000))
    }

    func testProgressiveRemoteTombstoneCannotAcknowledgeBeforeStagingAndSampleInventoryAreVerified() throws {
        let id = UUID(), store = UUID(), digest = String(repeating: "a", count: 64)
        let reply = try JSONSerialization.data(withJSONObject: [
            "version": 1, "intervalID": id.uuidString, "sourceStoreID": store.uuidString,
            "state": "erased", "commandSHA256": digest, "checkpoint": ["busy": 0, "log": 0, "checkpointed": 0, "walBytes": 0]
        ])
        XCTAssertNil(try CompanionHTTPTransport.checkedErasureReceipt(reply, id: id, store: store, digest: digest, complete: false))
        let receipt = try CompanionHTTPTransport.checkedErasureReceipt(reply, id: id, store: store, digest: digest, complete: true)
        XCTAssertEqual(receipt?.verified, true)
    }

    func testUnpublishedRawRowsAreFencedByHardwareTimeAfterACivilClockStep() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let db = DatabaseManager()
        try await db.initialize()
        let pointer = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let writer = AudioSegmentWriter(storageRoot: root), boot = UUID()
        let click = AudioPrivacyInstant(boot: boot, nanos: 900_000_000_000, date: Date(timeIntervalSince1970: 1_800_000_000))
        let civilDate = click.date.addingTimeInterval(-86_400)
        let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2))
        let sample = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0, sampleCount: 240_000,
            sampleRate: 16_000, approximateOrigin: civilDate)
        func prepare() async throws -> ProspectiveBlankRecording {
            let value = try await writer.prepareProspectiveBlank(audio: Data(count: 480_000), source: .system, start: civilDate,
                end: civilDate.addingTimeInterval(15), proof: .init(track: .system, samples: sample, originalFormat: format),
                ranges: [.init(source: sample, batchStartSample: 0)], enabledSince: civilDate.timeIntervalSince1970,
                privacySampleMap: .init(boot: boot, packets: [.init(frame: 0, count: 240_000, nanos: 870_000_000_000, uncertainty: 0)]))
            return try XCTUnwrap(value)
        }
        let committed = try await prepare(), retry = try await prepare(), id = UUID()
        _ = try await queries.commitProspectiveBlank(committed)
        _ = try await db.holdFiveMinutesOfAudio(id: id, clickedAt: click.date, clock: click)
        _ = try await db.prepareAudioPrivacyMedia(id: id)
        _ = try await db.confirmAudioErasure(id: id, peer: nil)
        let inventory = try await db.pendingPrivacyMedia(id, after: nil)
        XCTAssertEqual(inventory.map(\.original), [committed.relativePath])
        do { _ = try await queries.commitProspectiveBlank(retry); XCTFail("Replaying a hidden recording must not recreate its raw row") }
        catch { XCTAssertEqual(error as? AudioPrivacyIntervalError, .conflict) }
        try await db.close()
    }
}
