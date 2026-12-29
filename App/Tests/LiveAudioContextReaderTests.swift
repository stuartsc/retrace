import Foundation
import Shared
import SQLCipher
import XCTest
@testable import App
@testable import Database

final class LiveAudioContextReaderTests: XCTestCase {
    private var containers: [ServiceContainer] = []
    private var readers: [LiveAudioContextReader] = []
    private var directories: [URL] = []
    private var pointers: [OpaquePointer] = []

    override func tearDown() async throws {
        for reader in readers { await reader.close() }
        for container in containers { try await container.shutdown() }
        for pointer in pointers { XCTAssertEqual(sqlite3_close_v2(pointer), SQLITE_OK) }
        for directory in directories { try FileManager.default.removeItem(at: directory) }
    }

    func testCoordinatorFactoryPreservesPaginationAcrossRepeatedAcquisition() async throws {
        let (services, coordinator, start) = try await makeCoordinator()
        let end = start.addingTimeInterval(10)
        let firstReader = try await coordinator.getLiveAudioContextReader()
        let first = try await firstReader.getContextPage(from: start, to: end, limit: 1)
        let secondReader = try await coordinator.getLiveAudioContextReader()
        XCTAssertTrue(firstReader === secondReader)
        let second = try await secondReader.getContextPage(from: start, to: end, limit: 1,
            before: XCTUnwrap(first.nextCursor))
        let thirdReader = try await coordinator.getLiveAudioContextReader()
        let third = try await thirdReader.getContextPage(from: start, to: end, limit: 1,
            before: XCTUnwrap(second.nextCursor))
        XCTAssertEqual((first.entries + second.entries + third.entries).map(\.text),
            ["Authored passage 2", "Authored passage 1", "Authored passage 0"])
        XCTAssertNil(third.nextCursor)
        let refinementReader = try await services.getAutomaticRefinementSelectionReader()
        XCTAssertFalse(refinementReader === firstReader)
        let pendingReader = try await services.getPendingAudioSelectionReader()
        let samePendingReader = try await services.getPendingAudioSelectionReader()
        XCTAssertTrue(pendingReader === samePendingReader)
        XCTAssertFalse(pendingReader === firstReader)
        XCTAssertFalse(pendingReader === refinementReader)
        _ = try await pendingReader.getPendingAudioSummary(limit: 5)
        _ = try await refinementReader.selectAutomaticRefinement(inputPass: 1, recentSince: start,
            before: nil, excluding: [], requireNearbyContext: false)
        // The actual service close must revoke a retained factory result before
        // the canonical SQLite writer closes, even if a view still retains it.
        await services.setBeforeDatabaseCloseForTesting {
            do {
                _ = try await firstReader.getContextPage(from: start, to: end)
                XCTFail("The reader must close before the recording database")
            } catch AudioContextReadError.closed { }
            do {
                _ = try await pendingReader.selectPendingAudio(.fresh(excluding: []))
                XCTFail("The pending audio reader must close before the recording database")
            } catch AudioContextReadError.closed { }
            do {
                _ = try await refinementReader.selectAutomaticRefinement(inputPass: 1, recentSince: start,
                    before: nil, excluding: [], requireNearbyContext: false)
                XCTFail("The refinement reader must close before the recording database")
            } catch AudioContextReadError.closed { }
        }
        try await services.shutdown()
        do {
            _ = try await coordinator.getLiveAudioContextReader()
            XCTFail("A shut-down service container cannot mint another reader")
        } catch AudioContextReadError.closed { }
        do {
            _ = try await firstReader.getContextEntry(id: first.entries[0].id)
            XCTFail("A retained reader cannot access its released connection")
        } catch AudioContextReadError.closed { }

        let (_, reopened, _) = try await makeCoordinator()
        let replacement = try await reopened.getLiveAudioContextReader()
        do {
            _ = try await replacement.getContextPage(from: start, to: end,
                before: XCTUnwrap(first.nextCursor))
            XCTFail("A continuation must not cross recording-reader lifetimes")
        } catch AudioContextReadError.invalidContinuation { }
    }

    func testOwnedFileReaderObservesCommittedChangesWithoutBorrowingWriterTransaction() async throws {
        let (path, writer) = try makePrivateFile()
        let reader = LiveAudioContextReader(openConnection: { try SQLiteConnection(readOnlyDatabasePath: path) })
        readers.append(reader)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(10)
        let first = try await reader.getContextPage(from: start, to: end)
        XCTAssertEqual(first.entries.map(\.id), [1])
        try writer.execute(sql: "BEGIN IMMEDIATE")
        try writer.execute(sql: "INSERT INTO audio_captures(id,text,start_time,end_time,source) VALUES(2,'Authored pending commit',1700000002000,1700000003000,'microphone')")
        let duringWrite = try await reader.getContextPage(from: start, to: end)
        XCTAssertEqual(duringWrite.entries.map(\.id), [1])
        try writer.commit()
        let committed = try await reader.getContextPage(from: start, to: end)
        XCTAssertEqual(committed.entries.map(\.id), [2, 1])
    }

    #if DEBUG
    func testPendingQueueReadsCommittedRowsWhileWriterIsLockedAndRechecksPrivacy() async throws {
        let path = try makePrivateDirectory().appendingPathComponent("pending.sqlite").path
        let database = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await database.initialize()
        let pointer = await database.getConnection()
        let handle = try XCTUnwrap(pointer)
        let writer = SQLiteConnection(db: handle)
        let canonical = AudioTranscriptionQueries(db: handle)
        let reader = LiveAudioContextReader(database: database, busyTimeoutMilliseconds: 0)
        let now = Date()
        let start = now.addingTimeInterval(-15)
        let committedPath = "audio/batch_committed.m4a"
        let pendingPath = "audio/batch_pending.m4a"

        do {
            let id = try await canonical.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(5),
                source: .system, audioPath: committedPath, audioSize: 100)
            try writer.beginTransaction()
            // Registration returns only after its own commit. The competing
            // writer needs an uncommitted row, so create it in this transaction.
            try writer.execute(sql: """
                INSERT INTO audio_captures(text, start_time, end_time, source, audio_path, audio_size,
                                           transcription_pass, pipeline_version, transcript_status, audio_variant)
                SELECT text, start_time - 15000, end_time - 15000, source, '\(pendingPath)', audio_size,
                       transcription_pass, pipeline_version, transcript_status, audio_variant
                FROM audio_captures WHERE id = \(id)
                """)
            XCTAssertEqual(sqlite3_changes(handle), 1)
            XCTAssertEqual(sqlite3_get_autocommit(handle), 0)
            let mutex = UInt(bitPattern: try XCTUnwrap(sqlite3_db_mutex(handle)))
            let release = DispatchSemaphore(value: 0)
            let selection: UntranscribedBatch?
            do {
                defer { release.signal() }
                await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async {
                        let address = OpaquePointer(bitPattern: mutex)
                        sqlite3_mutex_enter(address)
                        entered.resume()
                        _ = release.wait(timeout: .now() + 5)
                        sqlite3_mutex_leave(address)
                    }
                }
                let started = ContinuousClock.now
                selection = try await reader.selectPendingAudio(.fresh(excluding: []))
                let candidate = try XCTUnwrap(selection)
                let valid = try await reader.automaticPendingRawBatchMatches(candidate, isRepair: false)
                let current = try await reader.pendingRawBatchMatches(candidate)
                XCTAssertTrue(valid && current, "Exact reads must also avoid the busy writer")
                XCTAssertLessThan(started.duration(to: .now), .seconds(3))
            }
            XCTAssertEqual(selection?.audioPath, committedPath)
            try writer.commit()
            let afterCommit = try await reader.selectPendingAudio(.fresh(excluding: []))
            XCTAssertEqual(afterCommit?.audioPath, pendingPath)
            let candidate = try XCTUnwrap(afterCommit)
            let canonicalBeforeHold = try await canonical.automaticPendingRawBatchMatches(candidate, isRepair: false)
            XCTAssertTrue(canonicalBeforeHold)

            _ = try await database.holdFiveMinutesOfAudio(id: UUID(), clickedAt: now)
            let afterHold = try await reader.selectPendingAudio(.fresh(excluding: []))
            XCTAssertNil(afterHold)
            let canonicalAfterHold = try await canonical.automaticPendingRawBatchMatches(candidate, isRepair: false)
            XCTAssertFalse(canonicalAfterHold)
            let visible = try await reader.automaticPendingRawBatchMatches(candidate, isRepair: false)
            XCTAssertFalse(visible)
        } catch {
            if sqlite3_get_autocommit(handle) == 0 { try? writer.rollback() }
            await reader.close()
            try await database.close()
            throw error
        }
        await reader.close()
        try await database.close()
    }

    func testPendingQueueContinuesOldestSpeechPagingOnTheSameConnection() async throws {
        let path = try makePrivateDirectory().appendingPathComponent("pending-pages.sqlite").path
        let database = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await database.initialize()
        let pointer = await database.getConnection()
        let writer = SQLiteConnection(db: try XCTUnwrap(pointer))
        let reader = LiveAudioContextReader(database: database, busyTimeoutMilliseconds: 0)
        do {
            try writer.execute(sql: """
                WITH RECURSIVE rows(n) AS (VALUES (1) UNION ALL SELECT n + 1 FROM rows WHERE n < 512)
                INSERT INTO audio_captures(text,start_time,end_time,source,audio_path,audio_size,transcript_status,quality_flags)
                SELECT '',1700000000000+n,1700000001000+n,'system','audio/batch_quiet_' || n || '.m4a',100,'pending',
                    '\(AudioPreparationMetadata.lowEnergyPending)' FROM rows;
                """)
            _ = try await AudioTranscriptionQueries(db: try XCTUnwrap(pointer)).insertRawBatch(
                startTime: Date(timeIntervalSince1970: 1_700_000_002),
                endTime: Date(timeIntervalSince1970: 1_700_000_003), source: .system,
                audioPath: "audio/batch_old_speech.m4a", audioSize: 100)
            let request = AudioTranscriptionQueries.PendingAudioSelection.firstPass(preferRecent: false,
                excluding: [], preferSpeech: true)
            let firstPage = try await reader.selectPendingAudio(request)
            XCTAssertEqual(firstPage?.audioPath, "audio/batch_quiet_1.m4a")
            let secondPage = try await reader.selectPendingAudio(request)
            XCTAssertEqual(secondPage?.audioPath, "audio/batch_old_speech.m4a")
        } catch {
            await reader.close()
            try await database.close()
            throw error
        }
        await reader.close()
        try await database.close()
    }

    func testAutomaticSelectionUsesCommittedWALStateAndCurrentPrivacy() async throws {
        let path = try makePrivateDirectory().appendingPathComponent("selection.sqlite").path
        let database = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await database.initialize()
        let pointer = await database.getConnection()
        let handle = try XCTUnwrap(pointer)
        let writer = SQLiteConnection(db: handle)
        let reader = LiveAudioContextReader(database: database, busyTimeoutMilliseconds: 0)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let committedPath = "audio/batch_1700000000000_system_committed.m4a"
        let pendingPath = "audio/batch_1700000002000_system_pending.m4a"

        do {
            try writer.execute(sql: """
                INSERT INTO audio_captures(text,start_time,end_time,source,batch_audio_path,transcript_status)
                VALUES('Committed fixture',1700000000000,1700000001000,'system','\(committedPath)','transcribed');
                """)
            try writer.beginTransaction()
            try writer.execute(sql: """
                INSERT INTO audio_captures(text,start_time,end_time,source,batch_audio_path,transcript_status)
                VALUES('Pending fixture',1700000002000,1700000003000,'system','\(pendingPath)','transcribed');
                """)
            let mutex = UInt(bitPattern: try XCTUnwrap(sqlite3_db_mutex(handle)))
            let release = DispatchSemaphore(value: 0)
            let selection: AudioTranscriptionQueries.AutomaticRefinementSelection
            do {
                defer { release.signal() }
                await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async {
                        let address = OpaquePointer(bitPattern: mutex)
                        sqlite3_mutex_enter(address)
                        entered.resume()
                        _ = release.wait(timeout: .now() + 5)
                        sqlite3_mutex_leave(address)
                    }
                }
                let began = ContinuousClock.now
                selection = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: start,
                    before: nil, excluding: [], requireNearbyContext: false)
                let loaded = try await reader.automaticRecordingForRefinement(batchAudioPath: committedPath, inputPass: 1)
                let recording = try XCTUnwrap(loaded)
                let context = try await reader.automaticNearbyRefinementText(forBatchPath: committedPath, recording: recording)
                XCTAssertNil(context, "The uncommitted neighbour must be invisible")
                XCTAssertLessThan(began.duration(to: .now), .seconds(3))
            }
            if case let .candidate(candidate) = selection { XCTAssertEqual(candidate.path, committedPath) }
            else { XCTFail("Selection must reach committed work while the writer is busy") }
            try writer.commit()
            let afterCommit = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: start,
                before: nil, excluding: [], requireNearbyContext: false)
            if case let .candidate(candidate) = afterCommit { XCTAssertEqual(candidate.path, pendingPath) }
            else { XCTFail("The next selection must observe the committed write") }

            _ = try await database.holdFiveMinutesOfAudio(id: UUID(), clickedAt: start.addingTimeInterval(4))
            let afterHold = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: start,
                before: nil, excluding: [], requireNearbyContext: false)
            if case .exhausted = afterHold {} else { XCTFail("The existing reader must see the newly provisioned hold") }
            let queries = AudioTranscriptionQueries(db: handle)
            let afterValidation = try await queries.automaticRecordingForRefinement(batchAudioPath: pendingPath, inputPass: 1)
            XCTAssertNil(afterValidation, "Discovery cannot authorise a recording read after a privacy hold")
            let afterReaderValidation = try await reader.automaticRecordingForRefinement(batchAudioPath: committedPath, inputPass: 1)
            XCTAssertNil(afterReaderValidation)

            let permit = BackgroundProcessingPermit(threadCount: 1)
            permit.cancellation.cancel()
            try await BackgroundProcessingContext.$permit.withValue(permit) {
                do {
                    _ = try await reader.selectAutomaticRefinement(inputPass: 1, recentSince: start,
                        before: nil, excluding: [], requireNearbyContext: false)
                    XCTFail("A revoked permit must not select a recording")
                } catch is CancellationError {}
            }
        } catch {
            if sqlite3_get_autocommit(handle) == 0 { try? writer.rollback() }
            await reader.close()
            try await database.close()
            throw error
        }
        await reader.close()
        try await database.close()
    }
    #endif

    func testConcurrentFirstReadsShareOneConnectionAndCursorIdentity() async throws {
        let (path, writer) = try makePrivateFile()
        try writer.execute(sql: "INSERT INTO audio_captures(id,text,start_time,end_time,source) VALUES(2,'Authored second passage',1700000002000,1700000003000,'microphone')")
        let opens = LiveAudioOpenCounter()
        let reader = LiveAudioContextReader(openConnection: {
            await opens.increment()
            await Task.yield()
            return try SQLiteConnection(readOnlyDatabasePath: path)
        })
        readers.append(reader)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        async let first = reader.getContextPage(from: start, to: start.addingTimeInterval(10), limit: 1)
        async let second = reader.getContextPage(from: start, to: start.addingTimeInterval(10), limit: 1)
        let pages = try await (first, second)
        XCTAssertEqual(pages.0.entries.map(\.id), pages.1.entries.map(\.id))
        let count = await opens.count
        XCTAssertEqual(count, 1)
        for cursor in [try XCTUnwrap(pages.0.nextCursor), try XCTUnwrap(pages.1.nextCursor)] {
            let continued = try await reader.getContextPage(from: start, to: start.addingTimeInterval(10),
                limit: 1, before: cursor)
            XCTAssertEqual(continued.entries.map(\.id), [1])
        }
    }

    func testCloseJoinsOpeningBeforeReleasingOwnedConnection() async throws {
        let (path, _) = try makePrivateFile()
        let entered = expectation(description: "owned connection open is held")
        let gate = LiveAudioOpenGate(entered: entered)
        let reader = LiveAudioContextReader(openConnection: {
            // Own an actual independent connection while the factory is held.
            let connection = try SQLiteConnection(readOnlyDatabasePath: path)
            await gate.hold()
            return connection
        })
        readers.append(reader)
        let closeEntered = expectation(description: "close has revoked read admission")
        await reader.setCloseRequestForTesting { closeEntered.fulfill() }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let read = Task { try await reader.getContextPage(from: start, to: start.addingTimeInterval(10)) }
        await fulfillment(of: [entered], timeout: 3)
        let closeCompletions = LiveAudioOpenCounter()
        let close = Task { await reader.close(); await closeCompletions.increment() }
        await fulfillment(of: [closeEntered], timeout: 3)
        try? await Task.sleep(for: .milliseconds(50))
        let prematureCompletions = await closeCompletions.count
        XCTAssertEqual(prematureCompletions, 0, "Close must remain joined to the held connection open")
        // Even though close is waiting, no competing request may reopen it.
        do {
            _ = try await reader.getContextEntry(id: 1)
            XCTFail("Closing readers must reject new work immediately")
        } catch AudioContextReadError.closed { }
        catch {
            await gate.release()
            _ = try? await read.value
            await close.value
            throw error
        }
        await gate.release()
        let readResult = await read.result
        await close.value
        do {
            _ = try readResult.get()
            XCTFail("An open finishing after close cannot publish a reader")
        } catch AudioContextReadError.closed { }
        let finalCompletions = await closeCompletions.count
        XCTAssertEqual(finalCompletions, 1)
    }

    private func makeCoordinator() async throws -> (ServiceContainer, AppCoordinator, Date) {
        let services = ServiceContainer(inMemory: true)
        containers.append(services)
        try await services.database.initialize()
        let coordinator = AppCoordinator(services: services)
        let value = await coordinator.getAudioTranscriptionQueries()
        let writer = try XCTUnwrap(value)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<3 {
            _ = try await writer.insertTranscription(sessionID: nil, text: "Authored passage \(index)",
                startTime: start.addingTimeInterval(Double(index)), endTime: start.addingTimeInterval(Double(index + 1)),
                source: .microphone, confidence: nil, words: [])
        }
        return (services, coordinator, start)
    }

    private func makePrivateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("live-audio-reader-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        directories.append(directory)
        return directory
    }

    private func makePrivateFile() throws -> (String, SQLiteConnection) {
        let path = try makePrivateDirectory().appendingPathComponent("authored.sqlite").path
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &raw, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil), SQLITE_OK)
        let pointer = try XCTUnwrap(raw)
        pointers.append(pointer)
        let writer = SQLiteConnection(db: pointer)
        try writer.execute(sql: "PRAGMA journal_mode=WAL")
        try writer.execute(sql: """
            CREATE TABLE audio_captures (
                id INTEGER PRIMARY KEY, session_id TEXT, text TEXT NOT NULL,
                start_time INTEGER NOT NULL, end_time INTEGER NOT NULL, source TEXT NOT NULL,
                confidence REAL, created_at INTEGER DEFAULT 0, audio_path TEXT, audio_size INTEGER,
                transcript_status TEXT DEFAULT 'transcribed', detected_language TEXT,
                audio_variant TEXT DEFAULT 'original', quality_flags TEXT,
                transcription_pass INTEGER DEFAULT 1, batch_audio_path TEXT)
            """)
        try writer.execute(sql: "INSERT INTO audio_captures(id,text,start_time,end_time,source) VALUES(1,'Authored committed passage',1700000000000,1700000001000,'microphone')")
        return (path, writer)
    }
}

private actor LiveAudioOpenCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor LiveAudioOpenGate {
    let entered: XCTestExpectation
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    init(entered: XCTestExpectation) { self.entered = entered }
    func hold() async {
        entered.fulfill()
        if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}
