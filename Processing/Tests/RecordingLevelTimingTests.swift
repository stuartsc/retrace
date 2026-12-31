import Foundation
import XCTest
@testable import Database
import Shared
import SQLCipher
import Storage
@testable import Processing

final class RecordingLevelTimingTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var root: URL!
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var writer: AudioSegmentWriter!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("recorded-timing-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        try await database.initialize()
        let connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        writer = AudioSegmentWriter(storageRoot: root)
    }

    override func tearDown() async throws {
        try await database?.close()
        if let root { try FileManager.default.removeItem(at: root) }
    }

    func testPartialUnplacedOrOutOfBoundsWordsKeepWholeRecordingWithoutCertainty() throws {
        let word = TranscriptionWord(word: "Hold", start: 0.001, end: 0.005, confidence: 0.9)
        let cases: [(String, [TranscriptionWord], TranscriptionWordTimingCoverage)] = [
            ("Hold hold the invoice.", [word], .partial),
            ("Hold hold the invoice.", [], .unavailable),
            ("Hold hold the invoice.", [word], .complete),
            ("Hold", [.init(word: "Hold", start: 0, end: 18)], .complete),
            ("disapprove", [.init(word: "dis", start: 0, end: 0.002),
                            .init(word: "approve", start: 0.002, end: 0.005)], .complete),
            ("Hold hold", [word, .init(word: "hold", start: 0.001, end: 0.005)], .complete)
        ]
        for (text, words, coverage) in cases {
            let rows = SentenceSegmenter.segment(words: words, fullText: text, fallbackDuration: 0.007,
                                                 wordTimingCoverage: coverage)
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.text, text)
            XCTAssertEqual(row.startTime, 0)
            XCTAssertEqual(row.endTime, 0.007)
            XCTAssertTrue(row.words.isEmpty)
            XCTAssertNil(row.confidence)
        }
        for duration in [Double.nan, 0] {
            XCTAssertTrue(SentenceSegmenter.segment(words: [], fullText: "Unplaced text", fallbackDuration: duration).isEmpty)
        }
    }

    func testCompleteWordsRetainRealRepeatAndOnlyMeasuredConfidences() throws {
        let words: [TranscriptionWord] = [
            .init(word: "Repeat", start: 0.2, end: 0.4),
            .init(word: "repeat", start: 0.4, end: 0.6),
            .init(word: "these", start: 0.7, end: 0.85),
            .init(word: "words.", start: 0.9, end: 1.1),
            .init(word: "Again.", start: 1.3, end: 1.5, confidence: 0.75)
        ]
        let rows = SentenceSegmenter.segment(words: words, fullText: "Repeat repeat these words. Again.", fallbackDuration: 2)
        XCTAssertEqual(rows.map(\.text), ["Repeat repeat these words.", "Again."])
        XCTAssertEqual(rows.map(\.startTime), [0.2, 1.3])
        XCTAssertEqual(rows.map(\.endTime), [1.1, 1.5])
        XCTAssertEqual(rows.first?.words.count, 4)
        XCTAssertNil(rows[0].confidence)
        XCTAssertEqual(rows[1].confidence, 0.75)
        let mixed = SentenceSegmenter.segment(words: [words[0], words[4]], fullText: "Repeat Again.", fallbackDuration: 2)
        XCTAssertEqual(mixed.first?.confidence, 0.75)
    }

    func testFreshSearchUsesOnlyRecordedDurationAndPreservesPartialNativeEvidenceForCallback() async throws {
        let model = RecordingLevelFixtureModel(onlyFirstWord: true)
        let observations = RecordingLevelObservations()
        let manager = AudioProcessingManager(transcriptionService: model, transcriptionQueries: queries, audioWriter: writer,
            config: .init(transcriptionCallback: { _, result in await observations.capture(result) }))
        let input = Self.signal()
        await manager.startProcessing(audioStream: AsyncStream { continuation in
            continuation.yield(.init(timestamp: start, audioData: input, duration: Double(input.count) / 32_000, source: .system))
            continuation.finish()
        })
        let hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.count, 1)
        let hit = try XCTUnwrap(hits.first)
        let path = try XCTUnwrap(hit.audioPath)
        try assertRow(hit, pass: 1, path: path, duration: Double(input.count) / 32_000)
        let native = await observations.result
        XCTAssertEqual(native?.wordTimingCoverage, .partial)
        XCTAssertEqual(native?.words.map(\.word), ["Repeat"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
    }

    func testExplicitBackfillAndBothRefinementsRetainWholeTextOriginalTrackAndExactAAC() async throws {
        let model = RecordingLevelFixtureModel()
        let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: start, source: .system)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(saved.filePath))
        _ = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(41), source: .system,
                                             audioPath: saved.filePath, audioSize: saved.fileSize)
        for pass in [1, 3] {
            _ = try await seed(path: "audio/batch_1799999998000_system_prompt.m4a", source: .system, pass: pass,
                               date: start.addingTimeInterval(-2), text: "Earlier invoice context.")
        }
        let backfill = AudioBackfillManager(transcriptionService: model, transcriptionQueries: queries,
                                            audioWriter: writer, storageRoot: root)
        let raw = await backfill.processAllPendingBatches(maxBatches: 1)
        XCTAssertEqual(raw.processedCount, 1)
        var hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.count, 1)
        try assertRow(try XCTUnwrap(hits.first), pass: 1, path: saved.filePath, duration: decoded.duration)

        let refinement = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                                                audioWriter: writer, storageRoot: root)
        let second = await refinement.processAllPendingRefinements(maxBatches: 1)
        XCTAssertEqual(second.refinedCount, 1)
        hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.count, 1)
        try assertRow(try XCTUnwrap(hits.first), pass: 2, path: saved.filePath, duration: decoded.duration)

        let contextual = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                                                          audioWriter: writer, storageRoot: root)
        let third = await contextual.processAllPendingRefinements(runMode: .manual, maxBatches: 1)
        XCTAssertEqual(third.refinedCount, 1)
        hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.count, 1)
        try assertRow(try XCTUnwrap(hits.first), pass: 3, path: saved.filePath, duration: decoded.duration)
        let calls = await model.calls
        XCTAssertTrue(calls.contains { $0.prompt?.contains("Earlier invoice context.") == true })
        XCTAssertTrue(calls.allSatisfy { $0.bytes == decoded.data.count }, "Neighbouring audio never extends this recording")
    }

    func testAmbiguousOriginalsDoNotStarveRepairAndMislabelledLaterPassDoesNotChangeOrigin() async throws {
        for index in 1...8 {
            let path = "audio/batch_1000_system_conflict\(index).m4a"
            let early = start.addingTimeInterval(Double(-2 * index))
            _ = try await seed(path: path, source: .system, pass: 1, date: early)
            _ = try await seed(path: path, source: .microphone, pass: 1, date: early)
            if index.isMultiple(of: 2) { _ = try await seed(path: path, source: .microphone, pass: 2, date: early) }
        }
        let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: start, source: .system)
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        let passTwo = try await queries.getDistinctBatchPathsForRefinement(limit: 1)
        XCTAssertEqual(passTwo, [saved.filePath])
        _ = try await seed(path: saved.filePath, source: .microphone, pass: 2, date: start)
        let passThree = try await queries.getDistinctBatchPathsForContextualRefinement(limit: 1)
        XCTAssertEqual(passThree, [saved.filePath])
        let source = try await queries.recordingForRefinement(batchAudioPath: saved.filePath, inputPass: 2)
        XCTAssertEqual(source?.source, .system)
        let missing = try await queries.recordingForRefinement(batchAudioPath: "missing", inputPass: 1)
        XCTAssertNil(missing)

        // A real contextual retry requires separate, unambiguous evidence.
        _ = try await seed(path: "audio/batch_1799999980000_system_near.m4a", source: .system, pass: 1,
                           date: start.addingTimeInterval(-20), text: "Earlier calendar context.")
        let model = RecordingLevelFixtureModel()
        let contextual = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                                                          audioWriter: writer, storageRoot: root)
        let completed = await contextual.processAllPendingRefinements(runMode: .manual, maxBatches: 1)
        let usedContext = await model.calls
        XCTAssertEqual(usedContext.first?.prompt, "Earlier calendar context.")
        XCTAssertEqual(completed.refinedCount, 1)
        let hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.source, .system)
    }

    func testLocalPassTwoUsesNewestRecentRecordingAndOneVerifiedDecode() async throws {
        let signal = Self.signal()
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let older = try await writer.writeFullBatch(audioData: signal, timestamp: start.addingTimeInterval(-15), source: .system)
        _ = try await seed(path: older.filePath, source: .system, pass: 1, date: start.addingTimeInterval(-15))
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        let model = RecordingLevelFixtureModel()
        let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries, audioWriter: writer,
            storageRoot: root, mediaReader: try refinementMedia(path: saved.filePath, frames: signal.count / 2))
        await manager.setPass1ActiveCheck { true }

        let result = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: start.addingTimeInterval(-30))
        let hits = try await queries.searchTranscriptions(query: "invoices")
        let calls = await model.calls
        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.refinedCount, 1)
        XCTAssertEqual(calls.count, 1)
        XCTAssertNil(calls.first?.prompt)
        try assertRow(try XCTUnwrap(hits.first), pass: 2, path: saved.filePath, duration: Double(signal.count) / 32_000)
    }

    func testFreshQualityReachesEligibleRecordingAcrossThreePagesInOneTurn() async throws {
        let signal = Self.signal()
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        try await seedScreenedRecentRecordings(count: 260)
        let model = RecordingLevelFixtureModel()
        let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries, audioWriter: writer,
            storageRoot: root, mediaReader: try refinementMedia(path: saved.filePath, frames: signal.count / 2))

        let result = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: start.addingTimeInterval(-30),
                                                               freshOnly: true)
        let calls = await model.calls
        let hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.refinedCount, 1)
        XCTAssertEqual(calls.map(\.bytes), [signal.count])
        XCTAssertEqual(hits.count, 1)
        try assertRow(try XCTUnwrap(hits.first), pass: 2, path: saved.filePath, duration: Double(signal.count) / 32_000)
    }

    func testFreshQualityResumesDenseRecentPagesAndStillTakesNewSpeechImmediately() async throws {
        let signal = Self.signal()
        let deep = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let newDate = start.addingTimeInterval(500)
        let newest = try await writer.writeFullBatch(audioData: signal, timestamp: newDate, source: .system)
        _ = try await seed(path: deep.filePath, source: .system, pass: 1, date: start)
        try await seedScreenedRecentRecordings(count: 440)
        let model = RecordingLevelFixtureModel()
        let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries, audioWriter: writer,
            storageRoot: root, mediaReader: try refinementMedia(paths: [deep.filePath, newest.filePath], frames: signal.count / 2))
        let since = start.addingTimeInterval(-30)

        let firstTurn = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: since, freshOnly: true)
        XCTAssertEqual(firstTurn.attemptedCount, 0)
        XCTAssertEqual(firstTurn.deferredCount, 0)
        let initialCalls = await model.calls
        XCTAssertTrue(initialCalls.isEmpty)
        _ = try await seed(path: newest.filePath, source: .system, pass: 1, date: newDate)
        let head = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: since, freshOnly: true)
        XCTAssertEqual(head.refinedCount, 1)
        let headHits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(headHits.map(\.batchAudioPath), [newest.filePath])

        let resumed = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: since, freshOnly: true)
        XCTAssertEqual(resumed.refinedCount, 1)
        let finished = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: since, freshOnly: true)
        XCTAssertEqual(finished.attemptedCount, 0)
        let hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(Set(hits.compactMap(\.batchAudioPath)), Set([deep.filePath, newest.filePath]))
        XCTAssertEqual(hits.map(\.transcriptionPass), [2, 2])
        let calls = await model.calls
        XCTAssertEqual(calls.count, 2)
    }

    func testFreshQualityResumesSavedPageAfterHeadTimeoutThenChecksNewestAgain() async throws {
        let db = try XCTUnwrap(queries)
        let deep = try await seedFreshQuality(offset: 0)
        try await seedScreenedRecentRecordings(count: 440)
        var boundaries = [AutomaticRefinementProgression.Candidate]()
        for _ in 0..<3 {
            let page = try await db.automaticRefinementSelection(inputPass: 1, scope: .newestSince(start),
                cursor: boundaries.last, excluding: [])
            guard case .scanIncomplete(let boundary) = page else {
                return XCTFail("Expected a SQLite continuation after a screened page")
            }
            boundaries.append(boundary)
        }
        let reader = ScriptedRecordingLevelReviewReader(queries: db, steps:
            boundaries.map { .result(.scanIncomplete(before: $0)) } + [.budgetExceeded, .readSQLite, .readSQLite])
        var progress = AutomaticRefinementProgression()

        let first = try await selectFreshQuality(&progress, reader: { reader })
        XCTAssertNil(first)
        let firstReads = await reader.reads
        XCTAssertEqual(firstReads.map(\.cursor), [nil, boundaries[0], boundaries[1]])
        let deadline = try XCTUnwrap(firstReads.first?.deadline)
        XCTAssertEqual(firstReads.compactMap(\.deadline), [deadline, deadline, deadline])

        do {
            _ = try await selectFreshQuality(&progress, reader: { reader })
            XCTFail("Expected the fresh head read to run out of time")
        } catch AudioContextReadError.budgetExceeded {}
        let timeoutReads = await reader.reads
        XCTAssertEqual(timeoutReads.map(\.cursor), [nil, boundaries[0], boundaries[1], nil])

        let newest = try await seedFreshQuality(offset: 500)
        let resumed = try await selectFreshQuality(&progress, reader: { reader })
        XCTAssertEqual(resumed?.path, deep)
        let head = try await selectFreshQuality(&progress, reader: { reader })
        XCTAssertEqual(head?.path, newest)
        let recoveredReads = await reader.reads
        XCTAssertEqual(recoveredReads.map(\.cursor), [nil, boundaries[0], boundaries[1], nil, boundaries[2], nil])
    }

    func testSlowScreenedHeadGivesItsContinuationOneFullBudgetThenChecksNewest() async throws {
        let db = try XCTUnwrap(queries)
        let deep = try await seedFreshQuality(offset: 0)
        try await seedScreenedRecentRecordings(count: 130)
        let reader = ScriptedRecordingLevelReviewReader(queries: db,
            steps: [.readSQLite, .budgetExceeded, .readSQLite, .readSQLite])
        var progress = AutomaticRefinementProgression()
        do {
            _ = try await selectFreshQuality(&progress, reader: { reader })
            XCTFail("Expected the continuation to exceed the shared head deadline")
        } catch AudioContextReadError.budgetExceeded {}
        let newest = try await seedFreshQuality(offset: 500)
        let resumed = try await selectFreshQuality(&progress, reader: { reader })
        let head = try await selectFreshQuality(&progress, reader: { reader })
        XCTAssertEqual(resumed?.path, deep)
        XCTAssertEqual(head?.path, newest)
        let reads = await reader.reads
        let boundary = try XCTUnwrap(reads.dropFirst().first?.cursor)
        XCTAssertEqual(reads.map(\.cursor), [nil, boundary, boundary, nil])
    }

    func testExplicitReviewStopsAfterProvingTheScreenedContinuationIsEmpty() async throws {
        let db = try XCTUnwrap(queries)
        try await seedScreenedRecentRecordings(count: 130)
        let reader = ScriptedRecordingLevelReviewReader(queries: db, steps: [.readSQLite, .readSQLite])
        var progress = AutomaticRefinementProgression()
        let result = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await selectFreshQuality(&progress, reader: { reader })
        }
        XCTAssertNil(result)
        let reads = await reader.reads
        XCTAssertEqual(reads.count, 2)
        XCTAssertNil(reads.first?.cursor)
        XCTAssertNotNil(reads.last?.cursor)
    }

    func testFreshQualityCancellationAfterScreenedPageStopsBeforeContinuation() async throws {
        let db = try XCTUnwrap(queries)
        _ = try await seedFreshQuality(offset: 0)
        try await seedScreenedRecentRecordings(count: 130)
        let page = try await db.automaticRefinementSelection(inputPass: 1, scope: .newestSince(start),
            cursor: nil, excluding: [])
        guard case .scanIncomplete = page else { return XCTFail("Expected a screened SQLite page") }
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let reader = ScriptedRecordingLevelReviewReader(queries: db, steps: [.cancel(permit.cancellation, returning: page),
                                                                              .readSQLite])
        var progress = AutomaticRefinementProgression()

        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(permit) {
                try await selectFreshQuality(&progress, reader: { reader })
            }
            XCTFail("Expected cancellation during the screened read")
        } catch is CancellationError {}
        let cancelledReads = await reader.reads
        XCTAssertEqual(cancelledReads.map(\.cursor), [nil])

        let newest = try await seedFreshQuality(offset: 500)
        let head = try await selectFreshQuality(&progress, reader: { reader })
        XCTAssertEqual(head?.path, newest)
        let recoveredReads = await reader.reads
        XCTAssertEqual(recoveredReads.map(\.cursor), [nil, nil])
    }

    private func seedScreenedRecentRecordings(count: Int) async throws {
        for second in 1...count {
            _ = try await seed(path: "audio/screened-\(second).m4a", source: .system, pass: 3,
                               date: start.addingTimeInterval(Double(second)))
        }
    }

    func testFreshQualityDeferralSharesCooldownWithHistoricalQuality() async throws {
        let path = "audio/batch_1800000000000_system_missing.m4a"
        _ = try await seed(path: path, source: .system, pass: 1, date: start)
        let manager = AudioRefinementManager(transcriptionService: RecordingLevelFixtureModel(),
            transcriptionQueries: queries, audioWriter: writer, storageRoot: root)

        let fresh = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: start.addingTimeInterval(-30),
                                                               freshOnly: true)
        XCTAssertEqual(fresh.attemptedCount, 1)
        XCTAssertEqual(fresh.failedCount, 1)
        let historical = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(historical.attemptedCount, 0)
    }

    func testScheduledHistoricalQualityRetriesLookupTimeoutAfterMissingAudio() async throws {
        try await assertScheduledHistoricalReviewRetriesLookupTimeout(inputPass: 1)
    }

    func testScheduledHistoricalContextRetriesLookupTimeoutAfterMissingAudio() async throws {
        try await assertScheduledHistoricalReviewRetriesLookupTimeout(inputPass: 2)
    }

    func testScheduledHistoricalContextRetriesNearbyTextTimeoutAfterMissingAudio() async throws {
        try await assertScheduledHistoricalReviewRetriesLookupTimeout(inputPass: 2, timeoutOnNearbyText: true)
    }

    private func assertScheduledHistoricalReviewRetriesLookupTimeout(
        inputPass: Int, timeoutOnNearbyText: Bool = false
    ) async throws {
        let signal = Self.signal()
        let playableDate = start.addingTimeInterval(60)
        let playable = try await writer.writeFullBatch(audioData: signal, timestamp: playableDate, source: .system)
        let missing = "audio/batch_1800000000000_system_missing.m4a"
        let context = "Previous system conversation."
        for (path, date) in [(missing, start), (playable.filePath, playableDate)] {
            _ = try await seed(path: path, source: .system, pass: 1, date: date)
            if inputPass == 2 {
                let preceding = date.addingTimeInterval(-10)
                let precedingPath = "audio/batch_\(Int64(preceding.timeIntervalSince1970 * 1000))_system_preceding.m4a"
                _ = try await seed(path: precedingPath, source: .system, pass: 1, date: preceding, text: context)
                _ = try await seed(path: path, source: .system, pass: 2, date: date, confidence: 0.5)
            }
        }
        let reader = ScriptedRecordingLevelReviewReader(queries: queries,
            steps: [.readSQLite, .readSQLite, .readSQLite],
            recordingBudgetExceededAt: timeoutOnNearbyText ? nil : 1,
            neighbourBudgetExceededAt: timeoutOnNearbyText ? 1 : nil)
        let media = try refinementMedia(path: playable.filePath, frames: signal.count / 2)
        let model = RecordingLevelFixtureModel()
        let before = playableDate.addingTimeInterval(30)
        let runTurn: () async -> (attempted: Int, failed: Int, deferred: Int, refined: Int)
        if inputPass == 1 {
            let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: media, automaticReader: { reader })
            runTurn = {
                let result = await manager.processAllPendingRefinements(maxBatches: 1, historicalBefore: before)
                return (result.attemptedCount, result.failedCount, result.deferredCount, result.refinedCount)
            }
        } else {
            let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: media, automaticReader: { reader },
                power: { (onAC: true, lowPower: false) })
            runTurn = {
                await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                    let result = await manager.processAllPendingRefinements(runMode: .automatic, maxBatches: 1,
                        historicalBefore: before)
                    return (result.attemptedCount, result.failedCount, result.deferredCount, result.refinedCount)
                }
            }
        }

        let deferred = await runTurn()
        let firstReads = await reader.recordingReads
        let firstNeighbourReads = await reader.neighbourDeadlines
        let firstCalls = await model.calls
        XCTAssertEqual(firstReads, [missing, playable.filePath])
        XCTAssertEqual(firstNeighbourReads.count, inputPass == 1 ? 0 : (timeoutOnNearbyText ? 2 : 1))
        XCTAssertEqual(deferred.attempted, 0)
        XCTAssertEqual(deferred.failed, 1)
        XCTAssertEqual(deferred.deferred, 1)
        XCTAssertEqual(deferred.refined, 0)
        XCTAssertTrue(firstCalls.isEmpty)

        let resumed = await runTurn()
        let resumedReads = await reader.recordingReads
        let resumedCalls = await model.calls
        XCTAssertEqual(resumedReads, [missing, playable.filePath, playable.filePath])
        XCTAssertEqual(resumed.attempted, 1)
        XCTAssertEqual(resumed.failed, 0)
        XCTAssertEqual(resumed.deferred, 0)
        XCTAssertEqual(resumed.refined, 1)
        XCTAssertEqual(resumedCalls.count, 1)
        XCTAssertEqual(resumedCalls.first?.prompt, inputPass == 2 ? context : nil)
        let hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.map(\.batchAudioPath), [playable.filePath])
        XCTAssertEqual(hits.map(\.transcriptionPass), [inputPass + 1])
    }

    func testFreshQualityReviewsOldestRecentRecordingDespiteNewArrivals() async throws {
        try await assertFreshReviewMakesRoomForOldestRecent(inputPass: 1)
    }

    func testFreshContextReviewsOldestRecentRecordingDespiteNewArrivals() async throws {
        try await assertFreshReviewMakesRoomForOldestRecent(inputPass: 2)
    }

    func testFreshQualityContinuesPastExpiredRetriesAndProbesNewestWhenOldestScanWraps() async throws {
        let failing = try await seedFreshQuality(offset: 0)
        let waiting = try await seedFreshQuality(offset: 4)
        var progress = AutomaticRefinementProgression()
        for turn in 1...8 {
            let expected: String
            switch turn {
            case 3: expected = failing
            case 6: expected = waiting
            default: expected = try await seedFreshQuality(offset: 10 + turn)
            }
            let selection = try await selectFreshQuality(&progress)
            let candidate = try XCTUnwrap(selection)
            XCTAssertEqual(candidate.path, expected, "Recent turn \(turn)")
            let attemptTime = candidate.path == failing ? ContinuousClock.now.advanced(by: .seconds(-121)) : .now
            progress.advance(candidate, needsCooldown: true, at: attemptTime, moveCursor: false)
        }

        // This completed first pass falls behind the saved ascending cursor.
        let late = try await seedFreshQuality(offset: 2)
        let selected = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await selectFreshQuality(&progress)
        }
        let candidate = try XCTUnwrap(selected, "The exhausted reserved page must give the head its probe")
        XCTAssertEqual(candidate.path, late)
        progress.advance(candidate, needsCooldown: true, moveCursor: false)

        let newest = try await seedFreshQuality(offset: 30)
        let head = try await selectFreshQuality(&progress)
        let headCandidate = try XCTUnwrap(head)
        XCTAssertEqual(headCandidate.path, newest)
        progress.advance(headCandidate, needsCooldown: true, moveCursor: false)
        let wrapped = try await selectFreshQuality(&progress)
        XCTAssertEqual(wrapped?.path, failing, "The next reserved turn starts from the recent cutoff")
    }

    func testFreshQualityReviewsLateFirstPassOnNextReservedOldestTurn() async throws {
        let db = try XCTUnwrap(queries)
        let cutoff = start.addingTimeInterval(-15 * 60)
        let outsideWindow = -920
        let lateFirstPass = -875
        let initialOldest = -800
        let nextOldest = -740
        let waiting = [initialOldest, nextOldest, -680, -620]
        let turns: [(arrival: Int?, expected: Int)] = [
            (-300, -300), (-260, -260), (nil, initialOldest),
            (-220, -220), (-180, -180), (nil, lateFirstPass),
            (-140, -140), (-100, -100), (nil, nextOldest)
        ]
        let signal = Self.signal()
        var paths: [Int: String] = [:]
        for offset in [outsideWindow, lateFirstPass] + waiting + turns.compactMap(\.arrival) {
            let date = start.addingTimeInterval(Double(offset))
            let saved = try await writer.writeFullBatch(audioData: signal, timestamp: date, source: .system)
            paths[offset] = saved.filePath
        }

        func completeFirstPass(at offset: Int) async throws {
            let path = try XCTUnwrap(paths[offset])
            _ = try await seed(path: path, source: .system, pass: 1, date: start.addingTimeInterval(Double(offset)))
        }

        for offset in [outsideWindow] + waiting {
            try await completeFirstPass(at: offset)
        }
        let reader = ScriptedRecordingLevelReviewReader(queries: db,
            steps: Array(repeating: .readSQLite, count: turns.count * 3))
        let media = try refinementMedia(paths: Array(paths.values), frames: signal.count / 2)
        let model = RecordingLevelFixtureModel()
        let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: db, audioWriter: writer,
            storageRoot: root, mediaReader: media, automaticReader: { reader })

        for (index, turn) in turns.enumerated() {
            if let arrival = turn.arrival { try await completeFirstPass(at: arrival) }
            if index == 3 {
                // The audio was already saved when the first reserved turn committed a newer recording.
                // Other eligible recordings remain ahead of that ascending cursor on every reserved turn.
                try await completeFirstPass(at: lateFirstPass)
            }
            let result = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: cutoff, freshOnly: true)
            let reads = await reader.recordingReads
            XCTAssertEqual(result.attemptedCount, 1, "Fresh review turn \(index + 1)")
            XCTAssertEqual(result.refinedCount, 1, "Fresh review turn \(index + 1)")
            XCTAssertEqual(reads.last, try XCTUnwrap(paths[turn.expected]), "Fresh review turn \(index + 1)")
        }

        let hits = try await queries.searchTranscriptions(query: "invoices")
        let reviewedPaths = await reader.recordingReads
        let calls = await model.calls
        XCTAssertEqual(calls.count, turns.count)
        XCTAssertEqual(hits.count, turns.count)
        XCTAssertEqual(Set(hits.compactMap(\.batchAudioPath)), Set(reviewedPaths))
        XCTAssertEqual(Set(reviewedPaths).count, turns.count, "Each committed recording is reviewed only once")
        XCTAssertTrue(hits.allSatisfy { $0.transcriptionPass == 2 })
    }

    func testMissedQualityLooksForLateArrivalsWithoutDisplacingTheOlderScan() async throws {
        let db = try XCTUnwrap(queries)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: start.addingTimeInterval(-86_400), before: start.addingTimeInterval(-900))
        var progress = AutomaticRefinementProgression()
        let first = try await seedFreshQuality(offset: -3_600)
        let second = try await seedFreshQuality(offset: -5_400)
        _ = try await seedFreshQuality(offset: -7_200)
        _ = try await seedFreshQuality(offset: -300)
        func pick() async throws -> String {
            let next = try await progress.selectForReview(inputPass: 1, scope: scope, freshOnly: false,
                requireNearbyContext: false, component: "test", reader: { db })
            let candidate = try XCTUnwrap(next)
            progress.advance(candidate, needsCooldown: true, moveCursor: false)
            return candidate.path
        }
        let initial = try await pick()
        XCTAssertEqual(initial, first)
        let late = try await seedFreshQuality(offset: -1_200)
        let refreshed = try await pick()
        XCTAssertEqual(refreshed, late)
        let later = try await seedFreshQuality(offset: -960)
        let continued = try await pick()
        XCTAssertEqual(continued, second, "Keep the older position even when new missed speech keeps arriving")
        let following = try await pick()
        XCTAssertEqual(following, later)
    }

    func testMissedWordingReviewFindsFirstSavedSentenceBehindBlankRecordings() async throws {
        let oldest = start.addingTimeInterval(-86_400)
        let secondInOrder = try await seedFreshQuality(offset: -86_400)
        let firstInOrder = "audio/batch_\(Schema.dateToTimestamp(oldest))_system_missed_review.m4a"
        _ = try await seed(path: firstInOrder, source: .system, pass: 1, date: oldest,
                           text: "The fixture review starts on Monday.")
        _ = try await seedFreshQuality(offset: -900)
        try await seedMissedBlankRecordings(from: oldest)

        var progress = AutomaticRefinementProgression()
        let first = try await selectMissedReview(&progress, inputPass: 1)
        let candidate = try XCTUnwrap(first)
        XCTAssertEqual(candidate.path, firstInOrder)
        XCTAssertEqual(candidate.inputPass, 1)

        // Equal start and end keys still have distinct row IDs. Resume at the
        // next sentence without losing it or returning the first one again.
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: oldest, before: start.addingTimeInterval(-900))
        let next = try await queries.selectAutomaticRefinement(inputPass: 1, scope: scope, cursor: candidate,
            excluding: [], requireNearbyContext: false)
        guard case .candidate(let following) = next else {
            return XCTFail("Expected the next sentence with the same start and end keys")
        }
        XCTAssertEqual(following.path, secondInOrder)
    }

    func testMissedContextReviewFindsRetainedDraftBehindBlankRecordings() async throws {
        let oldest = start.addingTimeInterval(-86_400)
        let preceding = oldest.addingTimeInterval(-10)
        let hint = "The warehouse team confirmed the delivery date."
        let previous = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: preceding, source: .system)
        _ = try await seed(path: previous.filePath, source: .system, pass: 1, date: preceding, text: hint)
        _ = try await seed(path: previous.filePath, source: .system, pass: 3, date: preceding, text: hint)
        let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: oldest, source: .system)
        let raw = try await queries.insertRawBatch(startTime: oldest, endTime: oldest.addingTimeInterval(3),
            source: .system, audioPath: saved.filePath, audioSize: saved.fileSize)
        let draft = "The draft still needs the confirmed date."
        let flags = [AudioPreparationMetadata.nativeFirstPassPending, AudioPreparationMetadata.wordReview,
                     AudioPreparationMetadata.contextRequested].joined(separator: ",")
        try await queries.updateBatchOutcome(id: raw, text: draft, transcriptStatus: "needs_review",
                                             detectedLanguage: nil, audioVariant: "raw", qualityFlags: flags)
        try await seedMissedBlankRecordings(from: oldest.addingTimeInterval(1))

        var progress = AutomaticRefinementProgression()
        let result = try await selectMissedReview(&progress, inputPass: 2)
        let candidate = try XCTUnwrap(result)
        XCTAssertEqual(candidate.path, saved.filePath)
        XCTAssertEqual(candidate.inputPass, 1, "The retained draft has no replacement from wording review")
        let original = try await queries.recordingForRefinement(batchAudioPath: saved.filePath, inputPass: candidate.inputPass)
        let recording = try XCTUnwrap(original)
        XCTAssertEqual(recording.inputText, draft)
        let nearby = try await queries.getNearbyRefinementText(forBatchPath: saved.filePath, recording: recording)
        XCTAssertEqual(nearby, hint)
    }

    func testMissedScanResumesAtTheFirstHiddenSentenceOnceTheHoldIsCancelled() async throws {
        let saved = try await seedFreshQuality(offset: -3_600)
        _ = try await seedFreshQuality(offset: -5_400)
        try await seedMissedBlankRecordings(from: start.addingTimeInterval(-3_000), count: 260)
        try await seedMissedBlankRecordings(from: start.addingTimeInterval(-4_500), count: 180)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: start.addingTimeInterval(-86_400), before: start.addingTimeInterval(-900))
        let hold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: hold, clickedAt: start.addingTimeInterval(-3_550))
        _ = try await database.prepareAudioPrivacyMedia(id: hold)
        let hidden = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
        guard case .scanIncomplete(let boundary) = hidden else {
            return XCTFail("Expected a cursor before the held sentence")
        }
        XCTAssertTrue(boundary.path.isEmpty)
        _ = try await database.cancelAudioPrivacyHold(id: hold)
        let resumed = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: boundary, excluding: [])
        guard case .candidate(let restored) = resumed else {
            return XCTFail("The shortcut must pass the newer blanks and stop before the held recording")
        }
        XCTAssertEqual(restored.path, saved)
    }

    private func seedMissedBlankRecordings(from oldest: Date, count: Int = 3_600) async throws {
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        let oldestMilliseconds = Schema.dateToTimestamp(oldest)
        // One statement commits completed raw recordings in the same shape as
        // their production rows. Three rows share each start and end key.
        let sql = """
            WITH RECURSIVE blank(n) AS (
                SELECT 0 UNION ALL SELECT n + 1 FROM blank WHERE n + 1 < \(count)
            ), timed AS (
                SELECT n, \(oldestMilliseconds) + (n / 3) * 1000 AS captured FROM blank
            )
            INSERT INTO audio_captures (
                session_id, text, start_time, end_time, source, confidence, audio_path,
                audio_size, transcription_pass, pipeline_version, transcript_status, audio_variant, quality_flags
            )
            SELECT NULL, '', captured, captured + 1000, 'system', NULL,
                   'audio/batch_' || captured || '_system_blank_' || n || '.m4a',
                   4096, 1, \(CURRENT_PIPELINE_VERSION), 'transcribed', 'raw', NULL
            FROM timed
            """
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        guard result == SQLITE_OK else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(db)))
        }
        XCTAssertEqual(Int(sqlite3_changes(db)), count)
    }

    private func selectMissedReview(_ progress: inout AutomaticRefinementProgression,
                                    inputPass: Int) async throws -> AutomaticRefinementProgression.Candidate? {
        let db = try XCTUnwrap(queries)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: start.addingTimeInterval(-86_400), before: start.addingTimeInterval(-900))
        let reader = ScriptedRecordingLevelReviewReader(queries: db, steps: Array(repeating: .readSQLite, count: 3))
        let candidate = try await progress.selectForReview(inputPass: inputPass, scope: scope, freshOnly: false,
            requireNearbyContext: inputPass == 2, component: "test", reader: { reader })
        let reads = await reader.reads
        XCTAssertLessThanOrEqual(reads.count, 3)
        XCTAssertEqual(Set(reads.compactMap(\.deadline)).count, 1)
        return candidate
    }

    func testMissedRefreshContinuesThroughScreenedRowsWithoutLosingTheOlderScan() async throws {
        let db = try XCTUnwrap(queries)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.missed(
            since: start, before: start.addingTimeInterval(900))
        var progress = AutomaticRefinementProgression()
        let reader = ScriptedRecordingLevelReviewReader(queries: db, steps: Array(repeating: .readSQLite, count: 12))
        func pick() async throws -> String {
            let prior = await reader.reads.count
            let result = try await progress.selectForReview(inputPass: 1, scope: scope, freshOnly: false,
                requireNearbyContext: false, component: "test", reader: { reader })
            let reads = await reader.reads.dropFirst(prior)
            XCTAssertLessThanOrEqual(reads.count, 3)
            XCTAssertEqual(Set(reads.compactMap(\.deadline)).count, 1)
            let candidate = try XCTUnwrap(result)
            progress.advance(candidate, needsCooldown: true, moveCursor: false)
            return candidate.path
        }
        let scheduled = try await seedFreshQuality(offset: 450)
        let older = try await seedFreshQuality(offset: 400)
        let earlier = try await seedFreshQuality(offset: 350)
        _ = try await seedFreshQuality(offset: 300)
        let initial = try await pick()
        XCTAssertEqual(initial, scheduled)
        let late = try await seedFreshQuality(offset: 500)
        for offset in 601...730 {
            _ = try await seed(path: "audio/checked-\(offset).m4a", source: .system, pass: 3,
                               date: start.addingTimeInterval(Double(offset)))
        }
        var picked: [String] = []
        for _ in 0..<3 { picked.append(try await pick()) }
        XCTAssertEqual(picked.filter { $0 != late }, [older, earlier])
        XCTAssertTrue(picked.contains(late))
    }

    func testReservedOldestTurnKeepsItsScanWhileCheckingForLateSpeech() async throws {
        let db = try XCTUnwrap(queries)
        let reader = ScriptedRecordingLevelReviewReader(queries: db, steps: Array(repeating: .readSQLite, count: 27))
        var progress = AutomaticRefinementProgression()
        let initial = try await seedFreshQuality(offset: 200)
        let next = try await seedFreshQuality(offset: 240)
        _ = try await seedFreshQuality(offset: 280)
        var late: String?
        var reserved: [String] = []
        for turn in 1...9 {
            if turn == 4 {
                try await seedScreenedRecentRecordings(count: 130)
                late = try await seedFreshQuality(offset: 170)
            }
            let latest = try await seedFreshQuality(offset: 300 + turn)
            let prior = await reader.reads.count
            let result = try await selectFreshQuality(&progress, reader: { reader })
            let reads = await reader.reads.dropFirst(prior)
            XCTAssertLessThanOrEqual(reads.count, 3)
            XCTAssertEqual(Set(reads.compactMap(\.deadline)).count, 1)
            let candidate = try XCTUnwrap(result)
            if turn.isMultiple(of: 3) { reserved.append(candidate.path) }
            else { XCTAssertEqual(candidate.path, latest) }
            let first = try await db.getContextBatchEntries(batchAudioPath: candidate.path).first
            _ = try await seed(path: candidate.path, source: .system, pass: 2, date: XCTUnwrap(first?.startTime))
            progress.advance(candidate, needsCooldown: false, moveCursor: false)
        }
        XCTAssertEqual(reserved.first, initial)
        XCTAssertEqual(Set(reserved.dropFirst()), [next, try XCTUnwrap(late)])
    }

    func testFreshQualityResumesNewestAfterAnOldestReadDeferral() async throws {
        _ = try await seedFreshQuality(offset: 0)
        var progress = AutomaticRefinementProgression()
        for offset in [1, 2] {
            let newest = try await seedFreshQuality(offset: offset)
            let selection = try await selectFreshQuality(&progress)
            let candidate = try XCTUnwrap(selection)
            XCTAssertEqual(candidate.path, newest)
            progress.advance(candidate, needsCooldown: true, moveCursor: false)
        }

        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        do {
            guard sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else {
                return XCTFail("Expected a private SQLite transaction")
            }
            defer { XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK) }
            do {
                _ = try await selectFreshQuality(&progress)
                XCTFail("The reserved read must defer while a writer owns this connection")
            } catch AudioPrivacyIntervalError.unavailable {}
        }

        let newest = try await seedFreshQuality(offset: 3)
        let recovered = try await selectFreshQuality(&progress)
        XCTAssertEqual(recovered?.path, newest)
    }

    private func seedFreshQuality(offset: Int) async throws -> String {
        let path = "audio/batch_\(1_800_000_000_000 + offset * 1000)_system_fresh_quality.m4a"
        _ = try await seed(path: path, source: .system, pass: 1, date: start.addingTimeInterval(Double(offset)))
        return path
    }

    private func selectFreshQuality(_ progress: inout AutomaticRefinementProgression,
                                    reader: AutomaticAudioReviewReader? = nil) async throws
        -> AutomaticRefinementProgression.Candidate? {
        let queries = try XCTUnwrap(self.queries)
        return try await progress.selectForReview(inputPass: 1, scope: .newestSince(start), freshOnly: true,
            requireNearbyContext: false, component: "test", reader: reader ?? { queries })
    }

    private func assertFreshReviewMakesRoomForOldestRecent(inputPass: Int) async throws {
        let queries = try XCTUnwrap(self.queries)
        let needsContext = inputPass == 2

        func seedCandidate(offset: Int, retainedFirstPass: Bool = false) async throws -> String {
            let date = start.addingTimeInterval(Double(offset))
            let path = "audio/batch_\(1_800_000_000_000 + offset * 1000)_system_fresh_review.m4a"
            let flags = retainedFirstPass
                ? [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested].joined(separator: ",")
                : nil
            _ = try await queries.insertTranscription(sessionID: nil, text: "Saved fixture speech", startTime: date,
                endTime: date.addingTimeInterval(1), source: .system, confidence: nil, words: [], audioPath: path,
                transcriptionPass: 1, batchAudioPath: path, qualityFlags: flags)
            if needsContext && !retainedFirstPass {
                _ = try await seed(path: path, source: .system, pass: 2, date: date, confidence: 0.5)
            }
            return path
        }

        // Keep a visible, already-reviewed hint even for the first historical candidate.
        if needsContext {
            let hint = "audio/batch_1799999980000_system_hint.m4a"
            let date = start.addingTimeInterval(-20)
            _ = try await seed(path: hint, source: .system, pass: 1, date: date)
            _ = try await seed(path: hint, source: .system, pass: 3, date: date)
        }
        let historical = try await seedCandidate(offset: -10)
        let oldestRecent = try await seedCandidate(offset: 0, retainedFirstPass: needsContext)
        var progress = AutomaticRefinementProgression()
        for turn in 1...4 {
            let newest = try await seedCandidate(offset: turn * 2)
            let selected = try await progress.selectForReview(inputPass: inputPass, scope: .newestSince(start),
                freshOnly: true, requireNearbyContext: needsContext, component: "test", reader: { queries })
            let candidate = try XCTUnwrap(selected)
            XCTAssertEqual(candidate.path, turn == 3 ? oldestRecent : newest, "Recent turn \(turn)")
            XCTAssertEqual(candidate.inputPass, turn == 3 && needsContext ? 1 : inputPass)
            // A claimed turn uses the normal shared cooldown when it does not commit.
            progress.advance(candidate, needsCooldown: true, moveCursor: false)
        }

        let old = try await progress.selectForReview(inputPass: inputPass, scope: .oldestBefore(start),
            freshOnly: false, requireNearbyContext: needsContext, component: "test", reader: { queries })
        XCTAssertEqual(old?.path, historical)
    }

    func testScheduledAndManualPassTwoPreserveSavedOpeningWhenLargerModelOmitsIt() async throws {
        let signal = Self.signal()
        let original = "The blue proposal is still a draft. \(RecordingLevelFixtureModel.text)"
        for (index, scheduled) in [true, false].enumerated() {
            let date = start.addingTimeInterval(Double(index) * 10)
            let saved = try await writer.writeFullBatch(audioData: signal, timestamp: date, source: .system)
            _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: date, text: original)
            let model = RecordingLevelFixtureModel()
            let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries, audioWriter: writer,
                storageRoot: root, mediaReader: try refinementMedia(path: saved.filePath, frames: signal.count / 2))

            let result = await manager.processAllPendingRefinements(maxBatches: 1,
                recentSince: scheduled ? date.addingTimeInterval(-30) : nil)
            let calls = await model.calls
            let rows = try await queries.searchTranscriptions(query: "proposal")
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(result.attemptedCount, 1)
            XCTAssertEqual(result.refinedCount, 0)
            XCTAssertEqual(rows.map(\.text), [original])
            XCTAssertEqual(rows.map(\.transcriptionPass), [1])
            XCTAssertEqual(rows.map(\.transcriptStatus), ["transcribed"])
            let manual = try await queries.getDistinctBatchPathsForRefinement(limit: 1)
            let fresh = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: date.addingTimeInterval(-30),
                before: nil, excluding: [])
            XCTAssertTrue(manual.isEmpty, "A veto must leave the next recording eligible, even after restart")
            XCTAssertNil(fresh)
            _ = try await queries.deletePass1RecordsForBatch(batchAudioPath: saved.filePath)
        }
    }

    func testLocalPassThreeSelectsUncertainTextAndOnlyUsesNearbySameTrack() async throws {
        let signal = Self.signal()
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system, pass: 1,
                           date: start.addingTimeInterval(-10), text: "Previous system conversation.")
        _ = try await seed(path: "audio/batch_1799999999000_microphone_near.m4a", source: .microphone, pass: 1,
                           date: start.addingTimeInterval(-1), text: "Separate microphone conversation.")
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        _ = try await seed(path: saved.filePath, source: .system, pass: 2, date: start,
                           text: RecordingLevelFixtureModel.earlierText, confidence: 0.5)
        let other = "audio/batch_1800000004000_system_confirmed.m4a"
        _ = try await seed(path: other, source: .system, pass: 1, date: start.addingTimeInterval(4))
        _ = try await seed(path: other, source: .system, pass: 2, date: start.addingTimeInterval(4), confidence: 0.95)
        let model = RecordingLevelFixtureModel()
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: try refinementMedia(path: saved.filePath, frames: signal.count / 2))

        // Exercise bounded selection with an explicit idle bypass in the private fixture.
        let result = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: start.addingTimeInterval(-30))
        let hits = try await queries.searchTranscriptions(query: "invoices")
        let calls = await model.calls
        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.refinedCount, 1)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.prompt, "Previous system conversation.")
        try assertRow(try XCTUnwrap(hits.first), pass: 3, path: saved.filePath, duration: Double(signal.count) / 32_000)
    }

    func testMissedContextReachesEligibleSpeechBehindTwoScreenedPagesInOneAdmission() async throws {
        let signal = Self.signal()
        let original = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let context = "Previous system conversation."
        _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system,
                           pass: 1, date: start.addingTimeInterval(-10), text: context)
        _ = try await seed(path: original.filePath, source: .system, pass: 1, date: start)
        _ = try await seed(path: original.filePath, source: .system, pass: 2, date: start, confidence: 0.5)
        try await seedScreenedRecentRecordings(count: 260)
        let model = RecordingLevelFixtureModel()
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: try refinementMedia(path: original.filePath, frames: signal.count / 2))
        let result = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1,
            recentSince: start, historicalBefore: start.addingTimeInterval(300))
        let calls = await model.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.prompt, context)
        XCTAssertEqual(result.refinedCount, 1)
        let hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.count, 1)
        try assertRow(try XCTUnwrap(hits.first), pass: 3, path: original.filePath, duration: Double(signal.count) / 32_000)
    }

    func testFreshContextCanImproveNewDisagreementWhileHistoricalCursorIsOlder() async throws {
        let signal = Self.signal()
        let newest = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let older = "audio/batch_1799999990000_system_near.m4a"
        let olderDate = start.addingTimeInterval(-10)
        let context = "Previous system conversation."
        _ = try await seed(path: older, source: .system, pass: 1, date: olderDate, text: context)
        _ = try await seed(path: older, source: .system, pass: 2, date: olderDate, text: context, confidence: 0.5)
        _ = try await seed(path: "audio/batch_1799999999000_microphone_near.m4a", source: .microphone, pass: 3,
                           date: start.addingTimeInterval(-1), text: "Separate microphone conversation.")
        let original = RecordingLevelFixtureModel.earlierText
        let originalID = try await seed(path: newest.filePath, source: .system, pass: 1, date: start, text: original, confidence: 0.95)
        let media = try refinementMedia(path: newest.filePath, frames: signal.count / 2)
        let since = start.addingTimeInterval(-30)
        let contextualModel = RecordingLevelFixtureModel()
        let contextual = AudioContextualRefinementManager(transcriptionService: contextualModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: media)
        let historical = await contextual.processAllPendingRefinements(runMode: .manual, maxBatches: 1,
            recentSince: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(historical.attemptedCount, 1)

        let qualityModel = RecordingLevelFixtureModel(text: "Repeat repeat the fourteen for tomorrow's meeting.")
        let quality = AudioRefinementManager(transcriptionService: qualityModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: media)

        let second = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since)
        let firstPass = try await queries.getContextBatchEntries(batchAudioPath: newest.filePath)
        XCTAssertEqual(second.keptCount, 1)
        XCTAssertEqual(second.skippedCount, 0)
        XCTAssertEqual(firstPass.map(\.id), [originalID])
        XCTAssertEqual(firstPass.map(\.text), [original])
        XCTAssertEqual(firstPass.map(\.transcriptionPass), [1])

        let third = await contextual.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since,
                                                                 freshOnly: true)
        let calls = await contextualModel.calls
        let latest = try await queries.searchTranscriptions(query: "invoices").filter { $0.batchAudioPath == newest.filePath }
        XCTAssertEqual(third.refinedCount, 1)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.prompt, context)
        try assertRow(try XCTUnwrap(latest.first), pass: 3, path: newest.filePath, duration: Double(signal.count) / 32_000)
        let retained = try await queries.getRetainedFirstPassEntry(id: originalID)
        XCTAssertEqual(retained?.text, original)
        XCTAssertEqual(retained?.transcriptionPass, 1)
        XCTAssertEqual(retained?.transcriptStatus, "transcribed")
    }

    func testLocalPassThreeVetoKeepsReviewedFirstPassSearchableAcrossRestart() async throws {
        let signal = Self.signal()
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let neighbourPath = "audio/batch_1799999990000_system_near.m4a"
        let neighbourDate = start.addingTimeInterval(-10)
        let prompt = "Earlier invoice context."
        _ = try await seed(path: neighbourPath, source: .system, pass: 1, date: neighbourDate,
                           text: "Earlier context.")
        _ = try await seed(path: neighbourPath, source: .system, pass: 3, date: neighbourDate, text: prompt)
        let original = "The blue proposal is still a draft. \(RecordingLevelFixtureModel.text)"
        let originalID = try await seed(path: saved.filePath, source: .system, pass: 1, date: start, text: original)
        let media = try refinementMedia(path: saved.filePath, frames: signal.count / 2)
        let since = start.addingTimeInterval(-30)
        let quality = AudioRefinementManager(transcriptionService: RecordingLevelFixtureModel(), transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: media)
        let second = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since)
        XCTAssertEqual(second.keptCount, 1)
        XCTAssertEqual(second.skippedCount, 0)

        let contextualModel = RecordingLevelFixtureModel()
        let contextual = AudioContextualRefinementManager(transcriptionService: contextualModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: media)
        let third = await contextual.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        XCTAssertEqual(third.attemptedCount, 1)
        XCTAssertEqual(third.keptCount, 1)
        XCTAssertEqual(third.skippedCount, 0)
        XCTAssertEqual(third.deferredCount, 0)
        XCTAssertEqual(third.refinedCount, 0)

        try await database.close()
        database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        try await database.initialize()
        let connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let restarted = AudioContextualRefinementManager(transcriptionService: contextualModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: media)
        let afterRestart = await restarted.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        let calls = await contextualModel.calls
        XCTAssertEqual(afterRestart.attemptedCount, 0)
        XCTAssertEqual(calls.map(\.prompt), [prompt])
        let hits = try await queries.searchTranscriptions(query: "proposal")
        XCTAssertEqual(hits.map(\.id), [originalID])
        XCTAssertEqual(hits.map(\.text), [original])
        XCTAssertEqual(hits.map(\.transcriptionPass), [1])
        XCTAssertEqual(hits.map(\.transcriptStatus), ["transcribed"])
    }

    func testLowPowerContextStopsWhenUnpluggedDuringMediaReadOrRecognition() async throws {
        let signal = Self.signal()
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system, pass: 1,
                           date: start.addingTimeInterval(-10), text: "Previous system conversation.")
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        let id = try await seed(path: saved.filePath, source: .system, pass: 2, date: start,
                                text: RecordingLevelFixtureModel.earlierText, confidence: 0.5)
        let original = try await queries.getContextEntry(id: id)
        for duringRead in [true, false] {
            let unplugged = BackgroundProcessingCancellation()
            let media = try refinementMedia(paths: [saved.filePath], frames: signal.count / 2) { _ in
                if duringRead { unplugged.cancel() }
            }
            let model = RecordingLevelFixtureModel()
            if !duringRead { await model.beforeReturn { unplugged.cancel() } }
            let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: media, power: { (!unplugged.isCancelled, true) })
            let permit = BackgroundProcessingPermit(threadCount: 1)
            let since = start.addingTimeInterval(-30)
            let result = await BackgroundProcessingContext.$permit.withValue(permit) {
                await manager.processAllPendingRefinements(maxBatches: 1, recentSince: since, idleLowPowerPermitID: permit.id)
            }
            let calls = await model.calls
            XCTAssertTrue(unplugged.isCancelled)
            XCTAssertEqual(calls.count, duringRead ? 0 : 1)
            XCTAssertEqual(result.deferredCount, 1)
            XCTAssertEqual(result.refinedCount + result.keptCount, 0)
            let after = try await queries.getContextEntry(id: id)
            XCTAssertEqual(after?.text, original?.text)
            XCTAssertEqual(after?.qualityFlags, original?.qualityFlags)
        }
    }

    func testContextualRefinementUsesItsGovernorPermitWithoutAnIndependentIdleDelay() {
        XCTAssertTrue(AudioContextualRefinementManager.allowsAutomaticTurn(onAC: true, lowPower: false, hasPermit: true, idleSeconds: 0))
        XCTAssertFalse(AudioContextualRefinementManager.allowsAutomaticTurn(onAC: true, lowPower: false, hasPermit: false, idleSeconds: 0))
        XCTAssertFalse(AudioContextualRefinementManager.allowsAutomaticTurn(onAC: false, lowPower: false, hasPermit: true, idleSeconds: 600))
        XCTAssertFalse(AudioContextualRefinementManager.allowsAutomaticTurn(onAC: true, lowPower: true, hasPermit: true, idleSeconds: 600))
    }

    func testContextualRevisionPreservesExistingSpeechAndRejectsPromptEcho() {
        let opening = "The blue proposal is still a draft."
        let middle = "It needs a piano review before approval."
        let closing = "Read the totals back to Finance."
        let saved = [opening, middle, closing].joined(separator: " ")
        let corrected = middle.replacingOccurrences(of: "piano", with: "panel")
        let prompt = "Previous speaker finished. \(opening)"
        func accepts(_ candidate: String, prompt: String = "Unrelated earlier context.") -> Bool {
            AudioContextualRefinementManager.acceptsContextualRevision(saved: saved, candidate: candidate, prompt: prompt)
        }

        XCTAssertFalse(accepts("\(corrected) \(closing)", prompt: prompt))
        XCTAssertFalse(accepts("\(opening) \(corrected)"))
        XCTAssertFalse(accepts("The team discussed several other points today. \(corrected) \(closing)"))
        XCTAssertFalse(accepts("\(opening) \(corrected) \(closing) Previous speaker finished.", prompt: prompt))
        XCTAssertFalse(accepts("\(opening) \(corrected) \(closing) Extra Previous speaker finished now.", prompt: prompt))
        XCTAssertTrue(accepts("\(opening) \(corrected) \(closing)", prompt: prompt))

        let fullerSpeech = "\(opening) \(corrected) \(closing)"
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "An uncertain section was missed.", candidate: fullerSpeech, prompt: "Unrelated earlier context."))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "An uncertain section was missed.", candidate: fullerSpeech, prompt: "Previous words. \(fullerSpeech)"))
    }

    func testContextualRevisionKeepsTheSavedAmount() {
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "Please set aside $30 for the updated proposal.",
            candidate: "Please set aside $300 for the updated proposal.", prompt: ""))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "Please set aside thirty dollars for the updated proposal.",
            candidate: "Please set aside forty dollars for the updated proposal.", prompt: ""))
    }

    func testAOneWordChangeCannotCompleteAQuotedPhraseFromThePriorRecording() {
        let before = "Move the blue folder to the front desk before lunch."
        let after = "Move the green folder to the front desk before lunch."
        let evidence = after.split(separator: " ").map { (String($0), Optional(0.99)) }
        let lexical = TranscriptRevisionQuality.evaluate(stage: .context, saved: before, candidate: after,
            confidence: 0.99, candidateIsClean: true, wordEvidence: evidence)
        XCTAssertTrue(lexical.accept, "Reproduce a substitution that reaches the prompt check")
        for prior in ["The green folder belongs elsewhere.", "Move the green box.", "Green folder to archive."] {
            let hint = AudioContextualRefinementManager.independentContext(prior, saved: before)
            XCTAssertEqual(prior, hint)
            XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
                saved: before, candidate: after, prompt: hint))
        }
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: before, candidate: after, prompt: "At the FRONT desk, someone waited."))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: before, candidate: after, prompt: "Green is our favourite colour."))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: before, candidate: "Please " + before, prompt: "Please move the sample."))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: before, candidate: before + " Tomorrow.", prompt: "Before lunch tomorrow."))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: before, candidate: before.replacingOccurrences(of: "blue", with: "blue paper"),
            prompt: "Blue paper folder."))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: before, candidate: after, prompt: "The green"))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: before, candidate: after, prompt: "It was green. Folder to archive."))
        // “green folder” itself is a copied sentence ending, regardless
        // of whether “then” would have completed a cross-sentence triple.
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "Move the blue folder. Then call the front desk.",
            candidate: "Move the green folder. Then call the front desk.", prompt: "Green folder then goes to archive."))
        // Only “folder next” crosses the stop. No changed pair within
        // either sentence came from this hint.
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "Move the blue folder. Then call the front desk.",
            candidate: "Move the blue folder. Next call the front desk.", prompt: "Blue folder next week."))
    }

    func testContextualRevisionDoesNotRemoveNegation() {
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We shouldn’t send the payment out on Monday.",
            candidate: "We should send the payment out on Monday.", prompt: ""))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "Don't send the payment.",
            candidate: "We should send the scheduled payment out to Finance on Monday morning.", prompt: ""))
    }

    func testContextualRevisionDoesNotInsertNegationIntoAlreadyRecognisedSpeech() {
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We should send the payment out on Monday.",
            candidate: "We shouldn't send the payment out on Monday.", prompt: ""))
    }

    func testContextualRevisionRejectsAPromptFragmentAtTheEndOfTheRecording() {
        let saved = "We placed the old cabinet by the garage door."
        let candidate = "We placed the old cabinet by the loading door."
        let words = candidate.split(separator: " ").enumerated().map { index, word in
            let start = Double(index) * 0.25
            return TranscriptionWord(word: String(word), start: start, end: start + 0.20, confidence: 0.99)
        }
        let windows: [Range<Double>?] = words.map { $0.start..<$0.end }
        let reading = DetailedTranscriptionResult(text: candidate, words: words, language: "en", duration: 4,
                                                  wordTimingCoverage: .complete)
        let quality = TranscriptRevisionQuality.evaluateRecording(stage: .context, saved: saved, candidate: candidate,
            result: reading, candidateIsClean: true, verifiedExcerptDuration: 4, excerptWindows: windows)
        XCTAssertTrue(quality.accept, quality.diagnostic)

        for neighbour in ["A loading door needed a new lock.", "Someone had locked a loading door downstairs."] {
            let prompt = AudioContextualRefinementManager.independentContext(neighbour, saved: saved)
            XCTAssertEqual(prompt, neighbour)
            XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
                saved: saved, candidate: candidate, prompt: prompt), neighbour)
        }
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: saved, candidate: candidate, prompt: "Someone inspected a storage gate downstairs."))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: saved, candidate: candidate, prompt: "Did they keep loading? Door repairs are scheduled."))
    }

    func testContextualRevisionProtectsTheEndOfEachSentence() {
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We placed the old cabinet by the garage door. Then everyone headed outside.",
            candidate: "We placed the old cabinet by the loading door. Then everyone headed outside.",
            prompt: "A loading door needed a new lock."))
    }

    func testAConfidentReaderCannotReverseTheMeaningOfUnableAtAnyStage() {
        let positive = "We are able to locate the red folder."
        let negative = "We are unable to locate the red folder."
        for (saved, candidate) in [(negative, positive), (positive, negative)] {
            let words = candidate.split(separator: " ").enumerated().map { i, token in
                TranscriptionWord(word: String(token), start: Double(i) * 0.5, end: Double(i) * 0.5 + 0.4, confidence: 0.99)
            }
            let result = DetailedTranscriptionResult(text: candidate, words: words, language: "en", duration: 4)
            for stage in [TranscriptRevisionQuality.Stage.firstPass, .quality, .context] {
                let check = TranscriptRevisionQuality.evaluateRecording(stage: stage, saved: saved, candidate: candidate,
                    result: result, candidateIsClean: true, verifiedExcerptDuration: 4, excerptWindows: words.map { $0.start..<$0.end })
                XCTAssertFalse(check.accept, check.diagnostic)
            }
        }
    }

    func testContextualRevisionRejectsWordsAddedFromThePrompt() {
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We filed the revised report with operations.",
            candidate: "We filed the revised report with operations this morning.",
            prompt: "Someone spoke this morning near reception."))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We met near the office during the afternoon.",
            candidate: "We met mira near the office during the afternoon.", prompt: "Mira brought a blue notebook."))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We met near the office during the afternoon.",
            candidate: "We met early near the office during the afternoon.", prompt: "Mira brought a blue notebook."))
    }

    func testContextualRevisionPreservesNegativeMeaningOfAnOrdinaryWord() {
        let negative = "We are unable to locate the red folder."
        let affirmative = "We are able to locate the red folder."
        let prompt = "An earlier speaker discussed filing."
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: negative, candidate: affirmative, prompt: prompt))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: affirmative, candidate: negative, prompt: prompt))
    }

    func testContextualRevisionDoesNotReinstateASeparatedDuplicatePhrase() {
        let original = "We logged the error near reception before lunch."
        let repeated = "We logged the error near reception before lunch, near reception."
        let prompt = "Someone was waiting at the main entrance."
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: original, candidate: repeated, prompt: prompt))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: repeated, candidate: "We logged the fault near reception before lunch, near reception.", prompt: prompt))
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We checked the file.", candidate: "We checked the file during lunch and the file.", prompt: prompt))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: "We checked the file.", candidate: "We checked the file during lunch and took notes.", prompt: prompt))
    }

    func testContextualRevisionDoesNotRestoreOverlappingTextTrimmedFromThePrompt() {
        let saved = "We filed the revised report with operations yesterday."
        let neighbour = "Stock count finished. We filed the revised report with operations yesterday upstairs."
        let prompt = AudioContextualRefinementManager.independentContext(neighbour, saved: saved)
        XCTAssertEqual(prompt, "Stock count finished.")
        XCTAssertFalse(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: saved, candidate: "We filed the revised report with operations yesterday upstairs.",
            prompt: prompt, originalHint: neighbour))
        XCTAssertTrue(AudioContextualRefinementManager.acceptsContextualRevision(
            saved: saved, candidate: "We filed the updated report with operations yesterday.",
            prompt: prompt, originalHint: neighbour))
    }

    func testOnlyNonOverlappingContextIsGivenToTheRecognizer() {
        let saved = "The blue proposal is still a draft. Do not approve it."
        let hint = AudioContextualRefinementManager.independentContext
        XCTAssertEqual(hint("Previous item. THE BLUE proposal, is still a draft.", saved), "Previous item.")
        XCTAssertEqual(hint("the blue proposal is still a draft", saved), "")
        XCTAssertEqual(hint("Please read the blue proposal.", saved), "Please read the blue proposal.")
        XCTAssertEqual(hint("The blue proposal. Is still a draft.", saved), "The blue proposal.")
        XCTAssertEqual(hint("Please pay 25.50 today. The blue proposal is still new.", saved), "Please pay 25.50 today.")
    }

    func testOverlapAloneCannotCommitAThirdPassWithoutIndependentContext() async throws {
        let signal = Self.signal()
        let file = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system,
                           pass: 1, date: start.addingTimeInterval(-10), text: RecordingLevelFixtureModel.earlierText)
        _ = try await seed(path: file.filePath, source: .system, pass: 1, date: start)
        _ = try await seed(path: file.filePath, source: .system, pass: 2, date: start,
                           text: RecordingLevelFixtureModel.earlierText, confidence: 0.5)
        let model = RecordingLevelFixtureModel()
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: try refinementMedia(path: file.filePath, frames: signal.count / 2))
        let result = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1,
            recentSince: start.addingTimeInterval(-15))
        let calls = await model.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(result.skippedCount, 1)
        XCTAssertEqual(result.keptCount, 0)
        XCTAssertEqual(result.refinedCount, 0)
        let repeated = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1,
            recentSince: start.addingTimeInterval(-15))
        XCTAssertEqual(repeated.attemptedCount, 0, "A shared overlap must not cause a hot retry")
        let rows = try await queries.searchTranscriptions(query: "fourteen").filter { $0.batchAudioPath == file.filePath }
        XCTAssertEqual(rows.map(\.transcriptionPass), [2])
        XCTAssertFalse(rows.first?.qualityFlags?.contains(AudioPreparationMetadata.wordReview) == true)
    }

    func testScheduledPassThreeUsesEarlierSpeechBehindTwoOverlappingNeighbours() async throws {
        let model = RecordingLevelFixtureModel()
        let fixture = try await makePassThreeFixtureWithOverlappingNeighbours(model: model)
        let since = start.addingTimeInterval(-30)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let (result, repeated) = await BackgroundProcessingContext.$permit.withValue(permit) {
            let result = await fixture.manager.processAllPendingRefinements(maxBatches: 1, recentSince: since)
            let repeated = await fixture.manager.processAllPendingRefinements(maxBatches: 1, recentSince: since)
            return (result, repeated)
        }

        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.refinedCount, 1)
        XCTAssertEqual(repeated.attemptedCount, 0)
        let calls = await model.calls
        XCTAssertEqual(calls.map(\.prompt), ["Previous system conversation."])
        let rows = try await queries.searchTranscriptions(query: "fourteen").filter { $0.batchAudioPath == fixture.path }
        XCTAssertEqual(rows.count, 1)
        try assertRow(try XCTUnwrap(rows.first), pass: 3, path: fixture.path, duration: fixture.duration)
    }

    func testScheduledPassThreeRejectsResultWhenEarlierIndependentSpeechChangesDuringInference() async throws {
        let model = RecordingLevelFixtureModel()
        let fixture = try await makePassThreeFixtureWithOverlappingNeighbours(model: model)
        let query = try XCTUnwrap(queries)
        let original = try await query.searchTranscriptions(query: "fourteen").filter { $0.batchAudioPath == fixture.path }
        XCTAssertEqual(original.map(\.transcriptionPass), [2])
        let contextID = fixture.contextID
        let changedText = "Updated system conversation."
        await model.beforeReturn {
            try await query.updateTranscriptionText(id: contextID, text: changedText)
        }

        let since = start.addingTimeInterval(-30)
        let result = await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
            await fixture.manager.processAllPendingRefinements(maxBatches: 1, recentSince: since)
        }

        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.refinedCount, 0)
        XCTAssertEqual(result.keptCount, 0)
        let calls = await model.calls
        XCTAssertEqual(calls.map(\.prompt), ["Previous system conversation."])
        let updatedContext = try await query.getContextEntry(id: contextID)
        XCTAssertEqual(updatedContext?.text, changedText)
        let unchanged = try await query.searchTranscriptions(query: "fourteen").filter { $0.batchAudioPath == fixture.path }
        XCTAssertEqual(unchanged, original)
    }

    private func makePassThreeFixtureWithOverlappingNeighbours(model: RecordingLevelFixtureModel) async throws
        -> (manager: AudioContextualRefinementManager, path: String, duration: Double, contextID: Int64) {
        let signal = Self.signal()
        let file = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let earlierText = RecordingLevelFixtureModel.earlierText
        let contextID = try await seed(path: "audio/batch_1799999975000_system_earlier.m4a",
            source: .system, pass: 1, date: start.addingTimeInterval(-25), text: "Previous system conversation.")
        for offset in [-10.0, -5.0] {
            let date = start.addingTimeInterval(offset)
            let path = "audio/batch_\(Int64(date.timeIntervalSince1970 * 1000))_system_overlap.m4a"
            _ = try await seed(path: path, source: .system, pass: 1, date: date, text: earlierText)
        }
        _ = try await seed(path: file.filePath, source: .system, pass: 1, date: start)
        _ = try await seed(path: file.filePath, source: .system, pass: 2, date: start, text: earlierText, confidence: 0.5)
        let media = try refinementMedia(path: file.filePath, frames: signal.count / 2)
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: media, power: { (onAC: true, lowPower: false) })
        return (manager, file.filePath, Double(signal.count) / 32_000, contextID)
    }

    func testScheduledPassThreeChecksIndependentContextBehindTwoOverlapOnlyRecordings() async throws {
        try await assertScopedPassThreeScreensOverlap(runMode: .automatic, overlapCount: 2)
    }

    func testExplicitPassThreeChecksIndependentContextBehindTwoOverlapOnlyRecordings() async throws {
        try await assertScopedPassThreeScreensOverlap(runMode: .manual, overlapCount: 2)
    }

    func testScheduledPassThreeStopsAtOverlapScreeningLimitAndContinuesNextTurn() async throws {
        try await assertScopedPassThreeScreensOverlap(runMode: .automatic, overlapCount: 3)
    }

    private func assertScopedPassThreeScreensOverlap(
        runMode: AudioContextualRefinementManager.RunMode, overlapCount: Int
    ) async throws {
        let signal = Self.signal()
        let savedText = RecordingLevelFixtureModel.earlierText
        let independentContext = "Previous system conversation."
        var paths: [String] = []
        var overlapRows: [AudioTranscription] = []
        for index in 0...overlapCount {
            // Each candidate has only its own nearby row within the 30-second prompt window.
            let date = start.addingTimeInterval(Double(index * 60))
            let saved = try await writer.writeFullBatch(audioData: signal, timestamp: date, source: .system)
            paths.append(saved.filePath)
            let preceding = date.addingTimeInterval(-10)
            let precedingPath = "audio/batch_\(Int64(preceding.timeIntervalSince1970 * 1000))_system_preceding.m4a"
            _ = try await seed(path: precedingPath, source: .system, pass: 1, date: preceding,
                text: index == 0 ? independentContext : savedText)
            _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: date)
            let revisionID = try await seed(path: saved.filePath, source: .system, pass: 2, date: date,
                text: savedText, confidence: 0.5)
            if index > 0 {
                let row = try await queries.getContextEntry(id: revisionID)
                overlapRows.append(try XCTUnwrap(row))
            }
        }
        let eligible = try XCTUnwrap(paths.first)
        let reader = ScriptedRecordingLevelReviewReader(queries: queries,
            steps: Array(repeating: .readSQLite, count: 8))
        let media = try refinementMedia(paths: paths, frames: signal.count / 2) { path in
            await reader.recordMediaRead(path)
        }
        let model = RecordingLevelFixtureModel()
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: media, automaticReader: { reader },
            power: { (onAC: true, lowPower: false) })
        let since = start
        let before = start.addingTimeInterval(300)
        func runTurn() async -> AudioContextualRefinementManager.RefinementResult {
            await BackgroundProcessingContext.$explicitRequest.withValue(runMode == .manual) {
                await BackgroundProcessingContext.$permit.withValue(BackgroundProcessingPermit(threadCount: 1)) {
                    await manager.processAllPendingRefinements(runMode: runMode, maxBatches: 1,
                        recentSince: since, historicalBefore: before)
                }
            }
        }

        var result = await runTurn()
        let firstSelections = await reader.reads
        let deadlines = firstSelections.compactMap(\.deadline)
        XCTAssertEqual(firstSelections.count, 3)
        XCTAssertEqual(deadlines.count, runMode == .manual ? 2 : 3)
        XCTAssertEqual(Set(deadlines).count, 1, "Extra candidates must not restart the read budget")
        let recordingDeadlines = await reader.recordingDeadlines
        let neighbourDeadlines = await reader.neighbourDeadlines
        XCTAssertEqual(Array(recordingDeadlines.dropFirst()), Array(firstSelections.dropFirst().map(\.deadline)))
        XCTAssertEqual(Array(neighbourDeadlines.dropFirst()), Array(firstSelections.dropFirst().map(\.deadline)))
        if overlapCount == 3 {
            XCTAssertEqual(result.refinedCount, 0)
            XCTAssertEqual(result.attemptedCount, 0, "An overlap check did not get as far as inference")
            XCTAssertEqual(result.skippedCount, 3)
            let mediaReads = await reader.mediaReads
            let calls = await model.calls
            XCTAssertTrue(mediaReads.isEmpty)
            XCTAssertTrue(calls.isEmpty)
            result = await runTurn()
        } else {
            XCTAssertEqual(result.skippedCount, overlapCount)
        }
        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.refinedCount, 1)
        let hits = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(hits.map(\.batchAudioPath), [eligible])
        try assertRow(try XCTUnwrap(hits.first), pass: 3, path: eligible, duration: Double(signal.count) / 32_000)

        let repeated = await runTurn()
        XCTAssertEqual(repeated.attemptedCount, 0)
        let recordingReads = await reader.recordingReads
        XCTAssertEqual(recordingReads, Array(paths.reversed()), "Each candidate is checked once")
        let mediaReads = await reader.mediaReads
        XCTAssertEqual(mediaReads, [eligible], "Only independent context can reach AAC decode")
        let calls = await model.calls
        XCTAssertEqual(calls.map(\.prompt), [independentContext])
        for original in overlapRows {
            let unchanged = try await queries.getContextEntry(id: original.id)
            XCTAssertEqual(unchanged, original, "Overlap screening preserves the saved words and flags")
        }
    }

    func testLocalContextualOmissionKeepsTheCompleteSecondPassSearchable() async throws {
        let signal = Self.signal()
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let opening = "The blue proposal is still a draft."
        let suffix = RecordingLevelFixtureModel.text
        let original = "\(opening) \(suffix)"
        _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system, pass: 1,
                           date: start.addingTimeInterval(-10), text: "Previous transcript. \(suffix)")
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        _ = try await seed(path: saved.filePath, source: .system, pass: 2, date: start, text: original, confidence: 0.5)
        let model = RecordingLevelFixtureModel()
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: try refinementMedia(path: saved.filePath, frames: signal.count / 2))

        let result = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: start.addingTimeInterval(-30))
        let calls = await model.calls
        let rows = try await queries.searchTranscriptions(query: "proposal")
        XCTAssertEqual(calls.first?.prompt, "Previous transcript.")
        XCTAssertEqual(result.refinedCount, 0)
        XCTAssertEqual(result.skippedCount, 0)
        XCTAssertEqual(result.keptCount, 1)
        XCTAssertEqual(result.deferredCount, 0)
        XCTAssertEqual(rows.first?.text, original)
        XCTAssertEqual(rows.first?.transcriptionPass, 2)
        XCTAssertEqual(rows.first?.transcriptStatus, "transcribed")
    }

    func testManualContextualPromptEchoKeepsTheSecondPassSearchable() async throws {
        let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: start, source: .system)
        let prompt = "The green contract expires soon."
        let original = RecordingLevelFixtureModel.text
        for pass in [1, 3] {
            _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system, pass: pass,
                               date: start.addingTimeInterval(-10), text: prompt)
        }
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        _ = try await seed(path: saved.filePath, source: .system, pass: 2, date: start, text: original)
        let model = RecordingLevelFixtureModel(text: "\(original) \(prompt)")
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root)

        let result = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1)
        let calls = await model.calls
        let rows = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(calls.first?.prompt, prompt)
        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.refinedCount, 0)
        XCTAssertEqual(rows.map(\.text), [original])
        XCTAssertEqual(rows.map(\.transcriptionPass), [2])
        XCTAssertEqual(rows.map(\.transcriptStatus), ["transcribed"])
    }

    func testLocalPassTwoRetainsInterruptedRecordingAndRefinesNeighbour() async throws {
        let signal = Self.signal()
        let older = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let later = start.addingTimeInterval(10)
        let newest = try await writer.writeFullBatch(audioData: signal, timestamp: later, source: .system)
        _ = try await seed(path: older.filePath, source: .system, pass: 1, date: start)
        let original = "Keep these original recorded words."
        _ = try await seed(path: newest.filePath, source: .system, pass: 1, date: later, text: original)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let model = RecordingLevelFixtureModel()
        await model.beforeReturn { permit.cancellation.cancel() }
        let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries, audioWriter: writer,
            storageRoot: root, mediaReader: try refinementMedia(paths: [newest.filePath, older.filePath], frames: signal.count / 2))
        let recentSince = start.addingTimeInterval(-30)
        let result = await BackgroundProcessingContext.$permit.withValue(permit) {
            await manager.processAllPendingRefinements(maxBatches: 1, recentSince: recentSince)
        }

        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.deferredCount, 1)
        XCTAssertEqual(result.refinedCount, 0)
        let before = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertTrue(before.isEmpty)

        let next = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: recentSince)
        XCTAssertEqual(next.refinedCount, 1)
        let improved = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(improved.map(\.batchAudioPath), [older.filePath])
        let retained = try await queries.getContextBatchEntries(batchAudioPath: newest.filePath)
        XCTAssertEqual(retained.map(\.text), [original])
        XCTAssertEqual(retained.map(\.transcriptStatus), ["transcribed"])
        XCTAssertEqual(retained.map(\.transcriptionPass), [1])

        // Once the cursor wraps, the interrupted path still cools down.
        for _ in 0..<2 {
            let coolingDown = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: recentSince)
            XCTAssertEqual(coolingDown.attemptedCount, 0)
        }
    }

    func testLocalPassThreeRetainsInterruptedRecordingAndRefinesNeighbour() async throws {
        let signal = Self.signal()
        let older = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let later = start.addingTimeInterval(10)
        let newest = try await writer.writeFullBatch(audioData: signal, timestamp: later, source: .system)
        _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system, pass: 1,
                           date: start.addingTimeInterval(-10), text: "Earlier calendar context.")
        let original = RecordingLevelFixtureModel.earlierText
        for (path, date) in [(older.filePath, start), (newest.filePath, later)] {
            _ = try await seed(path: path, source: .system, pass: 1, date: date)
            _ = try await seed(path: path, source: .system, pass: 2, date: date, text: original, confidence: 0.5)
        }
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let model = RecordingLevelFixtureModel()
        await model.beforeReturn { permit.cancellation.cancel() }
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root,
            mediaReader: try refinementMedia(paths: [newest.filePath, older.filePath], frames: signal.count / 2))
        let recentSince = start.addingTimeInterval(-30)
        // Use the bounded scheduled path with the fixture's explicit idle bypass.
        let result = await BackgroundProcessingContext.$permit.withValue(permit) {
            await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: recentSince)
        }
        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.deferredCount, 1)
        XCTAssertEqual(result.refinedCount, 0)

        let next = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: recentSince)
        XCTAssertEqual(next.refinedCount, 1)
        let improved = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(improved.map(\.batchAudioPath), [older.filePath])
        XCTAssertEqual(improved.map(\.transcriptionPass), [3])
        let retained = try await queries.searchTranscriptions(query: "fourteen").filter { $0.batchAudioPath == newest.filePath }
        XCTAssertEqual(retained.map(\.batchAudioPath), [newest.filePath])
        XCTAssertEqual(retained.map(\.text), [original])
        XCTAssertEqual(retained.map(\.transcriptionPass), [2])
        XCTAssertEqual(retained.map(\.transcriptStatus), ["transcribed"])
    }

    func testLocalReviewReportsCommitWhenPermitIsRevokedAtCommitNotification() async throws {
        let signal = Self.signal()
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        let permit = BackgroundProcessingPermit(threadCount: 1)
        let manager = AudioRefinementManager(transcriptionService: RecordingLevelFixtureModel(), transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: try refinementMedia(path: saved.filePath, frames: signal.count / 2))
        let onCommit = NotificationCenter.default.addObserver(forName: .retraceAudioTextCommitted, object: nil, queue: nil) { _ in
            guard BackgroundProcessingContext.permit?.id == permit.id else { return }
            permit.cancellation.cancel()
        }
        defer { NotificationCenter.default.removeObserver(onCommit) }

        let recentSince = start.addingTimeInterval(-30)
        let result = await BackgroundProcessingContext.$permit.withValue(permit) {
            await manager.processAllPendingRefinements(maxBatches: 1, recentSince: recentSince)
        }
        XCTAssertTrue(permit.cancellation.isCancelled)
        XCTAssertEqual(result.attemptedCount, 1)
        XCTAssertEqual(result.deferredCount, 0)
        XCTAssertEqual(result.refinedCount, 1)
        XCTAssertEqual(result.totalSentences, 1)
        let improved = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(improved.map(\.batchAudioPath), [saved.filePath])
        XCTAssertEqual(improved.map(\.transcriptionPass), [2])
    }

    func testReviewDeferralsAndPartialPagesDoNotRetireRecordings() async throws {
        let path = "audio/batch_1800000000000_system_fixture.m4a"
        _ = try await seed(path: path, source: .system, pass: 1, date: start)
        let first = try await queries.automaticRefinementCandidate(inputPass: 1,
            recentSince: start.addingTimeInterval(-1), before: nil, excluding: [])
        let row = try XCTUnwrap(first)
        var progress = AutomaticRefinementProgression()
        for _ in 0..<3 {
            XCTAssertNil(progress.take(.scanIncomplete(before: row), component: "test"))
        }
        XCTAssertNil(progress.before, "New speech gets a turn")
        XCTAssertNil(progress.take(.exhausted, component: "test"))
        XCTAssertEqual(progress.before, row, "Return to the older scan")
        XCTAssertTrue(progress.exclusions(at: .now).isEmpty)
        XCTAssertNil(progress.take(.exhausted, component: "test"))
        XCTAssertNil(progress.before)
        XCTAssertEqual(AutomaticRefinementProgression.deferralReason(AudioContextReadError.connectionBusy), "connection_busy")
        XCTAssertEqual(AutomaticRefinementProgression.deferralReason(AudioContextReadError.budgetExceeded), "read_budget_exceeded")
        XCTAssertNil(AutomaticRefinementProgression.deferralReason(AudioContextReadError.closed))
    }

    func testAutomaticReviewCooldownExpires() async throws {
        let path = "audio/batch_1800000000000_system_fixture.m4a"
        _ = try await seed(path: path, source: .system, pass: 1, date: start)
        let since = start.addingTimeInterval(-30)
        let selection = try await queries.automaticRefinementCandidate(inputPass: 1, recentSince: since, before: nil, excluding: [])
        let candidate = try XCTUnwrap(selection)
        let now = ContinuousClock.now
        var progression = AutomaticRefinementProgression()
        progression.advance(candidate, needsCooldown: true, at: now)
        XCTAssertEqual(progression.before, candidate)
        progression.reachedEnd()
        let duringCooldown = progression.exclusions(at: now.advanced(by: .seconds(119)))
        XCTAssertEqual(duringCooldown, [path])
        let afterCooldown = progression.exclusions(at: now.advanced(by: .seconds(120)))
        let retry = try await queries.automaticRefinementCandidate(
            inputPass: 1, recentSince: since, before: progression.before, excluding: afterCooldown)
        XCTAssertEqual(retry, candidate)
    }

    func testLocalContextualSkipKeepsSavedStatusAndLetsOlderAndNewerRecordingsProgress() async throws {
        let signal = Self.signal()
        let older = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: .system)
        let later = start.addingTimeInterval(60)
        let newest = try await writer.writeFullBatch(audioData: signal, timestamp: later, source: .system)
        _ = try await seed(path: "audio/batch_1799999990000_system_near.m4a", source: .system, pass: 1,
                           date: start.addingTimeInterval(-10), text: "Earlier invoice context.")
        for (path, date) in [(older.filePath, start), (newest.filePath, later)] {
            _ = try await seed(path: path, source: .system, pass: 1, date: date)
            _ = try await seed(path: path, source: .system, pass: 2, date: date,
                               text: RecordingLevelFixtureModel.earlierText, confidence: 0.5)
        }
        let model = RecordingLevelFixtureModel()
        let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: try refinementMedia(path: older.filePath, frames: signal.count / 2))
        let since = start.addingTimeInterval(-15)
        let skipped = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        XCTAssertEqual(skipped.skippedCount, 1)
        let olderTurn = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        XCTAssertEqual(olderTurn.refinedCount, 1)
        let coolingDown = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        XCTAssertEqual(coolingDown.attemptedCount, 0)
        let original = try await queries.searchTranscriptions(query: "fourteen").filter { $0.batchAudioPath == newest.filePath }
        XCTAssertEqual(original.count, 1)
        XCTAssertEqual(original.first?.batchAudioPath, newest.filePath)
        XCTAssertEqual(original.first?.transcriptStatus, "transcribed")

        let newDate = later.addingTimeInterval(60)
        let fresh = try await writer.writeFullBatch(audioData: signal, timestamp: newDate, source: .system)
        _ = try await seed(path: fresh.filePath, source: .system, pass: 1, date: newDate)
        _ = try await seed(path: fresh.filePath, source: .system, pass: 2, date: newDate, confidence: 0.5)
        let newTurn = await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        XCTAssertEqual(newTurn.skippedCount, 1)
        let calls = await model.calls
        XCTAssertEqual(calls.count, 1)
    }

    private func refinementMedia(path: String, frames: Int) throws -> AudioRefinementMediaReader {
        try refinementMedia(paths: [path], frames: frames)
    }

    private func refinementMedia(paths: [String], frames: Int,
                                 onRead: @escaping @Sendable (String) async -> Void = { _ in }) throws
        -> AudioRefinementMediaReader {
        let recordings = try Dictionary(uniqueKeysWithValues: paths.map { path in
            let bytes = try Data(contentsOf: root.appendingPathComponent(path))
            let manifest = AudioMediaManifest(nativeStoreID: UUID(), source: .system, relativePath: path,
                                              sha256: "", frameCount: Int64(frames), sourceRanges: [])
            return (path, (manifest, bytes))
        })
        return AudioRefinementMediaReader { path, _ in
            await onRead(path)
            guard let recording = recordings[path] else { throw CocoaError(.fileReadNoSuchFile) }
            return recording
        }
    }

    func testSourceConflictDuringInferenceRejectsNewPassWithoutRetiringOriginal() async throws {
        let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: start, source: .system)
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: start)
        let model = RecordingLevelFixtureModel()
        let query = try XCTUnwrap(queries)
        let date = start
        await model.beforeReturn {
            _ = try await query.insertTranscription(sessionID: nil, text: "Conflicting historical evidence.", startTime: date,
                endTime: date.addingTimeInterval(1), source: .microphone, confidence: nil, words: [],
                audioPath: saved.filePath, batchAudioPath: saved.filePath)
        }
        let refinement = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                                                audioWriter: writer, storageRoot: root)
        let completed = await refinement.processAllPendingRefinements(maxBatches: 1)
        XCTAssertEqual(completed.refinedCount, 0)
        XCTAssertEqual(completed.failedCount, 1)
        let additions = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertTrue(additions.isEmpty)
        let retained = try await queries.searchTranscriptions(query: "fourteen")
        XCTAssertEqual(retained.first?.transcriptStatus, "transcribed")
    }

    func testFailureAfterReplacementCannotRetireTheNewRecording() async throws {
        let query = try XCTUnwrap(queries)
        let date = start
        let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: date, source: .system)
        _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: date)
        let model = RecordingLevelFixtureModel()
        await model.beforeReturn {
            _ = try await query.deletePass1RecordsForBatch(batchAudioPath: saved.filePath)
            _ = try await query.insertTranscription(sessionID: nil, text: "Replacement remains eligible.", startTime: date,
                endTime: date.addingTimeInterval(2), source: .system, confidence: nil, words: [],
                audioPath: saved.filePath, batchAudioPath: saved.filePath)
            throw CocoaError(.fileReadCorruptFile)
        }
        let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: query,
                                             audioWriter: writer, storageRoot: root)
        let result = await manager.processAllPendingRefinements(maxBatches: 1)
        XCTAssertEqual(result.refinedCount, 0)
        let eligible = try await query.getDistinctBatchPathsForRefinement(limit: 1)
        XCTAssertEqual(eligible, [saved.filePath])
        let retained = try await query.searchTranscriptions(query: "replacement")
        XCTAssertEqual(retained.first?.transcriptStatus, "transcribed")
        XCTAssertEqual(retained.first?.transcriptionPass, 1)
    }

    func testSameTrackRowOrAACReplacementAndPrivacyHoldWinDuringInference() async throws {
        let query = try XCTUnwrap(queries)
        let db = try XCTUnwrap(database)
        for attempt in 0..<3 {
            let date = start.addingTimeInterval(Double(attempt * 360))
            let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: date, source: .system)
            _ = try await seed(path: saved.filePath, source: .system, pass: 1, date: date)
            let model = RecordingLevelFixtureModel()
            let hold = UUID()
            let file = root.appendingPathComponent(saved.filePath)
            switch attempt {
            case 0:
                await model.beforeReturn {
                    _ = try await query.deletePass1RecordsForBatch(batchAudioPath: saved.filePath)
                    _ = try await query.insertTranscription(sessionID: nil, text: "Same source replacement.", startTime: date,
                        endTime: date.addingTimeInterval(2), source: .system, confidence: nil, words: [],
                        audioPath: saved.filePath, batchAudioPath: saved.filePath)
                }
            case 1:
                let other = try await writer.writeFullBatch(audioData: Self.signal(frequency: 0.16),
                    timestamp: date.addingTimeInterval(10), source: .system)
                let replacement = try Data(contentsOf: root.appendingPathComponent(other.filePath))
                await model.beforeReturn { try replacement.write(to: file, options: .atomic) }
            default:
                await model.beforeReturn { _ = try await db.holdFiveMinutesOfAudio(id: hold, clickedAt: date.addingTimeInterval(1)) }
            }
            let refinement = AudioRefinementManager(transcriptionService: model, transcriptionQueries: query,
                                                    audioWriter: writer, storageRoot: root)
            let completed = await refinement.processAllPendingRefinements(maxBatches: 1)
            XCTAssertEqual(completed.refinedCount, 0)
            XCTAssertEqual(completed.failedCount, 1)
            if attempt == 2 {
                _ = try await db.cancelAudioPrivacyHold(id: hold)
                let visible = try await query.getDistinctBatchPathsForRefinement(limit: 1)
                XCTAssertEqual(visible, [saved.filePath], "The privacy reader remains usable after the hold is released")
            }
            let hits = try await query.searchTranscriptions(query: "invoices")
            XCTAssertTrue(hits.isEmpty)
            let surviving = try await query.getContextBatchEntries(batchAudioPath: saved.filePath)
            XCTAssertEqual(surviving.count, 1)
            XCTAssertEqual(surviving.first?.transcriptStatus, "transcribed")
            _ = try await query.deletePass1RecordsForBatch(batchAudioPath: saved.filePath)
        }
    }

    func testLegacyRecordingUsesAgreeingRawStartAndLeavesUnknownOrConflictingStartsIntact() async throws {
        let query = try XCTUnwrap(queries)
        let paths = ["audio/unanchored.m4a", "audio/disputed.m4a", "audio/legacy.m4a"]
        let saved = try await writer.writeFullBatch(audioData: Self.signal(), timestamp: start, source: .system)
        let target = root.appendingPathComponent(paths[2])
        try FileManager.default.moveItem(at: root.appendingPathComponent(saved.filePath), to: target)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: target)
        for (index, path) in paths.enumerated() {
            let sentenceStart = start.addingTimeInterval(Double(index) + 0.6)
            _ = try await seed(path: path, source: .system, pass: 1, date: sentenceStart)
        }
        for (index, offset) in [(1, -3.0), (1, -2.0), (2, 0.0)] {
            let rawStart = start.addingTimeInterval(offset)
            _ = try await query.insertRawBatch(startTime: rawStart, endTime: rawStart.addingTimeInterval(decoded.duration),
                source: .system, audioPath: paths[index], audioSize: saved.fileSize)
        }
        let candidates = try await query.getDistinctBatchPathsForRefinement(limit: 1)
        XCTAssertEqual(candidates, [paths[2]])
        let manager = AudioRefinementManager(transcriptionService: RecordingLevelFixtureModel(), transcriptionQueries: query,
                                             audioWriter: writer, storageRoot: root)
        let result = await manager.processAllPendingRefinements(maxBatches: 1)
        XCTAssertEqual(result.refinedCount, 1)
        let hits = try await query.searchTranscriptions(query: "invoices")
        try assertRow(try XCTUnwrap(hits.first), pass: 2, path: paths[2], duration: decoded.duration)
        for path in paths.prefix(2) {
            let entries = try await query.getContextBatchEntries(batchAudioPath: path)
            XCTAssertEqual(entries.first?.transcriptStatus, "transcribed")
        }
    }

    private func seed(path: String, source: AudioSource, pass: Int, date: Date,
                      text: String = RecordingLevelFixtureModel.earlierText, confidence: Double? = nil) async throws -> Int64 {
        try await queries.insertTranscription(sessionID: nil, text: text, startTime: date,
            endTime: date.addingTimeInterval(1), source: source, confidence: confidence, words: [], audioPath: path,
            transcriptionPass: pass, batchAudioPath: path)
    }

    private func assertRow(_ hit: AudioTranscription, pass: Int, path: String, duration: Double,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(hit.text, RecordingLevelFixtureModel.text, file: file, line: line)
        XCTAssertEqual(hit.startTime.timeIntervalSince(start), 0, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(hit.endTime.timeIntervalSince(start), duration, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(hit.source, .system, file: file, line: line)
        XCTAssertEqual(hit.transcriptionPass, pass, file: file, line: line)
        XCTAssertEqual(hit.audioPath, path, file: file, line: line)
        XCTAssertNil(hit.confidence, file: file, line: line)
    }

    private static func signal(frequency: Double = 0.09) -> Data {
        (0..<48_000).map { Int16(6000 * sin(Double($0) * frequency)) }.withUnsafeBytes { Data($0) }
    }
}

private actor ScriptedRecordingLevelReviewReader: AutomaticAudioReviewReading {
    typealias Candidate = AudioTranscriptionQueries.AutomaticRefinementCandidate
    typealias Selection = AudioTranscriptionQueries.AutomaticRefinementSelection

    enum Step: Sendable {
        case result(Selection)
        case budgetExceeded
        case cancel(BackgroundProcessingCancellation, returning: Selection)
        case readSQLite
    }

    private let queries: AudioTranscriptionQueries
    private let steps: [Step]
    private let recordingBudgetExceededAt: Int?
    private let neighbourBudgetExceededAt: Int?
    private(set) var reads: [(cursor: Candidate?, deadline: ContinuousClock.Instant?)] = []
    private(set) var recordingReads: [String] = []
    private(set) var mediaReads: [String] = []
    private(set) var recordingDeadlines: [ContinuousClock.Instant?] = []
    private(set) var neighbourDeadlines: [ContinuousClock.Instant?] = []

    init(queries: AudioTranscriptionQueries, steps: [Step], recordingBudgetExceededAt: Int? = nil,
         neighbourBudgetExceededAt: Int? = nil) {
        self.queries = queries
        self.steps = steps
        self.recordingBudgetExceededAt = recordingBudgetExceededAt
        self.neighbourBudgetExceededAt = neighbourBudgetExceededAt
    }

    func selectAutomaticRefinement(inputPass: Int, scope: AudioTranscriptionQueries.AutomaticRefinementScope,
        cursor: Candidate?, excluding: [String], requireNearbyContext: Bool) async throws -> Selection {
        let index = reads.count
        reads.append((cursor, AudioTranscriptionQueries.reviewSelectionDeadline))
        guard steps.indices.contains(index) else { throw AudioContextReadError.invalidContinuation }
        switch steps[index] {
        case .result(let result): return result
        case .budgetExceeded: throw AudioContextReadError.budgetExceeded
        case .cancel(let cancellation, let result):
            cancellation.cancel()
            return result
        case .readSQLite:
            return try await queries.selectAutomaticRefinement(inputPass: inputPass, scope: scope, cursor: cursor,
                excluding: excluding, requireNearbyContext: requireNearbyContext)
        }
    }

    func automaticRecordingForRefinement(batchAudioPath: String, inputPass: Int) async throws
        -> AudioTranscriptionQueries.RefinementRecording? {
        let index = recordingReads.count
        recordingReads.append(batchAudioPath)
        recordingDeadlines.append(AudioTranscriptionQueries.reviewSelectionDeadline)
        if index == recordingBudgetExceededAt { throw AudioContextReadError.budgetExceeded }
        return try await queries.automaticRecordingForRefinement(batchAudioPath: batchAudioPath, inputPass: inputPass)
    }

    func recordMediaRead(_ path: String) { mediaReads.append(path) }

    func automaticRefinementContext(forBatchPath: String, recording: AudioTranscriptionQueries.RefinementRecording)
        async throws -> AudioTranscriptionQueries.RefinementContext? {
        let index = neighbourDeadlines.count
        neighbourDeadlines.append(AudioTranscriptionQueries.reviewSelectionDeadline)
        if index == neighbourBudgetExceededAt { throw AudioContextReadError.budgetExceeded }
        return try await queries.automaticRefinementContext(forBatchPath: forBatchPath, recording: recording)
    }
}

private actor RecordingLevelObservations {
    private(set) var result: DetailedTranscriptionResult?
    func capture(_ value: DetailedTranscriptionResult) { result = value }
}

private actor RecordingLevelFixtureModel: TranscriptionProtocol {
    static let text = "Repeat repeat the fourteen invoices for tomorrow's planning meeting."
    static let earlierText = "Repeat repeat the fourteen for tomorrow's planning meeting."
    private let text: String
    private(set) var calls: [(bytes: Int, prompt: String?)] = []
    private var onReturn: (@Sendable () async throws -> Void)?
    private let onlyFirstWord: Bool
    init(text: String = RecordingLevelFixtureModel.text, onlyFirstWord: Bool = false) {
        self.text = text
        self.onlyFirstWord = onlyFirstWord
    }
    func beforeReturn(_ operation: @escaping @Sendable () async throws -> Void) { onReturn = operation }
    func initialize() async throws {}
    func cleanup() async {}
    func transcribe(_ audioData: Data) async throws -> TranscriptionResult { .init(text: text) }
    func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        calls.append((audioData.count, initialPrompt))
        let operation = onReturn
        onReturn = nil
        try await operation?()
        // Lexical scores can cover the words while the timing is unusable for seeking.
        let words = text.split(separator: " ").prefix(onlyFirstWord ? 1 : 64).map {
            TranscriptionWord(word: String($0), start: 0.1, end: 0.35, confidence: 0.94)
        }
        return .init(text: text, words: words, language: "en", duration: 42, wordTimingCoverage: .partial)
    }
}
