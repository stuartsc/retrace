import CryptoKit
import Foundation
import XCTest
import Database
@testable import Processing
import Shared
import Storage

final class RetainedDraftReviewIntegrationTests: XCTestCase {
    func testRecoverAPreciselyTimedInteriorExcerptFromOriginalRecordingWithoutErasingDraft() async throws {
        try await checkExcerpt(fragment: "the folder with the review team",
                               whole: "please share the folder with the review team during lunch.", timed: true)
    }

    func testHighScoresWithoutTimingCannotPresentAnExcerptAsACompleteRecording() async throws {
        try await checkExcerpt(fragment: "please review the draft today",
                               whole: "please review the draft today over lunch", timed: false)
    }

    private func checkExcerpt(fragment: String, whole: String, timed: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("interior-excerpt-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        do {
            try await database.initialize()
            let connection = await database.getConnection()
            let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            let writer = AudioSegmentWriter(storageRoot: root)
            let time = Date(timeIntervalSince1970: 1_800_000_000)
            let samples = Self.signal(frames: 64_000, frequency: 0.17)
            let saved = try await writer.writeFullBatch(audioData: samples, timestamp: time, source: .microphone)
            let file = root.appendingPathComponent(saved.filePath)
            let bytes = try Data(contentsOf: file)
            let manifest = AudioMediaManifest(nativeStoreID: try await database.activityStoreID(), source: .microphone,
                relativePath: saved.filePath, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                frameCount: 64_000, sourceRanges: [])
            let reader = AudioRefinementMediaReader { path, source in
                guard path == manifest.relativePath, source == .microphone else { throw CocoaError(.fileReadNoSuchFile) }
                return (manifest, try Data(contentsOf: file))
            }
            let raw = try await queries.insertRawBatch(startTime: time, endTime: time.addingTimeInterval(4),
                source: .microphone, audioPath: saved.filePath, audioSize: saved.fileSize)
            try await queries.updateBatchOutcome(id: raw, text: fragment, transcriptStatus: "needs_review",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
            let model = RetainedDraftReviewModel(text: whole, timed: timed)
            let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: reader)
            let stats = await manager.processAllPendingRefinements(maxBatches: 1, recentSince: time.addingTimeInterval(-1))
            XCTAssertEqual(stats.refinedCount, timed ? 1 : 0)
            let visible = try await queries.searchTranscriptions(query: "lunch")
            if timed {
                XCTAssertEqual(visible.map(\.transcriptionPass), [2])
                XCTAssertEqual(visible.map(\.text), [whole])
                XCTAssertEqual(visible.first?.batchAudioPath, saved.filePath)
            } else {
                XCTAssertTrue(visible.isEmpty)
                let savedWords = try await queries.searchTranscriptions(query: "draft")
                XCTAssertEqual(savedWords.map(\.text), [fragment])
                XCTAssertEqual(savedWords.map(\.id), [raw])
            }
            let prior = try await queries.getRetainedFirstPassEntry(id: raw)
            XCTAssertEqual(prior?.text, fragment)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            try await database.close()
            try FileManager.default.removeItem(at: root)
        } catch {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func testTerminalNativeDraftKeepsNegationUntilIndependentContextCanImproveIt() async throws {
        try await checkReviews(localDraft: false)
    }

    func testTerminalLocalDraftWithDetectedLanguageStillReceivesBothReviews() async throws {
        try await checkReviews(localDraft: true)
    }

    func testMixedSoundAndSpeechKeepsTheOriginalThroughContradictoryLaterPasses() async throws {
        try await checkLegacyShortResponse(agrees: false, timed: true, mixed: true)
    }

    func testLegacyShortResponseRequiresVerifiedAudioForBothReviews() async throws {
        try await checkLegacyShortResponse(agrees: false, timed: true)
    }

    func testLegacyShortResponseWithStrongAgreementCompletesAfterOneReview() async throws {
        try await checkLegacyShortResponse(agrees: true, timed: true)
    }

    func testLegacyShortResponseRequiresEachWordToBeConfidentAndTimedWithinTheRecording() {
        func agrees(word: String = "thanks.", start: Double = 0.3, end: Double = 0.6,
                    confidence: Double? = 0.90, language: String? = "en") -> Bool {
            let words = [TranscriptionWord(word: "No", start: 0, end: 0.3, confidence: 1),
                         TranscriptionWord(word: word, start: start, end: end, confidence: confidence)]
            let reading = DetailedTranscriptionResult(text: "No thanks.", words: words, language: language,
                                                       wordTimingCoverage: .complete)
            return LocalAudioRefinementDecode.agreesWithShortReply("No thanks.", result: reading, duration: 0.6)
        }
        XCTAssertTrue(agrees())
        XCTAssertFalse(agrees(confidence: 0.89))
        XCTAssertFalse(agrees(confidence: nil))
        XCTAssertFalse(agrees(confidence: .nan))
        XCTAssertFalse(agrees(confidence: 1.1))
        XCTAssertFalse(agrees(word: "proceed."))
        XCTAssertFalse(agrees(language: nil))
        XCTAssertFalse(agrees(start: 0.29))
        XCTAssertFalse(agrees(start: 0.6))
        XCTAssertFalse(agrees(end: 0.61))
        XCTAssertFalse(agrees(end: .nan))
    }

    func testLegacyShortResponseWithUncertainTimingStillRequestsContext() async throws {
        try await checkLegacyShortResponse(agrees: true, timed: false)
    }

    private func checkLegacyShortResponse(agrees: Bool, timed: Bool, mixed: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-short-response-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        do {
            try await exerciseLegacyShortResponse(database: database, root: root, agrees: agrees, timed: timed, mixed: mixed)
            try await database.close()
        } catch {
            try? await database.close()
            throw error
        }
    }

    private func exerciseLegacyShortResponse(database: DatabaseManager, root: URL, agrees: Bool, timed: Bool, mixed: Bool) async throws {
        try await database.initialize()
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        let queries = AudioTranscriptionQueries(db: db)
        let writer = AudioSegmentWriter(storageRoot: root)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(3)
        let source: AudioSource = .microphone
        let original = mixed ? "[music] I did not approve it. [music]" : "No thanks."
        let contradiction = "Yes, please approve the Brisbane proposal."
        let neighbour = "The committee discussed the new shipping contract."
        let flags = mixed
            ? "speech_with_caption,variant:raw,language_hint:en,attempts:1," + AudioPreparationMetadata.retainedLocalDraft
            : "short_text,variant:raw,language_hint:en,attempts:1"
        let frameCount = 48_000
        let saved = try await writer.writeFullBatch(audioData: Self.signal(frames: frameCount, frequency: 0.09),
            timestamp: start, source: source)
        let path = saved.filePath
        let file = root.appendingPathComponent(path)
        let bytes = try Data(contentsOf: file)
        let decoded = try AudioFileDecoder.decodeVerified(bytes, expectedFrames: Int64(frameCount))
        let rawID = try await queries.insertRawBatch(startTime: start, endTime: end, source: source,
            audioPath: path, audioSize: saved.fileSize)
        // The legacy short answer predates a handoff marker. A newer mixed draft requires one.
        try await queries.updateBatchOutcome(id: rawID, text: original, transcriptStatus: "needs_review",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: flags)
        let pinned = try SQLiteConnection(db: db).execute(sql: """
            UPDATE audio_captures SET pipeline_version = 9 WHERE id = \(rawID) AND audio_size > 0
            """)
        XCTAssertEqual(pinned, 1)

        let manifest = AudioMediaManifest(nativeStoreID: try await database.activityStoreID(), source: source,
            relativePath: path, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            frameCount: Int64(frameCount), sourceRanges: [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                    sampleCount: Int64(frameCount), sampleRate: 16_000, approximateOrigin: start),
                    batchStartSample: 0)
            ])
        let verified = AudioRefinementMediaReader { requestedPath, requestedSource in
            guard requestedPath == path, requestedSource == source else { throw CocoaError(.fileReadNoSuchFile) }
            return (manifest, try Data(contentsOf: file))
        }
        let missing = AudioRefinementMediaReader(authorizeLegacy: { _ in
            XCTFail("These drafts require the registered source")
        }) { _, _ in
            throw AudioRefinementMediaError.missingManifest(NativeMutationFence())
        }
        let model = RetainedDraftReviewModel(text: agrees ? original : contradiction, timed: timed)

        func reviewQuality(using reader: AudioRefinementMediaReader) async -> AudioRefinementManager.RefinementResult {
            let manager = AudioRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: reader)
            return await manager.processAllPendingRefinements(maxBatches: 1, recentSince: start)
        }

        func reviewContext(using reader: AudioRefinementMediaReader) async -> AudioContextualRefinementManager.RefinementResult {
            let manager = AudioContextualRefinementManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, storageRoot: root, mediaReader: reader)
            return await manager.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: start)
        }

        try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            let missingQuality = await reviewQuality(using: missing)
            XCTAssertEqual(missingQuality.failedCount, 1)
            let unchanged = try await queries.getRetainedFirstPassEntry(id: rawID)
            XCTAssertEqual(unchanged?.qualityFlags, flags)

            let quality = await reviewQuality(using: verified)
            XCTAssertEqual(quality.attemptedCount, 1)
            XCTAssertEqual(quality.keptCount, 1)
            XCTAssertEqual(quality.refinedCount, 0)
            let afterQuality = try await queries.getRetainedFirstPassEntry(id: rawID)
            if agrees && timed {
                XCTAssertEqual(afterQuality?.text, original)
                XCTAssertEqual(afterQuality?.qualityFlags, flags + "," + AudioPreparationMetadata.wordReview)
                let followup = await reviewQuality(using: verified)
                XCTAssertEqual(followup.attemptedCount, 0)
                return
            }
            let reviewedFlags = [flags, AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
            XCTAssertEqual(afterQuality?.text, original)
            XCTAssertEqual(afterQuality?.qualityFlags, reviewedFlags.joined(separator: ","))

            try await saveNeighbour(neighbour, source: source, start: start.addingTimeInterval(-10), writer: writer,
                queries: queries)
            let missingContext = await reviewContext(using: missing)
            XCTAssertEqual(missingContext.failedCount, 1)

            let context = await reviewContext(using: verified)
            XCTAssertEqual(context.attemptedCount, 1)
            XCTAssertEqual(context.keptCount, 1)
            XCTAssertEqual(context.refinedCount, 0)
            let retainedRow = try await queries.getRetainedFirstPassEntry(id: rawID)
            let retained = try XCTUnwrap(retainedRow)
            XCTAssertEqual(retained.text, original)
            XCTAssertEqual(retained.transcriptionPass, 1)
            XCTAssertEqual(retained.transcriptStatus, "needs_review")
            XCTAssertEqual(retained.qualityFlags, (reviewedFlags + [AudioPreparationMetadata.contextReview]).joined(separator: ","))
            XCTAssertEqual(retained.audioPath, path)
            XCTAssertNil(retained.batchAudioPath)
            let visible = try await queries.getTranscriptions(from: start, to: end)
            XCTAssertEqual(visible, [retained])
        }
        let calls = await model.calls
        XCTAssertEqual(calls.map(\.prompt), agrees && timed ? [nil] : [nil, neighbour])
        XCTAssertEqual(calls.map(\.pcm), agrees && timed ? [decoded.data] : [decoded.data, decoded.data])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testContextSubstitutionAfterRejectedQualityReviewOnFullRecording() async throws {
        try await checkContextSubstitution(retainedExcerpt: false)
    }

    func testContextSubstitutionAfterRejectedQualityReviewOnTimedExcerpt() async throws {
        try await checkContextSubstitution(retainedExcerpt: true)
    }

    func testContextSubstitutionKeepsExcerptWhenOneWordLacksTiming() async throws {
        try await checkContextSubstitution(retainedExcerpt: true, missingFinalTiming: true)
    }

    func testContextSubstitutionKeepsExcerptWhenOnlyTheRecordingSurvives() async throws {
        try await checkContextSubstitution(retainedExcerpt: true, missingInputWindow: true)
    }

    private func checkContextSubstitution(retainedExcerpt: Bool, missingFinalTiming: Bool = false,
                                          missingInputWindow: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("context-substitution-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        do {
            try await exerciseContextSubstitution(database: database, root: root, retainedExcerpt: retainedExcerpt,
                missingFinalTiming: missingFinalTiming, missingInputWindow: missingInputWindow)
            try await database.close()
            try FileManager.default.removeItem(at: root)
        } catch {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func exerciseContextSubstitution(database: DatabaseManager, root: URL, retainedExcerpt: Bool,
                                             missingFinalTiming: Bool, missingInputWindow: Bool) async throws {
        try await database.initialize()
        let connection = await database.getConnection()
        let lineage = ConversationAudioLineage()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection), conversationLineage: lineage)
        let writer = AudioSegmentWriter(storageRoot: root)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(4)
        let source: AudioSource = .microphone
        let original = "We left the velvet jacket inside the cupboard."
        let regressive = "We never left the velvet jacket inside the cupboard."
        let corrected = "We left the yellow jacket inside the cupboard."
        let neighbour = "The shipping committee has finished its quarterly agenda."
        let saved = try await writer.writeFullBatch(audioData: Self.signal(frames: 64_000, frequency: 0.17),
            timestamp: start, source: source)
        let path = saved.filePath
        let file = root.appendingPathComponent(path)
        let bytes = try Data(contentsOf: file)
        let decoded = try AudioFileDecoder.decodeVerified(bytes, expectedFrames: 64_000)
        let manifest = AudioMediaManifest(nativeStoreID: try await database.activityStoreID(), source: source,
            relativePath: path, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            frameCount: 64_000, sourceRanges: retainedExcerpt ? [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 32_000,
                    sampleCount: 64_000, sampleRate: 16_000, approximateOrigin: start.addingTimeInterval(-2)),
                      batchStartSample: 0)
            ] : [])
        let reader = AudioRefinementMediaReader { requestedPath, requestedSource in
            guard requestedPath == path, requestedSource == source else { throw CocoaError(.fileReadNoSuchFile) }
            return (manifest, try Data(contentsOf: file))
        }

        let firstID: Int64
        if retainedExcerpt {
            firstID = try await queries.insertRawBatch(startTime: start, endTime: end, source: source,
                audioPath: path, audioSize: saved.fileSize)
            // Keep the two clocks independent. Precise timestamps from the
            // new model cannot supply the enclosing window of the old words.
            if !missingInputWindow {
                lineage.register(manifest, rawID: firstID)
                let recording = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: firstID, relativePath: path,
                    encodedSHA256: manifest.sha256, frameCount: manifest.frameCount, source: source,
                    sampleRate: manifest.sampleRate, channels: 1, ranges: manifest.sourceRanges, mappingIncomplete: false))
                let draft = try XCTUnwrap(WindowedRecordingExcerpt(storeID: manifest.nativeStoreID, recording: recording,
                    text: original, expiresAt: Date().addingTimeInterval(60), lane: NativeMutationFence(), output: nil,
                    sourceWindows: [32_000..<80_000], sourceUTF8Lengths: [original.utf8.count]))
                let pending = try await queries.getOldestUntranscribedBatch()
                let published = try await queries.publishWindowedExcerpt(draft, for: XCTUnwrap(pending),
                    registeredMedia: manifest, mediaIsCurrent: { true })
                XCTAssertTrue(published)
            }
            try await queries.updateBatchOutcome(id: firstID, text: original, transcriptStatus: "needs_review",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.reviewedWindowedExcerpt)
            let windows = queries.excerptWindows(rowID: firstID, manifest: manifest, saved: original)
            XCTAssertEqual(windows, missingInputWindow ? nil : Array(repeating: 0..<48_000, count: 8))
        } else {
            firstID = try await queries.insertTranscription(sessionID: nil, text: original, startTime: start,
                endTime: end, source: source, confidence: nil, words: [], audioPath: path, transcriptionPass: 1,
                batchAudioPath: path)
        }
        let firstInput = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 1)
        XCTAssertEqual(firstInput?.isRetainedWindowedExcerpt, retainedExcerpt)

        let qualityModel = RetainedDraftReviewModel(text: regressive, timed: true)
        let quality = AudioRefinementManager(transcriptionService: qualityModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: reader)
        let second = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: start)
        XCTAssertEqual(second.attemptedCount, 1)
        XCTAssertEqual(second.keptCount, 1)
        XCTAssertEqual(second.refinedCount, 0)
        XCTAssertEqual(second.failedCount, 0)
        let qualityCalls = await qualityModel.calls
        XCTAssertEqual(qualityCalls.map(\.prompt), [nil])
        XCTAssertEqual(qualityCalls.map(\.pcm), [decoded.data])
        let afterSecond = try await queries.searchTranscriptions(query: "velvet")
        let rejected = try await queries.searchTranscriptions(query: "never")
        let pass2 = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
        XCTAssertTrue(rejected.isEmpty)
        XCTAssertNil(pass2)
        XCTAssertEqual(afterSecond.map(\.id), [firstID])
        let kept = try XCTUnwrap(afterSecond.first)
        XCTAssertEqual(kept.text, original)
        XCTAssertEqual(kept.transcriptionPass, 1)
        let qualityFlags = [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        let firstFlags = retainedExcerpt ? [AudioPreparationMetadata.reviewedWindowedExcerpt] + qualityFlags : qualityFlags
        XCTAssertEqual(kept.qualityFlags, firstFlags.joined(separator: ","))

        try await saveNeighbour(neighbour, source: source, start: start.addingTimeInterval(-10), writer: writer,
            queries: queries)
        let contextModel = RetainedDraftReviewModel(text: corrected, timed: true, missingFinalTiming: missingFinalTiming)
        let context = AudioContextualRefinementManager(transcriptionService: contextModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: reader)
        let third = await context.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: start)
        XCTAssertEqual(third.attemptedCount, 1)
        XCTAssertEqual(third.failedCount, 0)
        let contextCalls = await contextModel.calls
        XCTAssertEqual(contextCalls.map(\.prompt), [neighbour])
        XCTAssertEqual(contextCalls.map(\.pcm), [decoded.data])

        let newSearch = try await queries.searchTranscriptions(query: "yellow")
        let oldSearch = try await queries.searchTranscriptions(query: "velvet")
        let retainedRow = try await queries.getRetainedFirstPassEntry(id: firstID)
        let retained = try XCTUnwrap(retainedRow)
        XCTAssertEqual(retained.text, original)
        XCTAssertEqual(retained.source, source)
        XCTAssertEqual(retained.audioPath, path)
        XCTAssertEqual(retained.batchAudioPath, retainedExcerpt ? nil : path)
        XCTAssertEqual(retained.startTime, start)
        XCTAssertEqual(retained.endTime, end)
        let timeline = try await queries.getTranscriptions(from: start, to: end)
        if missingFinalTiming || missingInputWindow {
            XCTAssertEqual(third.keptCount, 1)
            XCTAssertEqual(third.refinedCount, 0)
            XCTAssertTrue(newSearch.isEmpty)
            XCTAssertEqual(oldSearch, [retained])
            XCTAssertEqual(timeline, [retained])
            XCTAssertEqual(retained.transcriptStatus, kept.transcriptStatus)
            XCTAssertEqual(retained.qualityFlags, (firstFlags + [AudioPreparationMetadata.contextReview]).joined(separator: ","))
        } else {
            XCTAssertEqual(third.refinedCount, 1)
            XCTAssertEqual(third.totalSentences, 1)
            XCTAssertTrue(oldSearch.isEmpty)
            XCTAssertEqual(newSearch.map(\.text), [corrected])
            XCTAssertEqual(timeline, newSearch)
            let latest = try XCTUnwrap(newSearch.first)
            XCTAssertEqual(latest.transcriptionPass, 3)
            XCTAssertEqual(latest.source, source)
            XCTAssertEqual(latest.audioPath, path)
            XCTAssertEqual(latest.batchAudioPath, path)
            XCTAssertEqual(latest.startTime, start)
            XCTAssertEqual(latest.endTime.timeIntervalSince(start), 2.34, accuracy: 0.001)
            XCTAssertEqual(retained, kept)
        }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    private func checkReviews(localDraft: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retained-draft-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = DatabaseManager(databasePath: root.appendingPathComponent("private.sqlite").path)
        do {
            try await exerciseReviews(database: database, root: root, localDraft: localDraft)
            try await database.close()
            try FileManager.default.removeItem(at: root)
        } catch {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func exerciseReviews(database: DatabaseManager, root: URL, localDraft: Bool) async throws {
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let writer = AudioSegmentWriter(storageRoot: root)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let frameCount = 48_000
        let end = start.addingTimeInterval(Double(frameCount) / 16_000)
        let since = start.addingTimeInterval(-30)
        let source: AudioSource = .microphone
        let original = "Please do not approve the twelve invoices for the Brisbane project."
        let regressive = "Please do approve the twelve revised invoices for the Brisbane project."
        let improved = "Please do not approve the twelve invoices for the Brisbane warehouse project."
        let preceding = "The shipping committee has finished its quarterly agenda."
        let signal = Self.signal(frames: frameCount, frequency: 0.09)
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: source)
        let path = saved.filePath
        let file = root.appendingPathComponent(path)
        let bytes = try Data(contentsOf: file)
        let decoded = try AudioFileDecoder.decodeVerified(bytes, expectedFrames: Int64(frameCount))
        let manifest = AudioMediaManifest(nativeStoreID: try await database.activityStoreID(), source: source,
            relativePath: path, sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            frameCount: Int64(frameCount), sourceRanges: [])
        let reader = AudioRefinementMediaReader { requestedPath, requestedSource in
            guard requestedPath == path, requestedSource == source else { throw CocoaError(.fileReadNoSuchFile) }
            return (manifest, try Data(contentsOf: file))
        }

        let rawID = try await queries.insertRawBatch(startTime: start, endTime: end, source: source,
                                                     audioPath: path, audioSize: saved.fileSize)
        let firstFlags = localDraft ? ["variant:raw", "language_hint:en", "attempts:1"]
            : [AudioPreparationMetadata.nativeFirstPassPending]
        let language = localDraft ? "nn" : nil
        try await queries.updateBatchOutcome(id: rawID, text: original, transcriptStatus: "needs_repair",
            detectedLanguage: language, audioVariant: "raw",
            qualityFlags: (firstFlags + [AudioPreparationMetadata.firstPassRepairPending]).joined(separator: ","))
        let pending = try await queries.getOldestRepairBatch()
        let terminal = try await preserveFirstPassDraft(try XCTUnwrap(pending), queries: queries, media: nil)
        XCTAssertTrue(terminal)
        let pendingCount = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pendingCount, 0)

        let qualityModel = RetainedDraftReviewModel(text: regressive)
        let quality = AudioRefinementManager(transcriptionService: qualityModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: reader)
        let second = await quality.processAllPendingRefinements(maxBatches: 1, recentSince: since)
        XCTAssertEqual(second.attemptedCount, 1)
        XCTAssertEqual(second.keptCount, 1)
        XCTAssertEqual(second.refinedCount, 0)
        XCTAssertEqual(second.failedCount, 0)
        let afterSecond = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(afterSecond.map(\.id), [rawID])
        XCTAssertEqual(afterSecond.map(\.text), [original])
        XCTAssertEqual(afterSecond.map(\.transcriptionPass), [1])
        let kept = try XCTUnwrap(afterSecond.first)
        XCTAssertEqual(kept.transcriptStatus, "needs_review")
        XCTAssertEqual(kept.source, source)
        XCTAssertEqual(kept.audioPath, path)
        XCTAssertNil(kept.batchAudioPath)
        XCTAssertEqual(kept.detectedLanguage, language)
        let provenance = localDraft ? firstFlags + ["retained_local_draft_v1"] : firstFlags
        XCTAssertEqual(Set((kept.qualityFlags ?? "").split(separator: ",").map(String.init)),
                       Set(provenance + [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]))
        let rejected = try await queries.searchTranscriptions(query: "revised")
        XCTAssertTrue(rejected.isEmpty)
        let qualityCandidates = try await queries.getDistinctBatchPathsForRefinement(limit: 1)
        XCTAssertTrue(qualityCandidates.isEmpty)

        // A confirmed row on the other track doesn't supply context for this recording.
        try await saveNeighbour("Separate system conversation about payroll.", source: .system,
            start: start.addingTimeInterval(-5), writer: writer, queries: queries)
        let contextModel = RetainedDraftReviewModel(text: improved)
        let context = AudioContextualRefinementManager(transcriptionService: contextModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: reader)
        // A scoped manual turn uses the scheduled read and decode paths without the machine power gate.
        let noContext = await context.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        let noContextCalls = await contextModel.calls
        XCTAssertEqual(noContext.attemptedCount, 0)
        XCTAssertTrue(noContextCalls.isEmpty)
        let waiting = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(waiting.map(\.qualityFlags), [kept.qualityFlags])

        try await saveNeighbour(preceding, source: source, start: start.addingTimeInterval(-10), writer: writer, queries: queries)
        let third = await context.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        XCTAssertEqual(third.attemptedCount, 1)
        XCTAssertEqual(third.refinedCount, 1)
        XCTAssertEqual(third.totalSentences, 1)
        let found = try await queries.searchTranscriptions(query: "invoices")
        let visible = try await queries.getTranscriptions(from: start, to: end)
        let latest = try XCTUnwrap(found.first)
        XCTAssertEqual(found.map(\.text), [improved])
        XCTAssertEqual(visible.map(\.id), [latest.id])
        XCTAssertEqual(latest.transcriptionPass, 3)
        XCTAssertEqual(latest.transcriptStatus, "transcribed")
        XCTAssertEqual(latest.source, source)
        XCTAssertEqual(latest.audioPath, path)
        XCTAssertEqual(latest.batchAudioPath, path)
        XCTAssertEqual(latest.startTime, start)
        XCTAssertEqual(latest.endTime, end)
        let superseded = try await queries.getContextEntry(id: rawID)
        XCTAssertNil(superseded)
        let retained = try await queries.getRetainedFirstPassEntry(id: rawID)
        XCTAssertEqual(retained?.text, original)
        XCTAssertEqual(retained?.source, source)
        XCTAssertEqual(retained?.audioPath, path)
        XCTAssertNil(retained?.batchAudioPath)
        XCTAssertEqual(retained?.qualityFlags, kept.qualityFlags)
        XCTAssertEqual(try Data(contentsOf: file), bytes)

        // New managers have empty in-memory cursors and cooldowns.
        let nextQuality = AudioRefinementManager(transcriptionService: qualityModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: reader)
        let nextContext = AudioContextualRefinementManager(transcriptionService: contextModel, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: reader)
        let secondAgain = await nextQuality.processAllPendingRefinements(maxBatches: 1, recentSince: since)
        let thirdAgain = await nextContext.processAllPendingRefinements(runMode: .manual, maxBatches: 1, recentSince: since)
        XCTAssertEqual(secondAgain.attemptedCount, 0)
        XCTAssertEqual(thirdAgain.attemptedCount, 0)
        let qualityCalls = await qualityModel.calls
        let contextCalls = await contextModel.calls
        XCTAssertEqual(qualityCalls.map(\.prompt), [nil])
        XCTAssertEqual(contextCalls.map(\.prompt), [preceding])
        XCTAssertEqual(qualityCalls.map(\.pcm), [decoded.data])
        XCTAssertEqual(contextCalls.map(\.pcm), [decoded.data])
    }

    private func saveNeighbour(_ text: String, source: AudioSource, start: Date, writer: AudioSegmentWriter,
                               queries: AudioTranscriptionQueries) async throws {
        let signal = Self.signal(frames: 16_000, frequency: 0.17)
        let saved = try await writer.writeFullBatch(audioData: signal, timestamp: start, source: source)
        for pass in [1, 3] {
            _ = try await queries.insertTranscription(sessionID: nil, text: text, startTime: start,
                endTime: start.addingTimeInterval(1), source: source, confidence: nil, words: [],
                audioPath: saved.filePath, transcriptionPass: pass, batchAudioPath: saved.filePath)
        }
    }

    private static func signal(frames: Int, frequency: Double) -> Data {
        (0..<frames).map { Int16(6_000 * sin(Double($0) * frequency)) }.withUnsafeBytes { Data($0) }
    }
}

private actor RetainedDraftReviewModel: TranscriptionProtocol {
    let text: String
    let timed: Bool
    let missingFinalTiming: Bool
    private(set) var calls: [(pcm: Data, prompt: String?)] = []

    init(text: String, timed: Bool = false, missingFinalTiming: Bool = false) {
        self.text = text
        self.timed = timed
        self.missingFinalTiming = missingFinalTiming
    }
    func initialize() async throws {}
    func cleanup() async {}
    func transcribe(_ audioData: Data) async throws -> TranscriptionResult { .init(text: text) }

    func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool,
                                  initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        calls.append((audioData, initialPrompt))
        if timed {
            let words = text.split(separator: " ").enumerated().map { index, word in
                TranscriptionWord(word: String(word), start: Double(index) * 0.3,
                                  end: Double(index) * 0.3 + 0.24, confidence: 0.97)
            }
            let timedWords = missingFinalTiming ? Array(words.dropLast()) : words
            return .init(text: text, words: timedWords, language: "en", duration: Double(audioData.count) / 32_000,
                         wordTimingCoverage: TranscriptionWordTimingCoverage.comparing(text, with: timedWords))
        }
        let words = text.split(separator: " ").map { TranscriptionWord(word: String($0), start: 0.1, end: 0.35, confidence: 0.95) }
        // Lexical confidence supports the correction, while partial timing keeps one recording-level row.
        return .init(text: text, words: words, language: "en", duration: Double(audioData.count) / 32_000,
                     wordTimingCoverage: .partial)
    }
}
