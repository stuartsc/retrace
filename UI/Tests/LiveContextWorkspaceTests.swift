import Shared
import Storage
import XCTest
@testable import App
@testable import Database
@testable import Retrace

@MainActor
final class LiveContextWorkspaceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testHistoryLoadsNewestFirstAcrossDaysAndPastFiveHundredWithoutChangingScope() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        var expected: [Int64] = []
        for index in 0..<620 {
            // Equal start/end pairs exercise the reader's final row-ID key.
            let start = now.addingTimeInterval(-Double(index / 2) * 300 - 10)
            let id = try await queries.insertTranscription(sessionID: nil, text: "Authored history item \(index)",
                startTime: start, endTime: start.addingTimeInterval(3), source: .microphone,
                confidence: nil, words: [])
            if index.isMultiple(of: 2) { expected.append(id) }
            else { expected.insert(id, at: expected.count - 1) }
        }
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            let page = try await queries.getContextPage(from: interval.start, to: interval.end,
                limit: 100, before: cursor, query: query)
            XCTAssertLessThanOrEqual(page.entries.count, 100)
            XCTAssertLessThanOrEqual(page.scannedCandidates, 512)
            return page
        }, loadScreens: { _ in .init(rows: [], hasMore: false) },
           readEntry: { try await queries.getContextEntry(id: $0) })
        model.setActive(true)
        await model.refresh(now: now)
        XCTAssertEqual(model.transcripts.map(\.id), Array(expected.prefix(100)))
        model.pauseFollowing()
        let scope = model.interval
        var requests = 0
        while model.canLoadOlder, requests < 12 {
            await model.refresh(now: now.addingTimeInterval(60), loadOlder: true)
            XCTAssertEqual(model.interval, scope, "Continuation must retain its original query scope")
            requests += 1
        }
        XCTAssertEqual(model.transcripts.map(\.id), expected)
        XCTAssertEqual(model.transcriptItems.compactMap(\.recording).map(\.id), expected,
            "Newest first is also the presented order, not just the SQL order")
        XCTAssertEqual(Set(model.transcripts.map(\.id)).count, 620)
        XCTAssertFalse(model.canLoadOlder)
        model.setActive(false)
        try await database.close()
    }

    func testLatestTranscriptTimeComesFromReadableSavedTextRatherThanPendingAudio() {
        let rows = [row(id: 1, text: "Saved text", offset: -120), row(id: 2, text: "", offset: -10)]
        XCTAssertEqual(LiveContextPresentation.latestTranscriptDate(rows), now.addingTimeInterval(-117))
        XCTAssertNil(LiveContextPresentation.latestTranscriptDate([rows[1]]))
    }

    func testCustomIntervalRejectsReversedDatesAndRecentWindowIsThirtyMinutes() {
        XCTAssertNil(LiveContextRange.custom.interval(now: now, from: now, to: now.addingTimeInterval(-10)))
        let recent = LiveContextRange.recent.interval(now: now, from: now, to: now)
        XCTAssertEqual(recent?.duration, 1_800)
        XCTAssertEqual(recent?.end, now)
    }

    func testHeldReadCannotPublishAfterCloseAndReopeningJoinsTheOldRead() async throws {
        let gate = LiveContextReadGate()
        let first = row(id: 1, text: "Saved text", offset: -10)
        let model = makeModel(loadAudio: { _, _ in
            await gate.wait()
            return AudioContextPage(entries: [first], nextCursor: nil)
        })
        model.setActive(true)
        let old = Task { await model.refresh(now: now) }
        await gate.waitUntilEntered()
        model.setActive(false)
        model.setActive(true)
        let reopened = Task { await model.refresh(now: now) }
        await Task.yield()
        XCTAssertTrue(model.transcripts.isEmpty)
        await gate.open()
        await old.value
        await reopened.value
        XCTAssertEqual(model.transcripts.map(\.id), [first.id])
        let attempts = await gate.attempts
        XCTAssertEqual(attempts, 2)
        model.setActive(false)
    }

    func testReadingHistoryKeepsVisibleRowsWhileReportingNewerSavedText() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let first = try await queries.insertTranscription(sessionID: nil, text: "Original saved text",
            startTime: now.addingTimeInterval(-100), endTime: now.addingTimeInterval(-95),
            source: .microphone, confidence: nil, words: [])
        let model = makeModel(loadAudio: { interval, cursor in
            try await queries.getContextPage(from: interval.start, to: interval.end, limit: 20, before: cursor)
        })
        model.setActive(true)
        await model.refresh(now: now)
        model.pauseFollowing()
        let pendingID = try await queries.insertRawBatch(startTime: now.addingTimeInterval(1), endTime: now.addingTimeInterval(4),
            source: .microphone, audioPath: "audio/batch_1800000001000_microphone_fixture.m4a", audioSize: 20)
        let originalPending = try await queries.getContextEntry(id: pendingID)
        XCTAssertEqual(originalPending?.transcriptStatus, "pending")
        let initialPendingCount = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(initialPendingCount, 1, "The authored fixture must be eligible for the pending queue")
        let second = try await queries.insertTranscription(sessionID: nil, text: "New saved text",
            startTime: now.addingTimeInterval(10), endTime: now.addingTimeInterval(15),
            source: .microphone, confidence: nil, words: [])
        await model.refresh(now: now.addingTimeInterval(30))
        XCTAssertEqual(model.transcripts.map(\.id), [first])
        XCTAssertEqual(model.latestTranscriptAt, now.addingTimeInterval(15))
        XCTAssertEqual(model.interval?.end, now, "The visible page and its cursor retain their original interval")
        XCTAssertTrue(model.hasNewerContent)
        model.returnToLive()
        await model.refresh(now: now.addingTimeInterval(30))
        XCTAssertEqual(model.transcripts.first?.id, second)
        XCTAssertEqual(model.transcripts.count, 3, "Pending recordings must remain visible beside prepared text")
        let pending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pending, 1, "Opening and refreshing the workspace must not start inference")
        let retainedPending = try await queries.getContextEntry(id: pendingID)
        XCTAssertTrue(LiveContextPresentation.sameRecording(try XCTUnwrap(originalPending), try XCTUnwrap(retainedPending)),
            "Opening the workspace must preserve the complete pending recording")
        model.setActive(false)
        try await database.close()
    }

    func testPinnedRecordingReceivesCorrectedWordsWithoutAddingNewArrivals() async throws {
        let first = row(id: 12, text: "The copy is reed.", offset: -20)
        let corrected = row(id: 12, text: "The copy is ready.", offset: -20)
        let incoming = row(id: 13, text: "A later conversation.", offset: 1)
        let reads = LiveContextReadCounter()
        let model = makeModel { _, _ in
            let count = await reads.recordAndReturn()
            let entries = count == 1 ? [first] : (count == 2 ? [corrected] : [incoming, corrected])
            return AudioContextPage(entries: entries, nextCursor: nil)
        }
        model.setActive(true)
        await model.refresh(now: now)
        let readingID = try XCTUnwrap(model.transcriptItems.first?.id)
        model.pauseFollowing()
        let interval = model.interval
        await model.refresh(now: now)
        XCTAssertEqual(model.transcripts.map(\.text), [corrected.text])
        XCTAssertEqual(model.transcriptItems.first?.id, readingID)
        XCTAssertFalse(model.hasNewerContent, "Revising words alone is not a new arrival")
        await model.refresh(now: now.addingTimeInterval(20))
        XCTAssertEqual(model.transcripts.map(\.text), [corrected.text])
        XCTAssertTrue(model.hasNewerContent)
        XCTAssertEqual(model.interval, interval)
        model.setActive(false)
    }

    func testReadingTheConversationOnlyLoadsScreensWhenDetailsOpens() async {
        let screens = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in .init(entries: [], nextCursor: nil) },
            loadScreens: { _ in await screens.record(); return .init(rows: [], hasMore: false) })
        model.setIncludesScreens(false)
        model.setActive(true)
        await model.refresh(now: now)
        let initial = await screens.count
        XCTAssertEqual(initial, 0)
        model.setIncludesScreens(true)
        await model.refresh(now: now)
        let opened = await screens.count
        XCTAssertEqual(opened, 1)
        model.setIncludesScreens(false)
        await model.refresh(now: now)
        let closed = await screens.count
        XCTAssertEqual(closed, 1)
        model.setActive(false)
    }

    func testPinnedRecordingRevokesReusedRowIDWithDifferentSource() async {
        let original = row(id: 12, text: "Local recording.", offset: -20)
        let other = AudioTranscription(id: original.id, sessionID: nil, text: "Other recording.",
            startTime: original.startTime, endTime: original.endTime, source: .system,
            confidence: nil, createdAt: original.createdAt)
        let reads = LiveContextReadCounter()
        let model = makeModel { _, _ in
            let count = await reads.recordAndReturn()
            return AudioContextPage(entries: [count == 1 ? original : other], nextCursor: nil)
        }
        model.setActive(true)
        await model.refresh(now: now)
        model.selectAudio(original)
        await model.refresh(now: now)
        XCTAssertTrue(model.transcriptItems.isEmpty)
        XCTAssertNil(model.selectedAudio)
        model.setActive(false)
    }

    func testPinnedWordsKeepTheirPlaceWhenTheNextPassWritesANewRowForExactlyTheSameSamples() async throws {
        let original = row(id: 5, text: "The light is blew.", offset: -20)
        let updated = row(id: 25, text: "The light is blue.", offset: -20)
        let samples = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 48_000, sampleRate: 16_000, approximateOrigin: original.startTime)
        let anchor = try XCTUnwrap(ConversationAudioAnchor(storeID: UUID(), source: .microphone,
            identity: samples, samples: 0..<48_000))
        let reads = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            let count = await reads.recordAndReturn()
            return AudioContextPage(entries: [count == 1 ? original : updated], nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readConversationAnchors: { rows in
            Dictionary(uniqueKeysWithValues: rows.map { ($0.id, anchor) })
        })
        model.setActive(true)
        await model.refresh(now: now)
        let slot = try XCTUnwrap(model.conversationReading.rows(live: []).first?.id)
        model.pauseFollowing()
        await model.refresh(now: now)
        XCTAssertEqual(model.transcripts.map(\.id), [updated.id])
        XCTAssertEqual(model.conversationReading.rows(live: []).first?.id, slot)
        XCTAssertFalse(model.hasNewerContent)
        model.setActive(false)
    }

    func testCopyPreviewContainsOnlyLoadedRowsAndDisclosesCoverage() {
        let preview = LiveContextPresentation.copyPreview(rows: [row(id: 4, text: "Authored sentence", offset: -60)],
            interval: DateInterval(start: now.addingTimeInterval(-1_800), end: now),
            hasMore: true, selectedScreen: nil)
        XCTAssertTrue(preview.contains("Authored sentence"))
        XCTAssertTrue(preview.contains("More recordings are available"))
        XCTAssertTrue(preview.contains("Speaker: unassigned"))
        XCTAssertFalse(preview.contains("Operating Brief"))
    }

    func testActionValidationRejectsDeletedSQLiteRowsAndClosedWorkspace() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        _ = try await queries.insertTranscription(sessionID: nil, text: "Only the retained recording may be copied",
            startTime: now.addingTimeInterval(-20), endTime: now.addingTimeInterval(-15),
            source: .microphone, confidence: nil, words: [])
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            try await queries.getContextPage(from: interval.start, to: interval.end, before: cursor, query: query)
        }, loadScreens: { _ in LiveContextScreenPage(rows: [], hasMore: false) },
           readEntry: { try await queries.getContextEntry(id: $0) })
        model.setActive(true)
        await model.refresh(now: now)
        let retained = model.transcripts
        let valid = await model.validateForAction(retained)
        XCTAssertTrue(valid)
        _ = try await queries.deleteTranscriptions(olderThan: now)
        let deleted = await model.validateForAction(retained)
        XCTAssertFalse(deleted)
        model.setActive(false)
        let closed = await model.validateForAction(retained)
        XCTAssertFalse(closed)
        try await database.close()
    }

    func testHeldRecordingProofDoesNotDelaySavedAudioOrScreensAndCloseRejectsLateProof() async throws {
        let gate = LiveContextReadGate()
        let saved = row(id: 41, text: "Readable before optional identity enrichment", offset: -30)
        let screenReads = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            .init(entries: [saved], nextCursor: nil)
        }, loadScreens: { _ in
            await screenReads.record()
            return .init(rows: [], hasMore: true)
        }, referenceRecordings: { _ in
            await gate.wait()
            return []
        })
        model.setActive(true)
        let refresh = Task { await model.refresh(now: now) }
        await gate.waitUntilEntered()
        XCTAssertEqual(model.transcripts.map(\.id), [saved.id], "Optional source proofs cannot withhold ordinary saved text")
        let reads = await screenReads.count
        XCTAssertEqual(reads, 1, "Screen context must be read before an optional proof can suspend")
        XCTAssertTrue(model.screensHaveMore, "The screen page must publish independently of proof enrichment")
        model.setActive(false)
        let hiddenRevision = model.transcriptRevision
        await gate.open()
        await refresh.value
        XCTAssertEqual(model.transcriptRevision, hiddenRevision, "A cancelled proof cannot publish a late projection")
        XCTAssertFalse(model.presentationReady)
    }

    func testHeldAudioReaderDoesNotStarveScreenContext() async {
        let audioGate = LiveContextReadGate(), screens = LiveContextReadCounter()
        let saved = row(id: 39, text: "Audio arrives after the screen", offset: -30)
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            await audioGate.wait()
            return .init(entries: [saved], nextCursor: nil)
        }, loadScreens: { _ in
            await screens.record()
            return .init(rows: [], hasMore: true)
        })
        model.setActive(true)
        let refresh = Task { await model.refresh(now: now) }
        await audioGate.waitUntilEntered()
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.screensHaveMore, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(model.screensHaveMore, "A held audio database read must not withhold independently available screen context")
        let count = await screens.count
        XCTAssertEqual(count, 1)
        XCTAssertTrue(model.transcripts.isEmpty)
        await audioGate.open()
        await refresh.value
        XCTAssertEqual(model.transcripts.map(\.id), [saved.id])
        model.setActive(false)
    }

    func testReadingInteractionDuringHeldRefreshCannotReplacePinnedRows() async {
        let gate = LiveContextReadGate(), reads = LiveContextReadCounter()
        let original = row(id: 51, text: "Pinned before the delayed page returns", offset: -30)
        let arrived = row(id: 52, text: "Delayed arrival", offset: -10)
        let model = makeModel(loadAudio: { _, _ in
            await reads.record()
            if await reads.count == 1 { return .init(entries: [original], nextCursor: nil) }
            await gate.wait()
            return .init(entries: [arrived, original], nextCursor: nil)
        })
        model.setActive(true)
        await model.refresh(now: now)
        let oldItems = model.transcriptItems.map(\.id)
        let pending = Task { await model.refresh(now: now.addingTimeInterval(10)) }
        await gate.waitUntilEntered()
        model.pauseFollowing()
        await gate.open()
        await pending.value
        XCTAssertFalse(model.followingLive)
        XCTAssertEqual(model.transcripts.map(\.id), [original.id])
        XCTAssertEqual(model.transcriptItems.map(\.id), oldItems, "A read admitted while following cannot replace rows after native reading input")
        model.setActive(false)
    }

    func testHeldSpeakerPageDoesNotDelaySavedAudioOrScreensAndScopeChangeRejectsLatePage() async {
        let gate = LiveContextReadGate()
        let saved = row(id: 42, text: "The screen is useful while speakers are offline", offset: -30)
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            .init(entries: [saved], nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: true) }, loadSpeakers: { _, _ in
            await gate.wait()
            return .init(items: [], nextCursor: "stale-speaker-cursor", incomplete: true)
        })
        model.setActive(true)
        let refresh = Task { await model.refresh(now: now) }
        await gate.waitUntilEntered()
        XCTAssertEqual(model.transcripts.map(\.id), [saved.id])
        XCTAssertTrue(model.screensHaveMore, "An unavailable speaker reader cannot starve the screen page")
        model.configure(range: .custom, from: now.addingTimeInterval(-5), to: now, query: "new scope")
        await gate.open()
        await refresh.value
        XCTAssertNil(model.speakerCursor, "A cancelled optional page cannot attach its cursor to the replacement interval")
        XCTAssertFalse(model.speakerCoverageIncomplete)
        XCTAssertTrue(model.transcripts.isEmpty)
        model.setActive(false)
    }

    func testResumeRetainsPinnedHistoryButWaitsForCanonicalRowsAndRemovesHiddenDeletion() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let first = try await queries.insertTranscription(sessionID: nil, text: "Retained history", startTime: now.addingTimeInterval(-100),
            endTime: now.addingTimeInterval(-95), source: .microphone, confidence: nil, words: [])
        let deleted = try await queries.insertTranscription(sessionID: nil, text: "Deleted while Settings is visible", startTime: now.addingTimeInterval(-80),
            endTime: now.addingTimeInterval(-75), source: .microphone, confidence: nil, words: [])
        let validation = LiveContextReadGate()
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, _ in
            try await queries.getContextPage(from: interval.start, to: interval.end, before: cursor)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { id in
            await validation.wait()
            return try await queries.getContextEntry(id: id)
        })
        model.setActive(true)
        await model.refresh(now: now)
        model.pauseFollowing()
        let originalInterval = model.interval
        let retained = model.transcripts.map(\.id)
        XCTAssertEqual(Set(retained), [first, deleted])
        model.setActive(false)
        XCTAssertEqual(model.transcripts.map(\.id), retained, "Hiding retains the native list's bounded reading snapshot")
        XCTAssertFalse(model.presentationReady, "Retained rows are hidden evidence until canonical revalidation")
        _ = try await queries.deleteTranscription(id: deleted)
        _ = try await queries.insertTranscription(sessionID: nil, text: "New head does not replace pinned history", startTime: now.addingTimeInterval(10),
            endTime: now.addingTimeInterval(15), source: .microphone, confidence: nil, words: [])
        model.setActive(true)
        let resumed = Task { await model.refresh(now: now.addingTimeInterval(30)) }
        await validation.waitUntilEntered()
        XCTAssertFalse(model.presentationReady, "Returning from Settings must not expose rows before the held canonical read")
        XCTAssertFalse(model.followingLive)
        await validation.open()
        await resumed.value
        XCTAssertTrue(model.presentationReady)
        XCTAssertEqual(model.transcripts.map(\.id), [first])
        XCTAssertEqual(model.interval, originalInterval)
        XCTAssertFalse(model.followingLive)
        model.setActive(false)
        try await database.close()
    }

    func testRealSQLitePassCompletionRestoresOnlyPinnedWordsAndLaterDeletionRevokesThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pinned-writer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection(), lineage = ConversationAudioLineage()
        let audio = AudioTranscriptionQueries(db: try XCTUnwrap(connection), conversationLineage: lineage)
        let store = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let changes = ContextRangePresentationService(markers: markers, validateEvidence: { _ in }, currentEpoch: { "pinned-writer" })
        let fixture = LiveContextRecordingFixture(root: root, database: database, queries: audio, storeID: store)
        let media = fixture.media(for: markers)
        let start = now.addingTimeInterval(-120), end = start.addingTimeInterval(1)
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: start)
        let (original, manifest) = try await fixture.save(Data(count: 32_000), identity: source, media: media)
        let rawID = original.id, path = original.audioPath
        lineage.register(manifest, rawID: rawID)
        let flags = [AudioPreparationMetadata.nativeFirstPassPending, AudioPreparationMetadata.firstPassRepairPending].joined(separator: ",")
        let nativeProof = manifest.hasRecoveryPCMOrigin
            ? try await fixture.verifiedRecoveryMedia(for: original, markers: markers, media: media) : nil
        let published = try await audio.updatePendingRawBatchOutcome(original, text: "Hire.",
            transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw", qualityFlags: flags,
            verifiedExcerptMedia: nativeProof, nativeSpeechRanges: [0..<16_000])
        XCTAssertTrue(published)
        let otherID = try await audio.insertTranscription(sessionID: nil, text: "Still reading.", startTime: start.addingTimeInterval(-6),
            endTime: start.addingTimeInterval(-3), source: .system, confidence: nil, words: [])
        let reads = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            await reads.record()
            return try await audio.getContextPage(from: interval.start, to: interval.end,
                limit: interval.duration > 86_400 ? 2 : 100, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { try await audio.getContextEntry(id: $0) },
           sourceChanges: { changes }, readConversationSources: { rows in
               let identity = try await database.activityStoreID()
               return (identity, lineage.anchors(for: rows, storeID: identity))
           })
        model.setActive(true)
        await model.refresh(now: now)
        let first = try XCTUnwrap(model.transcripts.first), slot = try XCTUnwrap(model.conversationReading.recordingPassageIDs[rawID])
        model.noteReadingPosition(slot)
        model.selectAudio(first)
        let pinnedInterval = model.interval
        try await database.setSourceMutationObserver { changes.invalidate($0) }
        for index in 0..<4 {
            let later = now.addingTimeInterval(Double(index + 1) * 2)
            _ = try await audio.insertTranscription(sessionID: nil, text: "Unrelated newer arrival", startTime: later,
                endTime: later.addingTimeInterval(1), source: .system, confidence: nil, words: [])
        }
        let read = try await audio.getOldestRepairBatch()
        let batch = try XCTUnwrap(read)
        let repairProof = manifest.hasRecoveryPCMOrigin
            ? try await fixture.verifiedRecoveryMedia(for: batch, markers: markers, media: media) : nil
        let completed = try await audio.completePendingRawBatch(batch, with: [(sessionID: nil, text: "Higher.",
            startTime: start, endTime: end, source: .microphone, confidence: nil, words: [.init(word: "Higher.", start: 0, end: 1)],
            audioPath: path, transcriptionPass: 1, batchAudioPath: path, transcriptStatus: "transcribed",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)], verifiedExcerptMedia: repairProof)
        XCTAssertTrue(completed)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (model.transcripts.contains { $0.id == rawID } || model.presentationReady), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(model.transcripts.contains { $0.id == rawID }, "The writer must revoke the original words before rereading")
        XCTAssertNil(model.selectedAudio)
        let priorReads = await reads.count
        await model.refresh(now: now.addingTimeInterval(30))
        let readCount = await reads.count
        XCTAssertLessThanOrEqual(readCount - priorReads, 2, "The fresh head and one bounded recovery page must suffice")
        XCTAssertEqual(model.transcripts.map(\.text), ["Higher.", "Still reading."])
        let newID = try XCTUnwrap(model.transcripts.first?.id)
        XCTAssertNotEqual(newID, rawID)
        XCTAssertEqual(model.conversationReading.recordingPassageIDs[newID], slot)
        XCTAssertEqual(model.transcripts.last?.id, otherID)
        XCTAssertEqual(model.interval, pinnedInterval)
        XCTAssertFalse(model.followingLive)
        XCTAssertTrue(model.hasNewerContent)
        let canUseRemoved = await model.validateForAction([first])
        XCTAssertFalse(canUseRemoved)
        await model.refresh(now: now.addingTimeInterval(30))
        let routineReads = await reads.count
        XCTAssertEqual(routineReads - readCount, 1, "Routine polling must not keep scanning pinned history after recovery")
        try await audio.updateTranscriptionText(id: newID, text: "A corrected passage.")
        let revisedDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.transcripts.contains(where: { $0.id == newID }), ContinuousClock.now < revisedDeadline { await Task.yield() }
        XCTAssertFalse(model.transcripts.contains { $0.id == newID }, "The verified writer update revokes its previous words")
        XCTAssertTrue(model.transcripts.contains { $0.id == otherID }, "An unrelated pinned paragraph survives a scoped edit")
        await model.refresh(now: now.addingTimeInterval(30))
        XCTAssertEqual(model.transcripts.map(\.text), ["A corrected passage.", "Still reading."])
        XCTAssertEqual(model.conversationReading.recordingPassageIDs[newID], slot)
        _ = try await audio.deleteTranscription(id: newID)
        let deletedDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.transcripts.contains(where: { $0.id == newID }), ContinuousClock.now < deletedDeadline { await Task.yield() }
        await model.refresh(now: now.addingTimeInterval(30))
        XCTAssertEqual(model.transcripts.map(\.id), [otherID], "A real deletion cannot restore text from the saved reading identity")
        model.setActive(false)
        try await database.setSourceMutationObserver(nil)
        await changes.close(); try await markers.close(); try await database.close()
    }

    #if DEBUG
    func testFiveSecondOverlapAcrossSavedPagesSurvivesReopeningAndQualityCompletion() async throws {
        try await exerciseRevisedOverlap(timedSentences: false)
    }

    func testTwoRevisedSentencesKeepBothClipsThroughRestart() async throws {
        try await exerciseRevisedOverlap(timedSentences: true)
    }

    func testRecoveryWaveRevisedSentencesKeepBothClipsThroughRestart() async throws {
        try await exerciseRevisedOverlap(timedSentences: true, forceRecovery: true)
    }

    private func exerciseRevisedOverlap(timedSentences: Bool, forceRecovery: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("conversation-overlap-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        addTeardownBlock {
            try await database.close()
            try FileManager.default.removeItem(at: root)
        }
        try await database.initialize()
        let connection = await database.getConnection()
        let lineage = ConversationAudioLineage()
        let writer = AudioTranscriptionQueries(db: try XCTUnwrap(connection), conversationLineage: lineage)
        let store = try await database.activityStoreID()
        let cataloguePath = root.appendingPathComponent("context.db").path
        let catalogue = ContextDatabase(databasePath: cataloguePath, nativeStoreID: store)
        let markers = TimelineMarkerService(factory: { catalogue })
        addTeardownBlock { try await markers.close() }
        let fixture = LiveContextRecordingFixture(root: root, database: database, queries: writer, storeID: store)
        let media = fixture.media(for: markers)
        if forceRecovery { await fixture.writer.simulateUnsupportedAACForTesting() }
        let origin = now.addingTimeInterval(-30), generation = UUID(), continuity = UUID()
        let pcm = (0..<400_000).map { Int16($0 % 1_009 - 504) }
        let earlyStart = "The kettle is ready"
        let earlyOverlap = "when the lanterns flicker beside the empty garden gate remember to bring the old paperback map."
        let earlyText = earlyStart + " " + earlyOverlap
        let lateText = "When the lanterns flicker beside the empty garden gate remember to bring the old paperback mat."
        let lane = NativeMutationFence(), feature = NativeMutationFence()
        var originals: [(batch: UntranscribedBatch, manifest: AudioMediaManifest, bytes: Data, pcm: Data)] = []
        for (index, text) in [earlyText, lateText].enumerated() {
            let startSample = index * 160_000, frameCount = 240_000
            let samples = pcm[startSample..<(startSample + frameCount)]
            let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
            let original = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                startSample: Int64(startSample), sampleCount: Int64(frameCount), sampleRate: 16_000, approximateOrigin: origin)
            let (batch, manifest) = try await fixture.save(data, identity: original, media: media)
            if forceRecovery { XCTAssertTrue(manifest.hasRecoveryPCMOrigin) }
            let url = root.appendingPathComponent(batch.audioPath)
            lineage.register(manifest, rawID: batch.id)
            let recording = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: batch.id, relativePath: batch.audioPath,
                encodedSHA256: manifest.sha256, frameCount: manifest.frameCount, source: .microphone,
                sampleRate: 16_000, channels: 1, ranges: manifest.sourceRanges, mappingIncomplete: false))
            let windows: [Range<Int64>] = index == 0 ? [88_000..<160_000, 160_000..<232_000] : [160_000..<232_000]
            let textLengths = index == 0 ? [earlyStart.utf8.count, earlyOverlap.utf8.count] : [lateText.utf8.count]
            let excerpt = try XCTUnwrap(WindowedRecordingExcerpt(storeID: store, recording: recording, text: text,
                expiresAt: .distantFuture, lane: lane, output: nil, feature: feature,
                sourceWindows: windows, sourceUTF8Lengths: textLengths))
            let recoveryProof = manifest.hasRecoveryPCMOrigin
                ? try await fixture.verifiedRecoveryMedia(for: batch, markers: markers, media: media) : nil
            let published = try await writer.publishWindowedExcerpt(excerpt, for: batch, registeredMedia: manifest,
                                                                    mediaIsCurrent: recoveryProof?.isCurrent ?? { true })
            XCTAssertTrue(published)
            originals.append((batch, manifest, try Data(contentsOf: url), data))
        }
        XCTAssertNotEqual(originals[0].bytes, originals[1].bytes)

        func assertHistory(lineage: ConversationAudioLineage, catalogue: ContextDatabase, markers: TimelineMarkerService,
                           statuses: [String], expected: [String], needsVerification: Bool = false,
                           passes: [Int] = [1, 1]) async throws {
            let reader = LiveAudioContextReader(database: database)
            addTeardownBlock { await reader.close() }
            let playbackMedia = fixture.media(for: markers)
            let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
                try await reader.getContextPage(from: interval.start, to: interval.end, limit: 1, before: cursor, query: query)
            }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { try await reader.getContextEntry(id: $0) },
               readConversationSources: { rows in
                   var anchors = lineage.anchors(for: rows, storeID: store)
                   let restored = try await catalogue.conversationRecordingAnchors(lineage.missingRecordingRequests(for: rows))
                   anchors.merge(restored) { current, _ in current }
                   return (store, anchors)
               }, verifyConversationOverlap: { candidate in
                   // The model integration supplies a deterministic receipt. The
                   // separate App verifier tests exercise the recognition boundary.
                   ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
                       checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
               })
            model.setActive(true)
            defer { model.setActive(false) }
            await model.refresh(now: now)
            XCTAssertEqual(model.transcripts.map(\.audioPath), [originals[1].manifest.relativePath])
            XCTAssertTrue(model.canLoadOlder)
            await model.loadOlderIfNeeded()
            XCTAssertEqual(model.transcripts.map(\.transcriptStatus), statuses)
            XCTAssertEqual(model.transcripts.map(\.transcriptionPass), passes)
            XCTAssertFalse(model.canLoadOlder)
            XCTAssertEqual(model.transcripts.map(\.audioPath), originals.reversed().map(\.manifest.relativePath))
            if needsVerification {
                let unverified = model.conversationReading.rows(live: [])
                XCTAssertEqual(unverified.map(\.text), model.transcripts.map(\.text))
                let pinned = try XCTUnwrap(unverified.first?.id)
                model.noteReadingPosition(pinned)
                model.noteVisibleConversationPassage(pinned, visible: true)
                try await waitForWorkspace { model.conversationReading.rows(live: []).map(\.text) == expected }
                XCTAssertEqual(model.conversationReading.rows(live: []).first?.id, pinned)
            }
            let rows = model.conversationReading.rows(live: [])
            XCTAssertEqual(rows.map(\.text), expected)
            if !needsVerification {
                let alternate = try XCTUnwrap(rows.first?.alternatives.first)
                XCTAssertEqual(alternate.otherEnding, "mat.")
                XCTAssertEqual(alternate.passage.text, lateText)
            }
            let playable = rows.flatMap { row in [row] + row.alternatives.map(\.passage) }
                .compactMap { $0.actionItem?.recording }
            XCTAssertEqual(Set(playable.map(\.id)), Set(model.transcripts.map(\.id)))
            for original in playable {
                XCTAssertEqual(original, model.transcripts.first { $0.id == original.id })
                let saved = try XCTUnwrap(originals.first { $0.manifest.relativePath == original.audioPath })
                let request = TranscriptAudioRequest(transcription: original)
                if let excerpt = request.excerpt {
                    let bytes = try await WindowedExcerptAudio.read(excerpt, storeID: store, queries: writer,
                                                                  markers: markers, media: playbackMedia)
                    XCTAssertEqual(bytes, saved.bytes)
                } else if saved.manifest.hasRecoveryPCMOrigin {
                    XCTAssertTrue(request.needsVerifiedRecording)
                    let wave = try await RecoveryAudioPlayback.read(original, root: root, database: database,
                        markers: markers, media: playbackMedia, privacy: fixture.privacy.permit())
                    XCTAssertEqual(Data(wave.dropFirst(44)), saved.pcm)
                } else {
                    let clip = try await TranscriptAudioFileResolver.resolve(request: request, storageRoot: root)
                    XCTAssertEqual(try Data(contentsOf: clip.url), saved.bytes)
                    XCTAssertEqual(clip.startTime, 0, accuracy: 0.001)
                    XCTAssertEqual(clip.endTime, 15, accuracy: 0.1)
                }
            }
            let valid = await model.validateForAction(playable)
            XCTAssertTrue(valid)
            await reader.close()
        }

        try await assertHistory(lineage: lineage, catalogue: catalogue, markers: markers,
                                statuses: ["pending", "pending"], expected: [earlyText])
        try await markers.close()
        let reopened = ContextDatabase(databasePath: cataloguePath, nativeStoreID: store)
        let reopenedMarkers = TimelineMarkerService(factory: { reopened })
        let reopenedMedia = fixture.media(for: reopenedMarkers)
        addTeardownBlock { try await reopenedMarkers.close() }
        try await reopened.initialize()
        try await assertHistory(lineage: ConversationAudioLineage(), catalogue: reopened, markers: reopenedMarkers,
                                statuses: ["pending", "pending"], expected: ["mat.", earlyText], needsVerification: true)

        let continuation = "Take the striped umbrella."
        let pending = try await writer.getUntranscribedBatches()
        for (index, original) in originals.enumerated() {
            let batch = try XCTUnwrap(pending.first { $0.id == original.batch.id })
            let verified = original.manifest.hasRecoveryPCMOrigin
                ? try await fixture.verifiedRecoveryMedia(for: batch, markers: reopenedMarkers, media: reopenedMedia)
                : UntranscribedBatch.VerifiedMedia(rowID: batch.id, manifest: original.manifest, isCurrent: { true })
            let completed = try await writer.completePendingRawBatch(batch, with: [(sessionID: nil,
                text: index == 0 ? earlyText : lateText + " " + continuation, startTime: batch.startTime, endTime: batch.endTime,
                source: .microphone, confidence: nil, words: [], audioPath: batch.audioPath, transcriptionPass: 1,
                batchAudioPath: batch.audioPath, transcriptStatus: index == 0 ? "transcribed" : "needs_review",
                detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)], verifiedExcerptMedia: verified)
            XCTAssertTrue(completed)
        }
        try await assertHistory(lineage: ConversationAudioLineage(), catalogue: reopened, markers: reopenedMarkers,
                                statuses: ["needs_review", "transcribed"], expected: ["mat. " + continuation, earlyText], needsVerification: true)

        if timedSentences {
            let phrases = ["Please sign right here.", "Take your copy home."]
            var offsets = [Int64: Double]()
            for (index, original) in originals.enumerated() {
                let batch = original.batch
                let rows: [AudioTranscriptionQueries.TranscriptionBatchRecord] = phrases.enumerated().map { position, text in
                    let offset = Double(10 - index * 10 + position * 2) + 0.5
                    let words = text.split(separator: " ").enumerated().map { i, word in
                        let begin = offset + Double(i) * 0.25
                        return TranscriptionWord(word: String(word), start: begin, end: begin + 0.25, confidence: 0.95)
                    }
                    return (nil, text, batch.startTime + offset, batch.startTime + (offset + 1), .microphone, 0.95,
                            words, batch.audioPath, 2, batch.audioPath, "transcribed", "en", "raw", nil)
                }
                let ids = try await writer.replacePass1RecordsForBatch(batchAudioPath: batch.audioPath, with: rows)
                XCTAssertEqual(ids.count, 2)
                for (id, row) in zip(ids, rows) { offsets[id] = row.startTime.timeIntervalSince(batch.startTime) }
            }
            let reader = LiveAudioContextReader(database: database)
            addTeardownBlock { await reader.close() }
            let page = try await reader.getContextPage(from: origin - 1, to: now, limit: 10, before: nil, query: nil)
            let entries = page.entries
            XCTAssertEqual(Set(entries.map(\.id)), Set(offsets.keys))
            let feed = LiveTranscriptFeed(items: entries.map { .recording($0) })
            let current = lineage.anchors(for: entries, storeID: store)
            let warm = ConversationReading(feed: feed, anchors: current)
            XCTAssertEqual(warm.rows(live: []).map(\.text), Array(phrases.reversed()))
            let fresh = ConversationAudioLineage()
            let anchors = try await reopened.conversationRecordingAnchors(fresh.missingRecordingRequests(for: entries))
            XCTAssertEqual(anchors.count, 4)
            XCTAssertTrue(anchors.values.allSatisfy { $0.recognisedRanges.isEmpty && $0.savedSentenceEnvelope != nil })
            let cold = ConversationReading(feed: feed, anchors: anchors)
            XCTAssertEqual(cold.rows(live: []).count, 4)
            XCTAssertEqual(cold.overlapCandidates.count, 2)
            let proofs = try cold.overlapCandidates.map { candidate in
                try XCTUnwrap(ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
                    checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive))
            }
            let resolved = ConversationReading(feed: feed, anchors: anchors, previous: cold, overlapProofs: proofs)
            let rows = resolved.rows(live: [])
            XCTAssertEqual(rows.map(\.text), Array(phrases.reversed()))
            let linked = rows.flatMap { [$0] + $0.alternatives.map(\.passage) }.compactMap { $0.actionItem?.recording }
            XCTAssertEqual(Set(linked.map(\.id)), Set(offsets.keys))
            for row in linked {
                let original = try XCTUnwrap(originals.first { $0.manifest.relativePath == row.audioPath })
                let offset = try XCTUnwrap(offsets[row.id])
                if original.manifest.hasRecoveryPCMOrigin {
                    XCTAssertTrue(TranscriptAudioRequest(transcription: row).needsVerifiedRecording)
                    let wave = try await RecoveryAudioPlayback.read(row, root: root, database: database,
                        markers: reopenedMarkers, media: reopenedMedia, privacy: fixture.privacy.permit())
                    let start = Int(offset * 16_000) * MemoryLayout<Int16>.size
                    let end = start + 16_000 * MemoryLayout<Int16>.size
                    XCTAssertEqual(Data(wave.dropFirst(44)), original.pcm.subdata(in: start..<end))
                } else {
                    let clip = try await TranscriptAudioFileResolver.resolve(request: .init(transcription: row), storageRoot: root)
                    XCTAssertEqual(try Data(contentsOf: clip.url), original.bytes)
                    XCTAssertEqual(clip.startTime, offset, accuracy: 0.001)
                    XCTAssertEqual(clip.endTime, offset + 1, accuracy: 0.001)
                }
            }
            return
        }

        // Product reads replace only the revised side of the join. Both a live
        // writer and a fresh reader must request proof for the new pair of IDs.
        let revisedEarly = earlyStart + " " + lateText
        for pass in [2, 3] {
            for (index, original) in originals.enumerated() {
                let batch = original.batch
                let rows: [AudioTranscriptionQueries.TranscriptionBatchRecord] = [(sessionID: nil,
                    text: index == 0 ? revisedEarly : lateText + " " + continuation, startTime: batch.startTime,
                    endTime: batch.endTime, source: .microphone, confidence: nil, words: [], audioPath: batch.audioPath,
                    transcriptionPass: pass, batchAudioPath: batch.audioPath, transcriptStatus: "transcribed",
                    detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil)]
                if pass == 2 {
                    try await writer.replacePass1RecordsForBatch(batchAudioPath: batch.audioPath, with: rows)
                } else {
                    try await writer.replacePass2RecordsForBatch(batchAudioPath: batch.audioPath, with: rows)
                }
                try await assertHistory(lineage: lineage, catalogue: reopened, markers: reopenedMarkers,
                    statuses: [pass == 2 && index == 0 ? "needs_review" : "transcribed", "transcribed"],
                    expected: [continuation, revisedEarly], needsVerification: true,
                    passes: [index == 0 ? pass - 1 : pass, pass])
            }
            try await assertHistory(lineage: ConversationAudioLineage(), catalogue: reopened, markers: reopenedMarkers,
                statuses: ["transcribed", "transcribed"], expected: [continuation, revisedEarly],
                needsVerification: true, passes: [pass, pass])
        }
    }
    #endif

    func testOverlapWorkStartsAtVisibleRowsAndCachesNegativeResults() async throws {
        let older = try overlapFixture(firstID: 1, offset: -160)
        let newer = try overlapFixture(firstID: 3, offset: -60, store: older.store)
        let rows = newer.rows + older.rows
        let anchors = older.anchors.merging(newer.anchors) { first, _ in first }
        let requests = LiveContextReadGate()
        addTeardownBlock { await requests.open() }
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in .init(entries: rows, nextCursor: nil) },
            loadScreens: { _ in .init(rows: [], hasMore: false) },
            readConversationSources: { _ in (older.store, anchors) }, verifyConversationOverlap: { candidate in
                XCTAssertEqual(candidate.earlierRowID, older.rows.last?.id)
                await requests.wait()
                return nil
            })
        model.setActive(true)
        defer { model.setActive(false) }
        await model.refresh(now: now)
        XCTAssertEqual(model.conversationReading.overlapCandidates.count, 2)
        XCTAssertEqual(model.conversationReading.rows(live: []).map(\.text), rows.map(\.text))
        try await Task.sleep(for: .milliseconds(120))
        let idleCalls = await requests.attempts
        XCTAssertEqual(idleCalls, 0)
        let olderID = try XCTUnwrap(model.conversationReading.recordingPassageIDs[older.rows[0].id])
        model.noteVisibleConversationPassage(olderID, visible: true)
        try await waitForWorkspace { await requests.attempts == 1 }
        let originalReading = model.conversationReading
        model.pauseFollowing()
        await model.refresh(now: now.addingTimeInterval(8))
        XCTAssertTrue(model.conversationReading === originalReading, "A pending check must not block or rebuild saved words")
        await requests.open()
        model.noteVisibleConversationPassage(olderID, visible: true)
        for tick in 2...4 { await model.refresh(now: now.addingTimeInterval(Double(tick * 8))) }
        try await Task.sleep(for: .milliseconds(120))
        let total = await requests.attempts
        XCTAssertEqual(total, 1)
        XCTAssertTrue(model.conversationReading === originalReading, "A completed negative must keep both readings visible")
    }

    func testAnOffscreenOrRevisedPairCannotPublishItsHeldProof() async throws {
        let fixture = try overlapFixture(firstID: 1, offset: -60)
        let revision = AudioTranscription(id: fixture.rows[0].id, sessionID: nil, text: "The umbrella is on the shelf.",
            startTime: fixture.rows[0].startTime, endTime: fixture.rows[0].endTime, source: .microphone,
            confidence: nil, createdAt: fixture.rows[0].createdAt, audioPath: fixture.rows[0].audioPath,
            batchAudioPath: fixture.rows[0].batchAudioPath)
        for hide in [true, false] {
            let requests = LiveContextReadGate(), finish = LiveContextReadGate(), loads = LiveContextReadCounter()
            addTeardownBlock { await requests.open(); await finish.open() }
            let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
                let load = await loads.recordAndReturn()
                return .init(entries: load == 1 ? fixture.rows : [revision, fixture.rows[1]], nextCursor: nil)
            }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readConversationSources: { _ in (fixture.store, fixture.anchors) },
               verifyConversationOverlap: { candidate in
                   await requests.wait()
                   XCTAssertTrue(Task.isCancelled, "A departed or revised row must cancel the pending verifier")
                   await finish.open()
                   return ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
                       checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
               })
            model.setActive(true)
            await model.refresh(now: now)
            let id = try XCTUnwrap(model.conversationReading.recordingPassageIDs[fixture.rows[0].id])
            model.noteVisibleConversationPassage(id, visible: true)
            try await waitForWorkspace { await requests.attempts == 1 }
            if hide { model.setActive(false) }
            else { await model.refresh(now: now.addingTimeInterval(8)) }
            let current = model.conversationReading
            await requests.open()
            await finish.wait()
            await Task.yield()
            XCTAssertTrue(model.conversationReading === current)
            XCTAssertEqual(model.conversationReading.rows(live: []).map(\.text),
                           hide ? fixture.rows.map(\.text) : [revision.text, fixture.rows[1].text])
            model.setActive(false)
        }
    }

    func testVisibleVerificationResumesAfterSpeechPreemptionWithoutAnotherHistoryRead() async throws {
        let fixture = try overlapFixture(firstID: 1, offset: -60)
        let requests = LiveContextReadCounter(), reads = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            await reads.record()
            return .init(entries: fixture.rows, nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readConversationSources: { _ in (fixture.store, fixture.anchors) },
           verifyConversationOverlap: { candidate in
               if await requests.recordAndReturn() == 1 { throw CancellationError() }
               return ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
                   checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
           })
        model.setActive(true)
        defer { model.setActive(false) }
        await model.refresh(now: now)
        let pinned = try XCTUnwrap(model.conversationReading.recordingPassageIDs[fixture.rows[0].id])
        model.noteReadingPosition(pinned)
        model.pauseFollowing()
        let started = ContinuousClock.now
        model.noteVisibleConversationPassage(pinned, visible: true)
        try await waitForWorkspace { await requests.count == 1 }
        XCTAssertEqual(model.conversationReading.rows(live: []).map(\.text), fixture.rows.map(\.text))
        try await waitForWorkspace(timeout: .seconds(8)) {
            model.conversationReading.rows(live: []).first?.text == "Bring a scarf."
        }
        let elapsed = started.duration(to: .now)
        let count = await reads.count
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(3))
        XCTAssertEqual(count, 1, "The quiet retry should not read the saved transcript again")
        XCTAssertEqual(model.pinnedReadingID, pinned)
        XCTAssertEqual(model.conversationReading.recordingPassageIDs[fixture.rows[0].id], pinned)
        print("Visible Conversation resumed after pre-emption in \(elapsed) without a new history read")
    }

    func testUnchangedHeadAndSpeakerPollsPreserveTheReadingAcrossEightThousandRows() async throws {
        let history: [AudioTranscription] = (0..<8_000).map { index in
            let offset = -Double(index) * 18 - 20
            return row(id: Int64(index) + 1, text: "Authored passage \(index)", offset: offset)
        }
        let reads = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            let read = await reads.recordAndReturn()
            return .init(entries: read == 1 ? history : Array(history.prefix(100)), nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) })
        model.setActive(true)
        defer { model.setActive(false) }
        await model.refresh(now: now)
        let pinned = try XCTUnwrap(model.conversationReading.recordingPassageIDs[history[4_000].id])
        model.noteReadingPosition(pinned)
        model.pauseFollowing()
        let snapshot = model.conversationReading, revision = model.transcriptRevision
        let start = ContinuousClock.now
        for tick in 1...10 { await model.refresh(now: now.addingTimeInterval(Double(tick * 8))) }
        let elapsed = start.duration(to: ContinuousClock.now)
        XCTAssertTrue(model.conversationReading === snapshot)
        XCTAssertEqual(model.transcriptRevision, revision)
        XCTAssertEqual(model.transcripts.count, 8_000)
        XCTAssertEqual(model.pinnedReadingID, pinned)
        print("Ten unchanged polls across 8,000 retained rows: \(elapsed)")
    }

    func testWholeOriginalPromotionKeepsPinnedSlotFromAnExcerpt() async throws {
        let fixture = try overlapFixture(firstID: 1, offset: -60)
        let prior = fixture.rows[1], entire = try XCTUnwrap(fixture.anchors[prior.id])
        let raw = AudioTranscription(id: prior.id, sessionID: nil, text: "A shorter draft.", startTime: prior.startTime,
            endTime: prior.endTime, source: .microphone, confidence: nil, createdAt: prior.createdAt, audioPath: prior.audioPath,
            transcriptStatus: "pending", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
        let preview = try XCTUnwrap(ConversationAudioAnchor(storeID: fixture.store, source: .microphone, identity: entire.identity,
            samples: 112_000..<184_000, requiresExactPreviewRange: true))
        let promoted = AudioTranscription(id: 93, sessionID: nil, text: "All the words from the original are available.",
            startTime: prior.startTime, endTime: prior.endTime, source: .microphone, confidence: nil, createdAt: now,
            audioPath: prior.audioPath, batchAudioPath: prior.batchAudioPath)
        let reads = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            let read = await reads.recordAndReturn()
            return .init(entries: [read == 1 ? raw : promoted], nextCursor: nil)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, readConversationSources: { rows in
            let id = rows[0].id
            return (fixture.store, [id: id == raw.id ? preview : entire])
        })
        model.setActive(true)
        defer { model.setActive(false) }
        await model.refresh(now: now)
        let pinned = try XCTUnwrap(model.conversationReading.recordingPassageIDs[raw.id])
        model.noteReadingPosition(pinned)
        model.selectAudio(raw)
        await model.refresh(now: now.addingTimeInterval(8))
        XCTAssertEqual(model.transcripts, [promoted])
        XCTAssertEqual(model.selectedAudio, promoted)
        XCTAssertEqual(model.conversationReading.recordingPassageIDs[promoted.id], pinned)
        XCTAssertEqual(model.pinnedReadingID, pinned)
    }

    func testScopedSQLiteScreenMutationPreservesPinnedTranscriptIdentityAndInterval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-scoped-mutation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let audio = try await queries.insertTranscription(sessionID: nil, text: "Reading survives OCR replacement", startTime: now.addingTimeInterval(-30),
            endTime: now.addingTimeInterval(-20), source: .microphone, confidence: nil, words: [])
        let time = now.addingTimeInterval(-25)
        let segment = try await database.insertSegment(bundleID: "test.live.scoped", startDate: time, endDate: time,
            windowName: "Authored screen", browserUrl: nil, type: 0)
        let metadata = FrameMetadata(appBundleID: "test.live.scoped", appName: "Authored", windowName: "Authored screen")
        let frame = FrameID(value: try await database.insertFrame(.init(id: .init(value: 0), timestamp: time,
            segmentID: .init(value: segment), frameIndexInSegment: 0, metadata: metadata)))
        _ = try await database.commitFrameOCR(frameID: frame, text: .init(frameID: frame, timestamp: time, regions: [], fullText: "First OCR", metadata: metadata),
            frameWidth: 100, frameHeight: 100)
        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        let changes = ContextRangePresentationService(markers: markers, validateEvidence: { _ in }, currentEpoch: { "private-fixture" })
        let sourceGeneration = UUID().uuidString
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, _ in
            try await queries.getContextPage(from: interval.start, to: interval.end, before: cursor)
        }, loadScreens: { interval in
            let rows = try await database.getFramesWithVideoInfo(from: interval.start, to: interval.end, limit: 10)
            return .init(rows: rows.map { DashboardScreenshotRow(value: $0, sourceGeneration: sourceGeneration) }, hasMore: false)
        }, readEntry: { try await queries.getContextEntry(id: $0) }, sourceChanges: { changes })
        model.setActive(true)
        await model.refresh(now: now)
        model.pauseFollowing()
        let screen = try XCTUnwrap(model.screens.first)
        model.selectScreen(screen)
        let pinnedItems = model.transcriptItems.map(\.id), pinnedInterval = model.interval
        let revision = model.sourceInvalidationRevision
        try await database.setSourceMutationObserver { changes.invalidate($0) }
        _ = try await database.commitFrameOCR(frameID: frame, text: .init(frameID: frame, timestamp: time, regions: [], fullText: "Repaired OCR", metadata: metadata),
            frameWidth: 100, frameHeight: 100)
        let deadline = ContinuousClock.now + .seconds(2)
        while model.sourceInvalidationRevision == revision, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNotEqual(model.sourceInvalidationRevision, revision, "The real SQLite mutation must reach the subscribed workspace")
        XCTAssertEqual(model.transcripts.map(\.id), [audio])
        XCTAssertEqual(model.transcriptItems.map(\.id), pinnedItems, "Replacing a screen must not recreate unrelated transcript identities")
        XCTAssertEqual(model.interval, pinnedInterval)
        XCTAssertFalse(model.followingLive)
        XCTAssertNil(model.selectedScreenID, "The superseded screen selection must be revoked immediately")
        await model.refresh(now: now)
        XCTAssertEqual(model.transcripts.map(\.id), [audio])
        model.setActive(false)
        try await database.setSourceMutationObserver(nil)
        await changes.close(); try await markers.close(); try await database.close()
    }

    func testRequiredSourceSubscriptionFailureBlocksCoreReadsAndRetryRevalidatesRetainedRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-source-admission-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let audio = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let id = try await audio.insertTranscription(sessionID: nil, text: "Canonical row before Settings", startTime: now.addingTimeInterval(-30),
            endTime: now.addingTimeInterval(-20), source: .microphone, confidence: nil, words: [])
        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        let changes = ContextRangePresentationService(markers: markers, validateEvidence: { _ in }, currentEpoch: { "private-source-admission" })
        let admission = LiveContextSourceAvailability()
        let audioReads = LiveContextReadCounter(), screenReads = LiveContextReadCounter(), canonicalReads = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, _ in
            await audioReads.record()
            return try await audio.getContextPage(from: interval.start, to: interval.end, before: cursor)
        }, loadScreens: { _ in
            await screenReads.record()
            return .init(rows: [], hasMore: false)
        }, readEntry: { id in
            await canonicalReads.record()
            return try await audio.getContextEntry(id: id)
        }, sourceChanges: {
            guard await admission.available else { throw CompanionError.unavailable }
            return changes
        })
        model.setActive(true)
        await model.refresh(now: now)
        var audioCount = await audioReads.count, screenCount = await screenReads.count
        XCTAssertEqual(audioCount, 0)
        XCTAssertEqual(screenCount, 0)
        XCTAssertFalse(model.presentationReady)
        XCTAssertNotNil(model.audioError, "Failure to install a required source observer must explain the Retry state")
        await admission.setAvailable(true)
        await model.refresh(now: now)
        XCTAssertEqual(model.transcripts.map(\.id), [id])
        XCTAssertTrue(model.presentationReady)
        model.pauseFollowing()
        model.setActive(false)
        await admission.setAvailable(false)
        _ = try await audio.deleteTranscription(id: id)
        model.setActive(true)
        await model.refresh(now: now)
        audioCount = await audioReads.count; screenCount = await screenReads.count
        XCTAssertEqual(audioCount, 1)
        XCTAssertEqual(screenCount, 1)
        XCTAssertFalse(model.presentationReady)
        XCTAssertEqual(model.transcripts.map(\.id), [id], "The bounded cache stays hidden while observer registration is unavailable")
        await admission.setAvailable(true)
        await model.refresh(now: now)
        let canonicalCount = await canonicalReads.count
        XCTAssertEqual(canonicalCount, 1, "Successful Retry must check the retained row in canonical SQLite before revealing it")
        XCTAssertTrue(model.transcripts.isEmpty)
        XCTAssertTrue(model.presentationReady)
        XCTAssertFalse(model.followingLive)
        model.setActive(false)
        await changes.close(); try await markers.close(); try await database.close()
    }

    func testRequiredSpeakerSubscriptionFailureCannotPublishAvailableCoreEvidence() async {
        let audioReads = LiveContextReadCounter(), screenReads = LiveContextReadCounter()
        let saved = row(id: 62, text: "Must remain undisclosed without required source observation", offset: -30)
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in
            await audioReads.record()
            return .init(entries: [saved], nextCursor: nil)
        }, loadScreens: { _ in
            await screenReads.record()
            return .init(rows: [], hasMore: true)
        }, speakerChanges: { throw CompanionError.unavailable })
        model.setActive(true)
        await model.refresh(now: now)
        let audioCount = await audioReads.count, screenCount = await screenReads.count
        XCTAssertEqual(audioCount, 0)
        XCTAssertEqual(screenCount, 0)
        XCTAssertTrue(model.transcripts.isEmpty)
        XCTAssertFalse(model.screensHaveMore)
        XCTAssertFalse(model.presentationReady)
        XCTAssertNotNil(model.audioError)
        model.setActive(false)
    }

    func testOlderRequestsBehindHeldHeadShareOneSQLiteContinuation() async throws {
        let fixture = try await makePaginationFixture()
        let headGate = LiveContextReadGate(), olderGate = LiveContextReadGate()
        let headCalls = LiveContextReadCounter(), olderCalls = LiveContextReadCounter()
        let olderReadStarted = expectation(description: "One continuation reaches SQLite")
        olderReadStarted.assertForOverFulfill = true
        let model = makeModel { interval, cursor in
            if cursor == nil {
                if await headCalls.recordAndReturn() == 2 { await headGate.wait() }
            } else {
                await olderCalls.record()
                olderReadStarted.fulfill()
                await olderGate.wait()
            }
            return try await fixture.queries.getContextPage(from: interval.start, to: interval.end, limit: 2, before: cursor)
        }
        model.setActive(true)
        await model.refresh(now: now)
        XCTAssertEqual(model.transcripts.map(\.id), Array(fixture.ids.prefix(2)))
        XCTAssertNotNil(model.nextCursor)
        model.pauseFollowing()
        let retainedInterval = model.interval
        let head = Task { await model.refresh(now: now.addingTimeInterval(30)) }
        await headGate.waitUntilEntered()
        let callersStarted = expectation(description: "Both older callers wait behind the head")
        callersStarted.expectedFulfillmentCount = 2
        let first = Task { callersStarted.fulfill(); await model.refresh(now: now.addingTimeInterval(30), loadOlder: true) }
        let second = Task { callersStarted.fulfill(); await model.refresh(now: now.addingTimeInterval(30), loadOlder: true) }
        await fulfillment(of: [callersStarted], timeout: 2)
        await headGate.open()
        await fulfillment(of: [olderReadStarted], timeout: 2)
        await olderGate.open()
        await head.value; await first.value; await second.value
        let continuationCount = await olderCalls.count
        XCTAssertEqual(continuationCount, 1)
        XCTAssertEqual(model.transcripts.map(\.id), Array(fixture.ids.prefix(4)))
        XCTAssertEqual(model.interval, retainedInterval)
        XCTAssertNotNil(model.nextCursor, "Duplicate older callers must not drain the remaining page")
        XCTAssertFalse(model.followingLive)
        model.setActive(false)
        try await fixture.database.close()
    }

    func testCancelledOlderFooterCannotPinTheReaderAfterReturningToLive() async throws {
        let fixture = try await makePaginationFixture()
        let model = makeModel { interval, cursor in
            try await fixture.queries.getContextPage(from: interval.start, to: interval.end, limit: 2, before: cursor)
        }
        model.setActive(true)
        await model.refresh(now: now)
        XCTAssertTrue(model.canLoadOlder)
        model.pauseFollowing()
        // A disappearing lazy footer can be cancelled before its task gets the main actor.
        let staleFooter = Task { @MainActor in await model.loadOlderIfNeeded() }
        staleFooter.cancel()
        model.returnToLive()
        await staleFooter.value
        XCTAssertTrue(model.followingLive)
        XCTAssertEqual(model.transcripts.map(\.id), Array(fixture.ids.prefix(2)))
        model.setActive(false)
        try await fixture.database.close()
    }

    func testLazyAudioHistoryContinuesWhenOptionalSpeakerReadFails() async throws {
        let fixture = try await makePaginationFixture()
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            try await fixture.queries.getContextPage(from: interval.start, to: interval.end, limit: 2, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) },
           loadSpeakers: { _, _ in throw CompanionError.unavailable })
        model.setActive(true)
        await model.refresh(now: now)
        XCTAssertNotNil(model.speakerError)
        XCTAssertEqual(model.transcripts.map(\.id), Array(fixture.ids.prefix(2)))
        await model.loadOlderIfNeeded(near: model.transcriptItems.last?.id)
        XCTAssertEqual(model.transcripts.map(\.id), Array(fixture.ids.prefix(4)),
            "Unavailable optional speaker enrichment must not block scrolling saved audio")
        model.setActive(false)
        try await fixture.database.close()
    }

    func testHidingCancelsOlderRequestWaitingBehindHeldSQLiteHead() async throws {
        let fixture = try await makePaginationFixture()
        let gate = LiveContextReadGate(), heads = LiveContextReadCounter(), olderCalls = LiveContextReadCounter()
        let model = makeModel { interval, cursor in
            if cursor == nil {
                if await heads.recordAndReturn() == 2 { await gate.wait() }
            } else { await olderCalls.record() }
            return try await fixture.queries.getContextPage(from: interval.start, to: interval.end, limit: 2, before: cursor)
        }
        model.setActive(true)
        await model.refresh(now: now)
        let retained = model.transcripts.map(\.id)
        model.pauseFollowing()
        let head = Task { await model.refresh(now: now.addingTimeInterval(30)) }
        await gate.waitUntilEntered()
        let started = expectation(description: "Older caller waits behind the head")
        let older = Task { started.fulfill(); await model.refresh(now: now.addingTimeInterval(30), loadOlder: true) }
        await fulfillment(of: [started], timeout: 2)
        model.setActive(false)
        await gate.open()
        await head.value; await older.value
        let continuationCount = await olderCalls.count
        XCTAssertEqual(continuationCount, 0)
        XCTAssertEqual(model.transcripts.map(\.id), retained)
        XCTAssertFalse(model.presentationReady)
        try await fixture.database.close()
    }

    func testEmptyIncompleteAudioScanAdvancesOnlyExplicitlyAndPreservesPinnedCoverage() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        // These completed historical recordings do not overlap the recent
        // interval. A much earlier long recording does, after the first bound.
        for index in 0..<600 {
            let start = now.addingTimeInterval(-3_600 - Double(index) * 4)
            _ = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(3),
                source: .microphone, audioPath: "audio/history-\(index).m4a", audioSize: 20)
        }
        let overlap = try await queries.insertRawBatch(startTime: now.addingTimeInterval(-7_200),
            endTime: now.addingTimeInterval(-10), source: .microphone, audioPath: "audio/long-overlap.m4a", audioSize: 20)
        let calls = LiveContextReadCounter()
        let model = makeModel { interval, cursor in
            await calls.record()
            return try await queries.getContextPage(from: interval.start, to: interval.end, limit: 2, before: cursor)
        }
        model.configure(range: .recent, from: now.addingTimeInterval(-1_800), to: now, query: "")
        model.setActive(true)
        await model.refresh(now: now)
        var count = await calls.count
        XCTAssertEqual(count, 1, "An accepted partial page cannot automatically drain older candidates")
        XCTAssertTrue(model.transcripts.isEmpty)
        XCTAssertTrue(model.audioScanIncomplete)
        XCTAssertNotNil(model.audioScanNotice)
        XCTAssertNotNil(model.nextCursor)
        XCTAssertTrue(model.canLoadOlder)
        model.pauseFollowing()
        let retainedInterval = model.interval
        // A fresh head can prove another matching page, but must not overwrite
        // the pinned empty page's incomplete scan or its continuation.
        for index in 0..<3 {
            let start = now.addingTimeInterval(-20 - Double(index) * 4)
            _ = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(3),
                source: .microphone, audioPath: "audio/new-head-\(index).m4a", audioSize: 20)
        }
        await model.refresh(now: now.addingTimeInterval(30))
        count = await calls.count
        XCTAssertEqual(count, 2)
        XCTAssertTrue(model.transcripts.isEmpty)
        XCTAssertTrue(model.audioScanIncomplete)
        XCTAssertNotNil(model.audioScanNotice)
        XCTAssertEqual(model.interval, retainedInterval)
        await model.refresh(now: now.addingTimeInterval(30), loadOlder: true)
        count = await calls.count
        XCTAssertEqual(count, 3)
        XCTAssertEqual(model.transcripts.map(\.id), [overlap])
        XCTAssertFalse(model.audioScanIncomplete)
        XCTAssertNil(model.audioScanNotice)
        XCTAssertNil(model.nextCursor)
        XCTAssertFalse(model.canLoadOlder)
        XCTAssertEqual(model.interval, retainedInterval)
        model.configure(range: .recent, from: now.addingTimeInterval(-1_800), to: now, query: "")
        XCTAssertFalse(model.audioScanIncomplete)
        model.setActive(false)
        try await database.close()
    }

    private func makePaginationFixture() async throws -> (database: DatabaseManager, queries: AudioTranscriptionQueries, ids: [Int64]) {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        var ids: [Int64] = []
        for index in 0..<6 {
            let start = now.addingTimeInterval(-10 - Double(index) * 10)
            ids.append(try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(3),
                source: .microphone, audioPath: "audio/page-\(index).m4a", audioSize: 20))
        }
        return (database, queries, ids)
    }

    func testBusyAudioAdmissionRetriesWithinOneRefreshAndPublishesRecoveredPage() async {
        let saved = row(id: 81, text: "", offset: -30)
        let script = LiveContextAudioReadScript(failures: [.connectionBusy, .connectionBusy],
            page: .init(entries: [saved], nextCursor: nil))
        let model = makeModel { _, _ in try await script.read() }
        model.setActive(true)
        await model.refresh(now: now)
        let attempts = await script.attempts
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(model.transcripts.map(\.id), [saved.id])
        XCTAssertNil(model.audioError)
        XCTAssertTrue(model.presentationReady)
        model.setActive(false)
    }

    func testBusyAudioAdmissionStopsAfterThreeAttemptsAndNextRefreshCanRecover() async {
        let saved = row(id: 82, text: "", offset: -30)
        let script = LiveContextAudioReadScript(failures: Array(repeating: .connectionBusy, count: 3),
            page: .init(entries: [saved], nextCursor: nil))
        let model = makeModel { _, _ in try await script.read() }
        model.setActive(true)
        await model.refresh(now: now)
        let attempts = await script.attempts
        XCTAssertEqual(attempts, 3)
        XCTAssertTrue(model.transcripts.isEmpty)
        XCTAssertEqual(model.audioError, "Saved audio is temporarily busy. Retry in a moment.")
        await model.refresh(now: now)
        let recoveredAttempts = await script.attempts
        XCTAssertEqual(recoveredAttempts, 4)
        XCTAssertEqual(model.transcripts.map(\.id), [saved.id])
        XCTAssertNil(model.audioError)
        model.setActive(false)
    }

    func testNonBusyAudioFailuresAreReportedWithoutRetry() async {
        let cases: [(AudioContextReadError, String)] = [
            (.budgetExceeded, "This audio read exceeded its time limit. Retry or choose a narrower interval."),
            (.invalidContinuation, "This audio page is no longer available. Return to live or choose another interval."),
            (.closed, "The audio reader is unavailable. Retry when the library is ready.")
        ]
        for (failure, message) in cases {
            let script = LiveContextAudioReadScript(failures: [failure], page: .init(entries: [], nextCursor: nil))
            let model = makeModel { _, _ in try await script.read() }
            model.setActive(true)
            await model.refresh(now: now)
            let attempts = await script.attempts
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(model.audioError, message)
            model.setActive(false)
        }
    }

    func testHidingDuringBusyAudioBackoffCancelsRetryAndLatePublication() async {
        let saved = row(id: 83, text: "", offset: -30)
        let script = LiveContextAudioReadScript(failures: [.connectionBusy],
            page: .init(entries: [saved], nextCursor: nil))
        let model = makeModel { _, _ in try await script.read() }
        model.setActive(true)
        let refreshing = Task { await model.refresh(now: now) }
        await script.waitUntilAttempted()
        model.setActive(false)
        await refreshing.value
        let attempts = await script.attempts
        XCTAssertEqual(attempts, 1, "Cancellation during admission backoff must prevent a second database read")
        XCTAssertTrue(model.transcripts.isEmpty)
        XCTAssertNil(model.audioError)
        XCTAssertFalse(model.presentationReady)
    }

    func testTextCommitWakeAfterAReadSnapshotFetchesNewCanonicalTextWithoutPolling() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let time = Date().addingTimeInterval(-60)
        let initialID = try await queries.insertTranscription(sessionID: nil, text: "First authored sentence",
            startTime: time, endTime: time.addingTimeInterval(3), source: .microphone, confidence: nil, words: [])
        let gate = LiveContextReadGate(), counter = LiveContextReadCounter()
        let model = LiveContextWorkspaceModel(loadAudio: { interval, cursor, query in
            let attempt = await counter.recordAndReturn()
            let page = try await queries.getContextPage(from: interval.start, to: interval.end,
                limit: 100, before: cursor, query: query)
            if attempt == 1 { await gate.wait() }
            return page
        }, loadScreens: { _ in .init(rows: [], hasMore: false) },
           readEntry: { try await queries.getContextEntry(id: $0) })
        model.setActive(true)
        let initial = Task { await model.refresh() }
        await gate.waitUntilEntered()
        let newID = try await queries.insertTranscription(sessionID: nil, text: "Newly committed authored sentence",
            startTime: time.addingTimeInterval(10), endTime: time.addingTimeInterval(13),
            source: .microphone, confidence: nil, words: [])
        for _ in 0..<20 { model.audioTextCommitted() }
        // Ensure the event has joined the held old snapshot before releasing it.
        try await Task.sleep(for: .milliseconds(200))
        await gate.open(); await initial.value
        for _ in 0..<100 {
            if model.transcripts.contains(where: { $0.id == newID }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.transcripts.map(\.id), [newID, initialID])
        let count = await counter.count
        XCTAssertEqual(count, 2, "A burst coalesces to one fresh read after the old snapshot")
        model.setActive(false)
        model.audioTextCommitted()
        try await Task.sleep(for: .milliseconds(200))
        let hiddenCount = await counter.count
        XCTAssertEqual(hiddenCount, count, "Hidden views must not schedule event reads")
        try await database.close()
    }

    private func makeModel(loadAudio: @escaping @Sendable (DateInterval, AudioContextCursor?) async throws -> AudioContextPage) -> LiveContextWorkspaceModel {
        LiveContextWorkspaceModel(loadAudio: { interval, cursor, _ in try await loadAudio(interval, cursor) },
            loadScreens: { _ in LiveContextScreenPage(rows: [], hasMore: false) })
    }

    private func row(id: Int64, text: String, offset: TimeInterval) -> AudioTranscription {
        AudioTranscription(id: id, sessionID: nil, text: text, startTime: now.addingTimeInterval(offset),
            endTime: now.addingTimeInterval(offset + 3), source: .microphone, confidence: nil,
            createdAt: now, transcriptStatus: text.isEmpty ? "pending" : "transcribed")
    }

    private func overlapFixture(firstID: Int64, offset: TimeInterval, store: UUID = UUID()) throws
        -> (store: UUID, rows: [AudioTranscription], anchors: [Int64: ConversationAudioAnchor]) {
        let origin = now.addingTimeInterval(offset), generation = UUID(), continuity = UUID()
        let texts = ["Find the new lantern beside the garden gate.", "Beside the garden gate. Bring a scarf."]
        var rows: [AudioTranscription] = [], anchors: [Int64: ConversationAudioAnchor] = [:]
        for (index, text) in texts.enumerated() {
            let start = origin.addingTimeInterval(Double(index * 10)), id = firstID + Int64(index)
            let samples = Int64(index * 160_000)..<Int64(index * 160_000 + 240_000)
            let path = "audio/authored-\(id).m4a"
            let row = AudioTranscription(id: id, sessionID: nil, text: text, startTime: start,
                endTime: start.addingTimeInterval(15), source: .microphone, confidence: nil, createdAt: start,
                audioPath: path, batchAudioPath: path)
            let identity = LiveAudioSampleIdentity(recordingGeneration: generation, continuityID: continuity,
                startSample: samples.lowerBound, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: origin)
            anchors[id] = try XCTUnwrap(ConversationAudioAnchor(storeID: store, source: .microphone, identity: identity,
                                                              samples: samples, recognisedRanges: [], sentencePosition: .only))
            rows.append(row)
        }
        return (store, rows.reversed(), anchors)
    }

    private func waitForWorkspace(timeout: Duration = .seconds(3), file: StaticString = #filePath, line: UInt = #line,
                                  _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Conversation workspace condition timed out", file: file, line: line)
        throw WorkspaceTestFailure.conditionTimedOut
    }
}

private enum WorkspaceTestFailure: Error { case conditionTimedOut }

private actor LiveContextReadCounter {
    private(set) var count = 0
    func record() { count += 1 }
    func recordAndReturn() -> Int { count += 1; return count }
}

private actor LiveContextSourceAvailability {
    private(set) var available = false
    func setAvailable(_ value: Bool) { available = value }
}

private actor LiveContextReadGate {
    private var entered = false
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var attempts = 0

    func wait() async {
        attempts += 1
        entered = true
        let waiting = enteredWaiters
        enteredWaiters = []
        waiting.forEach { $0.resume() }
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        opened = true
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }
}

private actor LiveContextAudioReadScript {
    private var failures: [AudioContextReadError]
    private let page: AudioContextPage
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var attempts = 0

    init(failures: [AudioContextReadError], page: AudioContextPage) {
        self.failures = failures; self.page = page
    }

    func read() throws -> AudioContextPage {
        attempts += 1
        let pending = waiters; waiters = []
        pending.forEach { $0.resume() }
        if !failures.isEmpty { throw failures.removeFirst() }
        return page
    }

    func waitUntilAttempted() async {
        guard attempts == 0 else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
