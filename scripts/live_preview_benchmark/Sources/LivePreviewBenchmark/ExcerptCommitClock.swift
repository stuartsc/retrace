import Foundation
import Shared
import SQLCipher

/// The same autocommit raw INSERT boundary used by the saved-draft latency
/// test. Trace only this private writer, after the unrelated backlog is loaded.
final class ExcerptCommitClock: @unchecked Sendable {
    struct Insert { let start: UInt64; let completed: UInt64 }
    private let lock = NSLock()
    private let closeLock = NSLock()
    private var db: OpaquePointer?
    private var start: UInt64?
    private var inserts: [Int64: Insert] = [:]

    init(_ db: OpaquePointer) throws {
        self.db = db
        let code = sqlite3_trace_v2(db, UInt32(SQLITE_TRACE_STMT | SQLITE_TRACE_PROFILE), { kind, context, statement, detail in
            guard let context, let statement, let nativeSQL = sqlite3_sql(OpaquePointer(statement)) else { return 0 }
            let sql = String(cString: nativeSQL)
            guard sql.hasPrefix("INSERT INTO audio_captures ("), sql.contains("'pending', 'raw'") else { return 0 }
            let trace = Unmanaged<ExcerptCommitClock>.fromOpaque(context).takeUnretainedValue()
            if kind == UInt32(SQLITE_TRACE_STMT) {
                guard let detail, !String(cString: detail.assumingMemoryBound(to: CChar.self)).hasPrefix("--") else { return 0 }
                trace.lock.withLock { trace.start = AudioCaptureClock.nowNanos() }
            } else if let writer = sqlite3_db_handle(OpaquePointer(statement)), sqlite3_get_autocommit(writer) == 1 {
                let id = sqlite3_last_insert_rowid(writer)
                trace.lock.withLock {
                    if let start = trace.start { trace.inserts[id] = .init(start: start, completed: AudioCaptureClock.nowNanos()) }
                    trace.start = nil
                }
            }
            return 0
        }, Unmanaged.passUnretained(self).toOpaque())
        guard code == SQLITE_OK else { throw FixtureError.invalidInput }
    }

    func insert(for id: Int64) -> Insert? { lock.withLock { inserts[id] } }
    func close() {
        // The fixture may retry cleanup after its SQLite connection has closed.
        // Trace callbacks can take the data lock while SQLite serialises removal.
        closeLock.withLock {
            guard let db else { return }
            sqlite3_trace_v2(db, 0, nil, nil)
            self.db = nil
        }
    }
}
