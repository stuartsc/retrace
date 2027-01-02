import CryptoKit
import Database
import Foundation
import Processing
import Shared
import SQLCipher
import Storage
import XCTest
@testable import App

/// Real AAC/SQLite surrounds an explicitly held model boundary; no capture devices or models start.
final class InstalledManualRefinementTests: XCTestCase {
    func testManualRefinementStillRunsWhilePausedAfterPipelineStop() async throws {
        let fixture = try await makeFixture()
        try await fixture.coordinator.stopPipeline(persistState: false)
        let task = Task { await fixture.coordinator.triggerRefinementNow() }
        await fulfillment(of: [fixture.entered], timeout: 5)
        let during = await fixture.governor.snapshot()
        XCTAssertTrue(during.isRunning, "Explicit refinement must admit despite zero idle time")
        XCTAssertFalse(during.processNow, "Manual ownership does not modify the global override")
        await fixture.gate.release()
        let result = await task.value
        XCTAssertEqual(result.backfillProcessed, 1)
        XCTAssertEqual(result.reviewAttempted, 1)
        XCTAssertEqual(result.totalSentencesAffected, 1)
        let pending = try await fixture.queries.getUntranscribedBatchCount()
        XCTAssertEqual(pending, 0)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: fixture.audioURL)
        XCTAssertFalse(decoded.data.isEmpty)

        let empty = await fixture.coordinator.triggerRefinementNow()
        XCTAssertEqual(empty.reviewAttempted, 0)
        XCTAssertEqual(empty.failed, 0)
        XCTAssertEqual(empty.deferred, 0)
        XCTAssertEqual(empty.retained, 0)
    }

    func testLiveSpeechInterruptsDashboardBeforeAnyMoreRecordingsAreClaimed() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.seed(at: fixture.start.addingTimeInterval(-30), seconds: 2)
        let task = Task { await fixture.coordinator.triggerRefinementNow() }
        await fulfillment(of: [fixture.entered], timeout: 5)
        await fixture.governor.livePreviewSpeechWindowArrived()
        let held = await fixture.governor.snapshot()
        XCTAssertEqual(held.activeKind, .dashboardRefresh)
        await fixture.gate.release()
        let result = await task.value
        XCTAssertEqual(result.backfillProcessed, 0)
        XCTAssertEqual(result.deferred, 1)
        XCTAssertTrue(result.interrupted)
        let pending = try await fixture.queries.getUntranscribedBatchCount()
        XCTAssertEqual(pending, 2)
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testCallerCancellationJoinsNativeWorkAndPreservesPendingRecording() async throws {
        let fixture = try await makeFixture()
        let older = try await fixture.seed(at: fixture.start.addingTimeInterval(-30), seconds: 2)
        let returned = ManualRefinementFlag()
        let task = Task {
            let result = await fixture.coordinator.triggerRefinementNow()
            await returned.mark()
            return result
        }
        await fulfillment(of: [fixture.entered], timeout: 5)
        task.cancel()
        await fulfillment(of: [fixture.cancelled], timeout: 5)
        let returnedEarly = await returned.value
        XCTAssertFalse(returnedEarly, "Cancelling a caller must still join owned native inference")
        await fixture.gate.release()
        let result = await task.value
        XCTAssertEqual(result.backfillProcessed, 0)
        XCTAssertEqual(result.reviewAttempted, 1)
        XCTAssertEqual(result.deferred, 1)
        XCTAssertTrue(result.interrupted)
        let pending = try await fixture.queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(Set(pending.map(\.audioPath)), [fixture.audioPath, older.path])
        try await assertNoPublishedText(fixture)
    }

    func testDashboardRefreshStartsNewestSpeechAndLeavesQuietAndHistoricalAudioPending() async throws {
        let fixture = try await makeFixture()
        let olderSpeech = try await fixture.seed(at: fixture.start.addingTimeInterval(-30), seconds: 2)
        let third = try await fixture.seed(at: fixture.start.addingTimeInterval(-180), seconds: 3)
        let fourth = try await fixture.seed(at: fixture.start.addingTimeInterval(-240))
        let quiet = try await fixture.seed(at: fixture.start.addingTimeInterval(10), quiet: true)
        let excerpt = try await fixture.seed(at: fixture.start.addingTimeInterval(14))
        try await fixture.queries.updateBatchOutcome(id: excerpt.id, text: Self.neighbour,
            transcriptStatus: "pending", detectedLanguage: nil, audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.windowedExcerpt)
        let historical = try await fixture.seed(at: fixture.start.addingTimeInterval(-55 * 86_400))
        try await fixture.queries.updateBatchOutcome(id: historical.id, text: Self.original,
            transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw",
            qualityFlags: AudioPreparationMetadata.firstPassRepairPending)

        let task = Task { await fixture.coordinator.triggerRefinementNow() }
        await fulfillment(of: [fixture.entered], timeout: 5)
        await fixture.gate.release()
        let result = await task.value

        XCTAssertEqual(result.backfillProcessed, 3)
        XCTAssertEqual(result.reviewAttempted, 3)
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.count, 3, "Each new recording gets one reading on refresh")
        let languageHints = await fixture.service.languageHints
        XCTAssertEqual(languageHints, ["auto", "auto", "auto"])
        let timingsRequested = await fixture.service.timingsRequested
        XCTAssertEqual(timingsRequested, [true, true, true])
        let inputSizes = await fixture.service.inputSizes
        let expectedSizes = try [fixture.audioPath, olderSpeech.path, third.path].map { path in
            try AudioFileDecoder.decodeToPCM(fileURL: fixture.root.appendingPathComponent(path)).data.count
        }
        XCTAssertEqual(inputSizes, expectedSizes, "The latest recording gets the first reading")
        let saved = try await fixture.queries.searchTranscriptions(query: "Cedar")
        XCTAssertEqual(Set(saved.compactMap(\.batchAudioPath)), [fixture.audioPath, olderSpeech.path, third.path])
        let pending = try await fixture.queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(Set(pending.map(\.id)), [historical.id, fourth.id, quiet.id, excerpt.id])
        let original = try await fixture.queries.getRetainedFirstPassEntry(id: historical.id)
        XCTAssertEqual(original?.text, Self.original)
        XCTAssertEqual(original?.transcriptStatus, "needs_repair")
        let pendingExcerpt = try await fixture.queries.getRetainedFirstPassEntry(id: excerpt.id)
        XCTAssertEqual(pendingExcerpt?.text, Self.neighbour)
    }

    func testDashboardRefreshQueuesAnUncertainRecordingForLaterRepairAfterOneReading() async throws {
        let fixture = try await makeFixture(emptyFirstPass: true)
        let task = Task { await fixture.coordinator.triggerRefinementNow() }
        await fulfillment(of: [fixture.entered], timeout: 5)
        await fixture.gate.release()
        let result = await task.value

        XCTAssertEqual(result.reviewAttempted, 1)
        XCTAssertEqual(result.backfillProcessed, 0)
        XCTAssertEqual(result.failed, 0)
        let calls = await fixture.service.calls
        XCTAssertEqual(calls.count, 1)
        let pending = try await fixture.queries.getNewestRepairBatch(recentAt: Date())
        XCTAssertEqual(pending?.audioPath, fixture.audioPath)
        XCTAssertEqual(pending?.retainedFirstPass?.text, "")
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: fixture.audioURL)
        XCTAssertFalse(decoded.data.isEmpty)
    }

    func testRecentQualityAndContextReviewsRetainSavedWordsAfterFirstPass() async throws {
        let fixture = try await makeFixture(installReviews: true)
        let originalID = try XCTUnwrap(fixture.reviewedRecordingID)
        let task = Task { await fixture.coordinator.triggerRefinementNow() }
        await fulfillment(of: [fixture.entered], timeout: 5)
        let callsBeforeFirstPass = await fixture.reviewModel.calls
        XCTAssertTrue(callsBeforeFirstPass.isEmpty)

        let concurrent = await fixture.coordinator.triggerRefinementNow()
        XCTAssertEqual(concurrent.reviewAttempted, 0)
        XCTAssertEqual(concurrent.deferred, 1)

        await fixture.gate.release()
        let result = await task.value

        let reviewed = try await fixture.queries.searchTranscriptions(query: "invoices")
        let calls = await fixture.reviewModel.calls
        XCTAssertEqual(reviewed.map(\.id), [originalID])
        XCTAssertEqual(reviewed.map(\.text), [Self.original])
        XCTAssertEqual(reviewed.map(\.transcriptionPass), [1])
        let saved = try XCTUnwrap(reviewed.first)
        let flags = Set((saved.qualityFlags ?? "").split(separator: ","))
        XCTAssertTrue(flags.contains(Substring(AudioPreparationMetadata.wordReview)))
        XCTAssertTrue(flags.contains(Substring(AudioPreparationMetadata.contextRequested)))
        XCTAssertTrue(flags.contains(Substring(AudioPreparationMetadata.contextReview)))
        XCTAssertEqual(saved.transcriptStatus, "transcribed")
        XCTAssertEqual(TranscriptPreparation.label(saved), "Reviewed · original draft kept")
        XCTAssertEqual(TranscriptPreparation.revision(saved)?.stage, .preview)
        XCTAssertEqual(TranscriptPreparation.revision(saved)?.provisional, true)
        XCTAssertEqual(calls, [nil, Self.neighbour])

        XCTAssertEqual(result.backfillProcessed, 1)
        XCTAssertEqual(result.pass2Refined, 0)
        XCTAssertEqual(result.pass3Refined, 0)
        XCTAssertEqual(result.reviewAttempted, 3)
        XCTAssertEqual(result.retained, 2)
        XCTAssertEqual(result.totalSentencesAffected, 1)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.deferred, 0)
    }

    func testExplicitContextReviewContinuesAfterAnOverlapOnlyTurn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manual-context-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        addTeardownBlock {
            try await database.close()
            try FileManager.default.removeItem(at: root)
        }
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let writer = AudioSegmentWriter(storageRoot: root)
        let samples = (0..<16_000).map { index in
            Int16(sin(2 * Double.pi * 220 * Double(index) / 16_000) * 1_000)
        }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let cutoff = Date(timeIntervalSince1970: 1_700_000_000)
        var overlapRows: [AudioTranscription] = []
        var independentRow: AudioTranscription?
        for index in 0..<4 {
            // Recent review takes the two newest recordings, then the oldest.
            // Put independent context on the remaining recording.
            let independent = index == 1
            let start = cutoff.addingTimeInterval(Double(30 + 60 * index))
            let preceding = start.addingTimeInterval(-10)
            let saved = try await writer.writeFullBatch(audioData: pcm, timestamp: start, source: .system)
            let nearby = try await writer.writeFullBatch(audioData: pcm, timestamp: preceding, source: .system)
            _ = try await queries.insertTranscription(sessionID: nil,
                text: independent ? Self.neighbour : Self.original, startTime: preceding,
                endTime: preceding.addingTimeInterval(1), source: .system, confidence: nil, words: [],
                audioPath: nearby.filePath, batchAudioPath: nearby.filePath)
            _ = try await queries.insertTranscription(sessionID: nil, text: Self.original,
                startTime: start, endTime: start.addingTimeInterval(1), source: .system, confidence: 0.5, words: [],
                audioPath: saved.filePath, batchAudioPath: saved.filePath)
            let id = try await queries.insertTranscription(sessionID: nil, text: Self.original,
                startTime: start, endTime: start.addingTimeInterval(1), source: .system, confidence: 0.5, words: [],
                audioPath: saved.filePath, transcriptionPass: 2, batchAudioPath: saved.filePath)
            let entry = try await queries.getContextEntry(id: id)
            let row = try XCTUnwrap(entry)
            if independent {
                independentRow = row
            } else {
                overlapRows.append(row)
            }
        }
        let independent = try XCTUnwrap(independentRow)
        let expectedPath = try XCTUnwrap(independent.batchAudioPath)
        let storeID = try await database.activityStoreID()
        let frames = Int64(samples.count)
        let reader = AudioRefinementMediaReader { path, source in
            guard path == expectedPath, source == .system else { throw CocoaError(.fileReadNoSuchFile) }
            let bytes = try Data(contentsOf: root.appendingPathComponent(path))
            let manifest = AudioMediaManifest(nativeStoreID: storeID, source: source, relativePath: path,
                sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                frameCount: frames, sourceRanges: [])
            return (manifest, bytes)
        }
        let model = ManualRefinementTranscriber()
        let context = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: reader)
        let reviews = ManualTranscriptReviews(quality: nil, context: context, recentSince: cutoff,
            qualityLimit: 0, contextLimit: 1)
        await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            await reviews.runTurns(upTo: 3)
        }

        let result = await reviews.result(backfill: nil)
        let calls = await model.calls
        XCTAssertEqual(result.reviewAttempted, 1)
        XCTAssertEqual(result.skipped, 3)
        XCTAssertEqual(result.retained, 1)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.deferred, 0)
        XCTAssertEqual(calls, [Self.neighbour])
        let reviewed = try await queries.getContextEntry(id: independent.id)
        XCTAssertEqual(reviewed?.text, independent.text)
        XCTAssertTrue(reviewed?.qualityFlags?.contains(AudioPreparationMetadata.wordReview) == true)
        for original in overlapRows {
            let unchanged = try await queries.getContextEntry(id: original.id)
            XCTAssertEqual(unchanged, original)
        }
    }

    func testSelectionFailureIsReportedOnceWithoutUsingAReviewSlot() async throws {
        let failedReader: AutomaticAudioReviewReader = { throw CocoaError(.fileReadCorruptFile) }
        let fixture = try await makeFixture(installReviews: true, qualityReader: failedReader)
        let task = Task { await fixture.coordinator.triggerRefinementNow() }
        await fulfillment(of: [fixture.entered], timeout: 5)
        await fixture.gate.release()

        let result = await task.value
        XCTAssertEqual(result.backfillProcessed, 1)
        XCTAssertEqual(result.reviewAttempted, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.retained, 0)
        XCTAssertEqual(result.deferred, 0)
    }

    func testBackfillQueryStepFailureIsReportedWithoutTryingInference() async throws {
        let fixture = try await makeFixture(failBackfillRead: true)

        let result = await fixture.coordinator.triggerRefinementNow()
        let calls = await fixture.service.calls
        XCTAssertEqual(result.backfillProcessed, 0)
        XCTAssertEqual(result.reviewAttempted, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.deferred, 0)
        XCTAssertTrue(calls.isEmpty)
    }

    func testHistoricalPassTwoReviewsLegacySentenceWithoutManifest() async throws {
        try await assertLegacyReview(pass: 1, media: .missing, expectedPrompt: [nil])
    }

    func testHistoricalPassThreeReviewsLegacySentenceWithoutManifest() async throws {
        try await assertLegacyReview(pass: 2, media: .missing, expectedPrompt: [Self.neighbour])
    }

    func testHistoricalReviewDoesNotFallbackForChangedManifestOrDeniedMedia() async throws {
        for pass in [1, 2] {
            try await assertLegacyReview(pass: pass, media: .changed, expectedPrompt: [])
            try await assertLegacyReview(pass: pass, media: .denied, expectedPrompt: [])
            try await assertLegacyReview(pass: pass, media: .deniedInterval, expectedPrompt: [])
        }
    }

    func testHistoricalReviewRejectsSymlinkInLegacyRecordingPath() async throws {
        try await assertLegacyReview(pass: 1, media: .symlink, expectedPrompt: [])
    }

    private enum LegacyReviewMedia: Sendable { case missing, changed, denied, deniedInterval, symlink }

    private func assertLegacyReview(pass: Int, media: LegacyReviewMedia, expectedPrompt: [String?],
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        let fixture = try await makeFixture(installReviews: true, legacyReview: (pass, media))
        let originals = try await fixture.queries.searchTranscriptions(query: "invoices")
        let dashboard = await fixture.coordinator.triggerRefinementNow()
        XCTAssertEqual(dashboard.reviewAttempted, 0, file: file, line: line)
        XCTAssertEqual(dashboard.failed, 0, file: file, line: line)
        let result = await fixture.coordinator.repairAudioHistory(from: fixture.start,
            to: fixture.start.addingTimeInterval(120))
        let calls = await fixture.reviewModel.calls
        let reviewed = try await fixture.queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(result.totalSentencesAffected, 0, file: file, line: line)
        XCTAssertEqual(calls, expectedPrompt, file: file, line: line)
        XCTAssertEqual(reviewed.map(\.id), originals.map(\.id), file: file, line: line)
        XCTAssertEqual(reviewed.map(\.text), [Self.original], file: file, line: line)
    }

    private static let original = "Please do not approve the twelve invoices for the Brisbane project."
    private static let neighbour = "The shipping committee has finished its quarterly agenda."

    private struct Fixture {
        let coordinator: AppCoordinator
        let governor: BackgroundProcessingGovernor
        let queries: AudioTranscriptionQueries
        let service: ManualRefinementTranscriber
        let reviewModel: ManualRefinementTranscriber
        let reviewedRecordingID: Int64?
        let gate: ManualRefinementGate
        let entered: XCTestExpectation
        let cancelled: XCTestExpectation
        let audioURL: URL
        let audioPath: String
        let root: URL
        let start: Date
        let writer: AudioSegmentWriter
        let pcm: Data

        func seed(at time: Date, seconds: Int = 1, quiet: Bool = false) async throws -> (id: Int64, path: String) {
            let samples = quiet ? Data(count: pcm.count * seconds) : (0..<seconds).reduce(into: Data()) { data, _ in
                data.append(pcm)
            }
            let saved = try await writer.writeFullBatch(audioData: samples, sampleRate: 16_000,
                channels: 1, timestamp: time, source: .system)
            let id = try await queries.insertRawBatch(startTime: time, endTime: time.addingTimeInterval(Double(seconds)),
                source: .system, audioPath: saved.filePath, audioSize: saved.fileSize, deferForLowEnergy: quiet)
            return (id, saved.filePath)
        }
    }

    private func makeFixture(installReviews: Bool = false, qualityReader: AutomaticAudioReviewReader? = nil,
                             failBackfillRead: Bool = false, emptyFirstPass: Bool = false,
                             legacyReview: (inputPass: Int, media: LegacyReviewMedia)? = nil) async throws -> Fixture {
        let services = ServiceContainer(inMemory: true)
        let database = await services.database
        try await database.initialize()
        let pointer = await database.getConnection()
        let connection = try XCTUnwrap(pointer)
        let queries = AudioTranscriptionQueries(db: connection)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manual-refinement-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let writer = AudioSegmentWriter(storageRoot: root)
        let samples = (0..<16_000).map { index in
            Int16(sin(2 * Double.pi * 220 * Double(index) / 16_000) * 1_000)
        }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let start = legacyReview == nil
            ? Date().addingTimeInterval(installReviews ? -3_600 : -30)
            : Date(timeIntervalSince1970: 1_700_000_000)
        let (path, size) = try await writer.writeFullBatch(audioData: pcm, sampleRate: 16_000,
            channels: 1, timestamp: start, source: .system)
        _ = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(1),
            source: .system, audioPath: path, audioSize: size)
        let entered = XCTestExpectation(description: "native inference entered")
        // Only cancellation tests wait for this independently owned expectation.
        let cancelled = XCTestExpectation(description: "native inference cancellation requested")
        let gate = ManualRefinementGate(entered: { entered.fulfill() }, cancelled: { cancelled.fulfill() })
        let service = ManualRefinementTranscriber(gate: gate, empty: emptyFirstPass)
        let governor = await services.backgroundProcessing
        await governor.updateEnvironment(.init(idleSeconds: 0))
        let backfill = AudioBackfillManager(
            transcriptionService: BackgroundTranscriptionService(service: service, governor: governor),
            transcriptionQueries: queries, audioWriter: writer, storageRoot: root)
        if legacyReview == nil { await services.installManualRefinementFixture(backfill) }
        let reviewModel = ManualRefinementTranscriber()
        var reviewedRecordingID: Int64?
        if installReviews {
            let reviewedStart: Date
            let saved: (filePath: String, fileSize: Int64)
            if legacyReview != nil {
                reviewedStart = start.addingTimeInterval(60)
                saved = try await writer.writeAudioSegment(audioData: pcm, startTime: 0, endTime: 1,
                    timestamp: reviewedStart, source: .system)
                // A sentence filename carries no batch clock in the selector. Keep the original
                // capture row that establishes the time and track for this legacy recording.
                _ = try await queries.insertRawBatch(startTime: reviewedStart, endTime: reviewedStart.addingTimeInterval(1),
                    source: .system, audioPath: saved.filePath, audioSize: saved.fileSize)
            } else {
                reviewedStart = Date().addingTimeInterval(-30)
                saved = try await writer.writeFullBatch(audioData: pcm, sampleRate: 16_000,
                    channels: 1, timestamp: reviewedStart, source: .system)
            }
            let nearbyStart = reviewedStart.addingTimeInterval(-10)
            let nearby = try await writer.writeFullBatch(audioData: pcm, sampleRate: 16_000,
                channels: 1, timestamp: nearbyStart, source: .system)
            reviewedRecordingID = try await queries.insertTranscription(sessionID: nil, text: Self.original,
                startTime: reviewedStart, endTime: reviewedStart.addingTimeInterval(1), source: .system,
                confidence: 0.98, words: [], audioPath: saved.filePath, batchAudioPath: saved.filePath)
            if legacyReview?.inputPass == 2 {
                reviewedRecordingID = try await queries.insertTranscription(sessionID: nil, text: Self.original,
                    startTime: reviewedStart, endTime: reviewedStart.addingTimeInterval(1), source: .system,
                    confidence: 0.98, words: [], audioPath: saved.filePath, transcriptionPass: 2,
                    batchAudioPath: saved.filePath, transcriptStatus: "needs_review")
            }
            for pass in [1, 3] {
                _ = try await queries.insertTranscription(sessionID: nil, text: Self.neighbour,
                    startTime: nearbyStart, endTime: nearbyStart.addingTimeInterval(1), source: .system,
                    confidence: nil, words: [], audioPath: nearby.filePath, transcriptionPass: pass,
                    batchAudioPath: nearby.filePath)
            }
            if legacyReview?.media == .symlink {
                let day = root.appendingPathComponent(saved.filePath).deletingLastPathComponent()
                let moved = root.appendingPathComponent("moved-audio")
                try FileManager.default.moveItem(at: day, to: moved)
                try FileManager.default.createSymbolicLink(at: day, withDestinationURL: moved)
            }
            let storeID = try await database.activityStoreID()
            let frameCount = Int64(samples.count)
            let reader = AudioRefinementMediaReader(authorizeLegacy: { interval in
                if legacyReview?.media == .deniedInterval, interval.duration > 0.99 {
                    throw AudioPrivacyIntervalError.conflict
                }
                try await database.requireAudioPrivacyAccess(from: interval.start.timeIntervalSince1970,
                    to: interval.end.timeIntervalSince1970)
            }) { requestedPath, source in
                guard [path, saved.filePath].contains(requestedPath), source == .system else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                let media = requestedPath == saved.filePath ? legacyReview?.media : nil
                if media == .missing || media == .deniedInterval || media == .symlink {
                    throw AudioRefinementMediaError.missingManifest(NativeMutationFence())
                }
                if media == .denied { throw AudioPrivacyIntervalError.unavailable }
                let bytes = try Data(contentsOf: root.appendingPathComponent(requestedPath))
                let manifest = AudioMediaManifest(nativeStoreID: storeID, source: media == .changed ? .microphone : source,
                    relativePath: requestedPath, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                    frameCount: frameCount, sourceRanges: [])
                return (manifest, bytes)
            }
            let inference = BackgroundTranscriptionService(service: reviewModel, governor: governor)
            let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: reader, automaticReader: qualityReader)
            let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: reader)
            await services.installManualReviewFixtures(quality: legacyReview?.inputPass == 2 ? nil : quality,
                context: legacyReview?.inputPass == 1 ? nil : context)
        }
        let coordinator = AppCoordinator(services: services)
        if failBackfillRead {
            // Override LIKE only on this private connection so the query
            // prepares normally and fails when SQLite visits the pending row.
            let status = sqlite3_create_function_v2(connection, "like", 2, SQLITE_UTF8, nil,
                { context, _, _ in sqlite3_result_error(context, "Authored query step failure", -1) },
                nil, nil, nil)
            XCTAssertEqual(status, SQLITE_OK)
        }
        addTeardownBlock {
            await gate.release()
            try? await coordinator.stopPipeline(persistState: false)
            await governor.close()
            try await database.close()
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(coordinator: coordinator, governor: governor, queries: queries, service: service,
            reviewModel: reviewModel, reviewedRecordingID: reviewedRecordingID,
            gate: gate, entered: entered, cancelled: cancelled, audioURL: root.appendingPathComponent(path),
            audioPath: path, root: root, start: start, writer: writer, pcm: pcm)
    }

    private func assertNoPublishedText(_ fixture: Fixture) async throws {
        let rows = try await fixture.queries.getTranscriptions(from: fixture.start.addingTimeInterval(-1),
            to: fixture.start.addingTimeInterval(2))
        XCTAssertTrue(rows.isEmpty, "Cancelled inference cannot publish text")
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: fixture.audioURL)
        XCTAssertGreaterThan(decoded.duration, 0.9)
        XCTAssertFalse(decoded.data.isEmpty)
        let snapshot = await fixture.governor.snapshot()
        XCTAssertFalse(snapshot.isRunning)
    }
}

private extension ServiceContainer {
    func installManualRefinementFixture(_ backfill: AudioBackfillManager) { audioBackfill = backfill }
    func installManualReviewFixtures(quality: AudioRefinementManager?, context: AudioContextualRefinementManager?) {
        audioRefinement = quality
        audioContextualRefinement = context
    }
}

private actor ManualRefinementFlag {
    private(set) var value = false
    func mark() { value = true }
}

private actor ManualRefinementGate {
    private let entered: @Sendable () -> Void
    private let cancelled: @Sendable () -> Void
    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var released = false
    init(entered: @escaping @Sendable () -> Void, cancelled: @escaping @Sendable () -> Void) {
        self.entered = entered; self.cancelled = cancelled
    }
    func hold() async {
        guard !released else { return }
        entered()
        let stream = signal.stream, onCancel = cancelled
        await withTaskCancellationHandler {
            await Task.detached { var iterator = stream.makeAsyncIterator(); _ = await iterator.next() }.value
        } onCancel: { onCancel() }
    }
    func release() { released = true; signal.continuation.yield(()); signal.continuation.finish() }
}

private actor ManualRefinementTranscriber: TranscriptionProtocol {
    let gate: ManualRefinementGate?
    let empty: Bool
    private(set) var calls: [String?] = []
    private(set) var inputSizes: [Int] = []
    private(set) var languageHints: [String?] = []
    private(set) var timingsRequested: [Bool] = []
    init(gate: ManualRefinementGate? = nil, empty: Bool = false) { self.gate = gate; self.empty = empty }
    func initialize() {}
    func cleanup() {}
    func transcribe(_ data: Data) async throws -> TranscriptionResult {
        let result = try await transcribeWithTimestamps(data, wordLevel: true, initialPrompt: nil)
        return TranscriptionResult(text: result.text, language: result.language, duration: result.duration)
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?,
                                  languageHint: String?) async throws -> DetailedTranscriptionResult {
        calls.append(initialPrompt)
        inputSizes.append(data.count)
        languageHints.append(languageHint)
        timingsRequested.append(wordLevel)
        await gate?.hold()
        let duration = Double(data.count) / 32_000
        if empty { return DetailedTranscriptionResult(text: "", words: [], language: "en", duration: duration) }
        let words = ["Cedar", "meeting", "requires", "approval", "tomorrow."]
        let timings = wordLevel ? words.enumerated().map { index, word in
            TranscriptionWord(word: word, start: Double(index) * duration / Double(words.count),
                end: Double(index + 1) * duration / Double(words.count), confidence: 0.98)
        } : []
        return DetailedTranscriptionResult(text: words.joined(separator: " "), words: timings, language: "en", duration: duration)
    }
}
