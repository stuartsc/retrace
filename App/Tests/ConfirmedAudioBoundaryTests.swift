@testable import Database
import Darwin
import SQLCipher
import Foundation
import Processing
import Shared
@testable import Storage
import XCTest
@testable import App

final class ConfirmedAudioBoundaryTests: XCTestCase {
    #if DEBUG
    func testHiddenReviewControlRetainsHardwareProofAfterAnEarlierErasure() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("fixture.sqlite").path)
        try await database.initialize()
        let pointer = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let click = AudioPrivacyInstant(boot: UUID(), nanos: 900_000_000_000, date: Date(timeIntervalSince1970: 1_800_000_000))
        let interval = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: click.date, clock: click)
        _ = try await database.prepareAudioPrivacyMedia(id: interval)
        _ = try await database.confirmAudioErasure(id: interval, peer: nil)

        // The review control is hidden. AudioBufferManager still supplies the
        // original tap clock for safe retries. Never infer it from civil time.
        let start = click.date.addingTimeInterval(30)
        let range = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: start)
        func receipt(at nanos: UInt64?) -> RecoveryRecording {
            let clock = nanos.map { AudioPrivacySampleMap(boot: click.boot,
                packets: [.init(frame: 0, count: 16_000, nanos: $0, uncertainty: 0)]) }
            let batch = AudioBatch(audioData: Data(count: 32_000), source: .microphone, startTimestamp: start,
                endTimestamp: start.addingTimeInterval(1), duration: 1, sampleRate: 16_000, channels: 1,
                sourceRanges: [.init(source: range, batchStartSample: 0)], privacySampleMap: nil, recoverySampleMap: clock)
            let id = UUID()
            let path = "audio/2027/01/15/batch_1800000030000_microphone_\(id.uuidString.lowercased())_bound1.m4a"
            return batch.recoveryIntent(id: id, path: path, bytes: 1024,
                digest: String(repeating: "e", count: 64), deferForLowEnergy: false)
        }
        for bad in [receipt(at: nil), receipt(at: click.nanos - 3_000_000_000)] {
            do {
                _ = try await queries.commitRecoveryRecording(bad)
                XCTFail("Missing or erased hardware time cannot be replaced by the later wall clock")
            } catch is AudioPrivacyIntervalError {}
        }
        let fresh = receipt(at: click.nanos + 30_000_000_000)
        XCTAssertNotNil(fresh.privacySampleMap)
        let saved = try await queries.commitRecoveryRecording(fresh)
        let id = try XCTUnwrap(saved)
        let entry = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(entry?.transcriptStatus, "awaiting_media")
        let pending = try await queries.getUntranscribedBatches()
        XCTAssertTrue(pending.isEmpty)
        try await queries.acknowledgeRecoveryManifest(fresh, rawID: id)
        let ready = try await queries.getUntranscribedBatches()
        XCTAssertEqual(ready.map(\.id), [id])
        XCTAssertFalse(try XCTUnwrap(ready.first).requiresVerifiedRecoveryPCM)
        try await database.close()
    }

    func testStagedRecoveryWaveErasesAllSamplesWithoutARecordingRow() async throws {
        try await eraseStagedRecovery(leadingFrames: 0, commitBeforeHold: false)
    }

    func testStagedRecoveryWavePreservesAdjacentSamplesAfterDatabaseRegistrationAndReopen() async throws {
        try await eraseStagedRecovery(leadingFrames: 48_000, commitBeforeHold: true)
    }

    func testStagedRecoveryWaveAppliesBothConfirmedCutsBeforeKeepingAdjacentSamples() async throws {
        try await eraseStagedRecovery(leadingFrames: 48_000, commitBeforeHold: false, overlapsEarlierCut: true)
    }

    func testInterruptedRegisteredAACRespectsReadersAndKeepsExactSurvivorAfterCrash() async throws {
        try await eraseStagedRecovery(leadingFrames: 48_000, commitBeforeHold: true, aac: true)
    }

    func testInterruptedRegisteredAACNeverReappearsAfterAFullCutOrOverlappingCuts() async throws {
        try await eraseStagedRecovery(leadingFrames: 0, commitBeforeHold: false, aac: true)
        try await eraseStagedRecovery(leadingFrames: 48_000, commitBeforeHold: false, overlapsEarlierCut: true, aac: true)
    }

    private func eraseStagedRecovery(leadingFrames: Int64, commitBeforeHold: Bool, overlapsEarlierCut: Bool = false,
                                    aac: Bool = false) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let databasePath = root.appendingPathComponent("fixture.sqlite").path
        let db = DatabaseManager(testingUnencryptedDatabasePath: databasePath)
        try await db.initialize()
        let store = try await db.activityStoreID()
        let click = AudioPrivacyInstant(boot: UUID(), nanos: 900_000_000_000, date: Date(timeIntervalSince1970: 1_800_000_000))
        let (recording, originalURL, _, originalBytes, writer) = try await Self.stageRecovery(
            root: root, click: click, leadingFrames: leadingFrames, aac: aac)
        XCTAssertEqual(recording.isRegisteredAAC, aac)
        let relative = recording.relativePath
        let connection = await db.getConnection()
        let recordingSQL = try XCTUnwrap(connection)
        let query = AudioTranscriptionQueries(db: recordingSQL)
        if commitBeforeHold {
            let raw = try await query.commitRecoveryRecording(recording, awaitingManifest: true)
            XCTAssertNotNil(raw)
        }
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        if aac { _ = try await markers.setCompanionEnrollment(enabled: true) }
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
            output: AudioPrivacyOutput(), check: { try await db.requireAudioPrivacyAccess(to: $0) })
        let interval = UUID()
        _ = try await db.holdFiveMinutesOfAudio(id: interval, clickedAt: click.date, clock: click)
        _ = try await db.prepareAudioPrivacyMedia(id: interval)
        _ = try await db.confirmAudioErasure(id: interval, peer: nil)
        let earlierInterval = UUID()
        if overlapsEarlierCut {
            let earlier = AudioPrivacyInstant(boot: click.boot, nanos: click.nanos - 1_000_000_000, date: click.date.addingTimeInterval(-1))
            _ = try await db.holdFiveMinutesOfAudio(id: earlierInterval, clickedAt: earlier.date, clock: earlier)
            _ = try await db.prepareAudioPrivacyMedia(id: earlierInterval)
            _ = try await db.confirmAudioErasure(id: earlierInterval, peer: nil)
        }
        let originalManifest = try await markers.audioManifest(relativePath: relative)
        XCTAssertNil(originalManifest)
        if commitBeforeHold {
            let pending = try await db.pendingPrivacyMedia(interval, after: nil)
            let work = try XCTUnwrap(pending.first(where: { $0.original == relative }))
            do {
                try await media.reconcilePrivacyFile(work, interval: interval, click: click, database: db)
                XCTFail("The ordinary cutter must leave journal-owned WAVs to the staged erasure")
            } catch let error as MarkerAudioMediaError {
                guard case .incompleteCoverage = error else { throw error }
            }
        }

        let staged = try await writer.stagedRecoveryRecordingsForErasurePage()
        XCTAssertFalse(staged.incomplete)
        XCTAssertEqual(staged.ready, [recording])
        if commitBeforeHold {
            let lease = open(originalURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard lease >= 0 else { throw CocoaError(.fileReadUnknown) }
            defer { Darwin.close(lease) }
            XCTAssertEqual(flock(lease, LOCK_SH | LOCK_NB), 0)
            do {
                _ = try await media.reconcileStagedRecovery(recording, interval: interval, click: click, database: db)
                XCTFail("An active reader must retain the original even after publishing its successor")
            } catch is MarkerAudioMediaError {}
            XCTAssertEqual(flock(lease, LOCK_UN), 0)
            let pending = try await db.pendingPrivacyMedia(interval, after: nil)
            XCTAssertEqual(pending.first(where: { $0.original == relative })?.stage, "published")
        }
        // Losing the original without a durable retired receipt leaves the journal pending.
        try fm.removeItem(at: originalURL)
        let missing = try await writer.stagedRecoveryRecordingsForErasurePage()
        XCTAssertFalse(missing.incomplete)
        XCTAssertEqual(missing.ready, [recording])
        do {
            _ = try await media.reconcileStagedRecovery(recording, interval: interval, click: click, database: db)
            XCTFail("A missing original without a retired cut must remain pending")
        } catch is AudioPrivacyIntervalError {}
        try originalBytes.write(to: originalURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: originalURL.path)
        _ = try await db.pendingPrivacyMedia(interval, after: nil)
        try PipelineSQL.execute(recordingSQL, """
            CREATE TRIGGER interrupt_after_unlink BEFORE UPDATE OF stage ON retrace_audio_erasure_files
            WHEN NEW.stage='retired'
            BEGIN SELECT RAISE(ABORT,'fixture interruption after unlink'); END
            """)
        do {
            _ = try await media.reconcileStagedRecovery(recording, interval: interval, click: click, database: db)
            XCTFail("The fixture must interrupt the retired transaction after unlink")
        } catch {}
        XCTAssertFalse(fm.fileExists(atPath: originalURL.path))
        XCTAssertEqual(try PipelineSQL.integers(recordingSQL, "SELECT COUNT(*) FROM retrace_audio_erasure_files WHERE stage='retired'"), [0])
        XCTAssertEqual(try PipelineSQL.integers(recordingSQL, "SELECT COUNT(*) FROM retrace_staged_recovery_retirement"),
                       [overlapsEarlierCut ? 2 : 1])
        try await markers.close()
        try await db.close()

        // Reopen after the original was unlinked and its retired transaction rolled back.
        let reopenedDB = DatabaseManager(testingUnencryptedDatabasePath: databasePath)
        try await reopenedDB.initialize()
        let reopenedConnection = await reopenedDB.getConnection()
        let sqlite = try XCTUnwrap(reopenedConnection)
        try PipelineSQL.execute(sqlite, "DROP TRIGGER interrupt_after_unlink")
        let reopenedMarkers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let reopenedMedia = MarkerAudioMediaService(storageRoot: root, markers: reopenedMarkers, nativeStoreID: { store },
            output: AudioPrivacyOutput(), check: { try await reopenedDB.requireAudioPrivacyAccess(to: $0) })
        let reopenedWriter = AudioSegmentWriter(storageRoot: root)
        let afterRetirement = try await reopenedWriter.stagedRecoveryRecordingsForErasurePage()
        XCTAssertFalse(afterRetirement.incomplete)
        XCTAssertEqual(afterRetirement.ready, [recording])
        let retried = try await reopenedMedia.reconcileStagedRecovery(recording, interval: interval, click: click, database: reopenedDB)
        XCTAssertTrue(retried)
        try await reopenedWriter.finishRecoveryRecording(recording)
        let afterAcknowledgement = try await reopenedWriter.stagedRecoveryRecordingsForErasurePage()
        XCTAssertFalse(afterAcknowledgement.incomplete)
        XCTAssertTrue(afterAcknowledgement.ready.isEmpty)
        let remaining = try await reopenedDB.pendingPrivacyMedia(interval, after: nil)
        XCTAssertTrue(remaining.isEmpty)
        let erased = try await reopenedDB.erasedSourceSamples(interval).map(\.1.identity)
        XCTAssertEqual(erased.map(\.startSample), [leadingFrames])
        XCTAssertEqual(erased.map(\.sampleCount), [48_000])
        let keptFrames = overlapsEarlierCut ? leadingFrames - 16_000 : leadingFrames
        if overlapsEarlierCut {
            let earlierSamples = try await reopenedDB.erasedSourceSamples(earlierInterval).map(\.1.identity)
            XCTAssertEqual(earlierSamples.map(\.startSample), [keptFrames])
            XCTAssertEqual(earlierSamples.map(\.sampleCount), [64_000])
        }

        XCTAssertEqual(try PipelineSQL.integers(sqlite, "SELECT COUNT(*) FROM audio_captures WHERE audio_path=?", [.text(relative)]), [0])
        let replay = AudioTranscriptionQueries(db: sqlite)
        if commitBeforeHold {
            let raw = try await replay.commitRecoveryRecording(recording)
            XCTAssertNil(raw)
        } else {
            do {
                _ = try await replay.commitRecoveryRecording(recording)
                XCTFail("A recovery replay must not recreate the erased raw recording")
            } catch is AudioPrivacyIntervalError {}
        }

        let names = try fm.contentsOfDirectory(atPath: originalURL.deletingLastPathComponent().path)
        if keptFrames == 0 {
            XCTAssertTrue(names.isEmpty)
        } else {
            let name = try XCTUnwrap(names.first)
            XCTAssertEqual(names.count, 1)
            let survivorPath = (relative as NSString).deletingLastPathComponent + "/" + name
            let saved = try await reopenedMarkers.audioManifest(relativePath: survivorPath)
            let survivor = try XCTUnwrap(saved)
            XCTAssertEqual(survivor.frameCount, keptFrames)
            XCTAssertEqual(survivor.hasRecoveryPCMOrigin, !aac)
            XCTAssertNil(survivor.originalZeroCoverage)
            let companion = try await reopenedMarkers.companionBatchCandidate(manifestID: survivor.id)
            XCTAssertNil(companion)
            let bytes = try await reopenedMedia.verifiedBytes(for: survivor)
            let sourceSamples = try ExactAudioDecoder.canonical24(originalBytes, expectedFrames: recording.frameCount)
            let expected = Data(sourceSamples.prefix(Int(keptFrames) * 3))
            XCTAssertEqual(try ExactAudioDecoder.canonical24(bytes, expectedFrames: keptFrames, requireALAC: true), expected)
            XCTAssertEqual(survivor.sourceRanges.map(\.source.startSample), [0])
            XCTAssertEqual(survivor.sourceRanges.map(\.source.sampleCount), [keptFrames])
            if aac {
                let selected = try await replay.getOldestUntranscribedBatch()
                let pending = try XCTUnwrap(selected)
                XCTAssertEqual(pending.audioPath, survivorPath)
                let registered = try await WindowedExcerptAudio.readRegistered(pending, storeID: store,
                    queries: replay, markers: reopenedMarkers, media: reopenedMedia)
                XCTAssertEqual(registered.manifest, survivor)
                XCTAssertEqual(registered.bytes, bytes)
            }
        }
        try await reopenedMarkers.close()
        try await reopenedDB.close()
    }
    /// The transcript tests use the same staged WAVE and confirmed privacy-cut owner.
    static func makeRecoveryQualitySurvivor(root: URL, database: DatabaseManager, aac: Bool = false) async throws
        -> (manifest: AudioMediaManifest, bytes: Data, pcm: Data) {
        let click = AudioPrivacyInstant(boot: UUID(), nanos: 900_000_000_000,
            date: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        let leadingFrames: Int64 = 48_000
        let (recording, original, pcm, originalBytes, writer) = try await stageRecovery(
            root: root, click: click, leadingFrames: leadingFrames, aac: aac)
        if aac {
            let connection = await database.getConnection()
            let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            let erasedStart = recording.start.addingTimeInterval(Double(leadingFrames) / 16_000 + 0.25)
            _ = try await queries.insertTranscription(sessionID: nil, text: "Erasedfixturetoken",
                startTime: erasedStart, endTime: erasedStart.addingTimeInterval(0.25), source: recording.source,
                confidence: 0.99, words: [], audioPath: recording.relativePath, batchAudioPath: recording.relativePath)
            let visible = try await queries.searchTranscriptions(query: "Erasedfixturetoken")
            XCTAssertEqual(visible.count, 1)
        }
        let store = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
            output: AudioPrivacyOutput(), check: { try await database.requireAudioPrivacyAccess(to: $0) })
        let interval = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: interval, clickedAt: click.date, clock: click)
        _ = try await database.prepareAudioPrivacyMedia(id: interval)
        _ = try await database.confirmAudioErasure(id: interval, peer: nil)
        let retired = try await media.reconcileStagedRecovery(recording, interval: interval, click: click, database: database)
        XCTAssertTrue(retired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        try await writer.finishRecoveryRecording(recording)
        if aac {
            let cleanup = try await database.retireConfirmedAudioText(id: interval)
            XCTAssertTrue(cleanup.transcriptPagesClean)
            let connection = await database.getConnection()
            XCTAssertEqual(try PipelineSQL.integers(try XCTUnwrap(connection),
                "SELECT COUNT(*) FROM audio_captures WHERE text='Erasedfixturetoken'"), [0])
        }
        let directory = original.deletingLastPathComponent()
        let children = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(children.count, 1)
        let name = try XCTUnwrap(children.first)
        let path = (recording.relativePath as NSString).deletingLastPathComponent + "/" + name
        let saved = try await markers.audioManifest(relativePath: path)
        let manifest = try XCTUnwrap(saved)
        XCTAssertEqual(manifest.hasRecoveryPCMOrigin, !aac)
        XCTAssertEqual(manifest.frameCount, leadingFrames)
        let bytes = try await media.verifiedBytes(for: manifest)
        try await markers.close()
        if aac {
            let sourcePCM = try ExactAudioDecoder.canonical24(originalBytes, expectedFrames: recording.frameCount)
            XCTAssertEqual(try ExactAudioDecoder.canonical24(bytes, expectedFrames: leadingFrames, requireALAC: true),
                           Data(sourcePCM.prefix(Int(leadingFrames) * 3)))
            return (manifest, bytes, try AudioFileDecoder.decodeVerifiedALAC(bytes, expectedFrames: leadingFrames).data)
        }
        return (manifest, bytes, Data(pcm.prefix(Int(leadingFrames) * 2)))
    }

    private static func stageRecovery(root: URL, click: AudioPrivacyInstant, leadingFrames: Int64, aac: Bool = false) async throws
        -> (RecoveryRecording, URL, Data, Data, AudioSegmentWriter) {
        let fm = FileManager.default
        let start = click.date.addingTimeInterval(-300 - Double(leadingFrames) / 16_000)
        let frameCount = leadingFrames + 48_000
        let recordingID = UUID()
        let relative = "audio/2027/01/15/batch_\(Int64(start.timeIntervalSince1970 * 1000))_microphone_\(recordingID.uuidString.lowercased())_recovery.wav"
        let originalURL = root.appendingPathComponent(relative)
        try fm.createDirectory(at: originalURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let samples = (0..<frameCount).map { Int16(truncatingIfNeeded: $0 * 919) }
        let pcm = samples.withUnsafeBytes { Data($0) }
        if aac {
            let writer = AudioSegmentWriter(storageRoot: root)
            let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: frameCount, sampleRate: 16_000, approximateOrigin: start)
            let map = AudioPrivacySampleMap(boot: click.boot,
                packets: [.init(frame: 0, count: frameCount, nanos: 600_000_000_000 - UInt64(leadingFrames) * 62_500, uncertainty: 0)])
            let saved = try await writer.writeRecording(audioData: pcm, sampleRate: 16_000, channels: 1,
                timestamp: start, source: .microphone, requiresAACRegistration: true) { id, path, bytes, digest in
                RecoveryRecording(id: id, relativePath: path, bytes: bytes, start: start,
                    end: start.addingTimeInterval(Double(frameCount) / 16_000), source: .microphone, frameCount: frameCount,
                    sha256: digest, sourceRanges: [.init(source: source, batchStartSample: 0)],
                    sourceMappingIncomplete: false, privacySampleMap: map, deferForLowEnergy: false)
            }
            if AudioRecoveryPath.isRecording(saved.filePath) { throw XCTSkip("Native AAC encoder unavailable") }
            let url = root.appendingPathComponent(saved.filePath)
            return (try XCTUnwrap(saved.recovery), url, pcm, try Data(contentsOf: url), writer)
        }
        let wav = try RecordingPCM.encode(pcm)
        try wav.write(to: originalURL)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: originalURL.path)
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: frameCount, sampleRate: 16_000, approximateOrigin: start)
        let recording = RecoveryRecording(id: recordingID, relativePath: relative, bytes: Int64(wav.count), start: start,
            end: start.addingTimeInterval(Double(frameCount) / 16_000), source: .microphone, frameCount: frameCount,
            sha256: MarkerAudioMediaService.hash(wav), sourceRanges: [.init(source: source, batchStartSample: 0)],
            sourceMappingIncomplete: false, privacySampleMap: .init(boot: click.boot,
                packets: [.init(frame: 0, count: frameCount, nanos: 600_000_000_000 - UInt64(leadingFrames) * 62_500, uncertainty: 0)]),
            deferForLowEnergy: false)
        let writer = AudioSegmentWriter(storageRoot: root)
        try await writer.beginRecoveryRecordingForTesting(recording)
        return (recording, originalURL, pcm, wav, writer)
    }
    #endif

    func testPrivacySuccessorOfRecoveryWaveStaysLocalAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let relative = "audio/2027/01/15/batch_1799999697000_microphone_12345678-1234-1234-1234-123456789abc_recovery.wav"
        let originalURL = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: originalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #if DEBUG
        let db = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("fixture.sqlite").path)
        #else
        let db = DatabaseManager()
        #endif
        try await db.initialize()
        let store = try await db.activityStoreID()
        let connection = await db.getConnection()
        let query = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
            output: AudioPrivacyOutput(), check: { try await db.requireAudioPrivacyAccess(to: $0) },
            registerClock: { try await db.registerAudioPrivacyClock($0) })
        _ = try await markers.setCompanionEnrollment(enabled: true)
        let click = AudioPrivacyInstant(boot: UUID(), nanos: 900_000_000_000, date: Date(timeIntervalSince1970: 1_800_000_000))
        let start = click.date.addingTimeInterval(-303)
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 96_000, sampleRate: 16_000, approximateOrigin: start)
        let format = try XCTUnwrap(OriginalZeroPCMFormat(sampleRate: 48_000, channels: 2))
        let proof = OriginalZeroAudioCoverage(track: .microphone, samples: source, originalFormat: format)
        let bytes = try RecordingPCM.encode(Data(count: Int(source.sampleCount) * 2))
        try bytes.write(to: originalURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: originalURL.path)
        let captureClock = AudioPrivacySampleMap(boot: click.boot,
            packets: [.init(frame: 0, count: source.sampleCount, nanos: 597_000_000_000, uncertainty: 0)])
        let intent = RecoveryRecording(id: try XCTUnwrap(UUID(uuidString: "12345678-1234-1234-1234-123456789abc")),
            relativePath: relative, bytes: Int64(bytes.count), start: start, end: start + 6, source: .microphone,
            frameCount: source.sampleCount, sha256: MarkerAudioMediaService.hash(bytes),
            sourceRanges: [.init(source: source, batchStartSample: 0)], sourceMappingIncomplete: false,
            privacySampleMap: captureClock, deferForLowEnergy: false)
        let journal = RecoveryRecordingStore(root: root)
        try journal.begin(intent)
        let row = try await query.insertTranscription(sessionID: nil, text: "Local fixture", startTime: click.date - 299,
            endTime: click.date - 298, source: .microphone, confidence: nil, words: [], audioPath: relative)
        let original = try await media.register(.init(rawBatchID: row, relativePath: relative, fileURL: originalURL,
            fileSize: Int64(bytes.count), frameCount: source.sampleCount, sampleRate: 16_000, channels: 1, source: .microphone,
            startTimestamp: start, endTimestamp: start + 6, sourceRanges: [.init(source: source, batchStartSample: 0)],
            originalZeroCoverage: proof, privacySampleMap: captureClock))
        try journal.finish(intent)
        XCTAssertTrue(original.hasRecoveryPCMOrigin)
        XCTAssertNil(original.originalZeroCoverage)
        let interval = UUID()
        _ = try await db.holdFiveMinutesOfAudio(id: interval, clickedAt: click.date, clock: click)
        _ = try await db.prepareAudioPrivacyMedia(id: interval)
        _ = try await db.confirmAudioErasure(id: interval, peer: nil)
        let files = try await db.pendingPrivacyMedia(interval, after: nil)
        let file = try XCTUnwrap(files.first(where: { $0.original == relative }))
        try await media.reconcilePrivacyFile(file, interval: interval, click: click, database: db)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
        try await markers.close()

        let reopened = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let reader = MarkerAudioMediaService(storageRoot: root, markers: reopened, nativeStoreID: { store },
            output: AudioPrivacyOutput(), check: { try await db.requireAudioPrivacyAccess(to: $0) })
        let survivorPath = (relative as NSString).deletingLastPathComponent + "/" + file.newID.uuidString.lowercased() + ".m4a"
        let saved = try await reopened.audioManifest(relativePath: survivorPath)
        let survivor = try XCTUnwrap(saved)
        XCTAssertTrue(survivor.hasRecoveryPCMOrigin)
        XCTAssertNil(survivor.originalZeroCoverage)
        XCTAssertEqual(survivor.frameCount, 48_000)
        let candidate = try await reopened.companionBatchCandidate(manifestID: survivor.id)
        let blank = try await reader.inspectBlank(survivor)
        XCTAssertNil(candidate)
        XCTAssertEqual(blank.state, .noOriginalChannelProof)
        let survivorBytes = try await reader.verifiedBytes(for: survivor)
        XCTAssertEqual(try ExactAudioDecoder.canonical24(survivorBytes, expectedFrames: 48_000, requireALAC: true),
                       Data(count: 144_000))
        try await reopened.close()
        try await db.close()
    }

    func testRealAACCutAndJoinedGenerationsAcrossOverlappingFilesKeepEarlierSampleAnchor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UUID(), generation = UUID(), continuity = UUID(), boot = UUID()
        let click = AudioPrivacyInstant(boot: boot,nanos: 900_000_000_000,date: Date(timeIntervalSince1970: 1_800_000_000))
        #if DEBUG
        let nativeFile=root.appendingPathComponent("fixture.sqlite")
        let db=DatabaseManager(testingUnencryptedDatabasePath:nativeFile.path)
        #else
        let db=DatabaseManager()
        #endif
        let erasedToken="zx"+UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
        let neighbourToken="ab"+UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
        try await db.initialize()
        let pointer = await db.getConnection()
        let sqlite=try XCTUnwrap(pointer)
        let query=AudioTranscriptionQueries(db:sqlite)
        let neighbour=click.date.addingTimeInterval(-900)
        _=try await query.insertTranscription(sessionID:nil,text:neighbourToken,startTime:neighbour,
            endTime:neighbour.addingTimeInterval(1),source:.microphone,confidence:nil,words:[])
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store },
            output: AudioPrivacyOutput(), check: { try await db.requireAudioPrivacyAccess(to: $0) },
            registerClock: { try await db.registerAudioPrivacyClock($0) })
        let writer = AudioSegmentWriter(storageRoot: root)
        let start = click.date.addingTimeInterval(-303)
        var originals: [AudioMediaManifest] = []
        for (offset, frames) in [(0, 96_000), (24_000, 72_000)] {
            let samples = (0..<frames).map { Int16(8_000 * sin(Double($0 + offset) * 0.04)) }
            let bytes = samples.withUnsafeBytes { Data($0) }
            let stamp = start.addingTimeInterval(Double(offset)/16_000)
            let saved = try await writer.writeFullBatch(audioData: bytes,timestamp: stamp,source: .microphone)
            // A fully-contained sentence can reference a file that also holds an earlier word.
            let row = try await query.insertTranscription(sessionID: "fixture", text: erasedToken, startTime: click.date.addingTimeInterval(-299),
                endTime: click.date.addingTimeInterval(-298),source: .microphone,confidence: nil,words: [],audioPath: saved.filePath)
            let source = LiveAudioSampleIdentity(recordingGeneration: generation,continuityID: continuity,startSample: Int64(offset),
                sampleCount: Int64(frames),sampleRate: 16_000,approximateOrigin: start)
            let timing = AudioPrivacySampleMap(boot: boot,packets: [.init(frame: 0,count: Int64(frames),
                nanos: 597_000_000_000 + UInt64(offset)*62_500,uncertainty: 0)])
            let manifest = try await media.registerAuthoredBatch(.init(rawBatchID: row,relativePath: saved.filePath,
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
        let native=try await db.retireConfirmedAudioText(id:id)
        XCTAssertTrue(native.transcriptPagesClean)
        try PipelineSQL.execute(sqlite,"CREATE VIRTUAL TABLE temp.tokens USING fts5vocab(main,audio_captures_fts,'instance')")
        XCTAssertEqual(try PipelineSQL.integers(sqlite,"SELECT count(*) FROM temp.tokens WHERE term=?",[.text(erasedToken)]),[0])
        XCTAssertEqual(try PipelineSQL.integers(sqlite,"SELECT count(*) FROM temp.tokens WHERE term=?",[.text(neighbourToken)]),[1])
        for suffix in [erasedToken,String(erasedToken.dropFirst(2))] {
            XCTAssertEqual(try PipelineSQL.integers(sqlite,"SELECT count(*) FROM audio_captures_fts_data WHERE instr(block,CAST(? AS BLOB))>0",
                [.text(suffix)]),[0])
            XCTAssertEqual(try PipelineSQL.integers(sqlite,"SELECT count(*) FROM audio_captures_fts_idx WHERE instr(term,CAST(? AS BLOB))>0",
                [.text(suffix)]),[0])
        }
        #if DEBUG
        let wal=try FileManager.default.attributesOfItem(atPath:nativeFile.path+"-wal")
        XCTAssertEqual((wal[.size] as? NSNumber)?.int64Value,0)
        var length:Int64=0
        let pages=try XCTUnwrap(sqlite3_serialize(sqlite,"main",&length,0)); defer { sqlite3_free(pages) }
        XCTAssertGreaterThan(length,0)
        XCTAssertLessThan(length,32*1024*1024)
        let contents=Data(bytes:pages,count:Int(length))
        XCTAssertNil(contents.range(of:Data(erasedToken.utf8)))
        XCTAssertNotNil(contents.range(of:Data(neighbourToken.utf8)))
        #endif
        try await markers.close(); try await db.close()
    }
}
