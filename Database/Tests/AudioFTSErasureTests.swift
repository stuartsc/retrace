import CryptoKit
import Foundation
import SQLCipher
import Shared
import XCTest
@testable import Database

final class AudioFTSErasureTests: XCTestCase {
    /// Physical storage experiment on an invented V12 audio database. The hold and
    /// confirmation have separate semantics. An end-to-end receipt also needs other owners.
    func testCompactionRemovesCurrentAndSupersededTokensFromEncryptedMainFileAfterReaderReleases() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("audio.db")
        let key = SymmetricKey(size: .bits256)
        let writer = try open(url, key: key, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { sqlite3_close_v2(writer) }
        XCTAssertEqual(try strings(writer, "PRAGMA journal_mode=WAL"), ["wal"])
        XCTAssertEqual(try PipelineSQL.integers(writer, "PRAGMA wal_autocheckpoint=0"), [0])
        XCTAssertEqual(try PipelineSQL.integers(writer, "PRAGMA secure_delete=ON"), [1])
        XCTAssertEqual(sqlite3_busy_timeout(writer, 0), SQLITE_OK)
        try await V12_AudioCaptures().migrate(db: writer)
        try PipelineSQL.execute(writer, "CREATE VIRTUAL TABLE temp.vocab USING fts5vocab(main,audio_captures_fts,'instance')")

        // Distinct leading letters avoid a shared term prefix. The suffix probe also finds a
        // surviving partial marker in a prefix-compressed FTS segment.
        func token(_ prefix: String) -> String { prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
        let neighbour = token("a"), ordinaryDelete = token("f"), superseded = token("m"), current = token("z")
        let longTranscript = Array(repeating: current, count: 512).joined(separator: " ")
        let insert = "INSERT INTO audio_captures(id,text,start_time,end_time,source) VALUES(?,?,?,?,'microphone')"
        try PipelineSQL.execute(writer, insert, [.integer(1), .text(neighbour), .integer(0), .integer(100)])
        try PipelineSQL.execute(writer, insert, [.integer(2), .text(superseded), .integer(100), .integer(200)])
        try PipelineSQL.execute(writer, insert, [.integer(3), .text(ordinaryDelete), .integer(200), .integer(300)])
        try PipelineSQL.execute(writer, "DELETE FROM audio_captures WHERE id=3")
        try DatabaseManager.verifyMainWALTruncation(writer)

        func vocab(_ token: String) throws -> [Int64] {
            try PipelineSQL.integers(writer, "SELECT DISTINCT doc FROM temp.vocab WHERE term=?", [.text(token)])
        }
        func shadowContains(_ token: String) throws -> Bool {
            let sql = """
                SELECT EXISTS(SELECT 1 FROM audio_captures_fts_data WHERE instr(block,CAST(?1 AS BLOB))>0
                         UNION ALL SELECT 1 FROM audio_captures_fts_idx WHERE instr(term,CAST(?1 AS BLOB))>0)
                """
            return try PipelineSQL.integers(writer, sql, [.text(String(token.suffix(24)))]) == [1]
        }
        func contains(_ pages: Data, _ token: String) -> Bool {
            pages.range(of: Data(token.suffix(24).utf8)) != nil
        }
        let before = try originalPages(url, key: key)
        for token in [ordinaryDelete, superseded, neighbour] {
            XCTAssertTrue(try shadowContains(token))
            XCTAssertTrue(contains(before, token))
        }
        XCTAssertEqual(try vocab(superseded), [2])
        XCTAssertEqual(try vocab(neighbour), [1])
        XCTAssertEqual(try vocab(ordinaryDelete), [], "An ordinary deletion still has bytes in the index and main file")

        // FTS5 records format 5 on the first secured update or delete. Readers older
        // than SQLite 3.42.0 cannot use that index. Only this disposable fixture opts in.
        let format = "SELECT v FROM audio_captures_fts_config WHERE k='version'"
        let secure = "SELECT v FROM audio_captures_fts_config WHERE k='secure-delete'"
        XCTAssertEqual(try PipelineSQL.integers(writer, format), [4])
        try PipelineSQL.execute(writer, "INSERT INTO audio_captures_fts(audio_captures_fts,rank) VALUES('secure-delete',1)")
        XCTAssertEqual(try PipelineSQL.integers(writer, secure), [1])
        XCTAssertEqual(try PipelineSQL.integers(writer, "PRAGMA main.secure_delete"), [1])
        try PipelineSQL.execute(writer, "UPDATE audio_captures SET text=? WHERE id=2", [.text(longTranscript)])
        XCTAssertEqual(try PipelineSQL.integers(writer, format), [5])
        XCTAssertEqual(try vocab(superseded), [])
        XCTAssertFalse(try shadowContains(superseded), "The secure update removed postings before compaction")
        XCTAssertEqual(try vocab(current), [2])
        XCTAssertTrue(try shadowContains(current))
        try DatabaseManager.verifyMainWALTruncation(writer)
        XCTAssertTrue(contains(try originalPages(url, key: key), current))

        let pinned = try open(url, key: key, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close_v2(pinned) }
        try PipelineSQL.execute(pinned, "BEGIN")
        let selected = "SELECT text FROM audio_captures WHERE id=2"
        XCTAssertEqual(try strings(pinned, selected), [longTranscript])
        XCTAssertEqual(try PipelineSQL.integers(pinned, secure), [1])
        try PipelineSQL.execute(writer, "DELETE FROM audio_captures WHERE id=2")
        XCTAssertEqual(sqlite3_changes(writer), 1)
        XCTAssertEqual(try vocab(current), [])
        XCTAssertFalse(try shadowContains(current), "The secure delete removed postings before compaction")
        try PipelineSQL.execute(writer, "INSERT INTO audio_captures_fts(audio_captures_fts) VALUES('optimize')")
        try PipelineSQL.execute(writer, "INSERT INTO audio_captures_fts(audio_captures_fts,rank) VALUES('integrity-check',1)")
        XCTAssertEqual(try strings(pinned, selected), [longTranscript])
        XCTAssertThrowsError(try DatabaseManager.verifyMainWALTruncation(writer)) { error in
            guard case DatabaseError.queryFailed(_, let reason) = error else { return XCTFail("Unexpected checkpoint failure: \(error)") }
            XCTAssertTrue(reason.contains("busy=1"), reason)
        }
        let wal = URL(fileURLWithPath: url.path + "-wal")
        XCTAssertGreaterThan(try fileSize(wal), 0)
        try PipelineSQL.execute(pinned, "COMMIT")
        try DatabaseManager.verifyMainWALTruncation(writer)
        XCTAssertEqual(try fileSize(wal), 0)

        // The long transcript occupied overflow pages. They remain part of the original
        // encrypted file after deletion, even when SQLite releases them onto its freelist.
        XCTAssertGreaterThan(try XCTUnwrap(PipelineSQL.integers(writer, "PRAGMA freelist_count").first), 0)
        let after = try originalPages(url, key: key)
        for token in [ordinaryDelete, superseded, current] {
            XCTAssertEqual(try vocab(token), [])
            XCTAssertFalse(try shadowContains(token))
            XCTAssertFalse(contains(after, token))
        }
        XCTAssertEqual(try strings(writer, "SELECT text FROM audio_captures"), [neighbour])
        let match = "SELECT rowid FROM audio_captures_fts WHERE audio_captures_fts MATCH ?"
        XCTAssertEqual(try PipelineSQL.integers(writer, match, [.text(neighbour)]), [1])
        XCTAssertEqual(try vocab(neighbour), [1])
        XCTAssertTrue(try shadowContains(neighbour))
        XCTAssertTrue(contains(after, neighbour))
    }

    private func open(_ url: URL, key: SymmetricKey, flags: Int32) throws -> OpaquePointer {
        let hex = key.withUnsafeBytes { $0.map { String(format: "%02hhx", $0) }.joined() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let handle = db,
              sqlite3_exec(handle, "PRAGMA key = \"x'\(hex)'\"", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(db)
            throw CocoaError(.fileReadCorruptFile)
        }
        return handle
    }

    private func strings(_ db: OpaquePointer, _ sql: String) throws -> [String] {
        try PipelineSQL.query(db, sql) { String(cString: try XCTUnwrap(sqlite3_column_text($0, 0))) }
    }

    // URL.resourceValues caches its first size across a checkpoint. Read fresh file attributes.
    private func fileSize(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.size] as? NSNumber).intValue
    }

    /// Reopen the original file with an empty WAL and no writer activity. This checks the
    /// fixture's current database pages. It cannot speak for filesystem snapshots or backups.
    private func originalPages(_ url: URL, key: SymmetricKey) throws -> Data {
        let db = try open(url, key: key, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close_v2(db) }
        guard try fileSize(URL(fileURLWithPath: url.path + "-wal")) == 0,
              try PipelineSQL.integers(db, "PRAGMA cipher_use_hmac") == [1],
              try strings(db, "PRAGMA cipher_integrity_check").isEmpty,
              try strings(db, "PRAGMA integrity_check") == ["ok"] else { throw CocoaError(.fileReadCorruptFile) }
        let count = try XCTUnwrap(PipelineSQL.integers(db, "PRAGMA page_count").first)
        let size = try XCTUnwrap(PipelineSQL.integers(db, "PRAGMA page_size").first)
        guard (512...65_536).contains(size), (1...(1_048_576 / size)).contains(count) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let expectedBytes = Int(count * size)
        let header = Data("SQLite format 3\0".utf8)
        guard try fileSize(url) == expectedBytes, try !Data(contentsOf: url).starts(with: header) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let pageSize = Int(size)
        var image = Data()
        let modules = try strings(db, "SELECT name FROM pragma_module_list WHERE name='sqlite_dbpage'")
        if modules == ["sqlite_dbpage"] {
            _ = try PipelineSQL.query(db, "SELECT pgno,data FROM sqlite_dbpage('main') ORDER BY pgno") { row in
                guard sqlite3_column_int64(row, 0) == Int64(image.count / pageSize + 1),
                      sqlite3_column_bytes(row, 1) == pageSize, let bytes = sqlite3_column_blob(row, 1) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                image.append(bytes.assumingMemoryBound(to: UInt8.self), count: pageSize)
            }
        } else {
            // The pinned SQLCipher's sqlite3_serialize walks the original pager by number,
            // including freelist pages. It substitutes an all-zero page on read error. Reject
            // that result even if such a page could occur legitimately in a larger database.
            var length: Int64 = 0
            let bytes = try XCTUnwrap(sqlite3_serialize(db, "main", &length, 0))
            defer { sqlite3_free(bytes) }
            guard length == expectedBytes else { throw CocoaError(.fileReadCorruptFile) }
            image = Data(bytes: bytes, count: expectedBytes)
            for offset in stride(from: 0, to: image.count, by: pageSize) {
                guard image[offset..<(offset + pageSize)].contains(where: { $0 != 0 }) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        guard image.count == expectedBytes, image.starts(with: header) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }
}
