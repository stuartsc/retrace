import Foundation
import SQLCipher
import Shared
import XCTest
@testable import Database

final class WALCheckpointIntegrityTests: XCTestCase {
    func testNamedMemoryDatabaseCanCheckpointAndCloseWithoutAWALArtifact() async throws {
        let uri = "file:checkpoint-\(UUID().uuidString)?mode=memory&cache=shared"
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(uri, &handle, SQLITE_OPEN_URI | SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let seed = try XCTUnwrap(handle)
        defer { sqlite3_close_v2(seed) }
        XCTAssertEqual(sqlite3_exec(seed, "CREATE TABLE private_fixture(id INTEGER PRIMARY KEY AUTOINCREMENT); " +
            "INSERT INTO sqlite_sequence(name,seq) VALUES('frame',0)", nil, nil, nil), SQLITE_OK)
        let database = DatabaseManager(databasePath: uri)
        try await database.initialize()
        try await database.checkpoint(maxRetries: 1)
        try await database.close()
        let ready = await database.isReady()
        XCTAssertFalse(ready)
    }

    func testHeldReaderCannotAcknowledgeTruncationUntilItsPagesAndWALAreReleased() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("private.db").path

        // Seed the existing offset marker so private initialization does not look up a Rewind library.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let setup = try XCTUnwrap(handle)
        let seed = "CREATE TABLE checkpoint_fixture(id INTEGER PRIMARY KEY AUTOINCREMENT, value TEXT); " +
            "INSERT INTO sqlite_sequence(name,seq) VALUES('frame',0); INSERT INTO checkpoint_fixture(value) VALUES('keep');"
        XCTAssertEqual(sqlite3_exec(setup, seed, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(setup), SQLITE_OK)

        let manager = DatabaseManager(testingUnencryptedDatabasePath: path)
        try await manager.initialize()
        let opened = await manager.getConnection()
        let writer = try XCTUnwrap(opened)
        XCTAssertEqual(sqlite3_busy_timeout(writer, 0), SQLITE_OK)
        try await manager.checkpoint(maxRetries: 1)

        var readHandle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &readHandle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        let reader = try XCTUnwrap(readHandle)
        defer { sqlite3_close_v2(reader) }
        XCTAssertEqual(sqlite3_exec(reader, "BEGIN; SELECT value FROM checkpoint_fixture", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "INSERT INTO checkpoint_fixture(value) VALUES('private fixture')", nil, nil, nil), SQLITE_OK)
        func fileBytes() throws -> Int64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: path + "-wal")
            return try XCTUnwrap(attributes[.size] as? NSNumber).int64Value
        }
        func checkpointRow() throws -> [Int32] {
            let rows = try PipelineSQL.query(writer, "PRAGMA main.wal_checkpoint(TRUNCATE)") { statement in
                (0..<3).map { sqlite3_column_int(statement, $0) }
            }
            XCTAssertEqual(rows.count, 1)
            return try XCTUnwrap(rows.first)
        }
        let pinned = try checkpointRow()
        XCTAssertEqual(pinned[0], 1)
        XCTAssertGreaterThan(pinned[1], pinned[2])
        XCTAssertGreaterThan(try fileBytes(), 0)
        func expectPending() async throws {
            do {
                try await manager.checkpoint(maxRetries: 1)
                XCTFail("The main WAL is still pinned by a real reader")
            } catch StorageError.walCheckpointFailed(let retries) {
                XCTAssertEqual(retries, 1)
            }
            XCTAssertGreaterThan(try fileBytes(), 0)
        }
        try await expectPending()
        // The next reader pins a newer snapshot. All frames can reach the main
        // database while TRUNCATE still cannot obtain the exclusive read lock.
        XCTAssertEqual(sqlite3_exec(reader, "COMMIT; BEGIN; SELECT value FROM checkpoint_fixture", nil, nil, nil), SQLITE_OK)
        let copied = try checkpointRow()
        XCTAssertEqual(copied[0], 1)
        XCTAssertGreaterThan(copied[1], 0)
        XCTAssertEqual(copied[1], copied[2])
        try await expectPending()
        XCTAssertEqual(sqlite3_exec(reader, "COMMIT", nil, nil, nil), SQLITE_OK)
        try await manager.checkpoint(maxRetries: 1)
        XCTAssertEqual(try fileBytes(), 0)
        XCTAssertEqual(try checkpointRow(), [0, 0, 0])
        XCTAssertEqual(try PipelineSQL.integers(writer, "SELECT COUNT(*) FROM checkpoint_fixture"), [2])
        try await manager.close()
    }
}
