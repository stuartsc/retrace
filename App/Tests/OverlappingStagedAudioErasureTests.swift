import Foundation
import Shared
import SQLCipher
import XCTest
@testable import App
@testable import Database
@testable import Storage

final class OverlappingStagedAudioErasureTests: XCTestCase {
    func testTwoConfirmedCutsOnSameInterruptedAACRetainTheUnionComplementAndBothReceipts() async throws {
        for (offset, confirmed): (UInt64, Bool) in [(5, true), (299, true), (305, true), (5, false)] {
            try await runCuts(secondOffset: offset, confirmed: confirmed, firstPublished: false)
        }
    }

    func testLaterConfirmationAfterFirstPublishedALACRecoversAfterRestart() async throws {
        for offset: UInt64 in [5, 299] {
            try await runCuts(secondOffset: offset, confirmed: true, firstPublished: true)
        }
    }

    private func runCuts(secondOffset: UInt64, confirmed: Bool, firstPublished: Bool) async throws {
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
        let pointer = await db.getConnection()
        var sql = try XCTUnwrap(pointer)
        let query = AudioTranscriptionQueries(db: sql)
        let store = try await db.activityStoreID(), generation = UUID(), continuity = UUID(), boot = UUID()
        let first = AudioPrivacyInstant(boot: boot, nanos: 900_000_000_000, date: Date(timeIntervalSince1970: 1_800_000_000))
        let second = AudioPrivacyInstant(boot: boot, nanos: first.nanos + secondOffset * 1_000_000_000,
                                         date: first.date.addingTimeInterval(Double(secondOffset)))
        let origin = first.date.addingTimeInterval(-5)
        let source = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity, startSample: 0,
                                             sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: origin)
        let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2))
        var writer = AudioSegmentWriter(storageRoot: root)
        let pending = try await writer.prepareProspectiveBlank(audio: Data(count: 480_000), source: .microphone, start: origin,
            end: origin.addingTimeInterval(15), proof: .init(track: .microphone, samples: source, originalFormat: format),
            ranges: [.init(source: source, batchStartSample: 0)], enabledSince: origin.timeIntervalSince1970,
            privacySampleMap: .init(boot: boot, packets: [.init(frame: 0, count: 240_000, nanos: 895_000_000_000, uncertainty: 0)]))
        let original = try XCTUnwrap(pending)
        _ = try await query.commitProspectiveBlank(original) // Crash before public link and media registration.
        let originalPath = VerifiedBlankAudioStore(root: root).media(original.id)
        let originalBytes = try Data(contentsOf: originalPath)
        func readers() -> (TimelineMarkerService, MarkerAudioMediaService) {
            let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
            return (markers, MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
                output: AudioPrivacyOutput(), check: { try await db.requireAudioPrivacyAccess(to: $0) },
                registerClock: { try await db.registerAudioPrivacyClock($0) }))
        }
        var (markers, media) = readers()
        var priorFile: URL?
        let heldOriginal = root.appendingPathComponent("outside-original")
        let heldDerivative = root.appendingPathComponent("outside-derivative")
        let a = UUID(), b = UUID()
        func apply(_ id: UUID, click: AudioPrivacyInstant, interruptAcknowledgement: Bool = false) async throws {
            let currentMedia = media
            try await writer.erasePendingBlankIntervals(from: click.date.addingTimeInterval(-300), to: click.date, clock: click, interval: id) { file in
                try await currentMedia.reconcileStagedBlank(file, interval: id, click: click, database: db)
                if interruptAcknowledgement { throw CocoaError(.fileWriteUnknown) }
            }
        }
        _ = try await db.holdFiveMinutesOfAudio(id: a, clickedAt: first.date, clock: first)
        _ = try await db.prepareAudioPrivacyMedia(id: a)
        _ = try await db.confirmAudioErasure(id: a, peer: nil)
        if firstPublished {
            try fm.linkItem(at: originalPath, to: heldOriginal)
            do { try await apply(a, click: first); XCTFail("An unknown link must keep the first original") }
            catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
            let rows = try PipelineSQL.query(sql, "SELECT new_path,frames FROM retrace_audio_erasure_playback") {
                (String(cString: sqlite3_column_text($0, 0)), sqlite3_column_int64($0, 1))
            }
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.1, 160_000)
            let url = root.appendingPathComponent(row.0)
            XCTAssertTrue(try ExactAudioDecoder.canonical24(Data(contentsOf: url), expectedFrames: 160_000, requireALAC: true) == Data(count: 480_000))
            priorFile = url
        }
        _ = try await db.holdFiveMinutesOfAudio(id: b, clickedAt: second.date, clock: second)
        _ = try await db.prepareAudioPrivacyMedia(id: b)
        do { try await apply(a, click: first); XCTFail("An intersecting reversible hold must preserve the original") }
        catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
        XCTAssertEqual(try Data(contentsOf: originalPath), originalBytes)
        if confirmed { _ = try await db.confirmAudioErasure(id: b, peer: nil) }
        else { _ = try await db.cancelAudioPrivacyHold(id: b) }
        if let priorFile {
            try fm.linkItem(at: priorFile, to: heldDerivative)
            try fm.removeItem(at: heldOriginal)
            try await markers.close()
            writer = AudioSegmentWriter(storageRoot: root)
            #if DEBUG
            try await db.close()
            try await db.initialize()
            let reopened = await db.getConnection()
            sql = try XCTUnwrap(reopened)
            #endif
            (markers, media) = readers()
            do { try await apply(b, click: second); XCTFail("An unidentified derivative link must remain pending") }
            catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
            XCTAssertEqual(try Data(contentsOf: priorFile), try Data(contentsOf: heldDerivative))
            try fm.removeItem(at: heldDerivative)
        }
        if confirmed && secondOffset == 5 && !firstPublished {
            // An independent hardlink preserves the original while both SQL reservations reach publication.
            // A later interruption after unlink leaves only the durable joint receipt and private intent.
            let reader = root.appendingPathComponent("fixture-reader")
            try fm.linkItem(at: originalPath, to: reader)
            do { try await apply(b, click: second); XCTFail("An unknown link must defer both retirements") }
            catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
            XCTAssertEqual(try PipelineSQL.integers(sql, "SELECT count(*) FROM retrace_audio_erasure_files WHERE stage='published'"), [2])
            XCTAssertEqual(try Data(contentsOf: reader), originalBytes)
            try fm.removeItem(at: reader)
            do { try await apply(a, click: first, interruptAcknowledgement: true); XCTFail("Discarded final acknowledgement should remain pending") }
            catch { XCTAssertEqual(error as? VerifiedBlankAudioStore.BlankStorageError, .privacyPending) }
            XCTAssertEqual(try PipelineSQL.integers(sql, "SELECT count(*) FROM retrace_audio_erasure_files WHERE stage='retired'"), [2])
            #if DEBUG
            try await db.close()
            try await db.initialize()
            let reopened = await db.getConnection()
            sql = try XCTUnwrap(reopened)
            #endif
        }
        // Either confirmed owner can resume the interrupted first scan.
        if confirmed { try await apply(b, click: second) }
        try await apply(a, click: first)
        XCTAssertFalse(fm.fileExists(atPath: originalPath.path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(original.relativePath).path))
        let staging = originalPath.deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: staging.path), [])
        let expectedStart: Int64 = !confirmed || secondOffset == 305 ? 80_000 : 160_000
        let count: Int64 = confirmed ? (secondOffset == 299 ? 0 : 80_000) : 160_000
        if let priorFile { XCTAssertFalse(fm.fileExists(atPath: priorFile.path)) }
        let replacements = try PipelineSQL.query(sql, """
            SELECT p.new_path FROM retrace_audio_erasure_playback p JOIN audio_captures a ON a.id=p.row_id AND a.audio_path=p.new_path
            """) {
            String(cString: sqlite3_column_text($0, 0))
        }
        XCTAssertEqual(replacements.count, count == 0 ? 0 : 1, "Only the surviving observation can be playable")
        if count > 0 {
            let path = try XCTUnwrap(replacements.first)
            let survivor = try await markers.audioManifest(relativePath: path)
            XCTAssertEqual(survivor?.frameCount, count)
            XCTAssertEqual(survivor?.sourceRanges.first?.source.startSample, expectedStart)
            let file = try Data(contentsOf: root.appendingPathComponent(path))
            XCTAssertTrue(try ExactAudioDecoder.canonical24(file, expectedFrames: count, requireALAC: true) == Data(count: Int(count) * 3))
            let anchor = NativeAudioSampleRange(nativeStoreID: store, source: .microphone,
                identity: .init(recordingGeneration: generation, continuityID: continuity, startSample: expectedStart,
                                sampleCount: count, sampleRate: 16_000, approximateOrigin: origin))
            let pcm = try await media.resolvePCM(anchor)
            XCTAssertEqual(pcm.count, Int(count) * 2)
        }
        var boundsByID: [(UUID, Range<Int64>)] = [(a, 0..<80_000)]
        if confirmed {
            let cut: Range<Int64> = secondOffset == 5 ? 0..<160_000 : (secondOffset == 299 ? 64_000..<240_000 : 160_000..<240_000)
            boundsByID.append((b, cut))
        }
        for (id, bounds) in boundsByID {
            let receipts = try await db.compactErasedSourceSamples(id)
            XCTAssertEqual(receipts.count, 1)
            XCTAssertEqual(receipts.first?.identity.startSample, bounds.lowerBound)
            XCTAssertEqual(receipts.first?.identity.sampleCount, Int64(bounds.count))
            let pending = try await db.pendingPrivacyMedia(id, after: nil)
            XCTAssertTrue(pending.isEmpty)
            if let erased = receipts.first {
                do { _ = try await media.resolvePCM(erased); XCTFail("A confirmed erased range must not open through its original anchor") }
                catch { }
            }
        }
        let day = root.appendingPathComponent((original.relativePath as NSString).deletingLastPathComponent)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: day.path), replacements.map { URL(fileURLWithPath: $0).lastPathComponent })
        try await markers.close()
        try await db.close()
    }
}
