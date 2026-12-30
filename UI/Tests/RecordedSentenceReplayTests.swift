import Foundation
import SQLCipher
import Shared
import Storage
import XCTest
@testable import App
@testable import Database
@testable import Processing

final class RecordedSentenceReplayTests: XCTestCase {
    private enum IntegrityError: Error {
        case source, audio, missingCompletion, unexpectedPage
    }

    private struct Reading {
        let rows: [AudioTranscription]
        let bytes: Data
        let interval: DateInterval

        func record(_ stage: Int, for job: RecordedPassRun, attempts: Int, kept: Int, refined: Int,
                    skipped: Int, failed: Int, deferred: Int) async throws -> Bool {
            let witness = try await RecordedConversationProjection.verify(rows, within: interval, stage: stage)
            return try await job.record(witness, aac: bytes, attempts: attempts, kept: kept,
                                        refined: refined, skipped: skipped, failed: failed, deferred: deferred)
        }
    }

    func testOrdinarySavedSentenceThroughAutomaticReview() async throws {
        try await RecordedPassRun.forEachRecording { job in
            try await self.replay(job)
        }
    }

    private func replay(_ job: RecordedPassRun) async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let frameCount: Int64 = 240_000
        XCTAssertEqual(job.pcm.count, Int(frameCount) * 2)
        var connection: OpaquePointer?
        let opened = sqlite3_open_v2(":memory:", &connection,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        defer {
            if let connection { XCTAssertEqual(sqlite3_close_v2(connection), SQLITE_OK) }
        }
        XCTAssertEqual(opened, SQLITE_OK)
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA foreign_keys=ON", nil, nil, nil), SQLITE_OK)
        try await MigrationRunner(db: db).runMigrations()
        let queries = AudioTranscriptionQueries(db: db)
        let writer = AudioSegmentWriter(storageRoot: job.root)
        let encoded = try await writer.writeFullBatch(audioData: job.pcm, timestamp: start, source: .microphone)
        let path = encoded.filePath
        let file = job.root.appendingPathComponent(path)
        let bytes = try Data(contentsOf: file)
        let end = start.addingTimeInterval(15)
        let rawID = try await queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
            audioPath: path, audioSize: encoded.fileSize)
        let storeID = UUID()
        let markers = TimelineMarkerService(storageRoot: job.root, nativeStoreID: { storeID })
        let media = MarkerAudioMediaService(storageRoot: job.root, markers: markers, nativeStoreID: { storeID })
        let receipt = PersistedAudioBatchReceipt(rawBatchID: rawID, relativePath: path, fileURL: file,
            fileSize: encoded.fileSize, frameCount: frameCount, sampleRate: 16_000, channels: 1, source: .microphone,
            startTimestamp: start, endTimestamp: end, sourceRanges: [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                    sampleCount: frameCount, sampleRate: 16_000, approximateOrigin: start), batchStartSample: 0)
            ])

        do {
            let manifest = try await media.register(receipt)
            let reader = AudioRefinementMediaReader { candidate, source in
                guard candidate == path, source == manifest.source,
                      let registered = try await markers.audioManifest(relativePath: candidate, recordMetrics: false),
                      registered == manifest else { throw AudioRefinementMediaError.changed }
                return (registered, try await media.verifiedBytes(for: registered, recordMetrics: false))
            }

            if let earlier = job.earlier {
                let priorStart = start.addingTimeInterval(-8)
                let priorName = "audio/batch_\(Schema.dateToTimestamp(priorStart))_microphone_context.m4a"
                // Only the independently supplied text is available for this earlier recording.
                _ = try await queries.insertTranscription(sessionID: nil, text: earlier,
                    startTime: priorStart, endTime: priorStart.addingTimeInterval(1), source: .microphone,
                    confidence: nil, words: [], audioPath: priorName, batchAudioPath: priorName)
            }

            func savedRows(after stage: Int) async throws -> Reading {
                let interval = DateInterval(start: start, end: end.addingTimeInterval(1))
                let page = try await queries.getContextPage(from: interval.start, to: interval.end, limit: 256)
                guard page.nextCursor == nil, !page.scanIncomplete else { throw IntegrityError.unexpectedPage }
                for row in page.entries {
                    guard row.audioPath == path, row.source == receipt.source,
                          (1...stage).contains(row.transcriptionPass),
                          row.batchAudioPath == path || (row.batchAudioPath == nil && row.id == rawID)
                    else { throw IntegrityError.source }
                }
                let registeredBytes = try await media.verifiedBytes(for: manifest, recordMetrics: false)
                guard registeredBytes == bytes else { throw IntegrityError.audio }
                return Reading(rows: page.entries, bytes: registeredBytes, interval: interval)
            }

            let released = expectation(description: "The saved first-pass turn released its permit")
            let firstGovernor = SingleSavedSentencePermit(released: released)
            let first = AudioProcessingManager(transcriptionService: job.service(1), transcriptionQueries: queries,
                audioWriter: writer, governor: firstGovernor)
            let input = AsyncStream<CapturedAudio>.makeStream()
            let worker = Task { await first.startProcessing(audioStream: input.stream) }
            await fulfillment(of: [released], timeout: 180)
            input.continuation.finish()
            await worker.value

            let firstRows = try await savedRows(after: 1)
            let raw = try await queries.getRetainedFirstPassEntry(id: rawID)
            let ready = firstRows.rows.contains { $0.batchAudioPath != nil }
            let attempts = await firstGovernor.completedTurns
            let failed = attempts != 1 || (!ready && raw == nil) ||
                raw?.transcriptStatus == "pending" || raw?.transcriptStatus == AudioTranscriptStatus.decodeFailed.rawValue
            let unready = raw?.transcriptStatus == "needs_repair"
            if try await firstRows.record(1, for: job, attempts: attempts, kept: ready ? 1 : 0,
                refined: 0, skipped: !ready && !unready && !failed ? 1 : 0, failed: failed ? 1 : 0,
                deferred: unready ? 1 : 0) {
                guard !failed && !unready else { throw IntegrityError.missingCompletion }
                try await review(job, queries: queries, writer: writer, reader: reader, since: start,
                                 savedRows: savedRows)
            }
        } catch {
            try await markers.close()
            throw error
        }
        try await markers.close()
    }

    private func review(_ job: RecordedPassRun, queries: AudioTranscriptionQueries, writer: AudioSegmentWriter,
                        reader: AudioRefinementMediaReader, since: Date,
                        savedRows: (Int) async throws -> Reading) async throws {
        let secondGovernor = BackgroundProcessingGovernor(observeSystem: false)
        let thirdGovernor = BackgroundProcessingGovernor(observeSystem: false)
        await secondGovernor.updateEnvironment(.init(idleSeconds: 12))
        await thirdGovernor.updateEnvironment(.init(idleSeconds: 12))
        do {
            let quality = AudioRefinementManager(
                transcriptionService: BackgroundTranscriptionService(service: job.service(2), governor: secondGovernor),
                transcriptionQueries: queries, audioWriter: writer, storageRoot: job.root, mediaReader: reader)
            let second = try await BackgroundProcessingContext.run(governor: secondGovernor, kind: .localAudioRefinement) {
                await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since, freshOnly: true)
            }
            let secondRows = try await savedRows(2)
            if try await secondRows.record(2, for: job, attempts: second.attemptedCount,
                kept: second.keptCount, refined: second.refinedCount, skipped: second.skippedCount,
                failed: second.failedCount, deferred: second.deferredCount) {
                guard second.failedCount == 0, second.deferredCount == 0 else { throw IntegrityError.missingCompletion }
                let context = AudioContextualRefinementManager(
                    transcriptionService: BackgroundTranscriptionService(service: job.service(3), governor: thirdGovernor),
                    transcriptionQueries: queries, audioWriter: writer, storageRoot: job.root, mediaReader: reader,
                    power: { (true, false) })
                let third = try await BackgroundProcessingContext.run(governor: thirdGovernor, kind: .localAudioRefinement) {
                    await context.processAllPendingRefinements(runMode: .automatic, maxBatches: 1, recentSince: since,
                                                              freshOnly: true)
                }
                let thirdRows = try await savedRows(3)
                if try await thirdRows.record(3, for: job, attempts: third.attemptedCount,
                    kept: third.keptCount, refined: third.refinedCount, skipped: third.skippedCount,
                    failed: third.failedCount, deferred: third.deferredCount) {
                    guard third.failedCount == 0, third.deferredCount == 0 else { throw IntegrityError.missingCompletion }
                }
            }
        } catch {
            await secondGovernor.close()
            await thirdGovernor.close()
            throw error
        }
        await secondGovernor.close()
        await thirdGovernor.close()
    }
}

private actor SingleSavedSentencePermit: BackgroundProcessingProtocol {
    let released: XCTestExpectation
    private var issued: BackgroundProcessingPermit?
    private(set) var completedTurns = 0

    init(released: XCTestExpectation) { self.released = released }

    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        while issued != nil { try await Task.sleep(for: .milliseconds(10)) }
        try Task.checkCancellation()
        XCTAssertTrue(kind.isFirstPass)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        issued = permit
        return permit
    }

    func release(_ permit: BackgroundProcessingPermit) {
        XCTAssertEqual(issued?.id, permit.id)
        completedTurns += 1
        released.fulfill()
    }
}
