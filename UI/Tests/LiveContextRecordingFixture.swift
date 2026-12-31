import Database
import Foundation
import Shared
import Storage
import XCTest
@testable import App
@testable import Processing

struct LiveContextRecordingFixture {
    let writer: AudioSegmentWriter
    let privacy = AudioPrivacyOutput()
    private let boot = UUID()
    private let database: DatabaseManager
    private let queries: AudioTranscriptionQueries
    private let storeID: UUID

    init(root: URL, database: DatabaseManager, queries: AudioTranscriptionQueries, storeID: UUID) {
        writer = AudioSegmentWriter(storageRoot: root)
        self.database = database
        self.queries = queries
        self.storeID = storeID
    }

    func media(for markers: TimelineMarkerService) -> MarkerAudioMediaService {
        MarkerAudioMediaService(storageRoot: writer.storageRoot, markers: markers, nativeStoreID: { [storeID] in storeID },
            output: privacy, check: { [database] in try await database.requireAudioPrivacyAccess(to: $0) },
            registerClock: { [database] in try await database.registerAudioPrivacyClock($0) })
    }

    func save(_ pcm: Data, identity: LiveAudioSampleIdentity, media: MarkerAudioMediaService) async throws
        -> (batch: UntranscribedBatch, manifest: AudioMediaManifest) {
        let rate = identity.sampleRate
        let frames = identity.sampleCount
        let start = identity.approximateOrigin.addingTimeInterval(Double(identity.startSample) / Double(rate))
        let end = start.addingTimeInterval(Double(frames) / Double(rate))
        let ranges = [AudioBatchSourceRange(source: identity, batchStartSample: 0)]
        XCTAssertEqual(pcm.count, Int(frames) * MemoryLayout<Int16>.size)
        // The overlapping recordings share one authored continuous sample clock.
        let clock = AudioPrivacySampleMap(boot: boot, packets: [
            .init(frame: 0, count: frames, nanos: 600_000_000_000 + UInt64(identity.startSample) * 62_500, uncertainty: 0)
        ])
        let saved = try await writer.writeRecording(audioData: pcm, sampleRate: rate, channels: 1,
                                                     timestamp: start, source: .microphone) { id, path, bytes, digest in
            RecoveryRecording(id: id, relativePath: path, bytes: bytes, start: start, end: end,
                source: .microphone, frameCount: frames, sha256: digest, sourceRanges: ranges,
                sourceMappingIncomplete: false, privacySampleMap: clock, deferForLowEnergy: false)
        }
        let rawID: Int64
        if let recovery = saved.recovery {
            let committed = try await queries.commitRecoveryRecording(recovery, awaitingManifest: true)
            rawID = try XCTUnwrap(committed)
            let pending = try await queries.selectPendingAudio(.reservedFirstPass(id: rawID, excluding: []))
            XCTAssertNil(pending, "Recovery audio is held until its media registration is acknowledged")
        } else {
            rawID = try await queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
                                                      audioPath: saved.filePath, audioSize: saved.fileSize)
        }
        let file = writer.storageRoot.appendingPathComponent(saved.filePath)
        let manifest = try await media.register(.init(rawBatchID: rawID, relativePath: saved.filePath, fileURL: file,
            fileSize: saved.fileSize, frameCount: frames, sampleRate: rate, channels: 1, source: .microphone,
            startTimestamp: start, endTimestamp: end, sourceRanges: ranges, privacySampleMap: clock))
        XCTAssertEqual(manifest.privacySampleMap, clock)
        XCTAssertEqual(manifest.hasRecoveryPCMOrigin, saved.recovery != nil)
        if let recovery = saved.recovery {
            try await queries.acknowledgeRecoveryManifest(recovery, rawID: rawID)
            try await writer.finishRecoveryRecording(recovery)
            let staged = try await writer.hasStagedRecoveryRecording(relativePath: saved.filePath)
            XCTAssertFalse(staged)
        }
        let pending = try await queries.selectPendingAudio(.reservedFirstPass(id: rawID, excluding: []))
        let batch = try XCTUnwrap(pending)
        XCTAssertEqual(batch.requiresVerifiedRecoveryPCM, saved.recovery != nil)
        return (batch, manifest)
    }

    func verifiedRecoveryMedia(for batch: UntranscribedBatch, markers: TimelineMarkerService,
                               media: MarkerAudioMediaService) async throws -> UntranscribedBatch.VerifiedMedia {
        XCTAssertTrue(batch.requiresVerifiedRecoveryPCM)
        let reader = WindowedExcerptQualityReader(privacyPermit: { [privacy] in try privacy.permit() }) { [storeID, queries] row in
            try await WindowedExcerptAudio.readRegistered(row, storeID: storeID, queries: queries,
                                                           markers: markers, media: media)
        }
        return try await reader.decode(batch, at: writer.storageRoot.appendingPathComponent(batch.audioPath)).media
    }
}
