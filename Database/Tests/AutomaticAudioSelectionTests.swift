import XCTest
import Shared
import SQLCipher
@testable import Database

final class AutomaticAudioSelectionTests: XCTestCase {
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var connection: OpaquePointer!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        database = DatabaseManager(databasePath: "file:automatic_audio_\(UUID().uuidString)?mode=memory&cache=shared")
        try await database.initialize()
        connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
    }

    override func tearDown() async throws { try await database.close() }

    func testFaintReservationCannotOutliveItsRawBlankEvidence() async throws {
        let id = try await seed(at: now.addingTimeInterval(-20))
        try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: "needs_repair",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: AudioPreparationMetadata.faintBlankPending)
        let selected = try await queries.getNewestRepairBatch(recentAt: now)
        let batch = try XCTUnwrap(selected)
        XCTAssertTrue(batch.hasPendingFaintBlankRepair)
        let unchanged = try await queries.automaticPendingRawBatchMatches(batch, isRepair: true)
        XCTAssertTrue(unchanged)
        let reserved = try await queries.selectPendingAudio(.reservedRepair(id: id))
        XCTAssertEqual(reserved?.hasPendingFaintBlankRepair, true)

        // Keep the same file, time, words and repair flag. The generic
        // repair still exists but has lost the authority for a protected turn.
        try exec("UPDATE audio_captures SET quality_flags = quality_flags || ',other' WHERE id=\(id)")
        let changed = try await queries.automaticPendingRawBatchMatches(batch, isRepair: true)
        XCTAssertFalse(changed)
        let other = try await queries.selectPendingAudio(.reservedRepair(id: id))
        XCTAssertEqual(other?.needsFirstPassRepair, true)
        XCTAssertEqual(other?.hasPendingFaintBlankRepair, false)
    }

    func testRecentManualRetryUsesExactIDsBeyondSQLParameterPage() async throws {
        _ = try await seed(at: now.addingTimeInterval(-86_401))
        let oldest = try await seed(at: now.addingTimeInterval(-700))
        var failed = Set<Int64>()
        for index in 1...300 {
            failed.insert(try await seed(at: now.addingTimeInterval(-Double(index))))
        }
        // A late insert with a tied timestamp must be eligible on the next
        // refresh, despite hundreds of adjacent failures on both sides.
        let arrival = try await seed(at: now.addingTimeInterval(-150))
        let next = try await queries.getNewestSpeechPendingBatchWithoutText(now: now,
            excluding: [], deferring: failed)
        XCTAssertEqual(next?.id, arrival)
        let last = try await queries.getNewestSpeechPendingBatchWithoutText(now: now,
            excluding: [arrival], deferring: failed)
        XCTAssertEqual(last?.id, oldest)
        let end = try await queries.getNewestSpeechPendingBatchWithoutText(now: now,
            excluding: [arrival, oldest], deferring: failed)
        XCTAssertNil(end)
        let normal = try await queries.getNewestSpeechPendingBatchWithoutText(now: now, excluding: [])
        XCTAssertEqual(normal?.id, failed.min())
    }

    func testSelectedPendingAACRequiresTheExactUnmodifiedRowAndARegisteredProof() async throws {
        let start = Schema.dateToTimestamp(now)
        let path = "audio/2027/01/15/batch_\(start)_microphone_1_FIXTURE.m4a"
        let id = try await seed(at: now, path: path)
        let store = try await database.activityStoreID()
        let fetched = try await queries.getRetainedFirstPassEntry(id: id)
        let row = try XCTUnwrap(fetched)
        let wrongStore = try await queries.selectedPendingRecording(row, storeID: UUID())
        XCTAssertNil(wrongStore)
        let selected = try await queries.selectedPendingRecording(row, storeID: store)
        let batch = try XCTUnwrap(selected)
        XCTAssertEqual(batch.startTimeMilliseconds, start)
        XCTAssertEqual(batch.audioSize, 60_598)

        let samples = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: now)
        let manifest = AudioMediaManifest(nativeStoreID: store, relativePath: path, sha256: String(repeating: "a", count: 64),
            frameCount: samples.sampleCount, sourceRanges: [.init(source: samples, batchStartSample: 0)])
        let proof = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: manifest,
            privacyFence: NativeMutationFence(), selectedRecording: row, isCurrent: { true })
        let missingProof = try await finishPendingAAC(batch, media: nil)
        XCTAssertFalse(missingProof)
        try exec("UPDATE audio_captures SET created_at=created_at+1000 WHERE id=\(id)")
        let changed = try await queries.getRetainedFirstPassEntry(id: id)
        let changedRow = try XCTUnwrap(changed)
        let rebound = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: manifest,
            privacyFence: NativeMutationFence(), selectedRecording: changedRow, isCurrent: { true })
        let reboundCommit = try await finishPendingAAC(batch, media: rebound)
        XCTAssertFalse(reboundCommit)
        try exec("UPDATE audio_captures SET created_at=created_at-1000 WHERE id=\(id)")
        let repairStatus = "UPDATE audio_captures SET transcript_status='needs_repair' WHERE id=\(id)"
        for edit in [repairStatus, "UPDATE audio_captures SET text='Manual words' WHERE id=\(id)",
                     "UPDATE audio_captures SET created_at=created_at+1000 WHERE id=\(id)",
                     "UPDATE audio_captures SET audio_size=audio_size+1 WHERE id=\(id)",
                     "UPDATE audio_captures SET audio_path='audio/other.m4a' WHERE id=\(id)",
                     "UPDATE audio_captures SET transcript_status='transcribed' WHERE id=\(id)"] {
            try exec(edit)
            let finished = try await finishPendingAAC(batch, media: proof)
            XCTAssertFalse(finished, edit)
            try PipelineSQL.execute(connection, """
                UPDATE audio_captures SET text='',transcript_status='pending',created_at=?,audio_size=?,audio_path=? WHERE id=?
                """, [.integer(Schema.dateToTimestamp(row.createdAt)), .integer(batch.audioSize), .text(path), .integer(id)])
        }
        let competing = try await queries.insertTranscription(sessionID: nil, text: "A competing transcript",
            startTime: row.startTime, endTime: row.endTime, source: row.source, confidence: nil, words: [],
            audioPath: path, batchAudioPath: path)
        let superseded = try await queries.selectedPendingRecording(row, storeID: store)
        XCTAssertNil(superseded)
        let supersededCommit = try await finishPendingAAC(batch, media: proof)
        XCTAssertFalse(supersededCommit)
        try await queries.deleteTranscription(id: competing)
        let committed = try await finishPendingAAC(batch, media: proof)
        XCTAssertTrue(committed)
        let replayed = try await finishPendingAAC(batch, media: proof)
        XCTAssertFalse(replayed)
        let after = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(after?.text, "Authored fixture words.")
    }

    func testPendingAACAwaitingRegistrationCannotBeCompletedAsLegacyMedia() async throws {
        let start = Schema.dateToTimestamp(now)
        let path = "audio/2027/01/15/batch_\(start)_microphone_1_FIXTURE_bound1.m4a"
        let id = try await seed(at: now, path: path)
        let pending = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(pending)
        let written = try await finishPendingAAC(batch, media: nil)
        XCTAssertFalse(written)
        let unchanged = try await queries.getContextEntry(id: id)
        XCTAssertEqual(unchanged?.transcriptStatus, "pending")
        XCTAssertEqual(unchanged?.text, "")
    }

    func testRegisteredAACAllowsAClockCorrectionWithoutMovingTheStoredSelection() async throws {
        let start = Schema.dateToTimestamp(now)
        let path = "audio/2027/01/15/batch_\(start)_microphone_1_RESET.m4a"
        let id = try await queries.insertRawBatch(startTime: now, endTime: now.addingTimeInterval(-20),
            source: .microphone, audioPath: path, audioSize: 60_598)
        let store = try await database.activityStoreID()
        let row = try await queries.getRetainedFirstPassEntry(id: id)
        let original = try XCTUnwrap(row)
        let selected = try await queries.selectedPendingRecording(original, storeID: store)
        let batch = try XCTUnwrap(selected)
        let ranges = [0, 1].map { index in
            AudioBatchSourceRange(source: .init(recordingGeneration: UUID(), continuityID: UUID(),
                startSample: 0, sampleCount: 80_000, sampleRate: 16_000,
                approximateOrigin: index == 0 ? now : now.addingTimeInterval(-25)),
                batchStartSample: Int64(index * 80_000))
        }
        let manifest = AudioMediaManifest(nativeStoreID: store, source: .microphone, relativePath: path,
            sha256: String(repeating: "a", count: 64), frameCount: 160_000, sampleRate: 16_000, sourceRanges: ranges)
        let media = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: manifest,
            privacyFence: NativeMutationFence(), selectedRecording: original, isCurrent: { true })
        let saved = try await finishPendingAAC(batch, media: media)
        XCTAssertTrue(saved)
        let updated = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(updated?.startTime, original.startTime)
        XCTAssertEqual(updated?.endTime, original.endTime)
    }

    func testRegisteredPendingAACUsesManifestPrivacyAndRechecksMediaAtCommit() async throws {
        let start = Schema.dateToTimestamp(now)
        let path = "audio/2027/01/15/batch_\(start)_microphone_1_FIXTURE.m4a"
        let id = try await seed(at: now, path: path)
        let store = try await database.activityStoreID()
        let pending = try await queries.getOldestUntranscribedBatch()
        let batch = try XCTUnwrap(pending)
        let samples = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 160_000, sampleRate: 16_000, approximateOrigin: now)
        let click = AudioPrivacyInstant(boot: UUID(), nanos: 900_000_000_000, date: now.addingTimeInterval(86_400))
        let clock = AudioPrivacySampleMap(boot: click.boot,
            packets: [.init(frame: 0, count: samples.sampleCount, nanos: 800_000_000_000, uncertainty: 0)])
        func manifest(store: UUID, path: String, source: AudioSource = .microphone, rate: Int = 16_000,
                      frames: Int64 = 160_000) -> AudioMediaManifest {
            .init(nativeStoreID: store, source: source, relativePath: path, sha256: String(repeating: "a", count: 64),
                frameCount: frames, sampleRate: rate, sourceRanges: [.init(source: samples, batchStartSample: 0)],
                privacySampleMap: clock)
        }
        let registered = manifest(store: store, path: path)
        let fence = NativeMutationFence()
        let rejected: [UntranscribedBatch.VerifiedMedia] = [
            .init(rowID: id, manifest: registered, isCurrent: { true }),
            .init(rowID: id + 1, manifest: registered, privacyFence: fence, isCurrent: { true }),
            .init(rowID: id, manifest: manifest(store: UUID(), path: path), privacyFence: fence, isCurrent: { true }),
            .init(rowID: id, manifest: manifest(store: store, path: "audio/other.m4a"), privacyFence: fence, isCurrent: { true }),
            .init(rowID: id, manifest: manifest(store: store, path: path, source: .system), privacyFence: fence, isCurrent: { true }),
            .init(rowID: id, manifest: manifest(store: store, path: path, rate: 48_000), privacyFence: fence, isCurrent: { true }),
            .init(rowID: id, manifest: manifest(store: store, path: path, frames: 1), privacyFence: fence, isCurrent: { true })
        ]
        for proof in rejected {
            let finished = try await finishPendingAAC(batch, media: proof)
            XCTAssertFalse(finished)
        }

        let hold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: hold, clickedAt: click.date, clock: click)
        _ = try await database.prepareAudioPrivacyMedia(id: hold)
        // The row predates the civil hold. Only the manifest exposes the overlapping boot samples.
        let readable = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(readable?.transcriptStatus, "pending")
        let proof = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: registered, privacyFence: fence, isCurrent: { true })
        let hiddenMedia = try await finishPendingAAC(batch, media: proof)
        XCTAssertFalse(hiddenMedia)
        _ = try await database.cancelAudioPrivacyHold(id: hold)

        let fileVersion = NativeMutationFence()
        await queries.setPendingTransactionWillCommitForTesting { fileVersion.invalidate() }
        let changed = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: registered, privacyFence: fence,
            isCurrent: { (try? fileVersion.withAdmission { true }) ?? false })
        let changedCommit = try await finishPendingAAC(batch, media: changed)
        XCTAssertFalse(changedCommit)
        let stillPending = try await queries.getRetainedFirstPassEntry(id: id)
        XCTAssertEqual(stillPending?.text, "")

        await queries.setPendingTransactionWillCommitForTesting { fence.invalidate() }
        let revokedCommit = try await finishPendingAAC(batch, media: proof)
        XCTAssertFalse(revokedCommit)
        await queries.setPendingTransactionWillCommitForTesting(nil)
        let renewed = UntranscribedBatch.VerifiedMedia(rowID: id, manifest: registered,
            privacyFence: NativeMutationFence(), isCurrent: { true })
        let accepted = try await finishPendingAAC(batch, media: renewed)
        XCTAssertTrue(accepted)
    }

    private func finishPendingAAC(_ batch: UntranscribedBatch, media: UntranscribedBatch.VerifiedMedia?) async throws -> Bool {
        try await queries.updatePendingRawBatchOutcome(batch, text: "Authored fixture words.",
            transcriptStatus: "needs_review", detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil,
            verifiedExcerptMedia: media)
    }

    func testPendingSummaryIsBoundedAndReportsOldestAndEmptySeparately() async throws {
        let empty = try await queries.getPendingAudioSummary(limit: 2)
        XCTAssertEqual(empty.pendingCountLowerBound, 0)
        XCTAssertFalse(empty.hasMorePending)
        XCTAssertNil(empty.oldestPendingAt)
        XCTAssertEqual(empty.pendingBySource, [.microphone: 0, .system: 0])
        for offset in [30.0, 20.0, 10.0] { _ = try await seed(at: now.addingTimeInterval(-offset)) }
        _ = try await seed(at: now.addingTimeInterval(-60), status: "needs_repair")
        _ = try await seed(at: now.addingTimeInterval(-90), status: "transcribed")
        let summary = try await queries.getPendingAudioSummary(limit: 2)
        XCTAssertEqual(summary.pendingBySource, [.microphone: 2], "A truncated page cannot clear the other source's backlog")
        XCTAssertEqual(summary.pendingCountLowerBound, 2)
        XCTAssertTrue(summary.hasMorePending)
        XCTAssertEqual(summary.oldestPendingAt, now.addingTimeInterval(-30))
        XCTAssertEqual(summary.repairCountLowerBound, 1)
        XCTAssertFalse(summary.hasMoreRepair)
        XCTAssertEqual(summary.oldestRepairAt, now.addingTimeInterval(-60))
        XCTAssertLessThanOrEqual(summary.observedAt, Date())
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures"), 5)
    }

    func testSpeechOutsideOneDayCanPassSeveralPagesOfQuietWithoutRetiringAnyFile() async throws {
        let start = Int64(now.timeIntervalSince1970 * 1000) - 5 * 86_400_000
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM quiet WHERE i<1100)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,created_at,transcript_status,quality_flags)
            SELECT '',\(start)+i,\(start)+i+10,'microphone','audio/batch_quiet_'||i,\(start),'pending','pending_low_energy_v1'
            FROM quiet
            """)
        let speech = try await seed(at: now.addingTimeInterval(-3 * 86_400))
        var chosen: [Int64] = []
        for _ in 0..<4 {
            if let row = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true) {
                chosen.append(row.id)
            }
        }
        XCTAssertEqual(chosen.last, speech)
        let fallback = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now)
        XCTAssertEqual(fallback?.startTimeMilliseconds, start)
        let excluded = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, excluding: [speech], preferSpeech: true)
        XCTAssertEqual(excluded?.id, fallback?.id)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures WHERE transcript_status='pending'"), 1102)
    }

    func testOvernightQuietCheckReachesTheNewestPreviousSessionBeforeAncientSilence() async throws {
        let oldest = try await seed(at: now.addingTimeInterval(-90 * 86_400), deferForLowEnergy: true)
        let boundary = now.addingTimeInterval(-AudioTranscriptionQueries.missedReviewWindow)
        _ = try await seed(at: boundary.addingTimeInterval(-1), deferForLowEnergy: true)
        let edge = try await seed(at: boundary, deferForLowEnergy: true)
        let start = now.addingTimeInterval(-36 * 3_600)
        let first = try await seed(at: start, deferForLowEnergy: true)
        let second = try await seed(at: start, deferForLowEnergy: true)
        _ = try await seed(at: start.addingTimeInterval(10), path: "audio/segment.m4a", deferForLowEnergy: true)
        _ = try await seed(at: now.addingTimeInterval(60), deferForLowEnergy: true)
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        func select(_ exclusions: [Int64] = []) async throws -> Int64? {
            try await queries.getFirstPassPendingBatch(now: now, excluding: exclusions, preferSpeech: true,
                                                       order: .recentQuietCheck)?.id
        }
        let selected = try await select()
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(selected, second)
        let retry = try await select()
        let next = try await select([second])
        let last = try await select([first, second])
        let older = try await select([first, second, edge])
        XCTAssertEqual(retry, second)
        XCTAssertEqual(next, first)
        XCTAssertEqual(last, edge)
        XCTAssertEqual(older, oldest)
        let reserved = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: false)
        XCTAssertEqual(reserved?.id, oldest)
        let speech = try await seed(at: start.addingTimeInterval(-3600))
        let spoken = try await select()
        XCTAssertEqual(spoken, speech)
        let current = try await seed(at: now.addingTimeInterval(-60), deferForLowEnergy: true)
        let newest = try await select()
        XCTAssertEqual(newest, current)
        let plans = try trace.entries.filter { $0.sql.contains("audio_captures") }.flatMap { try plan($0.sql) }
        XCTAssertFalse(plans.isEmpty)
        XCTAssertFalse(plans.contains { $0.contains("TEMP B-TREE") || $0.contains("SCAN audio_captures") })
    }

    func testPreviousSessionCheckContinuesPastMissingPathsAndRechecksTheChosenRow() async throws {
        let old = try await seed(at: now.addingTimeInterval(-60 * 86_400), deferForLowEnergy: true)
        let moment = now.addingTimeInterval(-2 * 86_400)
        let candidate = try await seed(at: moment, deferForLowEnergy: true)
        let stamp = Schema.dateToTimestamp(moment)
        try exec("""
            WITH RECURSIVE rows(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM rows WHERE i<512)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(stamp),\(stamp)+1,'microphone',NULL,'pending',
                   '\(AudioPreparationMetadata.lowEnergyPending)' FROM rows
            """)
        func selection(_ exclude: [Int64] = []) async throws -> Int64? {
            try await queries.getFirstPassPendingBatch(now: now, excluding: exclude,
                                                       preferSpeech: true, order: .recentQuietCheck)?.id
        }
        let first = try await selection()
        let second = try await selection()
        let retry = try await selection()
        XCTAssertEqual(first, old)
        XCTAssertEqual(second, candidate)
        XCTAssertEqual(retry, candidate, "Admission must recheck the same row after seeking past a full page")
        let skipped = try await selection([candidate])
        XCTAssertEqual(skipped, old)
        let moreRecent = try await seed(at: moment.addingTimeInterval(900), deferForLowEnergy: true)
        let wrapped = try await selection()
        XCTAssertEqual(wrapped, moreRecent)
    }

    func testPreviousSessionQuietFallbackCannotScanAnEntireWeekOfMissingPaths() async throws {
        let old = try await seed(at: now.addingTimeInterval(-60 * 86_400), deferForLowEnergy: true)
        let start = Schema.dateToTimestamp(now.addingTimeInterval(-2 * 86_400))
        try exec("""
            WITH RECURSIVE rows(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM rows WHERE i<40000)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(start)+i,\(start)+i+1,'microphone',NULL,'pending',
                   '\(AudioPreparationMetadata.lowEnergyPending)' FROM rows
            """)
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        let result = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true, order: .recentQuietCheck)
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(result?.id, old)
        let steps = trace.entries.reduce(0) { $0 + $1.steps }
        print("PREVIOUS_SESSION_VM_STEPS \(steps)")
        XCTAssertLessThan(steps, 60_000, "Invalid paths must not turn a single quiet check into a full queue scan")
    }

    func testRecentQuietIsTheFallbackAfterSpeechChecksMiss() async throws {
        let oldest = Schema.dateToTimestamp(now.addingTimeInterval(-90 * 86_400))
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM quiet WHERE i<11999)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(oldest)+i,\(oldest)+i+10,'microphone','audio/batch_ancient_'||i,'pending',
                   '\(AudioPreparationMetadata.lowEnergyPending)' FROM quiet
            """)
        _ = try await seed(at: now.addingTimeInterval(-86_401), deferForLowEnergy: true)
        let earlierQuiet = try await seed(at: now.addingTimeInterval(-10_800), deferForLowEnergy: true)
        let newestQuiet = try await seed(at: now.addingTimeInterval(-30), deferForLowEnergy: true)
        let missedSpeech = try await seed(at: now.addingTimeInterval(-90_000))
        let fresh = try await queries.getFreshPendingBatch(now: now)
        XCTAssertNil(fresh)
        let missed = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
        XCTAssertEqual(missed?.id, missedSpeech)
        try await queries.deleteTranscription(id: missedSpeech)

        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        let fallback = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(fallback?.id, newestQuiet)
        XCTAssertEqual(fallback?.hasSpeechPriority, false)
        XCTAssertLessThan(trace.entries.reduce(0) { $0 + $1.steps }, 40_000)
        let plans = try trace.entries.filter { $0.sql.contains("audio_captures") }.flatMap { try plan($0.sql) }
        XCTAssertFalse(plans.isEmpty)
        XCTAssertFalse(plans.contains { $0.contains("TEMP B-TREE") || $0.contains("SCAN audio_captures") })

        let unrestricted = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now)
        XCTAssertEqual(unrestricted?.startTimeMilliseconds, oldest)
        XCTAssertEqual(unrestricted?.hasSpeechPriority, false)
        let noDayQuiet = try await queries.getFirstPassPendingBatch(now: now, excluding: [newestQuiet, earlierQuiet], preferSpeech: true)
        XCTAssertEqual(noDayQuiet?.id, unrestricted?.id)
        let daySpeech = try await seed(at: now.addingTimeInterval(-3_600))
        let day = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
        XCTAssertEqual(day?.id, daySpeech)
    }

    func testRecentQuietCheckKeepsSpeechWithinFifteenMinutesAheadOfQuiet() async throws {
        let olderSpeech = try await seed(at: now.addingTimeInterval(-1_800))
        let boundarySpeech = try await seed(at: now.addingTimeInterval(-900))
        let recentSpeech = try await seed(at: now.addingTimeInterval(-300))
        _ = try await seed(at: now.addingTimeInterval(-901), deferForLowEnergy: true)
        let earlierQuiet = try await seed(at: now.addingTimeInterval(-150), deferForLowEnergy: true)
        let latestQuiet = try await seed(at: now.addingTimeInterval(-30), deferForLowEnergy: true)
        _ = try await seed(at: now.addingTimeInterval(1), deferForLowEnergy: true)

        let recent = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true, order: .recentQuietCheck)
        XCTAssertEqual(recent?.id, recentSpeech)
        let boundary = try await queries.getFirstPassPendingBatch(now: now, excluding: [recentSpeech],
            preferSpeech: true, order: .recentQuietCheck)
        XCTAssertEqual(boundary?.id, boundarySpeech)

        let excludingSpeech = [recentSpeech, boundarySpeech]
        let ordinary = try await queries.getFirstPassPendingBatch(now: now, excluding: excludingSpeech, preferSpeech: true)
        XCTAssertEqual(ordinary?.id, olderSpeech)
        let quiet = try await queries.getFirstPassPendingBatch(now: now, excluding: excludingSpeech,
            preferSpeech: true, order: .recentQuietCheck)
        XCTAssertEqual(quiet?.id, latestQuiet)
        XCTAssertEqual(quiet?.hasSpeechPriority, false)
        let next = try await queries.getFirstPassPendingBatch(now: now, excluding: excludingSpeech + [latestQuiet],
            preferSpeech: true, order: .recentQuietCheck)
        XCTAssertEqual(next?.id, earlierQuiet)
        let fallback = try await queries.getFirstPassPendingBatch(now: now, excluding: excludingSpeech + [latestQuiet, earlierQuiet],
            preferSpeech: true, order: .recentQuietCheck)
        XCTAssertEqual(fallback?.id, olderSpeech)
    }

    func testNewerMissedSpeechIsReachableFromTheBackOfADeepQuietQueue() async throws {
        let old = Schema.dateToTimestamp(now.addingTimeInterval(-90 * 86_400))
        let newer = Schema.dateToTimestamp(now.addingTimeInterval(-26 * 3_600))
        // Use the two measured queue depths, not any private media or words.
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM quiet WHERE i<205255)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(old)+i,\(old)+i+10,'microphone','audio/batch_old_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet
            """)
        let missed = try await seed(at: now.addingTimeInterval(-30 * 3_600))
        let latest = try await seed(at: Schema.timestampToDate(newer))
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM quiet WHERE i<1865)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(newer),\(newer)+10,'microphone','audio/batch_tied_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet
            """)
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        for turn in 1...4 {
            let candidate = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
            if turn < 4 {
                XCTAssertEqual(candidate?.startTimeMilliseconds, old + 1)
            } else {
                XCTAssertEqual(candidate?.id, latest, "A 24-hour cutoff must not bury the newest missed speech")
            }
        }
        sqlite3_trace_v2(connection, 0, nil, nil)
        let steps = trace.entries.reduce(0) { $0 + $1.steps }
        print("NEWER_MISSED_SPEECH_VM_STEPS \(steps)")
        XCTAssertLessThan(steps, 100_000, "Four calls must not scan the preceding months")
        let statements = trace.entries.filter { $0.sql.contains("audio_captures") }
        let plans = try statements.flatMap { try plan($0.sql) }
        XCTAssertTrue(plans.contains { $0.contains("rowid<?") }, "Seek within the tied timestamp")
        XCTAssertFalse(plans.contains { $0.contains("TEMP B-TREE") || $0.contains("SCAN audio_captures") })
        let retry = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
        XCTAssertEqual(retry?.id, latest, "Rechecking after admission must not skip the selected recording")
        let excluded = try await queries.getFirstPassPendingBatch(now: now, excluding: [latest], preferSpeech: true)
        XCTAssertEqual(excluded?.id, missed, "Continue across the same-time boundary without the deferred file")
        let newest = try await seed(at: now.addingTimeInterval(-86_401))
        let resume = try await queries.getFirstPassPendingBatch(now: now, excluding: [latest, missed], preferSpeech: true)
        XCTAssertEqual(resume?.id, newest, "One replacement cannot postpone the next fresh seek indefinitely")
        let oldest = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertEqual(oldest?.startTimeMilliseconds, old + 1, "Ageing work keeps an independent turn")
        let fresh = try await seed(at: now.addingTimeInterval(-10))
        let current = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
        XCTAssertEqual(current?.id, fresh)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures WHERE transcript_status='pending'"), 205_255 + 1_865 + 4)
    }

    func testMissedSpeechRechecksRecentKeysWithoutLosingTheDeepCursor() async throws {
        let start = Schema.dateToTimestamp(now.addingTimeInterval(-2 * 86_400))
        let deep = try await seed(at: now.addingTimeInterval(-4 * 86_400))
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM quiet WHERE i<12000)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(start)+i,\(start)+i+10,'microphone','audio/batch_tied_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet
            """)
        let replay = try await seed(at: now.addingTimeInterval(-25 * 3_600))
        let quiet = try await seed(at: now.addingTimeInterval(-8 * 86_400))
        try exec("UPDATE audio_captures SET quality_flags='pending_low_energy_v1' WHERE id=\(quiet)")
        for _ in 0..<3 {
            let row = try await queries.getFirstPassPendingBatch(now: now, excluding: [replay], preferSpeech: true)
            XCTAssertEqual(row?.id, quiet)
        }
        // A row just outside the recent band may become visible above
        // the cursor after a clock change, retry, or cancelled privacy hold.
        let crossed = try await seed(at: now.addingTimeInterval(-86_399))
        var seen = [Int64]()
        for turn in 1...60 {
            let clock = now.addingTimeInterval(Double(turn * 10))
            let result = try await queries.getFirstPassPendingBatch(now: clock, preferSpeech: true)
            if let id = result?.id, id != quiet {
                if id == replay || id == crossed {
                    XCTAssertLessThanOrEqual(turn, 8, "An older sweep must not hide newly available recordings")
                }
                seen.append(id)
                try await queries.deleteTranscription(id: id)
                if id == deep { break }
            }
        }
        XCTAssertEqual(seen, [crossed, replay, deep])
    }

    func testBusyMissedPageDoesNotKeepServingOldMatchesBeforeANewlyAvailableBatch() async throws {
        let edge = Schema.dateToTimestamp(now.addingTimeInterval(-30 * 3_600))
        try exec("""
            WITH RECURSIVE recordings(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM recordings WHERE i<1024)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(edge)+i,\(edge)+i+10,'microphone','audio/batch_old_'||i,'pending',
                   CASE WHEN i>512 THEN 'pending_low_energy_v1' END FROM recordings
            """)
        let first = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
        XCTAssertEqual(first?.startTimeMilliseconds, edge + 1)
        let newer = try await seed(at: now.addingTimeInterval(-25 * 3_600))
        var earlier: [Int64] = []
        for _ in 0..<5 {
            let row = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
            let chosen = try XCTUnwrap(row)
            let retry = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
            XCTAssertEqual(retry?.id, chosen.id, "A permit wait must not silently change the selected row")
            if chosen.id == newer { break }
            earlier.append(chosen.id)
            try await queries.deleteTranscription(id: chosen.id)
        }
        XCTAssertLessThanOrEqual(earlier.count, 3, "Successful reads also owe a newer check")
    }

    func testMissedQuietReservesBothSidesOfOneDayWithoutFollowingEveryNewArrival() async throws {
        let ancient = try await seed(at: now.addingTimeInterval(-80 * 86_400), deferForLowEnergy: true)
        let speech = try await seed(at: now.addingTimeInterval(-20 * 86_400))
        let previous = try await seed(at: now.addingTimeInterval(-36 * 3_600), deferForLowEnergy: true)
        let start = now.addingTimeInterval(-17 * 3_600)
        let first = try await seed(at: start, deferForLowEnergy: true)
        let second = try await seed(at: start, deferForLowEnergy: true)
        let current = try await seed(at: now.addingTimeInterval(-100), deferForLowEnergy: true)
        func next(_ excluding: [Int64] = []) async throws -> Int64? {
            try await queries.getFirstPassPendingBatch(preferRecent: false, now: now,
                excluding: excluding, preferSpeech: true, order: .missedQuiet)?.id
        }
        let chosen = try await next()
        XCTAssertEqual(chosen, second)
        let incoming = try await seed(at: now.addingTimeInterval(-1_000), deferForLowEnergy: true)
        let tiedArrival = try await seed(at: start, deferForLowEnergy: true)
        let recheck = try await next()
        XCTAssertEqual(recheck, second)
        let deferred = try await next([second])
        XCTAssertEqual(deferred, first)
        try await queries.deleteTranscription(id: first)
        let older = try await next()
        XCTAssertEqual(older, previous)
        try await queries.deleteTranscription(id: previous)
        let wrap = try await next()
        XCTAssertEqual(wrap, speech)
        let refreshed = try await next()
        XCTAssertEqual(refreshed, incoming)
        let normal = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true, order: .recentQuietCheck)
        XCTAssertEqual(normal?.id, current)
        let fifo = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now)
        XCTAssertEqual(fifo?.id, ancient)
        let sameTime = try await next([incoming])
        XCTAssertEqual(sameTime, tiedArrival)
    }

    func testMissedQuietReservationHasABoundedSeekAndRejectsInvalidatedRows() async throws {
        let old = try await seed(at: now.addingTimeInterval(-60 * 86_400))
        let moment = now.addingTimeInterval(-2 * 86_400)
        let candidate = try await seed(at: moment, deferForLowEnergy: true)
        let stamp = Schema.dateToTimestamp(moment)
        try exec("""
            WITH RECURSIVE rows(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM rows WHERE i<1024)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(stamp),\(stamp)+1,'microphone',NULL,'pending',
                   '\(AudioPreparationMetadata.lowEnergyPending)' FROM rows
            """)
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        var ids: [Int64?] = []
        for _ in 0..<4 {
            ids.append(try await queries.getFirstPassPendingBatch(preferRecent: false, now: now,
                preferSpeech: true, order: .missedQuiet)?.id)
        }
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(ids, [old, old, candidate, candidate])
        let plans = try trace.entries.filter { $0.sql.contains("audio_captures") }.flatMap { try plan($0.sql) }
        XCTAssertFalse(plans.isEmpty)
        XCTAssertFalse(plans.contains { $0.contains("TEMP B-TREE") || $0.contains("SCAN audio_captures") })
        try exec("UPDATE audio_captures SET transcript_status='needs_repair' WHERE id=\(candidate)")
        let invalidated = try await queries.selectPendingAudio(.reservedFirstPass(id: candidate, excluding: []))
        XCTAssertNil(invalidated)
        let fallback = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now,
            preferSpeech: true, order: .missedQuiet)
        XCTAssertEqual(fallback?.id, old)
    }

    func testBusyQuietSweepAlsoRevisitsNewlyOverdueRows() async throws {
        let oldest = try await seed(at: now.addingTimeInterval(-60 * 86_400))
        var waiting = [Int64]()
        for index in 0..<16 {
            waiting.append(try await seed(at: now.addingTimeInterval(-108_000 + Double(index)),
                                          deferForLowEnergy: true))
        }
        func pick() async throws -> Int64 {
            let result = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now,
                preferSpeech: true, order: .missedQuiet)
            return try XCTUnwrap(result?.id)
        }
        var chosen = [Int64]()
        for index in 0..<10 {
            let id = try await pick()
            let pending = try await pick()
            XCTAssertEqual(pending, id)
            XCTAssertNotEqual(id, oldest)
            if index == 0 { _ = try await seed(at: now.addingTimeInterval(-1800), deferForLowEnergy: true) }
            try await queries.deleteTranscription(id: id)
            chosen.append(id)
        }
        XCTAssertEqual(Array(chosen.prefix(4)), Array(waiting.reversed().prefix(4)))
        XCTAssertFalse(waiting.contains(chosen[4]), "A long previous session must not hide the newest missed hint")
        XCTAssertTrue(chosen.contains(waiting[7]))
    }

    func testCrossingTheDayBoundaryCannotContinuouslyDisplaceTheNextMissedVoice() async throws {
        let older = try await seed(at: now.addingTimeInterval(-108_000))
        let head = try await seed(at: now.addingTimeInterval(-90_000))
        var seen = [Int64]()
        for turn in 0..<4 {
            let moment = now.addingTimeInterval(Double(turn * 10))
            if turn > 0 { _ = try await seed(at: moment.addingTimeInterval(-86_402)) }
            let row = try await queries.getFirstPassPendingBatch(preferRecent: false, now: moment,
                preferSpeech: true, order: .newestBeforePastDay)
            let id = try XCTUnwrap(row?.id)
            let again = try await queries.getFirstPassPendingBatch(preferRecent: false, now: moment,
                preferSpeech: true, order: .newestBeforePastDay)
            XCTAssertEqual(id, again?.id)
            try await queries.deleteTranscription(id: id)
            seen.append(id)
            if id == older { break }
        }
        XCTAssertEqual(seen, [head, older], "An arriving head cannot reset the deep sweep on every hit")
    }

    func testReservedSpeechFindsYesterdayWhileLiveAndBothOlderQueuesStayBusy() async throws {
        let quiet = try await seed(at: now.addingTimeInterval(-60 * 86_400))
        try exec("UPDATE audio_captures SET quality_flags='pending_low_energy_v1' WHERE id=\(quiet)")
        var old: Set<Int64> = [], today: Set<Int64> = []
        for index in 0..<12 {
            old.insert(try await seed(at: now.addingTimeInterval(-30 * 86_400 + Double(index))))
            today.insert(try await seed(at: now.addingTimeInterval(-3_600 + Double(index))))
        }
        let yesterday = try await seed(at: now.addingTimeInterval(-28 * 3_600))
        let edge = Schema.dateToTimestamp(now.addingTimeInterval(-26 * 3_600))
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM quiet WHERE i<580)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(edge),\(edge)+10,'microphone','audio/batch_quiet_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet
            """)
        var seen: [Int64] = []
        let orders: [AudioTranscriptionQueries.BacklogSpeechOrder] = [
            .oldest, .oldest, .oldestInPastDay, .newestBeforePastDay
        ]
        for turn in 1...8 {
            let clock = now.addingTimeInterval(Double(turn * 10))
            let live = try await seed(at: clock.addingTimeInterval(-10))
            let normal = try await queries.getFirstPassPendingBatch(now: clock, preferSpeech: true)
            XCTAssertEqual(normal?.id, live)
            let selected = try await queries.getFirstPassPendingBatch(preferRecent: false, now: clock, preferSpeech: true,
                order: orders[(turn - 1) % orders.count])
            let id = try XCTUnwrap(selected?.id)
            let admitted = try await queries.selectPendingAudio(.reservedFirstPass(id: id, excluding: []))
            XCTAssertEqual(admitted?.id, id)
            seen.append(id)
            let oldest = try await queries.getFirstPassPendingBatch(preferRecent: false, now: clock, preferSpeech: false)
            XCTAssertEqual(oldest?.id, quiet, "Speech recovery cannot spend the separate oldest turn")
            try await queries.deleteTranscription(id: id)
            try await queries.deleteTranscription(id: live)
        }
        XCTAssertTrue(seen.contains(yesterday), "Occupied first-pass queues cannot postpone yesterday until the oldest sweep wraps")
        XCTAssertFalse(old.isDisjoint(with: seen))
        XCTAssertFalse(today.isDisjoint(with: seen), "Missed speech from the last day also needs a turn")
    }

    func testReservedSpeechTurnRecoversThePastDayAndStillAdvancesThroughHistory() async throws {
        let start = Schema.dateToTimestamp(now.addingTimeInterval(-5 * 86_400))
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM quiet WHERE i<207306)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(start),\(start)+10,'microphone','audio/batch_quiet_'||i,'pending',
                   CASE WHEN i=700 THEN NULL ELSE 'pending_low_energy_v1' END FROM quiet
            """)
        let older = try scalar("SELECT id FROM audio_captures WHERE audio_path='audio/batch_quiet_700'")
        let lastTiedSpeech = try await seed(at: Schema.timestampToDate(start))
        let recovery = try await seed(at: now.addingTimeInterval(-23 * 3_600))
        let newer = try await seed(at: now.addingTimeInterval(-18 * 3_600))
        _ = try await seed(at: now.addingTimeInterval(-600))
        let recentSpeech = try await seed(at: now.addingTimeInterval(-180))
        let live = try await seed(at: now.addingTimeInterval(-70))
        let recent = try await queries.getFirstPassPendingBatch(now: now, preferSpeech: true)
        XCTAssertEqual(recent?.id, live)
        let noFresh = try await queries.getFirstPassPendingBatch(now: now, excluding: [live], preferSpeech: true)
        XCTAssertEqual(noFresh?.id, recentSpeech)

        let cancelledPermit = BackgroundProcessingPermit(threadCount: 1)
        cancelledPermit.cancellation.cancel()
        do {
            _ = try await BackgroundProcessingContext.$permit.withValue(cancelledPermit) {
                try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
            }
            XCTFail("A cancelled permit must leave both speech pages unread")
        } catch is CancellationError {}

        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        let selected = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(selected?.id, recovery, "A deep quiet queue must not hide yesterday's oldest speech-like batch")
        let steps = trace.entries.reduce(0) { $0 + $1.steps }
        print("RESERVED_SPEECH_QUERY_VM_STEPS \(steps)")
        XCTAssertLessThan(steps, 40_000, "Both speech reads must page through the status index")
        for entry in trace.entries where entry.sql.contains("audio_captures") {
            let plans = try plan(entry.sql)
            XCTAssertTrue(plans.contains { $0.contains("idx_audio_captures_transcript_status") })
            XCTAssertFalse(plans.contains { $0.contains("TEMP B-TREE") })
        }

        let admitted = try await queries.selectPendingAudio(.reservedFirstPass(id: recovery, excluding: []))
        XCTAssertEqual(admitted?.id, recovery, "The admission reread must keep the recovery batch")
        let deferred = try await queries.selectPendingAudio(.reservedFirstPass(id: recovery, excluding: [recovery]))
        XCTAssertNil(deferred, "An admission reread must respect newly deferred work")
        try await queries.deleteTranscription(id: recovery)
        let historyTrace = AutomaticAudioSQLTrace()
        beginTracing(historyTrace)
        let oldestSpeech = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(oldestSpeech?.id, Int64(older), "The historical sweep must continue after serving recovery")
        let historySteps = historyTrace.entries.reduce(0) { $0 + $1.steps }
        print("TIED_HISTORY_SPEECH_QUERY_VM_STEPS \(historySteps)")
        XCTAssertLessThan(historySteps, 20_000, "A timestamp tie must seek by row ID")
        let historyPlans = try historyTrace.entries.flatMap { try plan($0.sql) }
        XCTAssertTrue(historyPlans.contains { $0.contains("rowid>?") }, "The index must seek inside a timestamp tie")
        try await queries.deleteTranscription(id: Int64(older))
        let nextRecovery = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertEqual(nextRecovery?.id, newer)

        // Use only the ascending order here. Finding the last tied ID
        // with a descending probe would not demonstrate forward progress.
        var lastHistorical: Int64?
        for _ in 0..<410 {
            let next = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now,
                preferSpeech: true, order: .oldest)
            if next?.id == lastTiedSpeech {
                lastHistorical = next?.id
                break
            }
        }
        XCTAssertEqual(lastHistorical, lastTiedSpeech, "The historical sweep must reach the end of the timestamp tie")

        let quietTurn = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now)
        XCTAssertEqual(quietTurn?.startTimeMilliseconds, start)
        let quiet = try XCTUnwrap(quietTurn)
        let quietAdmission = try await queries.selectPendingAudio(.reservedFirstPass(id: quiet.id, excluding: []))
        XCTAssertEqual(quietAdmission?.id, quiet.id, "A reserved quiet batch also remains eligible for admission")
        XCTAssertFalse(quiet.hasSpeechPriority)
    }

    func testRecoveryPagesPastEqualTimeQuietRowsAndRevalidatesPrivacyAndExclusions() async throws {
        let start = Schema.dateToTimestamp(now.addingTimeInterval(-85_800))
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM quiet WHERE i<4096)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(start - 86_400_000),\(start - 86_399_990),'microphone','audio/batch_old_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet
            UNION ALL
            SELECT '',\(start),\(start + 10),'microphone','audio/batch_quiet_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet WHERE i <= 512
            """)
        let nonBatch = try await seed(at: now.addingTimeInterval(-85_800), path: "audio/segment.m4a")
        let tied = try await seed(at: now.addingTimeInterval(-85_800))
        let eligible = try await seed(at: now.addingTimeInterval(-85_800))
        let held = try await seed(at: now.addingTimeInterval(-15))
        let future = try await seed(at: now.addingTimeInterval(10))
        let hold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: hold, clickedAt: now)
        _ = try await database.prepareAudioPrivacyMedia(id: hold)
        _ = try await database.confirmAudioPrivacyHold(id: hold)

        let firstPage = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertEqual(firstPage?.startTimeMilliseconds, start - 86_400_000)
        let nextPage = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now,
            excluding: [tied], preferSpeech: true)
        XCTAssertEqual(nextPage?.id, eligible)

        let tieHold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: tieHold, clickedAt: now.addingTimeInterval(-85_790))
        let blockedAdmission = try await queries.selectPendingAudio(.reservedFirstPass(id: eligible, excluding: []))
        XCTAssertNil(blockedAdmission, "The admission reread must obey newly committed privacy holds")
        let unreadyHold = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertNil(unreadyHold, "A hold without media coverage suspends automatic selection")
        _ = try await database.prepareAudioPrivacyMedia(id: tieHold)
        let blocked = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertEqual(blocked?.id, firstPage?.id, "A newly held selection and future-dated audio cannot win recovery")
        XCTAssertNotEqual(blocked?.id, nonBatch)
        XCTAssertNotEqual(blocked?.id, held)

        let inserted = try await seed(at: now.addingTimeInterval(-86_395))
        let endOfSweep = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertEqual(endOfSweep?.id, firstPage?.id)
        let newSweep = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertEqual(newSweep?.id, inserted, "A new sweep can see a late insertion before the old cursor")
        let beforeInsertion = try await queries.getFirstPassPendingBatch(preferRecent: false,
            now: now.addingTimeInterval(-86_400), preferSpeech: true)
        XCTAssertEqual(beforeInsertion?.id, firstPage?.id, "A backwards clock excludes future-dated recovery rows")
        let afterExpiry = try await queries.getFirstPassPendingBatch(preferRecent: false,
            now: now.addingTimeInterval(650), preferSpeech: true)
        XCTAssertEqual(afterExpiry?.id, future, "The recovery window ages forward and admits newly current rows")
    }

    func testReservedHistoricalSpeechWrapsDespiteContinuousFreshArrivals() async throws {
        let quietStart = Schema.dateToTimestamp(now.addingTimeInterval(-3 * 86_400))
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM quiet WHERE i<1535)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(quietStart)+i,\(quietStart)+i+10,'microphone','audio/batch_quiet_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet
            """)
        let deferred = try await seed(at: Schema.timestampToDate(quietStart + 15))
        let first = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now,
            excluding: [deferred], preferSpeech: true)
        XCTAssertEqual(first?.startTimeMilliseconds, quietStart)
        let late = try await seed(at: Schema.timestampToDate(quietStart + 5))
        let restored = Int64(try scalar("SELECT id FROM audio_captures WHERE audio_path='audio/batch_quiet_25'"))
        try exec("UPDATE audio_captures SET quality_flags = NULL WHERE id = \(restored)")

        var resumedSpeech: [Int64] = []
        for turn in 1...7 {
            let clock = now.addingTimeInterval(Double(turn * 15))
            let fresh = try await seed(at: clock.addingTimeInterval(-10))
            let normalTurn = try await queries.getFirstPassPendingBatch(now: clock, preferSpeech: true)
            XCTAssertEqual(normalTurn?.id, fresh, "Fresh speech must keep its normal turn")

            let reservedTurn = try await queries.getFirstPassPendingBatch(preferRecent: false, now: clock,
                preferSpeech: true)
            XCTAssertNotEqual(reservedTurn?.id, fresh, "Fresh speech cannot keep the historical sweep from wrapping")
            if let selected = reservedTurn, selected.hasSpeechPriority, selected.id != fresh {
                resumedSpeech.append(selected.id)
                try await queries.deleteTranscription(id: selected.id)
            }
            try await queries.deleteTranscription(id: fresh)
        }

        XCTAssertEqual(resumedSpeech, [late, deferred, restored], "The next sweep revisits skipped keys in chronological order")
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures WHERE transcript_status='pending'"), 1535)
    }

    func testReservedRecentSpeechWrapsDespiteContinuousFreshArrivals() async throws {
        let quietStart = Schema.dateToTimestamp(now.addingTimeInterval(-23 * 3_600))
        let historicalStart = quietStart - 2 * 86_400_000
        try exec("""
            WITH RECURSIVE quiet(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM quiet WHERE i<4095)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status,quality_flags)
            SELECT '',\(historicalStart)+i,\(historicalStart)+i+10,'microphone','audio/batch_historical_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet
            UNION ALL
            SELECT '',\(quietStart)+i,\(quietStart)+i+10,'microphone','audio/batch_recent_'||i,'pending',
                   'pending_low_energy_v1' FROM quiet WHERE i<1024
            """)
        let first = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now, preferSpeech: true)
        XCTAssertEqual(first?.startTimeMilliseconds, historicalStart)
        let missed = try await seed(at: Schema.timestampToDate(quietStart + 10))

        var recovered: Int64?
        for turn in 1...5 {
            let clock = now.addingTimeInterval(Double(turn * 15))
            let fresh = try await seed(at: clock.addingTimeInterval(-10))
            let reserved = try await queries.getFirstPassPendingBatch(preferRecent: false, now: clock, preferSpeech: true)
            if reserved?.id == missed { recovered = reserved?.id }
            let normal = try await queries.getFirstPassPendingBatch(now: clock, preferSpeech: true)
            XCTAssertEqual(normal?.id, fresh, "Recovering speech before the cursor must preserve live priority")
            try await queries.deleteTranscription(id: fresh)
        }

        XCTAssertEqual(recovered, missed, "The recent sweep wraps while the historical sweep is still paging through quiet rows")
    }

    func testRecentRepairCursorDoesNotPromoteAncientOrFutureWorkToRecent() async throws {
        let week = now.addingTimeInterval(-7 * 86_400)
        let old = try await seed(at: week.addingTimeInterval(-0.010), status: "needs_repair")
        let boundary = try await seed(at: week, status: "needs_repair")
        let yesterday = try await seed(at: now.addingTimeInterval(-90_000), status: "needs_repair")
        let current = try await seed(at: now.addingTimeInterval(-100), status: "needs_repair")
        _ = try await seed(at: now.addingTimeInterval(30), status: "needs_repair")
        let result = try await queries.getNewestRepairBatch(recentAt: now)
        XCTAssertEqual(result?.id, current)
        let row = try XCTUnwrap(result)
        let earlier = try await queries.getNewestRepairBatch(before: (row.startTimeMilliseconds, row.id), recentAt: now)
        XCTAssertEqual(earlier?.id, yesterday)
        let next = try XCTUnwrap(earlier)
        let last = try await queries.getNewestRepairBatch(before: (next.startTimeMilliseconds, next.id), recentAt: now)
        XCTAssertEqual(last?.id, boundary)
        let edge = try XCTUnwrap(last)
        let past = try await queries.getNewestRepairBatch(before: (edge.startTimeMilliseconds, edge.id), recentAt: now)
        XCTAssertNil(past)
        let backlog = try await queries.getOldestRepairBatch()
        XCTAssertEqual(backlog?.id, old)
    }

    func testFirstPassEligibilitySurvivesAgeQuietHintsAndClockChanges() async throws {
        let quiet = try await seed(at: now.addingTimeInterval(-72 * 3_600))
        try exec("UPDATE audio_captures SET quality_flags = 'pending_low_energy_v1' WHERE id = \(quiet)")
        let speech = try await seed(at: now.addingTimeInterval(-180))
        let repair = try await seed(at: now.addingTimeInterval(-96 * 3_600), status: "needs_repair")
        let recent = try await queries.getFirstPassPendingBatch(now: now)
        XCTAssertEqual(recent?.id, speech, "A first pass older than two minutes remains eligible")
        let fairTurn = try await queries.getFirstPassPendingBatch(preferRecent: false, now: now)
        XCTAssertEqual(fairTurn?.id, quiet, "Quiet originals receive bounded fair first-pass turns")
        let advanced = try await queries.getFirstPassPendingBatch(now: now.addingTimeInterval(7 * 86_400))
        XCTAssertEqual(advanced?.id, quiet, "Even a week-old first pass remains eligible")
        let heavy = try await queries.getOldestRepairBatch()
        XCTAssertEqual(heavy?.id, repair)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures"), 3, "Read selection preserves every recording")
    }

    func testFreshLaneDefersLowEnergyHintWithoutCompletingOrLosingQuietAudio() async throws {
        let quiet = try await seed(at: now.addingTimeInterval(-90))
        try exec("UPDATE audio_captures SET quality_flags = 'pending_low_energy_v1' WHERE id = \(quiet)")
        let speech = try await seed(at: now.addingTimeInterval(-30))
        let selected = try await queries.getFreshPendingBatch(now: now)
        XCTAssertEqual(selected?.id, speech, "Quiet scheduling hints must not consume the live speech turn")
        let quietTime = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(quietTime?.id, quiet, "Quiet audio remains eligible for historical processing")
        let manual = try await queries.getUntranscribedBatches(limit: 10)
        XCTAssertEqual(manual.map(\.id), [quiet, speech])
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures WHERE transcript_status='pending'"), 2)
        try await queries.deleteTranscription(id: speech)
        let onlyQuiet = try await queries.getFreshPendingBatch(now: now)
        XCTAssertNil(onlyQuiet)
        let retained = try await queries.getRecentPendingBatch(now: now)
        XCTAssertEqual(retained?.id, quiet)
    }

    func testQuietBacklogAloneLeavesNoSpeechSoRepairIsAdmittable() async throws {
        let quietOld = try await seed(at: now.addingTimeInterval(-72 * 3_600))
        let quietRecent = try await seed(at: now.addingTimeInterval(-3_600))
        for id in [quietOld, quietRecent] {
            try exec("UPDATE audio_captures SET quality_flags = 'pending_low_energy_v1' WHERE id = \(id)")
        }
        let olderRepair = try await seed(at: now.addingTimeInterval(-96 * 3_600), status: "needs_repair")
        let newerRepair = try await seed(at: now.addingTimeInterval(-6 * 3_600), status: "needs_repair")
        let speech = try await queries.getSpeechPendingBatch(now: now)
        XCTAssertNil(speech, "The pending_low_energy_v1 backlog is not speech waiting")
        let repair = try await queries.getNewestRepairBatch()
        XCTAssertEqual(repair?.id, newerRepair, "Newest repair row first")
        let oldest = try await queries.getOldestRepairBatch()
        XCTAssertEqual(oldest?.id, olderRepair, "Oldest-first order is unchanged for the owner-cursor path")
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures"), 4, "Selection preserves every recording")
    }

    func testFreshOrRecentSpeechStillBeatsRepairLane() async throws {
        _ = try await seed(at: now.addingTimeInterval(-6 * 3_600), status: "needs_repair")
        let quiet = try await seed(at: now.addingTimeInterval(-72 * 3_600))
        try exec("UPDATE audio_captures SET quality_flags = 'pending_low_energy_v1' WHERE id = \(quiet)")
        let recent = try await seed(at: now.addingTimeInterval(-3_600))
        let recentSpeech = try await queries.getSpeechPendingBatch(now: now)
        XCTAssertEqual(recentSpeech?.id, recent)
        let fresh = try await seed(at: now.addingTimeInterval(-30))
        let freshSpeech = try await queries.getSpeechPendingBatch(now: now)
        XCTAssertEqual(freshSpeech?.id, fresh, "Fresh speech wins over recent speech and repair")
    }

    func testUnknownSchedulingMetadataStillGetsAFirstPass() async throws {
        let unknown = try await seed(at: now.addingTimeInterval(-30))
        try exec("UPDATE audio_captures SET quality_flags = 'unrecognized_future_hint' WHERE id = \(unknown)")
        let selected = try await queries.getFreshPendingBatch(now: now)
        XCTAssertEqual(selected?.id, unknown, "Only the exact supported hint may defer fresh processing")
    }

    func testFreshLaneIsChronologicalBoundedAndDoesNotClaimRepairs() async throws {
        _ = try await seed(at: now.addingTimeInterval(-121))
        let first = try await seed(at: now.addingTimeInterval(-90))
        let second = try await seed(at: now.addingTimeInterval(-30))
        _ = try await seed(at: now.addingTimeInterval(-100), status: "needs_repair")
        _ = try await seed(at: now.addingTimeInterval(1))
        let selected = try await queries.getFreshPendingBatch(now: now)
        XCTAssertEqual(selected?.id, first)
        try await queries.deleteTranscription(id: first)
        let next = try await queries.getFreshPendingBatch(now: now)
        XCTAssertEqual(next?.id, second)
        try await queries.deleteTranscription(id: second)
        let exhausted = try await queries.getFreshPendingBatch(now: now)
        XCTAssertNil(exhausted)
        let historical = try await queries.getOldestUntranscribedBatch()
        XCTAssertNotNil(historical, "Older saved audio is retained for catch-up")
    }

    func testRecentLaneChoosesNewestPendingAndSkipsRepairAndCompletedOutcomes() async throws {
        _ = try await seed(at: now.addingTimeInterval(-3_600))
        let newest = try await seed(at: now.addingTimeInterval(-60), path: "audio/batch_Élodie_😀_' OR 1=1 --.m4a")
        _ = try await seed(at: now.addingTimeInterval(-30), status: "needs_repair")
        _ = try await seed(at: now.addingTimeInterval(-20), status: "transcribed")
        _ = try await seed(at: now.addingTimeInterval(-10), status: "probable_silence")
        _ = try await seed(at: now.addingTimeInterval(-5), status: "needs_review")
        let selected = try await queries.getRecentPendingBatch(now: now)
        XCTAssertEqual(selected?.id, newest)
        XCTAssertEqual(selected?.audioPath, "audio/batch_Élodie_😀_' OR 1=1 --.m4a")
        let rows = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(rows.count, 3, "Read selection must not rewrite any retained status")
    }

    func testRecentHorizonIncludesBothExactBoundariesAndExcludesOutsideAndFuture() async throws {
        let start = now.addingTimeInterval(-24 * 3_600)
        _ = try await seed(at: start.addingTimeInterval(-0.001))
        let firstInside = try await seed(at: start)
        let finalInside = try await seed(at: now)
        _ = try await seed(at: now.addingTimeInterval(0.001))
        let newest = try await queries.getRecentPendingBatch(now: now)
        XCTAssertEqual(newest?.id, finalInside)
        try await queries.deleteTranscription(id: finalInside)
        let boundary = try await queries.getRecentPendingBatch(now: now)
        XCTAssertEqual(boundary?.id, firstInside)
        try await queries.deleteTranscription(id: firstInside)
        let outside = try await queries.getRecentPendingBatch(now: now)
        XCTAssertNil(outside)
    }

    func testClockChangeRecomputesWindowWithoutChangingStoredTimestamps() async throws {
        let older = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        let current = try await seed(at: now.addingTimeInterval(-60))
        let present = try await queries.getRecentPendingBatch(now: now)
        XCTAssertEqual(present?.id, current)
        let rewound = try await queries.getRecentPendingBatch(now: now.addingTimeInterval(-47 * 3_600))
        XCTAssertEqual(rewound?.id, older)
        let advanced = try await queries.getRecentPendingBatch(now: now.addingTimeInterval(48 * 3_600))
        XCTAssertNil(advanced)
        let rows = try await queries.getUntranscribedBatches(limit: 100)
        XCTAssertEqual(rows.map(\.startTimeMilliseconds), [
            Schema.dateToTimestamp(now.addingTimeInterval(-48 * 3_600)),
            Schema.dateToTimestamp(now.addingTimeInterval(-60))
        ])
    }

    func testTimestampTiesUseRowIDNewestForRecentAndOldestAcrossStatuses() async throws {
        let first = try await seed(at: now, status: "needs_repair")
        _ = try await seed(at: now)
        let newest = try await seed(at: now)
        let recent = try await queries.getRecentPendingBatch(now: now)
        let oldest = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(recent?.id, newest)
        XCTAssertEqual(oldest?.id, first)
    }

    func testOldestSelectsEitherStatusWithExactTiesAndHandlesSingleLane() async throws {
        let newerRepair = try await seed(at: now.addingTimeInterval(-40), status: "needs_repair")
        let pending = try await seed(at: now.addingTimeInterval(-60))
        let old = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(old?.id, pending)
        try await queries.deleteTranscription(id: pending)
        let repairOnly = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(repairOnly?.id, newerRepair)
        try await queries.deleteTranscription(id: newerRepair)
        let empty = try await queries.getOldestUntranscribedBatch()
        XCTAssertNil(empty)
        let pendingOnly = try await seed(at: now)
        let last = try await queries.getOldestUntranscribedBatch()
        XCTAssertEqual(last?.id, pendingOnly)
    }

    func testRecentAndOldestRejectNonBatchAndMissingMediaPaths() async throws {
        let invalidPath = try await seed(at: now, path: "audio/sentence.m4a")
        let noPath = try await seed(at: now)
        try exec("UPDATE audio_captures SET audio_path = NULL WHERE id = \(noPath)")
        let recent = try await queries.getRecentPendingBatch(now: now)
        let oldest = try await queries.getOldestUntranscribedBatch()
        XCTAssertNil(recent)
        XCTAssertNil(oldest)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures WHERE id IN (\(invalidPath), \(noPath))"), 2)
    }

    func testSelectedRowPreservesExactIntegerIdentityThroughCompletion() async throws {
        let id = try await seed(at: now)
        try exec("UPDATE audio_captures SET start_time = 10000002, end_time = 10001004 WHERE id = \(id)")
        let selected = try await queries.getRecentPendingBatch(now: Date(timeIntervalSince1970: 10_100))
        let batch = try XCTUnwrap(selected)
        XCTAssertEqual(batch.startTimeMilliseconds, 10_000_002)
        XCTAssertEqual(batch.endTimeMilliseconds, 10_001_004)
        let committed = try await queries.completePendingRawBatch(batch, with: [(
            sessionID: nil, text: "Retained exact sentence.", startTime: batch.startTime, endTime: batch.endTime,
            source: batch.source, confidence: 0.9, words: [], audioPath: batch.audioPath,
            transcriptionPass: 1, batchAudioPath: batch.audioPath, transcriptStatus: "transcribed",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil
        )])
        XCTAssertTrue(committed)
        let replay = try await queries.completePendingRawBatch(batch, with: [(
            sessionID: nil, text: "Stale duplicate.", startTime: batch.startTime, endTime: batch.endTime,
            source: batch.source, confidence: 0.9, words: [], audioPath: batch.audioPath,
            transcriptionPass: 1, batchAudioPath: batch.audioPath, transcriptStatus: "transcribed",
            detectedLanguage: "en", audioVariant: "raw", qualityFlags: nil
        )])
        XCTAssertFalse(replay)
    }

    func testManualQueryRetainsItsOriginalOldestFirstOrder() async throws {
        let recent = try await seed(at: now)
        let pending = try await seed(at: now.addingTimeInterval(-48 * 3_600))
        let repair = try await seed(at: now.addingTimeInterval(-72 * 3_600), status: "needs_repair")
        let selected = try await queries.getUntranscribedBatches(limit: 3)
        XCTAssertEqual(selected.map(\.id), [repair, pending, recent])
    }

    func testInvalidClockIsRejectedInsteadOfTrappingOrSelectingAllHistory() async throws {
        for interval in [Double.nan, .infinity, -.infinity, Double(Int64.max)] {
            do {
                _ = try await queries.getRecentPendingBatch(now: Date(timeIntervalSince1970: interval))
                XCTFail("Invalid clock must be rejected")
            } catch is DatabaseError {}
        }
    }

    func testSchemaAndStepFailuresPropagateRatherThanPretendingQueueIsEmpty() async throws {
        _ = try await seed(at: now)
        sqlite3_progress_handler(connection, 1, { _ in 1 }, nil)
        do {
            _ = try await queries.getOldestUntranscribedBatch()
            XCTFail("Interrupted SQLite read must throw")
        } catch is DatabaseError {}
        sqlite3_progress_handler(connection, 0, nil, nil)
        try exec("DROP INDEX idx_audio_captures_transcript_status")
        do {
            _ = try await queries.getRecentPendingBatch(now: now)
            XCTFail("Missing required installed-schema index must throw")
        } catch is DatabaseError {}
    }

    func testCancelledReadDoesNotSelectWork() async throws {
        _ = try await seed(at: now)
        let queries = try XCTUnwrap(self.queries)
        let now = self.now
        let gate = AutomaticAudioReadGate()
        let task = Task {
            await gate.wait()
            return try await queries.getRecentPendingBatch(now: now)
        }
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("Cancelled read must not return a candidate")
        } catch is CancellationError {}
        let count = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(count, 1)
    }

    func testLargeEligibleQueueUsesThreeIndexSeeksWithoutTemporarySort() async throws {
        let millis = Schema.dateToTimestamp(now)
        try exec("""
            WITH RECURSIVE sequence(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM sequence WHERE n < 20000)
            INSERT INTO audio_captures(text, start_time, end_time, source, audio_path, audio_size, transcript_status)
            SELECT '', \(millis)-n, \(millis)-n+10000, 'microphone', 'audio/batch_' || n || '.m4a', 60598,
                   CASE WHEN n % 2 = 0 THEN 'pending' ELSE 'needs_repair' END FROM sequence;
            """)
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        let newest = try await queries.getRecentPendingBatch(now: now)
        let oldest = try await queries.getOldestUntranscribedBatch()
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(newest?.startTimeMilliseconds, millis - 2)
        XCTAssertEqual(oldest?.startTimeMilliseconds, millis - 20_000)
        XCTAssertEqual(trace.entries.count, 3)
        XCTAssertLessThan(trace.entries.reduce(0) { $0 + $1.steps }, 250,
            "Eligible first candidates must not scan or sort a 20k-row backlog")
        for entry in trace.entries {
            let plans = try plan(entry.sql)
            print("AUTOMATIC_AUDIO_QUERY_VM_STEPS \(entry.steps) PLAN \(plans)")
            XCTAssertTrue(plans.contains { $0.contains("idx_audio_captures_transcript_status") })
            XCTAssertFalse(plans.contains { $0.contains("TEMP B-TREE") })
        }
    }

    func testRefinementOwnershipSeeksExactLegacyRawPathsBeforeQueueLimit() async throws {
        try exec("""
            WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<800),
            passes(p) AS (VALUES(1),(2),(3))
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,audio_path,transcript_status)
            SELECT 'Authored queue words',n,n+1,'system',p,'folder/legacy-'||n,'folder/legacy-'||n,'transcribed'
            FROM seq CROSS JOIN passes WHERE p<3 OR n<=795;
            WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<3000)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status)
            SELECT '',n+8000,n+8001,'microphone','unrelated-'||n,CASE WHEN n%2=0 THEN 'pending' ELSE 'old-status' END FROM seq;
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status)
            VALUES('',99000,99100,'microphone','folder/legacy-796','old-status');
            WITH RECURSIVE seq(n) AS (SELECT 797 UNION ALL SELECT n+1 FROM seq WHERE n<800)
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status)
            SELECT '',n+9000,n+9001,'system','folder/legacy-'||n,'pending' FROM seq;
            INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,transcript_status)
            VALUES('',700,800,'system','folder/old-aac','old-status');
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,audio_path,transcript_status)
            VALUES('Another original recording',810,815,'system',1,'folder/old-aac','folder/old-aac','transcribed');
            """)
        let earlyTrace = AutomaticAudioSQLTrace()
        let laterTrace = AutomaticAudioSQLTrace()
        beginTracing(earlyTrace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        let early = try await queries.getDistinctBatchPathsForRefinement(limit: 5)
        beginTracing(laterTrace)
        let later = try await queries.getDistinctBatchPathsForContextualRefinement(limit: 5)
        sqlite3_trace_v2(connection, 0, nil, nil)
        XCTAssertEqual(early, ["folder/old-aac"])
        XCTAssertEqual(later, (797...800).map { "folder/legacy-\($0)" })
        XCTAssertEqual(earlyTrace.entries.count, 1, "Capture the first-pass selector")
        XCTAssertEqual(laterTrace.entries.count, 1, "Capture the contextual selector")
        for selector in earlyTrace.entries + laterTrace.entries {
            let details = try plan(selector.sql)
            XCTAssertTrue(details.contains { $0.contains("SEARCH raw USING INDEX idx_audio_captures_repair (transcript_status=? AND audio_path=?)") })
            XCTAssertTrue(details.contains { $0.contains("SEARCH original USING INDEX idx_audio_captures_batch_pass_time (batch_audio_path=? AND transcription_pass=?)") })
            XCTAssertLessThan(selector.steps, 120_000, "Raw originals must be sought by path without scanning every pending file per candidate")
            print("REFINEMENT_ORIGIN_VM_STEPS \(selector.steps) PLAN \(details)")
        }
        let conflict = try await queries.recordingForRefinement(batchAudioPath: "folder/legacy-796", inputPass: 2)
        XCTAssertNil(conflict, "A conflicting original with an unexpected status and unrelated clock must still veto publication")
    }

    func testAutomaticRefinementReadsDeferWhileSharedConnectionIsHeld() async throws {
        let (path, recording) = try await seedRefinementRecording()
        let mutexAddress = UInt(bitPattern: try XCTUnwrap(sqlite3_db_mutex(connection)))
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                let mutex = OpaquePointer(bitPattern: mutexAddress)
                sqlite3_mutex_enter(mutex)
                continuation.resume()
                _ = release.wait(timeout: .now() + 5)
                sqlite3_mutex_leave(mutex)
            }
        }

        do {
            _ = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 2)
            XCTFail("A busy recording read must defer")
        } catch {
            XCTAssertEqual(error as? AudioContextReadError, .connectionBusy)
        }
        do {
            _ = try await queries.automaticNearbyRefinementText(forBatchPath: path, recording: recording)
            XCTFail("A busy context read must defer")
        } catch {
            XCTAssertEqual(error as? AudioContextReadError, .connectionBusy)
        }
        release.signal()

        // A manual read can wait for the owner to release the connection.
        let recovered = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
        XCTAssertEqual(recovered, recording)
        let context = try await queries.automaticNearbyRefinementText(forBatchPath: path, recording: recording)
        XCTAssertEqual(context, "Earlier fixture sentence")
    }

    func testRevokedReviewCannotBeginAutomaticRecordingOrContextReads() async throws {
        let (path, recording) = try await seedRefinementRecording()
        let permit = BackgroundProcessingPermit(threadCount: 1)
        permit.cancellation.cancel()
        try await BackgroundProcessingContext.$permit.withValue(permit) {
            do {
                _ = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 2)
                XCTFail("A revoked permit must not start a recording read")
            } catch is CancellationError {}
            do {
                _ = try await queries.automaticNearbyRefinementText(forBatchPath: path, recording: recording)
                XCTFail("A revoked permit must not start a context read")
            } catch is CancellationError {}
        }
        let recovered = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 2)
        XCTAssertEqual(recovered, recording)
    }

    func testAutomaticRefinementReadsRejectOpenTransactionsAndRetainWork() async throws {
        let (path, recording) = try await seedRefinementRecording()
        for begin in ["BEGIN DEFERRED", "BEGIN IMMEDIATE"] {
            try exec(begin)
            sqlite3_progress_handler(connection, 1, { _ in 1 }, nil)
            defer {
                sqlite3_progress_handler(connection, 0, nil, nil)
                try? exec("ROLLBACK")
            }
            do {
                _ = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 2)
                XCTFail("An automatic recording read cannot borrow another transaction")
            } catch AudioPrivacyIntervalError.unavailable {}
            do {
                _ = try await queries.automaticNearbyRefinementText(forBatchPath: path, recording: recording)
                XCTFail("An automatic context read cannot borrow another transaction")
            } catch AudioPrivacyIntervalError.unavailable {}
            XCTAssertEqual(sqlite3_get_autocommit(connection), 0)
            XCTAssertEqual(sqlite3_exec(connection, "SELECT 1", nil, nil, nil), SQLITE_INTERRUPT,
                           "The automatic reads must not replace the transaction owner's progress handler")
            sqlite3_progress_handler(connection, 0, nil, nil)
            if begin == "BEGIN IMMEDIATE" {
                let transactional = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
                XCTAssertEqual(transactional, recording)
                let context = try await queries.getNearbyRefinementText(forBatchPath: path, recording: recording)
                XCTAssertEqual(context, "Earlier fixture sentence")
            }
        }
        let recovered = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 2)
        XCTAssertEqual(recovered, recording)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM audio_captures"), 3)
    }

    func testAllHistoryContextProbeDoesNotReadThousandsOfScatteredPassTwoRows() async throws {
        // Old, completed second-pass sentences are interleaved with independent
        // recording times. Recent quiet windows must not trigger a full sort.
        try exec("""
            WITH RECURSIVE old(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM old WHERE i<5300)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,
                                       batch_audio_path,transcript_status,confidence)
            SELECT 'Old reviewed words',1600000000000+i,1600000000100+i,'microphone',2,
                   'audio/batch_old_'||i||'.m4a','transcribed',0.99 FROM old
            """)
        let (path, _) = try await seedRefinementRecording()
        try exec("""
            UPDATE audio_captures SET confidence=0.4 WHERE batch_audio_path='\(path)' AND transcription_pass=2;
            WITH RECURSIVE quiet(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM quiet WHERE i<300)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,transcript_status)
            SELECT '',1800000010000+i,1800000010100+i,'microphone',1,'transcribed' FROM quiet
            """)
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        let result = try await queries.automaticRefinementSelection(inputPass: 2,
            recentSince: Date(timeIntervalSince1970: 0), before: nil, excluding: [],
            requireNearbyContext: true, includeReviewedFirstPass: true)
        guard case .candidate(let hit) = result else { return XCTFail("A new quality revision should be checked immediately") }
        XCTAssertEqual(hit.path, path)
        let reads = trace.entries.filter { $0.sql.contains("pass_probe") }
        XCTAssertEqual(reads.count, 2)
        XCTAssertLessThan(reads.reduce(0) { $0 + $1.steps }, 50_000)
    }

    func testRecoveryOnlyRefinementPagesThroughAACAndChecksCompleteCandidateNames() async throws {
        let start = Schema.dateToTimestamp(now.addingTimeInterval(-60))
        let id = "aa3dbaf2-29d4-4b54-96b7-7f12b081c7ee"
        let recovery = "audio/2027/01/15/batch_\(start + 1)_microphone_\(id)_recovery.wav"
        let wrongFolder = "audio/other/01/15/batch_\(start + 1)_microphone_\(id)_recovery.wav"
        let invalidUUID = "audio/2027/01/15/batch_\(start + 1)_microphone_not-a-uuid_recovery.wav"
        let successor = "audio/2027/01/15/\(id).m4a"
        let fakeSuccessor = "audio/2027/01/15/\(id.uppercased()).m4a"
        try exec("""
            WITH RECURSIVE rows(i) AS (VALUES(1) UNION ALL SELECT i + 1 FROM rows WHERE i < 384)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,transcript_status)
            SELECT 'Completed ordinary AAC',\(start),\(start + 1),'microphone',1,
                   'audio/2027/01/15/batch_\(start)_microphone_' || i || '.m4a','transcribed' FROM rows;
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,audio_path,transcript_status)
            VALUES ('Wrong folder',\(start + 1),\(start + 2),'microphone',1,'\(wrongFolder)',NULL,'transcribed'),
                   ('Invalid identifier',\(start + 1),\(start + 2),'microphone',1,'\(invalidUUID)',NULL,'transcribed'),
                   ('Embedded NUL',\(start + 1),\(start + 2),'microphone',1,'\(recovery)' || char(0) || '.other',NULL,'transcribed'),
                   ('Recovered recording',\(start + 1),\(start + 2),'microphone',1,'\(recovery)',NULL,'transcribed'),
                   ('',\(start + 3),\(start + 4),'microphone',1,NULL,'\(fakeSuccessor)','transcribed'),
                   ('Malformed successor',\(start + 3),\(start + 4),'microphone',1,'\(fakeSuccessor)',NULL,'transcribed'),
                   ('',\(start + 3),\(start + 4),'microphone',1,NULL,'\(successor)','transcribed'),
                   ('Potential successor',\(start + 3),\(start + 4),'microphone',1,'\(successor)',NULL,'transcribed')
            """)
        let scope = AudioTranscriptionQueries.AutomaticRefinementScope.oldestBefore(now)
        let ordinary = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: nil, excluding: [])
        guard case .candidate(let ordinaryCandidate) = ordinary else { return XCTFail("Expected an ordinary AAC recording") }
        XCTAssertTrue(ordinaryCandidate.path.hasSuffix(".m4a"))
        XCTAssertNotEqual(ordinaryCandidate.path, successor)

        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            var cursor: AudioTranscriptionQueries.AutomaticRefinementCandidate?
            for _ in 0..<3 {
                let page = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [])
                guard case .scanIncomplete(let boundary) = page else { return XCTFail("Expected a bounded AAC-only page") }
                XCTAssertTrue(boundary.path.isEmpty)
                cursor = boundary
            }
            let page = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: cursor, excluding: [])
            guard case .candidate(let candidate) = page else { return XCTFail("Expected the recovered recording") }
            XCTAssertEqual(candidate.path, recovery)
            let exhausted = try await queries.automaticRefinementSelection(inputPass: 1, scope: scope, cursor: candidate, excluding: [])
            guard case .exhausted = exhausted else { return XCTFail("UUID names alone must fail review eligibility") }
        }
    }

    func testHistoricalRetainedDraftOpensLegacyRecoveryOnlyWithUsablePriorContext() async throws {
        let start = Schema.dateToTimestamp(now.addingTimeInterval(-3_600))
        let path = "audio/2027/01/15/batch_\(start)_microphone_\(UUID().uuidString.lowercased())_recovery.wav"
        // A legacy registration has no catalogue of paths. The saved comparison
        // disagreed but kept the first wording, so there is no pass-two row.
        let flags = [AudioPreparationMetadata.wordReview, AudioPreparationMetadata.contextRequested]
        try exec("""
            INSERT INTO retrace_recovery_recording VALUES('legacy-fixture','fixture-commitment',1);
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,audio_path,
                batch_audio_path,transcript_status,quality_flags)
            VALUES('Recover this wording',\(start),\(start + 3_000),'microphone',1,'\(path)',
                '\(path)','transcribed','\(flags.joined(separator: ","))')
            """)
        // Neither another track nor later-only text is a valid earlier hint.
        for (delta, source) in [(-8_000, AudioSource.system), (9_000, .microphone)] {
            let at = start + Int64(delta)
            let neighbour = "audio/2027/01/15/batch_\(at)_\(source.rawValue)_context.m4a"
            let when = Schema.timestampToDate(at)
            _ = try await queries.insertTranscription(sessionID: nil, text: "A nearby sentence from elsewhere",
                startTime: when, endTime: when.addingTimeInterval(3), source: source,
                confidence: 0.94, words: [], audioPath: neighbour, batchAudioPath: neighbour)
        }
        let withoutHint = try await queries.hasRecoveryRecordingsForReview(now: now)
        XCTAssertFalse(withoutHint)
        let previous = Schema.timestampToDate(start - 10_000)
        let hintPath = "audio/2027/01/15/batch_\(start - 10_000)_microphone_context.m4a"
        _ = try await queries.insertTranscription(sessionID: nil, text: "A useful earlier sentence",
            startTime: previous, endTime: previous.addingTimeInterval(3), source: .microphone,
            confidence: 0.94, words: [], audioPath: hintPath, batchAudioPath: hintPath)
        let waiting = try await queries.hasRecoveryRecordingsForReview(now: now)
        XCTAssertTrue(waiting)
        let selection = try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            try await queries.automaticRefinementSelection(inputPass: 2, scope: .oldestBefore(now.addingTimeInterval(-900)),
                cursor: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        }
        guard case .candidate(let chosen) = selection else { return XCTFail("Worker should find the same historical draft") }
        XCTAssertEqual(chosen.path, path)
        try exec("""
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,audio_path,
                batch_audio_path,transcript_status)
            VALUES('Already resolved',\(start),\(start + 3_000),'microphone',3,'\(path)','\(path)','transcribed')
            """)
        let superseded = try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            try await queries.automaticRefinementSelection(inputPass: 2, scope: .oldestBefore(now.addingTimeInterval(-900)),
                cursor: nil, excluding: [], requireNearbyContext: true, includeReviewedFirstPass: true)
        }
        if case .candidate = superseded { XCTFail("A cached hint cannot reopen superseded words") }
        try exec("DELETE FROM audio_captures WHERE transcription_pass = 3 AND audio_path = '\(path)'")
        try exec("UPDATE audio_captures SET quality_flags = quality_flags || ',\(AudioPreparationMetadata.contextReview)' WHERE audio_path = '\(path)'")
        let finished = try await queries.hasRecoveryRecordingsForReview(now: now)
        XCTAssertFalse(finished)
    }

    func testRecoveryReviewAvailabilityContinuesHistoryAndStopsAfterDeletion() async throws {
        let start = Schema.dateToTimestamp(now.addingTimeInterval(-3600))
        let path = "audio/2027/01/15/batch_\(start + 1)_microphone_\(UUID().uuidString.lowercased())_recovery.wav"
        try exec("""
            INSERT INTO retrace_recovery_recording VALUES('legacy-fixture','fixture-commitment',1);
            WITH RECURSIVE rows(i) AS (VALUES(1) UNION ALL SELECT i + 1 FROM rows WHERE i < 1024)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,transcript_status)
            SELECT 'Earlier ordinary recording', \(start), \(start + 1), 'microphone', 1,
                   'audio/batch_\(start)_microphone_' || i || '.m4a', 'transcribed' FROM rows
            """)
        let sentenceStart = Schema.timestampToDate(start + 1)
        let recovered = try await queries.insertTranscription(sessionID: nil, text: "A previously recovered recording", startTime: sentenceStart,
            endTime: sentenceStart.addingTimeInterval(0.5), source: .microphone, confidence: 0.5, words: [],
            audioPath: path, batchAudioPath: path)
        let first = try await queries.hasRecoveryRecordingsForReview(now: now)
        let second = try await queries.hasRecoveryRecordingsForReview(now: now)
        let third = try await queries.hasRecoveryRecordingsForReview(now: now)
        XCTAssertFalse(first)
        XCTAssertFalse(second)
        XCTAssertTrue(third)
        let fromProbe = try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            try await queries.automaticRefinementSelection(inputPass: 1, scope: .oldestBefore(now.addingTimeInterval(-900)),
                cursor: nil, excluding: [])
        }
        guard case .candidate(let historical) = fromProbe else { return XCTFail("Expected the earlier read's rechecked WAVE") }
        XCTAssertEqual(historical.path, path)
        _ = try await queries.deleteTranscription(id: recovered)
        let afterDeletion = try await queries.hasRecoveryRecordingsForReview(now: now)
        XCTAssertFalse(afterDeletion, "A historical receipt cannot keep admission active")
    }

    func testRegisteredRecoveryReviewSeeksUnderDenseAACInBothDirections() async throws {
        let historicalStart = Schema.dateToTimestamp(now.addingTimeInterval(-3600))
        let recentStart = Schema.dateToTimestamp(now.addingTimeInterval(-20))
        try exec("""
            WITH RECURSIVE rows(i) AS (VALUES(1) UNION ALL SELECT i + 1 FROM rows WHERE i < 100000)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,transcript_status)
            SELECT 'Ordinary AAC', \(historicalStart) - 100001 + i, \(historicalStart) - 100000 + i, 'microphone', 1,
                   'audio/batch_' || (\(historicalStart) - 100001 + i) || '_microphone_fixture.m4a', 'transcribed' FROM rows
            UNION ALL
            SELECT 'Ordinary AAC', \(recentStart) + i, \(recentStart) + i + 1, 'microphone', 1,
                   'audio/batch_' || (\(recentStart) + i) || '_microphone_fixture.m4a', 'transcribed' FROM rows
            """)
        let digest = String(repeating: "a", count: 64)
        for i in 1...24 {
            let timestamp = historicalStart - Int64(120_000 + i)
            let path = "audio/2027/01/15/batch_\(timestamp)_microphone_\(UUID().uuidString.lowercased())_recovery.wav"
            let rawID = 300_000 + Int64(i)
            try PipelineSQL.execute(connection, """
                INSERT INTO audio_captures(id,text,start_time,end_time,source,transcription_pass,audio_path,transcript_status)
                VALUES(?, '', ?, ?, 'microphone', 0, ?, 'pending')
                """, [.integer(rawID), .integer(timestamp), .integer(timestamp + 1), .text(path)])
            try RecoveryReviewSources.record(connection, path: path, rawID: rawID, start: timestamp,
                source: .microphone, digest: digest, isSuccessor: false)
        }
        var expectedPaths: [String] = []
        for timestamp in [historicalStart, recentStart] {
            let path = "audio/2027/01/15/batch_\(timestamp)_microphone_\(UUID().uuidString.lowercased())_recovery.wav"
            let start = Schema.timestampToDate(timestamp)
            let row = try await queries.insertTranscription(sessionID: nil, text: "Recovered speech", startTime: start,
                endTime: start.addingTimeInterval(0.5), source: .microphone, confidence: 0.55, words: [],
                audioPath: path, batchAudioPath: path)
            try RecoveryReviewSources.record(connection, path: path, rawID: row, start: timestamp,
                source: .microphone, digest: digest, isSuccessor: false)
            expectedPaths.append(path)
        }
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }

        try await AudioTranscriptionQueries.$automaticRecoveryOnly.withValue(true) {
            let cutoff = now.addingTimeInterval(-900)
            let recent = try await queries.automaticRefinementSelection(inputPass: 1, scope: .newestSince(cutoff),
                cursor: nil, excluding: [])
            guard case .candidate(let current) = recent else { return XCTFail("Expected a direct recent catalogue seek") }
            XCTAssertEqual(current.path, expectedPaths[1])
            let firstHistory = try await queries.automaticRefinementSelection(inputPass: 1, scope: .oldestBefore(cutoff),
                cursor: nil, excluding: [])
            guard case .scanIncomplete(let boundary) = firstHistory else { return XCTFail("Expected one screened catalogue page") }
            XCTAssertTrue(boundary.path.isEmpty)
            let secondHistory = try await queries.automaticRefinementSelection(inputPass: 1, scope: .oldestBefore(cutoff),
                cursor: boundary, excluding: [])
            guard case .candidate(let historical) = secondHistory else { return XCTFail("Expected the next catalogue recording") }
            XCTAssertEqual(historical.path, expectedPaths[0])
            let missed = try await queries.automaticRefinementSelection(inputPass: 1,
                scope: .missed(since: now.addingTimeInterval(-4000), before: cutoff),
                cursor: nil, excluding: [])
            guard case .candidate(let recovered) = missed else { return XCTFail("Expected a direct missed-window seek") }
            XCTAssertEqual(recovered.path, expectedPaths[0])
        }
        sqlite3_trace_v2(connection, 0, nil, nil)
        let selectionReads = trace.entries.filter { $0.sql.contains("pass_probe") }
        XCTAssertEqual(selectionReads.count, 4)
        XCTAssertTrue(selectionReads.allSatisfy { $0.sql.contains("source.path IN") })
        XCTAssertLessThan(selectionReads.reduce(0) { $0 + $1.steps }, 60_000)
    }

    func testAutomaticRefinementResolvesVerboseLegacyRecordingOncePerPage() async throws {
        let scopeStart = now.addingTimeInterval(-60)
        let start = Schema.dateToTimestamp(scopeStart)
        let verbose = "audio/batch_\(start)_verbose.m4a"
        let tied = "audio/batch_\(start)_tied.m4a"
        let longer = "audio/batch_\(start)_longer.m4a"
        let visible = "audio/batch_\(start + 65_000)_visible.m4a"
        let ambiguous = "audio/batch_\(start + 70_000)_ambiguous.m4a"
        try exec("""
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,transcript_status)
            VALUES ('Longer sentence',\(start),\(start + 500),'microphone',1,'\(longer)','transcribed'),
                   ('First sentence',\(start),\(start + 200),'microphone',1,'\(verbose)','transcribed'),
                   ('Tied sentence',\(start),\(start + 200),'microphone',1,'\(tied)','transcribed'),
                   ('Separate recording',\(start + 65_000),\(start + 66_000),'microphone',1,'\(visible)','transcribed'),
                   ('Mixed attribution',\(start + 70_000),\(start + 71_000),'microphone',1,'\(ambiguous)','transcribed'),
                   ('Conflicting original',\(start + 70_000),\(start + 71_000),'system',1,'\(ambiguous)','transcribed');
            WITH RECURSIVE sentences(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM sentences WHERE n<127)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,transcript_status)
            SELECT 'Another sentence',\(start),\(start + 200),'microphone',1,'\(verbose)','transcribed' FROM sentences;
            WITH RECURSIVE words(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM words WHERE n<1200)
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,transcript_status)
            SELECT 'word',\(start)-2000+n,\(start)-1999+n,'word',1,'\(verbose)','transcribed' FROM words;
            """)
        let trace = AutomaticAudioSQLTrace()
        beginTracing(trace)
        defer { sqlite3_trace_v2(connection, 0, nil, nil) }
        let first = try await queries.automaticRefinementSelection(inputPass: 1, scope: .oldestSince(scopeStart),
            cursor: nil, excluding: [])
        sqlite3_trace_v2(connection, 0, nil, nil)
        let read = try XCTUnwrap(trace.entries.first { $0.sql.contains("pass_probe") })
        print("VERBOSE_REFINEMENT_VM_STEPS \(read.steps)")
        XCTAssertLessThan(read.steps, 50_000, "Legacy word siblings should be checked once per recording, not once per sentence")
        guard case .candidate(let oldest) = first else { return XCTFail("Expected the oldest visible recording") }
        XCTAssertEqual(oldest.path, verbose)

        let olderTie = try await queries.automaticRefinementSelection(inputPass: 1, scope: .oldestSince(scopeStart),
            cursor: oldest, excluding: [])
        guard case .candidate(let nextOldest) = olderTie else { return XCTFail("Expected the next tied row") }
        XCTAssertEqual(nextOldest.path, tied, "An ascending cursor must use the earliest eligible sentence ID")
        let newest = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: scopeStart,
            before: nil, excluding: [])
        guard case .candidate(let latest) = newest else { return XCTFail("Expected the newest valid recording") }
        XCTAssertEqual(latest.path, visible, "Conflicting original tracks must still veto a candidate")
        let next = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: scopeStart,
            before: latest, excluding: [])
        guard case .candidate(let nextLatest) = next else { return XCTFail("Expected the longest tied recording") }
        XCTAssertEqual(nextLatest.path, longer, "End time precedes row ID when start times tie")
        let newerTie = try await queries.automaticRefinementSelection(inputPass: 1, recentSince: scopeStart,
            before: nextLatest, excluding: [])
        guard case .candidate(let newestTied) = newerTie else { return XCTFail("Expected the largest tied row ID") }
        XCTAssertEqual(newestTied.path, verbose, "A descending cursor must use the latest eligible sentence ID")

        let hold = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: hold, clickedAt: now)
        _ = try await database.prepareAudioPrivacyMedia(id: hold)
        var privatePage = try await queries.automaticRefinementSelection(inputPass: 1, scope: .oldestSince(scopeStart),
            cursor: nil, excluding: [])
        if case .scanIncomplete(let boundary) = privatePage {
            privatePage = try await queries.automaticRefinementSelection(inputPass: 1, scope: .oldestSince(scopeStart),
                cursor: boundary, excluding: [])
        }
        guard case .candidate(let afterHold) = privatePage else { return XCTFail("Expected a recording outside the hold") }
        XCTAssertEqual(afterHold.path, visible, "Neither hidden paths nor an ambiguous original can enter the queue")
    }

    func testAutomaticRecordingReadPreservesGenuineQueryFailures() async throws {
        let (path, _) = try await seedRefinementRecording()
        try exec("DROP TABLE audio_captures")
        do {
            _ = try await queries.automaticRecordingForRefinement(batchAudioPath: path, inputPass: 2)
            XCTFail("A schema failure must not look like an absent recording")
        } catch is DatabaseError {}
    }

    private func seedRefinementRecording() async throws -> (String, AudioTranscriptionQueries.RefinementRecording) {
        let start = Schema.dateToTimestamp(now)
        let prior = start - 10_000
        let path = "audio/batch_\(start)_system_fixture.m4a"
        let priorPath = "audio/batch_\(prior)_system_prior.m4a"
        try exec("""
            INSERT INTO audio_captures(text,start_time,end_time,source,transcription_pass,batch_audio_path,audio_path,transcript_status)
            VALUES('Earlier fixture sentence',\(prior),\(prior + 1000),'system',1,'\(priorPath)','\(priorPath)','transcribed'),
                  ('Current fixture sentence',\(start),\(start + 1000),'system',1,'\(path)','\(path)','transcribed'),
                  ('Current revised sentence',\(start),\(start + 1000),'system',2,'\(path)','\(path)','transcribed');
            """)
        let recording = try await queries.recordingForRefinement(batchAudioPath: path, inputPass: 2)
        return (path, try XCTUnwrap(recording))
    }

    private func beginTracing(_ trace: AutomaticAudioSQLTrace) {
        sqlite3_trace_v2(connection, UInt32(SQLITE_TRACE_PROFILE), { _, context, statement, _ in
            guard let context, let statement else { return 0 }
            let pointer = OpaquePointer(statement)
            guard let expanded = sqlite3_expanded_sql(pointer) else { return 0 }
            defer { sqlite3_free(expanded) }
            Unmanaged<AutomaticAudioSQLTrace>.fromOpaque(context).takeUnretainedValue().record(
                sql: String(cString: expanded), steps: sqlite3_stmt_status(pointer, SQLITE_STMTSTATUS_VM_STEP, 0))
            return 0
        }, Unmanaged.passUnretained(trace).toOpaque())
    }

    private func seed(at date: Date, status: String = "pending", path: String? = nil,
                      deferForLowEnergy: Bool = false) async throws -> Int64 {
        let id = try await queries.insertRawBatch(startTime: date, endTime: date.addingTimeInterval(10),
            source: .microphone, audioPath: path ?? "audio/batch_\(UUID().uuidString).m4a", audioSize: 60_598,
            deferForLowEnergy: deferForLowEnergy)
        if status != "pending" {
            try await queries.updateBatchOutcome(id: id, text: "", transcriptStatus: status,
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
        }
        return id
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw DatabaseError.queryExecutionFailed(String(cString: sqlite3_errmsg(connection)))
        }
    }

    private func scalar(_ sql: String) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(connection)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw DatabaseError.queryExecutionFailed("missing scalar") }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func plan(_ sql: String) throws -> [String] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(connection, "EXPLAIN QUERY PLAN \(sql)", -1, &stmt, nil) == SQLITE_OK else {
            throw DatabaseError.queryPreparationFailed(String(cString: sqlite3_errmsg(connection)))
        }
        defer { sqlite3_finalize(stmt) }
        var result: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW { result.append(String(cString: sqlite3_column_text(stmt, 3))) }
        return result
    }
}

private final class AutomaticAudioSQLTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(sql: String, steps: Int32)] = []
    var entries: [(sql: String, steps: Int32)] { lock.lock(); defer { lock.unlock() }; return storage }
    func record(sql: String, steps: Int32) {
        lock.lock(); defer { lock.unlock() }
        storage.append((sql, steps))
    }
}

private actor AutomaticAudioReadGate {
    private var open = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { open = true; continuation?.resume(); continuation = nil }
}
