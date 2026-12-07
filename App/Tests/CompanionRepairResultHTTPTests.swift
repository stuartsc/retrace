import Foundation
import XCTest
@testable import App

final class CompanionRepairResultHTTPTests: XCTestCase {
    func testAuthenticatedPendingReceiptsAndCompletedResultOverLoopback() async throws {
        let process = Process(), portPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        // A private loopback server emits the same envelope as the companion HTTP service.
        process.arguments = ["-I", "-c", #"""
            import json
            from http.server import BaseHTTPRequestHandler, HTTPServer
            class Read(BaseHTTPRequestHandler):
                def log_message(self, *args): pass
                def do_GET(self):
                    if self.headers.get("Authorization") != "Bearer " + "t" * 32:
                        self.send_error(401); return
                    parts = self.path.split("/")
                    if parts[:3] != ["", "v1", "results"] or len(parts) != 4:
                        self.send_error(404); return
                    job = parts[3]
                    reasons = {"a": "repair_baseline_unavailable", "b": "repair_baseline_mismatch"}
                    data = json.dumps(dict(jobID=job, state="pending", attempts=2, resultSHA256=None,
                                           reason=reasons.get(job[0]))).encode()
                    status = 202
                    if job[0] == "d": status, data = 200, b"completed fixture"
                    self.send_response(status); self.send_header("Content-Length", str(len(data)))
                    self.end_headers(); self.wfile.write(data)
            with HTTPServer(("127.0.0.1", 0), Read) as server:
                print(server.server_port, flush=True); server.serve_forever()
            """#]
        process.standardOutput = portPipe; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
        try portPipe.fileHandleForWriting.close()
        let text = String(decoding: portPipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try XCTUnwrap(UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)"))
        let client = try CompanionHTTPTransport(baseURL: url, bearerToken: String(repeating: "t", count: 32))
        let cases: [(String, CompanionResultPoll)] = [
            ("a", .deferredRepair(.missingEvidence)), ("b", .deferredRepair(.changedEvidence)),
            ("c", .pending), ("d", .complete(Data("completed fixture".utf8)))
        ]
        for (digit, expected) in cases {
            let actual = try await client.pollResult(id: String(repeating: digit, count: 64))
            XCTAssertEqual(actual, expected)
        }
        let legacy = try await client.result(id: String(repeating: "a", count: 64))
        XCTAssertNil(legacy)
        await client.close()
    }

    func testUnprovedAndLegacyPendingBodiesRemainOrdinaryPending() throws {
        let id = String(repeating: "a", count: 64)
        let valid: [String: Any] = ["jobID": id, "state": "pending", "attempts": 1,
                                    "reason": "repair_baseline_unavailable", "resultSHA256": NSNull()]
        for (field, invalid) in [
            ("jobID", "wrong"), ("state", "running"), ("attempts", 0), ("attempts", true),
            ("reason", "worker_offline"), ("reason", String(repeating: "x", count: 4_096)),
            ("resultSHA256", id)
        ] as [(String, Any)] {
            var value = valid; value[field] = invalid
            let bytes = try JSONSerialization.data(withJSONObject: value)
            XCTAssertEqual(CompanionHTTPTransport.pendingResult(bytes, id: id), .pending)
        }
        for missing in valid.keys {
            var value = valid; value[missing] = nil
            let bytes = try JSONSerialization.data(withJSONObject: value)
            XCTAssertEqual(CompanionHTTPTransport.pendingResult(bytes, id: id), .pending)
        }
        var oversized = valid
        oversized["padding"] = String(repeating: " ", count: 1_024)
        let padded = try JSONSerialization.data(withJSONObject: oversized)
        XCTAssertEqual(CompanionHTTPTransport.pendingResult(padded, id: id), .pending)
        XCTAssertEqual(CompanionHTTPTransport.pendingResult(Data(), id: id), .pending)
    }
}

/// Runs the real private companion HTTP + SQLite implementation. The test alone
/// advances its monotonic clock and emits worker heartbeats. It runs no model.
final class PendingRepairReceiver {
    struct State: Decodable {
        let permitted: Bool
        let attempt: String?
        let deadline: Double?
        let revoked: Int?
    }
    private let process = Process(), commands = Pipe(), replies = Pipe()
    let port: UInt16
    init(root: URL, repair: Data, media: URL) throws {
        let payload = root.appendingPathComponent("authored-repair.json")
        try repair.write(to: payload)
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", "-c", #"""
            import hashlib, json, sys, threading
            from pathlib import Path
            sys.path.insert(0, sys.argv[1])
            from retrace_companion import execution
            from retrace_companion.server import make_server
            now = 0
            execution.lease_clock = lambda: now
            server = make_server(("127.0.0.1", 0), Path(sys.argv[2]), "t" * 32)
            q = server.companion_queue
            payload, media = (Path(p).read_bytes() for p in sys.argv[3:])
            job = hashlib.sha256(payload).hexdigest()
            q.publish_object(hashlib.sha256(media).hexdigest(), media)
            q.publish(job, payload)
            execution.report_worker_state(q.db, "ready"); execution.heartbeat(q.db)
            assert q.claim()["jobID"] == job
            q.fail(job, "repair_baseline_unavailable")
            thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02})
            thread.start()
            print(server.server_port, flush=True)
            try:
                for line in sys.stdin:
                    now = int(line)
                    execution.heartbeat(q.db)
                    row = q.db.execute("SELECT attempt,deadline,revoked FROM execution_grants WHERE job_id=?", (job,)).fetchone()
                    state = dict(zip(("attempt", "deadline", "revoked"), row)) if row else {}
                    print(json.dumps(dict(state, permitted=execution.permitted(q.db, job))), flush=True)
            finally:
                server.shutdown(); thread.join(); server.server_close(); q.close()
            """#, scripts.path, root.appendingPathComponent("receiver").path, payload.path, media.path]
        process.standardOutput = replies; process.standardInput = commands
        try process.run()
        try replies.fileHandleForWriting.close(); try commands.fileHandleForReading.close()
        let text = String(decoding: replies.fileHandleForReading.availableData, as: UTF8.self)
        port = try XCTUnwrap(UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
    func at(_ seconds: Int) throws -> State {
        try commands.fileHandleForWriting.write(contentsOf: Data("\(seconds)\n".utf8))
        return try JSONDecoder().decode(State.self, from: replies.fileHandleForReading.availableData)
    }
    func close() {
        try? commands.fileHandleForWriting.close()
        process.waitUntilExit()
    }
}
