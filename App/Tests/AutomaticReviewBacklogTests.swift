import Darwin
import Foundation
import Shared
import Storage
import XCTest
@testable import App
@testable import Database
@testable import Processing

#if DEBUG
final class AutomaticReviewBacklogTests: XCTestCase {
    private static let original = "Please do not approve the twelve invoices for the Brisbane project."
    private static let regression = "Please do approve the twelve revised invoices for the Brisbane project."
    private static let neighbour = "The shipping committee has finished its quarterly agenda."
    private static let missedDraft = "Please do not release the catalogue for the spring exhibition."
    private static let olderDraft = "Please do not open the archive for public inspection."
    private static let quietCount = 207_307
    private static let unclassifiedCount = 1_031

    func testAutomaticQualityAndContextKeepFinishedDraftDespitePendingBacklog() async throws {
        try await checkBacklog(lowPowerDuringCatchUp: false)
    }

    func testQuietLowPowerGrantReviewsMissedContextAtOrdinaryPace() async throws {
        try await checkBacklog(lowPowerDuringCatchUp: true)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingQualityMedia() async throws {
        try await checkMissingMedia(.missingFile, needsContext: false)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingContextMedia() async throws {
        try await checkMissingMedia(.missingFile, needsContext: true)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingQualityManifest() async throws {
        try await checkMissingMedia(.missingManifest, needsContext: false)
    }

    func testOrdinaryGrantReviewsPlayableDraftAfterMissingContextManifest() async throws {
        try await checkMissingMedia(.missingManifest, needsContext: true)
    }

    func testOrdinaryGrantStopsQualityReviewWhenMediaChanges() async throws {
        try await checkMissingMedia(.changed, needsContext: false)
    }

    func testOrdinaryGrantStopsContextReviewWhenMediaChanges() async throws {
        try await checkMissingMedia(.changed, needsContext: true)
    }

    func testOrdinaryGrantStopsQualityReviewWhenUnregisteredAudioIsReplaced() async throws {
        try await checkMissingMedia(.replacedDuringManifestLookup, needsContext: false)
    }

    func testOrdinaryGrantStopsContextReviewWhenUnregisteredAudioIsReplaced() async throws {
        try await checkMissingMedia(.replacedDuringManifestLookup, needsContext: true)
    }

    func testSlowQualityReviewCommitsDuringContinuedSavedAudioArrivals() async throws {
        try await checkSlowReviewWithSavedWaiters(needsContext: false)
    }

    func testSlowContextReviewCommitsDuringContinuedSavedAudioArrivals() async throws {
        try await checkSlowReviewWithSavedWaiters(needsContext: true)
    }

    private func checkSlowReviewWithSavedWaiters(needsContext: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let reader = LiveAudioContextReader(database: database)
        addTeardownBlock { await reader.close() }

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let writer = AudioSegmentWriter(storageRoot: root)
        let target = try await saveFinishedDraft(start: now.addingTimeInterval(-120), writer: writer,
            queries: queries, root: root)
        let interrupted = try await saveFinishedDraft(start: now.addingTimeInterval(-30), writer: writer,
            queries: queries, root: root, text: Self.olderDraft, frames: 64_000)
        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        addTeardownBlock { try await markers.close() }
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        for receipt in [target, interrupted] {
            _ = try await media.registerAuthoredBatch(receipt)
            if needsContext {
                try await saveContext(start: receipt.startTimestamp.addingTimeInterval(-10), writer: writer, queries: queries)
                let input = try await reader.automaticRecordingForRefinement(batchAudioPath: receipt.relativePath, inputPass: 1)
                let marked = try await queries.markWordingReviewed(batchAudioPath: receipt.relativePath,
                    expected: XCTUnwrap(input), mediaIsCurrent: { true })
                XCTAssertTrue(marked)
            }
        }
        let before = try await reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        let interruptedBefore = try await reader.getRetainedFirstPassEntry(id: interrupted.rawBatchID)

        let clock = QuietGrantClock()
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now },
            reviewOnMains: { true })
        addTeardownBlock { await governor.close() }
        let refresh: @Sendable () async -> Void = {
            await governor.updateEnvironment(.init(idleSeconds: 600, resourceUsage: .init(
                observedAt: now, sampleUptime: clock.now, cpuPercent: 12, systemFiveSecondCPUPercent: 25,
                oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true)))
        }
        await refresh()
        let model = BacklogReviewTranscriber(text: Self.regression, governor: governor)
        let inference = BackgroundTranscriptionService(service: model, governor: governor)
        let mediaReader = verifiedMediaReader(markers: markers, media: media)
        let automaticReader: AutomaticAudioReviewReader = { reader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (true, false) })

        for (index, mayFinish) in [false, true].enumerated() {
            let gate = AsyncStream<Void>.makeStream()
            await model.holdNextResult(until: gate.stream)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var priority = AudioReviewPriority()
                    let rest = await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: governor,
                        quality: quality, context: context, now: { now }, stillEnabled: { true })
                    XCTAssertEqual(rest, .seconds(15))
                }
                defer {
                    gate.continuation.finish()
                    group.cancelAll()
                }
                try await waitForReviewFixture("Review never reached inference") {
                    await model.calls.count == index + 1
                }
                clock.advance(10)
                await refresh()
                let start = now.addingTimeInterval(Double(index * 10))
                let audio = try await writer.writeFullBatch(audioData: Data(count: 32_000),
                    timestamp: start, source: .microphone)
                let saved = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(1),
                    source: .microphone, audioPath: audio.filePath, audioSize: audio.fileSize)
                group.addTask {
                    try await BackgroundProcessingContext.run(governor: governor, kind: .freshTranscription) {
                        try await queries.updateBatchOutcome(id: saved, text: "",
                            transcriptStatus: AudioTranscriptStatus.probableSilence.rawValue, detectedLanguage: nil,
                            audioVariant: "raw", qualityFlags: nil)
                        let permit = try XCTUnwrap(BackgroundProcessingContext.permit)
                        await governor.noteFreshTranscriptionCommitted(permit)
                    }
                }
                try await waitForReviewFixture("Saved audio never queued behind the running review") {
                    await governor.snapshot().waitingCount == 1
                }
                let waiting = try await queries.getUntranscribedBatchCount()
                XCTAssertEqual(waiting, 1)
                clock.advance(5)
                await refresh()
                let afterOrdinaryDeadline = await governor.automaticReviewStatus()
                XCTAssertEqual(afterOrdinaryDeadline, mayFinish ? .admitted : .idle,
                    mayFinish ? "An ordinary timeout followed by a saved first pass should give the next quiet review more time"
                    : "The first saved recording must still be able to preempt a quiet review at 15 seconds")
                if mayFinish {
                    clock.advance(35)
                    await refresh()
                    let atFiftySeconds = await governor.automaticReviewStatus()
                    XCTAssertEqual(atFiftySeconds, .admitted,
                        "A slow quiet review must still be admitted after 50 seconds with a saved recording waiting")
                    let blocked = await governor.snapshot()
                    XCTAssertEqual(blocked.activeKind, .localAudioRefinement)
                    XCTAssertEqual(blocked.waitingCount, 1)
                }
                gate.continuation.finish()
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw ReviewTimeout()
                }
                _ = try await group.next()
                _ = try await group.next()
            }
            let pendingAfterRelease = try await queries.getUntranscribedBatchCount()
            XCTAssertEqual(pendingAfterRelease, 0, "The queued first pass must finish after the review releases")
            if !mayFinish {
                let targetAfterTimeout = try await reader.getRetainedFirstPassEntry(id: target.rawBatchID)
                let afterTimeout = try await reader.getRetainedFirstPassEntry(id: interrupted.rawBatchID)
                XCTAssertEqual(targetAfterTimeout, before)
                XCTAssertEqual(afterTimeout, interruptedBefore)
                clock.advance(15)
                grant.grant()
                await refresh()
            }
        }

        let targetAfter = try await reader.getRetainedFirstPassEntry(id: target.rawBatchID)
        let expected = needsContext
            ? [AudioPreparationMetadata.contextReview]
            : [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        XCTAssertEqual(reviewFlags(targetAfter), reviewFlags(before).union(expected),
            "Slow automatic review must commit its receipt to the retained draft")
        XCTAssertEqual(targetAfter?.text, Self.original)
        XCTAssertEqual(targetAfter?.transcriptionPass, 1)
        XCTAssertEqual(targetAfter?.transcriptStatus, "needs_review")
        let calls = await model.calls
        XCTAssertEqual(calls.map { $0.pcm.count }, [Int(interrupted.frameCount * 2), Int(target.frameCount * 2)])
        XCTAssertEqual(calls.map { $0.prompt != nil }, [needsContext, needsContext])
        XCTAssertTrue(calls.allSatisfy(\.automaticallyAdmitted))
    }

    private func waitForReviewFixture(_ message: String, ready: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await ready()) {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw ReviewTimeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private enum ReviewMediaIssue {
        case missingFile
        case missingManifest
        case changed
        case replacedDuringManifestLookup
    }

    private func checkMissingMedia(_ issue: ReviewMediaIssue, needsContext: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let reader = LiveAudioContextReader(database: database)
        addTeardownBlock { await reader.close() }

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let writer = AudioSegmentWriter(storageRoot: root)
        let playable = try await saveFinishedDraft(start: now.addingTimeInterval(-40), writer: writer,
            queries: queries, root: root)
        let newest = try await saveFinishedDraft(start: now.addingTimeInterval(-30), writer: writer,
            queries: queries, root: root, frames: 64_000)
        let newestAAC = try Data(contentsOf: newest.fileURL)

        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        addTeardownBlock { try await markers.close() }
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        let manifest = try await media.registerAuthoredBatch(playable)
        if issue != .missingManifest && issue != .replacedDuringManifestLookup {
            _ = try await media.registerAuthoredBatch(newest)
        }
        let stagedReplacement = newest.fileURL.appendingPathExtension("replacement")
        let replacementInode: UInt64?
        if issue == .replacedDuringManifestLookup {
            try newestAAC.write(to: stagedReplacement)
            let stagedInode = try inode(at: stagedReplacement)
            XCTAssertNotEqual(try inode(at: newest.fileURL), stagedInode)
            replacementInode = stagedInode
        } else {
            replacementInode = nil
        }
        let decoded = try AudioFileDecoder.decodeVerified(Data(contentsOf: playable.fileURL),
            expectedFrames: manifest.frameCount)
        let mediaReader = verifiedMediaReader(markers: markers, media: media,
            changedPath: issue == .changed ? newest.relativePath : nil,
            replaceOnMissingManifest: replacementInode == nil ? nil : (newest.relativePath, newest.fileURL, stagedReplacement))

        if needsContext {
            try await saveContext(start: playable.startTimestamp.addingTimeInterval(-10), writer: writer, queries: queries)
            for receipt in [playable, newest] {
                let input = try await reader.automaticRecordingForRefinement(batchAudioPath: receipt.relativePath, inputPass: 1)
                let recording = try XCTUnwrap(input)
                let marked = try await queries.markWordingReviewed(batchAudioPath: receipt.relativePath,
                    expected: recording, mediaIsCurrent: { true })
                XCTAssertTrue(marked)
                let nearby = try await reader.automaticNearbyRefinementText(forBatchPath: receipt.relativePath,
                    recording: recording)
                XCTAssertEqual(nearby, Self.neighbour)
            }
        }
        if issue == .missingFile {
            // Leave the transcript and its media manifest in place when the file goes missing.
            try FileManager.default.removeItem(at: newest.fileURL)
        }
        let initialNewest = try await reader.getRetainedFirstPassEntry(id: newest.rawBatchID)
        let newestBefore = try XCTUnwrap(initialNewest)
        let initialPlayable = try await reader.getRetainedFirstPassEntry(id: playable.rawBatchID)
        let playableBefore = try XCTUnwrap(initialPlayable)
        let recentSince = now.addingTimeInterval(-15 * 60)
        let inputPass = needsContext ? 2 : 1
        let first = try await reader.selectAutomaticRefinement(inputPass: inputPass, recentSince: recentSince,
            before: nil, excluding: [], requireNearbyContext: needsContext)
        guard case .candidate(let firstCandidate) = first else { return XCTFail("The newest draft must be selected first") }
        XCTAssertEqual(firstCandidate.path, newest.relativePath)
        let next = try await reader.selectAutomaticRefinement(inputPass: inputPass, recentSince: recentSince,
            before: nil, excluding: [newest.relativePath], requireNearbyContext: needsContext)
        guard case .candidate(let nextCandidate) = next else { return XCTFail("The playable draft must be eligible") }
        XCTAssertEqual(nextCandidate.path, playable.relativePath)
        if needsContext {
            let qualityCandidate = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: recentSince,
                before: nil, excluding: [], requireNearbyContext: false)
            guard case .exhausted = qualityCandidate else { return XCTFail("Only context review should be eligible") }
        }

        let clock = QuietGrantClock()
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
        addTeardownBlock { await governor.close() }
        let sample = ResourceUsageSnapshot(observedAt: now, sampleUptime: 1, cpuPercent: 12,
            systemFiveSecondCPUPercent: 25, oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60),
            isCurrent: true)
        await governor.updateEnvironment(.init(idleSeconds: 10, resourceUsage: sample))
        let model = BacklogReviewTranscriber(text: Self.regression, governor: governor)
        let inference = BackgroundTranscriptionService(service: model, governor: governor)
        let automaticReader: AutomaticAudioReviewReader = { reader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (true, false) })

        _ = try await runTurn(priority: AudioReviewPriority(), governor: governor, quality: quality, context: context, now: now)

        let newestAfter = try await reader.getRetainedFirstPassEntry(id: newest.rawBatchID)
        XCTAssertEqual(newestAfter, newestBefore)
        if issue == .missingFile {
            XCTAssertFalse(FileManager.default.fileExists(atPath: newest.fileURL.path))
        } else {
            XCTAssertEqual(try Data(contentsOf: newest.fileURL), newestAAC)
        }
        if let replacementInode {
            XCTAssertEqual(try inode(at: newest.fileURL), replacementInode,
                "The manifest lookup must have installed the staged inode")
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagedReplacement.path))
        }
        let calls = await model.calls
        let playableAfter = try await reader.getRetainedFirstPassEntry(id: playable.rawBatchID)
        if issue == .changed || issue == .replacedDuringManifestLookup {
            XCTAssertTrue(calls.isEmpty, "A media change must end this grant before any model call")
            XCTAssertEqual(playableAfter, playableBefore)
            return
        }
        XCTAssertEqual(calls.count, 1, "The same automatic grant must reach the playable recording once")
        XCTAssertEqual(calls.first?.pcm, decoded.data)
        XCTAssertEqual(calls.first?.prompt, needsContext ? Self.neighbour : nil)
        XCTAssertEqual(calls.first?.automaticallyAdmitted, true)
        XCTAssertEqual(playableAfter?.text, playableBefore.text)
        XCTAssertEqual(playableAfter?.transcriptStatus, playableBefore.transcriptStatus)
        let receiptFlags = needsContext
            ? [AudioPreparationMetadata.contextReview]
            : [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        XCTAssertEqual(reviewFlags(playableAfter), reviewFlags(playableBefore).union(receiptFlags))
    }

    private func checkBacklog(lowPowerDuringCatchUp: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let database = DatabaseManager(testingUnencryptedDatabasePath: root.appendingPathComponent("recordings.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let handle = try XCTUnwrap(connection)
        let queries = AudioTranscriptionQueries(db: handle)
        let reader = LiveAudioContextReader(database: database)
        addTeardownBlock { await reader.close() }

        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let start = now.addingTimeInterval(-30)
        try seedBacklog(SQLiteConnection(db: handle), now: now)
        let writer = AudioSegmentWriter(storageRoot: root)
        let recording = try await saveFinishedDraft(start: start, writer: writer, queries: queries, root: root)
        try await saveContext(start: start.addingTimeInterval(-10), writer: writer, queries: queries)
        let missedStart = now.addingTimeInterval(-2 * 3_600)
        let missed = try await saveFinishedDraft(start: missedStart, writer: writer, queries: queries,
            root: root, text: Self.missedDraft, frames: 64_000)
        try await saveContext(start: missedStart.addingTimeInterval(-10), writer: writer, queries: queries)
        // Put a reviewable recording before the blank rows so the old history-first fallback can reach it.
        let older = try await saveFinishedDraft(start: now.addingTimeInterval(-7 * 86_400), writer: writer,
            queries: queries, root: root, text: Self.olderDraft, frames: 32_000)

        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        addTeardownBlock { try await markers.close() }
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        let manifest = try await media.registerAuthoredBatch(recording)
        let missedManifest = try await media.registerAuthoredBatch(missed)
        _ = try await media.registerAuthoredBatch(older)
        let originalAAC = try Data(contentsOf: recording.fileURL)
        let decoded = try AudioFileDecoder.decodeVerified(originalAAC, expectedFrames: manifest.frameCount)
        let mediaReader = verifiedMediaReader(markers: markers, media: media)

        let clock = QuietGrantClock()
        let grant = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: grant, monotonicNow: { clock.now })
        addTeardownBlock { await governor.close() }
        let sample = ResourceUsageSnapshot(observedAt: now, sampleUptime: 1, cpuPercent: 12,
            systemFiveSecondCPUPercent: 25, oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60),
            isCurrent: true)
        let environment = BackgroundProcessingEnvironment(idleSeconds: 10, resourceUsage: sample)
        await governor.updateEnvironment(environment)
        let model = BacklogReviewTranscriber(text: Self.regression, governor: governor)
        let inference = BackgroundTranscriptionService(service: model, governor: governor)
        let automaticReader: AutomaticAudioReviewReader = { reader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (true, false) })

        let initialPending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(initialPending, Self.quietCount + Self.unclassifiedCount)
        let since = now.addingTimeInterval(-15 * 60)
        let selected = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: since,
            before: nil, excluding: [], requireNearbyContext: false)
        guard case .candidate(let initial) = selected else { return XCTFail("Finished draft is missing from quality review") }
        XCTAssertEqual(initial.path, recording.relativePath)
        let input = try await reader.automaticRecordingForRefinement(batchAudioPath: initial.path, inputPass: initial.inputPass)
        XCTAssertEqual(input?.inputText, Self.original)

        let fresh = try await governor.tryAcquire(.freshTranscription)
        let priority = try await runTurn(priority: AudioReviewPriority(), governor: governor, quality: quality,
            context: context, now: now, after: XCTUnwrap(fresh))
        let first = try await reader.getRetainedFirstPassEntry(id: recording.rawBatchID)
        XCTAssertEqual(first?.text, Self.original)
        XCTAssertEqual(reviewFlags(first), [AudioPreparationMetadata.nativeFirstPassPending,
            AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested])
        let contextCandidate = try await reader.selectAutomaticRefinement(inputPass: 2, recentSince: since,
            before: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let checked) = contextCandidate else { return XCTFail("Quality disagreement must enter context review") }
        XCTAssertEqual(checked.path, recording.relativePath)
        XCTAssertEqual(checked.inputPass, 1, "Context should read the retained draft without inventing a pass-two revision")

        // Advance through the real governor's cooldown without sleeping a full review interval.
        clock.advance(60)
        await governor.updateEnvironment(environment)
        _ = try await runTurn(priority: priority, governor: governor, quality: quality, context: context, now: now)

        let found = try await queries.searchTranscriptions(query: "invoices")
        XCTAssertEqual(found.map(\.id), [recording.rawBatchID])
        XCTAssertEqual(found.map(\.text), [Self.original])
        XCTAssertEqual(found.map(\.transcriptionPass), [1])
        XCTAssertEqual(found.map(\.transcriptStatus), ["needs_review"])
        XCTAssertEqual(reviewFlags(found.first), reviewFlags(first).union([AudioPreparationMetadata.contextReview]))
        let rejected = try await queries.searchTranscriptions(query: "revised")
        XCTAssertTrue(rejected.isEmpty)
        for pass in [1, 2] {
            let next = try await reader.selectAutomaticRefinement(inputPass: pass, recentSince: since,
                before: nil, excluding: [], requireNearbyContext: pass == 2)
            guard case .exhausted = next else { return XCTFail("Checked draft was eligible again for pass \(pass + 1)") }
        }
        let calls = await model.calls
        XCTAssertEqual(calls.map(\.prompt), [nil, Self.neighbour])
        XCTAssertTrue(calls.allSatisfy { $0.pcm == decoded.data && $0.automaticallyAdmitted })
        XCTAssertTrue(try Data(contentsOf: recording.fileURL) == originalAAC)
        let finalPending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(finalPending, initialPending)

        // The two recent turns above leave both passes empty in the newest 15 minutes.
        // Start a new rotation so the reserved history turn does not interrupt this pair.
        let historical = try await reader.selectAutomaticRefinement(inputPass: 1, scope: .oldestBefore(since),
            cursor: nil, excluding: [], requireNearbyContext: false)
        guard case .candidate(let historicalCandidate) = historical else {
            return XCTFail("The older recording must be a real quality candidate")
        }
        XCTAssertEqual(historicalCandidate.path, older.relativePath)

        // The short follow-up is only available at normal power. Low Power Mode
        // needs a new grant at the ordinary pace, even after a fast comparison.
        let missedContextManager = AudioContextualRefinementManager(transcriptionService: inference,
            transcriptionQueries: queries, audioWriter: writer, storageRoot: root,
            mediaReader: mediaReader, automaticReader: automaticReader, power: { (true, lowPowerDuringCatchUp) })
        func quiet(_ uptime: Double) -> BackgroundProcessingEnvironment {
            .init(idleSeconds: 600, lowPowerMode: lowPowerDuringCatchUp, resourceUsage: .init(observedAt: now, sampleUptime: uptime,
                cpuPercent: 12, systemFiveSecondCPUPercent: 25, oneMinute: sample.oneMinute, isCurrent: true))
        }
        clock.advance(60)
        grant.grant()
        await governor.updateEnvironment(quiet(clock.now))
        let missedPriority = try await runTurn(priority: AudioReviewPriority(), governor: governor, quality: quality,
            context: missedContextManager, now: now, expectedRest: .seconds(lowPowerDuringCatchUp ? 15 : 3))
        let missedAfterQuality = try await reader.getRetainedFirstPassEntry(id: missed.rawBatchID)
        guard reviewFlags(missedAfterQuality).contains(AudioPreparationMetadata.wordReview) else {
            return XCTFail("Pass 2 should review the two-hour-old draft before the historical quality candidate")
        }
        XCTAssertEqual(missedAfterQuality?.text, Self.missedDraft)
        XCTAssertEqual(reviewFlags(missedAfterQuality), reviewFlags(first))

        let missedContext = try await reader.selectAutomaticRefinement(inputPass: 2,
            recentSince: missedStart, before: nil, excluding: [], requireNearbyContext: true)
        guard case .candidate(let eligible) = missedContext else {
            return XCTFail("The reviewed two-hour-old draft should be eligible for Pass 3")
        }
        XCTAssertEqual(eligible.path, missed.relativePath)

        clock.advance(3)
        await governor.updateEnvironment(quiet(clock.now))
        if lowPowerDuringCatchUp {
            let early = try await governor.tryAcquire(.localAudioRefinement)
            XCTAssertNil(early)
            clock.advance(12)
            grant.grant()
            await governor.updateEnvironment(quiet(clock.now))
        }
        _ = try await runTurn(priority: missedPriority, governor: governor, quality: quality, context: missedContextManager, now: now)
        XCTAssertTrue(grant.allowsProcessing)
        let missedSearchResults = try await queries.searchTranscriptions(query: "catalogue")
        XCTAssertEqual(missedSearchResults.map(\.id), [missed.rawBatchID])
        XCTAssertEqual(missedSearchResults.map(\.text), [Self.missedDraft])
        XCTAssertEqual(reviewFlags(missedSearchResults.first),
            reviewFlags(missedAfterQuality).union([AudioPreparationMetadata.contextReview]))
        let olderSearchResults = try await queries.searchTranscriptions(query: "archive")
        XCTAssertEqual(olderSearchResults.map(\.id), [older.rawBatchID])
        XCTAssertEqual(reviewFlags(olderSearchResults.first), [AudioPreparationMetadata.nativeFirstPassPending])
        let missedAAC = try Data(contentsOf: missed.fileURL)
        let missedPCM = try AudioFileDecoder.decodeVerified(missedAAC, expectedFrames: missedManifest.frameCount).data
        let missedCalls = await model.calls.dropFirst(calls.count)
        XCTAssertEqual(missedCalls.map(\.prompt), [nil, Self.neighbour])
        XCTAssertTrue(missedCalls.allSatisfy { $0.pcm == missedPCM && $0.automaticallyAdmitted })
        let pendingAfterMissedReview = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pendingAfterMissedReview, initialPending)
    }

    private func inode(at file: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }

    private func verifiedMediaReader(
        markers: TimelineMarkerService, media: MarkerAudioMediaService, changedPath: String? = nil,
        replaceOnMissingManifest: (path: String, original: URL, staged: URL)? = nil
    ) -> AudioRefinementMediaReader {
        AudioRefinementMediaReader { path, source in
            guard let selected = try await markers.audioManifest(relativePath: path, recordMetrics: false) else {
                if let replacement = replaceOnMissingManifest, replacement.path == path,
                   Darwin.rename(replacement.staged.path, replacement.original.path) != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                throw AudioRefinementMediaError.missingManifest(NativeMutationFence())
            }
            guard selected.source == source else { throw AudioRefinementMediaError.changed }
            let bytes = try await media.verifiedBytes(for: selected, recordMetrics: false)
            guard path != changedPath else { throw AudioRefinementMediaError.changed }
            return (selected, bytes)
        }
    }

    private func seedBacklog(_ db: SQLiteConnection, now: Date) throws {
        let old = Schema.dateToTimestamp(now.addingTimeInterval(-5 * 86_400))
        let unclassified = Schema.dateToTimestamp(now.addingTimeInterval(-4 * 3_600))
        try db.execute(sql: """
            WITH RECURSIVE rows(n) AS (VALUES(0) UNION ALL SELECT n + 1 FROM rows WHERE n + 1 < \(Self.quietCount))
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(old)+n*1000,\(old)+n*1000+10000,'microphone','audio/batch_authored_quiet_'||n||'.m4a',
                   'pending','pending_low_energy_v1' FROM rows
            """)
        try db.execute(sql: """
            WITH RECURSIVE rows(n) AS (VALUES(0) UNION ALL SELECT n + 1 FROM rows WHERE n + 1 < \(Self.unclassifiedCount))
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status)
            SELECT '',\(unclassified)+n*1000,\(unclassified)+n*1000+10000,'microphone',
                   'audio/batch_authored_unclassified_'||n||'.m4a','pending' FROM rows
            """)
    }

    private func saveFinishedDraft(start: Date, writer: AudioSegmentWriter, queries: AudioTranscriptionQueries,
                                   root: URL, text: String = AutomaticReviewBacklogTests.original,
                                   frames: Int64 = 48_000) async throws -> PersistedAudioBatchReceipt {
        let end = start.addingTimeInterval(Double(frames) / 16_000)
        let encoded = try await writer.writeFullBatch(audioData: signal(frames: Int(frames)), timestamp: start, source: .microphone)
        let id = try await queries.insertRawBatch(startTime: start, endTime: end, source: .microphone,
            audioPath: encoded.filePath, audioSize: encoded.fileSize)
        try await queries.updateBatchOutcome(id: id, text: text, transcriptStatus: "needs_repair",
            detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.nativeFirstPassPending
                + "," + AudioPreparationMetadata.firstPassRepairPending)
        let pending = try await queries.getOldestRepairBatch()
        let finished = try await preserveFirstPassDraft(XCTUnwrap(pending), queries: queries, media: nil)
        XCTAssertTrue(finished)
        return .init(rawBatchID: id, relativePath: encoded.filePath, fileURL: root.appendingPathComponent(encoded.filePath),
            fileSize: encoded.fileSize, frameCount: frames, sampleRate: 16_000, channels: 1, source: .microphone,
            startTimestamp: start, endTimestamp: end, sourceRanges: [
                .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                    sampleCount: frames, sampleRate: 16_000, approximateOrigin: start), batchStartSample: 0)
            ])
    }

    private func saveContext(start: Date, writer: AudioSegmentWriter, queries: AudioTranscriptionQueries) async throws {
        let encoded = try await writer.writeFullBatch(audioData: signal(frames: 16_000), timestamp: start, source: .microphone)
        for pass in [1, 3] {
            _ = try await queries.insertTranscription(sessionID: nil, text: Self.neighbour,
                startTime: start, endTime: start.addingTimeInterval(1), source: .microphone, confidence: nil, words: [],
                audioPath: encoded.filePath, transcriptionPass: pass, batchAudioPath: encoded.filePath)
        }
    }

    private func runTurn(priority: AudioReviewPriority, governor: BackgroundProcessingGovernor,
                         quality: AudioRefinementManager, context: AudioContextualRefinementManager, now: Date,
                         after fresh: BackgroundProcessingPermit? = nil,
                         expectedRest: Duration = .seconds(15)) async throws -> AudioReviewPriority {
        try await withThrowingTaskGroup(of: AudioReviewPriority.self) { group in
            group.addTask {
                var next = priority
                let rest = await AppCoordinator.runLocalAudioRefinementTurn(priority: &next, governor: governor,
                    quality: quality, context: context, now: { now }, stillEnabled: { true })
                XCTAssertEqual(rest, expectedRest)
                return next
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw ReviewTimeout()
            }
            defer { group.cancelAll() }
            if let fresh {
                let deadline = ContinuousClock.now + .seconds(2)
                while await governor.automaticReviewStatus() != .waiting(.admission), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                let waiting = await governor.automaticReviewStatus()
                await governor.release(fresh)
                XCTAssertEqual(waiting, .waiting(.admission))
            }
            let completed = try await group.next()
            return try XCTUnwrap(completed)
        }
    }

    private func reviewFlags(_ row: AudioTranscription?) -> Set<String> {
        Set((row?.qualityFlags ?? "").split(separator: ",").map(String.init))
    }

    private func signal(frames: Int) -> Data {
        let samples = (0..<frames).map { Int16(6_000 * sin(Double($0) * 0.09)) }
        return samples.withUnsafeBytes { Data($0) }
    }

    private struct ReviewTimeout: Error {}
}

private actor BacklogReviewTranscriber: TranscriptionProtocol {
    struct Call: Sendable {
        let pcm: Data
        let prompt: String?
        let automaticallyAdmitted: Bool
    }

    let text: String
    let governor: BackgroundProcessingGovernor
    private(set) var calls: [Call] = []
    private var resultGate: AsyncStream<Void>?

    init(text: String, governor: BackgroundProcessingGovernor) {
        self.text = text
        self.governor = governor
    }

    func holdNextResult(until gate: AsyncStream<Void>) { resultGate = gate }

    func initialize() {}
    func cleanup() {}
    func transcribe(_ data: Data) -> TranscriptionResult { .init(text: text) }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async -> DetailedTranscriptionResult {
        let admission = await governor.automaticReviewStatus()
        calls.append(.init(pcm: data, prompt: initialPrompt, automaticallyAdmitted: admission == .admitted
            && BackgroundProcessingContext.permit != nil && !BackgroundProcessingContext.explicitRequest))
        if let gate = resultGate {
            resultGate = nil
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
        }
        let words = text.split(separator: " ").map {
            TranscriptionWord(word: String($0), start: 0.1, end: 0.35, confidence: 0.95)
        }
        return .init(text: text, words: words, language: "en", duration: Double(data.count) / 32_000,
            wordTimingCoverage: .partial)
    }
}
#endif
