import CryptoKit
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

    func testSavedPreviewThroughAutomaticReview() async throws {
        try await RecordedPassRun.forEachRecording(withPreview: true) { job in
            try await self.replay(job)
        }
    }

    func testRecordedPreviewRequiresItsOwnDigestAndOneBoundedInputPerClip() throws {
        func input(_ index: Int = 0, _ samples: Int = 60_000, _ text: String = "A saved sentence.") throws -> Data {
            let rows: [[String: Any]] = (0..<24).map { ordinal in
                ["index": ordinal == 0 ? index : ordinal, "samples": samples, "text": text]
            }
            return try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        }
        func pin(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let clean = try input()
        let rows = try RecordedPassRun.Preview.decode(clean, matching: pin(clean))
        XCTAssertEqual(rows.map(\.index), Array(0..<24))
        let changed = try input(0, 60_000, "Something else.")
        XCTAssertThrowsError(try RecordedPassRun.Preview.decode(changed, matching: pin(clean)))
        for invalid in try [input(1), input(0, 0), input(0, 80_001), input(0, 3, " "),
                            input(0, 3, "Two\nlines"), input(0, 3, String(repeating: "é", count: 2049))] {
            XCTAssertThrowsError(try RecordedPassRun.Preview.decode(invalid, matching: pin(invalid)))
        }
    }

    private func publishPreview(_ preview: RecordedPassRun.Preview, pcm: Data, rawID: Int64,
                                manifest: AudioMediaManifest, queries: AudioTranscriptionQueries) async throws {
        let proof = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: rawID, relativePath: manifest.relativePath,
            encodedSHA256: manifest.sha256, frameCount: manifest.frameCount, source: manifest.source,
            sampleRate: manifest.sampleRate, channels: 1, ranges: manifest.sourceRanges, mappingIncomplete: false))
        let ledger = WindowedRecordingExcerpts(storeID: manifest.nativeStoreID)
        let identity = proof.range.source
        // The short decoder received only the clip. The 400 ms of leading
        // padding and remainder of the AAC belong to the full readings.
        let start = 6_400
        let end = start + preview.samples
        let range = Int64(start)..<Int64(end)
        let complete = try XCTUnwrap(ledger.submit(identity: identity, samples: range,
            pcm: pcm.subdata(in: (start * 2)..<(end * 2)), source: manifest.source,
            lane: NativeMutationFence(), output: nil))
        complete(.init(source: identity, startSample: range.lowerBound, endSample: range.upperBound,
                       text: preview.text, tokens: [], isFinal: false))
        let excerpt = try XCTUnwrap(ledger.take(for: proof, originalPCM: pcm))
        let pending = try await queries.getOldestUntranscribedBatch()
        guard let pending, pending.id == rawID, excerpt.sourceWindows == [range],
              try await queries.publishWindowedExcerpt(excerpt, for: pending, registeredMedia: manifest,
                                                       mediaIsCurrent: { true }) else { throw IntegrityError.source }
    }

    func testPairedRecordingRequiresIdenticalSamplesAndPreservesOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paired-audio-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = AudioSegmentWriter(storageRoot: root)
        let file = root.appendingPathComponent("public-0.m4a")
        func encode(_ value: Int16, seconds: TimeInterval) async throws -> Data {
            let pcm = [Int16](repeating: value, count: 240_000).withUnsafeBytes { Data($0) }
            let result = try await writer.writeFullBatch(audioData: pcm,
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + seconds), source: .microphone)
            return try Data(contentsOf: root.appendingPathComponent(result.filePath))
        }
        let first = try await encode(0, seconds: 0)
        let same = try await encode(0, seconds: 20)
        let changed = try await encode(8_000, seconds: 40)
        XCTAssertThrowsError(try RecordedPassRun.pairedAudio(first, file: file, mode: "reuse"))
        XCTAssertEqual(try RecordedPassRun.pairedAudio(first, file: file, mode: "freeze"), first)
        XCTAssertThrowsError(try RecordedPassRun.pairedAudio(changed, file: file, mode: "freeze"))
        XCTAssertThrowsError(try RecordedPassRun.pairedAudio(changed, file: file, mode: "reuse"))
        XCTAssertEqual(try RecordedPassRun.pairedAudio(same, file: file, mode: "reuse"), first)
        XCTAssertEqual(try Data(contentsOf: file), first)
    }

    private func replay(_ job: RecordedPassRun) async throws {
        // The live excerpt ledger compares the source clock with Date() and
        // expires old windows. Replay an immediately completed recording,
        // preserving the original fixed fixture for archived full reads.
        let start = Date(timeIntervalSince1970: job.preview == nil
            ? 1_800_000_000 : Date().timeIntervalSince1970.rounded(.down) - 15)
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
        let lineage = ConversationAudioLineage()
        let queries = AudioTranscriptionQueries(db: db, conversationLineage: lineage)
        let writer = AudioSegmentWriter(storageRoot: job.root)
        let encoded = try await writer.writeFullBatch(audioData: job.pcm, timestamp: start, source: .microphone)
        let path = encoded.filePath
        let file = job.root.appendingPathComponent(path)
        let fresh = try Data(contentsOf: file)
        let bytes = try job.pairedAudio(fresh)
        if fresh != bytes {
            // The file is in this test's new temporary root. Install the
            // matched container before any DB, digest or playback reference.
            try bytes.write(to: file, options: .atomic)
        }
        let end = start.addingTimeInterval(15)
        let rawID = try await queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
            audioPath: path, audioSize: Int64(bytes.count))
        let storeID = try RecallSQL.nativeStore(db)
        let markers = TimelineMarkerService(storageRoot: job.root, nativeStoreID: { storeID })
        let media = MarkerAudioMediaService(storageRoot: job.root, markers: markers, nativeStoreID: { storeID })
        let receipt = PersistedAudioBatchReceipt(rawBatchID: rawID, relativePath: path, fileURL: file,
            fileSize: Int64(bytes.count), frameCount: frameCount, sampleRate: 16_000, channels: 1, source: .microphone,
            startTimestamp: start, endTimestamp: end, sourceRanges: [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                    sampleCount: frameCount, sampleRate: 16_000, approximateOrigin: start), batchStartSample: 0)
            ])

        do {
            let manifest = try await media.register(receipt)
            let privacy = AudioPrivacyOutput()
            let reader = AudioRefinementMediaReader(agreement: privacy.readingAgreement,
                privacyPermit: { try privacy.permit() }) { candidate, source in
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
            if let preview = job.preview {
                lineage.register(manifest, rawID: rawID)
                try await publishPreview(preview, pcm: job.pcm, rawID: rawID, manifest: manifest, queries: queries)
                let snapshot = try await savedRows(after: 1)
                guard snapshot.rows.count == 1, snapshot.rows.first?.id == rawID,
                      try await snapshot.record(0, for: job, attempts: 0, kept: 0, refined: 0, skipped: 0,
                                                failed: 0, deferred: 0) else { throw IntegrityError.unexpectedPage }
                await first.setWindowedQualityReader(.init(agreement: privacy.readingAgreement,
                    privacyPermit: { try privacy.permit() }) { batch in
                    try await WindowedExcerptAudio.readQuality(batch, storeID: storeID, queries: queries,
                                                               markers: markers, media: media)
                })
                await first.setStandaloneExcerptReviewAvailability { _ in .ready }
            }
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
