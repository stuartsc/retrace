import Foundation
import Shared
import XCTest
@testable import App

final class LiveSpellingHintsTests: XCTestCase {
    private let met = FrameMetadata(appBundleID: "test.fixture", windowName: "A")
    private let address = URL(string: "http://127.0.0.1:9011/mcp")!

    func testOptInAndAddressAreExplicitAndPrivate() throws {
        let name = "io.retrace.fixture.\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        XCTAssertFalse(LiveSpellingSettings.current(in: preferences).enabled)
        for value in ["https://example.org/mcp", "http://remote.ts.net/mcp", "http://user@localhost/mcp",
                      "http://localhost/mcp?token=hi", "https://example.ts.net/intel_search"] {
            XCTAssertThrowsError(try LiveSpellingSettings.save(enabled: true, endpoint: value, in: preferences))
            XCTAssertFalse(LiveSpellingSettings.current(in: preferences).enabled)
        }
        let enabled = try LiveSpellingSettings.save(enabled: true, endpoint: address.absoluteString, in: preferences)
        XCTAssertTrue(enabled.enabled)
        XCTAssertEqual(LiveSpellingSettings.current(in: preferences), enabled)
        XCTAssertFalse(try LiveSpellingSettings.save(enabled: false, endpoint: "invalid", in: preferences).enabled)
    }

    func testSlowRequestDoesNotBlockAndARevokedResultCannotReenter() async throws {
        let slow = SpellingRequestFixture(), wall = Date()
        let hints = LiveSpellingHints(wall: { wall }, observeWorkspace: false) { _, _ in await slow.terms() }
        hints.setActive(true)
        hints.observed(met, at: wall)
        XCTAssertNil(hints.snapshot())
        let beforeConsent = await slow.calls
        XCTAssertEqual(beforeConsent, 0)
        hints.configure(address)
        hints.observed(met, at: wall)
        XCTAssertNil(hints.snapshot())
        for _ in 0..<150 {
            if await slow.calls == 1 { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        let requests = await slow.calls
        XCTAssertEqual(requests, 1)
        // A redaction supersedes an older admitted frame that arrives late.
        hints.observed(.init(appBundleID: "test.fixture", redactionReason: "blocked"),
                       at: wall.addingTimeInterval(1))
        hints.observed(met, at: wall)
        await slow.finish(["Kestrel"])
        XCTAssertNil(hints.snapshot())
        hints.configure(nil)
        hints.observed(met, at: wall.addingTimeInterval(2))
        XCTAssertNil(hints.snapshot())
    }

    func testLeaseIsBoundedAndClearsOnContextChangePrivacyAndExpiry() async throws {
        let clock = SpellingTestClock(), wall = Date()
        let hints = LiveSpellingHints(now: { clock.read() }, wall: { wall }, observeWorkspace: false) { _, _ in
            ["Jacaranda", "jacaranda", "Harper Vale", "unsafe@example.com"]
        }
        hints.configure(address)
        hints.setActive(true)
        hints.observed(met, at: wall)
        func fetch() async throws -> LiveSpellingHints.Lease {
            for _ in 0..<300 {
                if let lease = hints.snapshot() { return lease }
                try await Task.sleep(for: .milliseconds(3))
            }
            throw SpellingFixtureError.missingLease
        }
        let first = try await fetch()
        XCTAssertEqual(first.terms, ["Jacaranda", "Harper Vale"])
        XCTAssertTrue(hints.admits(first))
        hints.observed(.init(appBundleID: "test.fixture", windowName: "B"), at: wall)
        XCTAssertFalse(hints.admits(first))
        clock.advance(61)
        let second = try await fetch()
        hints.setActive(false)
        XCTAssertFalse(hints.admits(second))
        clock.advance(61)
        hints.setActive(true)
        hints.observed(met, at: wall)
        let third = try await fetch()
        clock.advance(900)
        XCTAssertFalse(hints.admits(third))
        XCTAssertNil(hints.snapshot())
        hints.configure(nil)
    }

    func testWireHandshakeSendsOnlyTimeSourcesAndLimitAndReadsSSE() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpellingMCPFixture.self]
        let words = try await FuseIntelSpellingClient.terms(at: address, now: SpellingMCPFixture.wall, configuration: config)
        XCTAssertEqual(words, ["Harper Vale"])
    }

    func testOnlyFreshAdmittedSourcesInsideIntervalCanSupplyTerms() {
        let wall = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = ISO8601DateFormatter().string(from: wall)
        let states = ["outlook_email": ["verdict": "fresh"], "teams_chat_one": ["verdict": "fresh"],
                      "teams_chat_two": ["verdict": "stale"], "teams_transcript_one": ["verdict": "fresh"]]
        let health: [String: Any] = ["daemon": [:], "synced": ["snapshot_stale": false, "as_of": stamp, "sources": states]]
        let sources = FuseIntelSpellingClient.freshSources(health, now: wall)
        XCTAssertEqual(sources, ["email", "teams"])
        XCTAssertTrue(FuseIntelSpellingClient.freshSources(health, now: wall.addingTimeInterval(1801)).isEmpty)
        let rows: [[String: Any]] = [
            ["source": "teams", "timestamp": stamp, "participants": ["Harper Vale", "private@address.au", "https://private", "Harper Vale"]],
            ["source": "teams_chat", "timestamp": stamp, "participants": ["Stale"]],
            ["source": "email", "timestamp": "2020-01-01T00:00:00Z", "participants": ["Old"]],
            ["source": "teams", "timestamp": stamp, "body": "Do not copy this text"]]
        let within = DateInterval(start: wall.addingTimeInterval(-900), end: wall)
        XCTAssertEqual(FuseIntelSpellingClient.extract(["events":rows], sources: sources, interval: within), ["Harper Vale"])
        XCTAssertEqual(FuseIntelSpellingClient.extract(["events":rows, "degraded":["neo4j":true]], sources: sources, interval: within), [])
        let words = (0..<200).map { "Fixture" + String(UnicodeScalar(0x4e00+$0)!) }
        let lease = LiveSpellingHints.Lease(terms: FuseIntelSpellingClient.normalized(words), generation: UUID(), expiry: .now)
        XCTAssertEqual(lease.terms.count, 100)
        XCTAssertLessThanOrEqual(lease.whisperPrompt?.utf8.count ?? 999, 192)
    }
}

private enum SpellingFixtureError: Error { case missingLease }

private actor SpellingRequestFixture {
    var calls = 0
    private var continuation: CheckedContinuation<[String], Never>?
    func terms() async -> [String] {
        calls += 1
        return await withCheckedContinuation { continuation = $0 }
    }
    func finish(_ words: [String]) { continuation?.resume(returning: words); continuation = nil }
}

private final class SpellingTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    func read() -> ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ seconds: Int) { lock.withLock { instant = instant.advanced(by: .seconds(seconds)) } }
}

/// A URL loading fixture for the actual MCP exchange. Every unexpected field fails the test.
private final class SpellingMCPFixture: URLProtocol, @unchecked Sendable {
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            var body: Data
            if let direct = request.httpBody { body = direct }
            else {
                let input = try XCTUnwrap(request.httpBodyStream)
                input.open()
                defer { input.close() }
                body = Data()
                var buf = [UInt8](repeating: 0, count: 512)
                while body.count <= 4096 {
                    let count = input.read(&buf, maxLength: buf.count)
                    guard count >= 0 else { throw SpellingFixtureError.missingLease }
                    if count == 0 { break }
                    body.append(contentsOf: buf.prefix(count))
                }
            }
            let rpc = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            let method = try XCTUnwrap(rpc["method"] as? String)
            let id = rpc["id"] as? Int
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(url.absoluteString, "http://127.0.0.1:9011/mcp")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            let stamp = ISO8601DateFormatter().string(from: Self.wall)
            var result: [String: Any] = [:]
            switch method {
            case "initialize":
                XCTAssertEqual(id, 1)
                result = ["protocolVersion": "2025-11-25"]
            case "notifications/initialized":
                XCTAssertNil(id)
            case "tools/list":
                XCTAssertEqual(id, 2)
                result = ["tools": [["name": "intel_freshness"], ["name": "intel_timeline"]]]
            case "tools/call":
                let params = try XCTUnwrap(rpc["params"] as? [String: Any])
                let args = try XCTUnwrap(params["arguments"] as? [String: Any])
                var envelope: [String: Any] = ["answered_by": ["role": "primary"]]
                if id == 3 {
                    XCTAssertEqual(params["name"] as? String, "intel_freshness")
                    XCTAssertTrue(args.isEmpty)
                    envelope["daemon"] = [String: String]()
                    envelope["synced"] = ["snapshot_stale": false, "as_of": stamp, "sources": ["teams_transcript_fixture": ["verdict": "fresh"]]]
                } else {
                    XCTAssertEqual(id, 4)
                    XCTAssertEqual(params["name"] as? String, "intel_timeline")
                    XCTAssertEqual(Set(args.keys), ["start_iso", "end_iso", "sources", "limit"])
                    XCTAssertEqual(args["start_iso"] as? String, ISO8601DateFormatter().string(from: Self.wall.addingTimeInterval(-900)))
                    XCTAssertEqual(args["end_iso"] as? String, stamp)
                    XCTAssertEqual(args["limit"] as? Int, 24)
                    XCTAssertEqual(args["sources"] as? String, "teams")
                    envelope["events"] = [["source": "teams", "timestamp": stamp, "participants": ["Harper Vale"]]]
                }
                let body = try JSONSerialization.data(withJSONObject: envelope)
                result = ["content": [["type": "text", "text": String(decoding: body, as: UTF8.self)]]]
            default: throw SpellingFixtureError.missingLease
            }
            if method != "initialize" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), "fixture")
                XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-11-25")
            }
            let sse = id == 4
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: id == nil ? 202 : 200,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json", "Mcp-Session-Id": "fixture"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let id {
                let payload = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
                client?.urlProtocol(self, didLoad: sse ? Data("event: message\ndata: ".utf8) + payload + Data("\n\n".utf8) : payload)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
