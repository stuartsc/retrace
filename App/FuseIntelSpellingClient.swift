import Foundation
import NaturalLanguage

/// Reads a bounded time window from the explicitly configured read-only FuseIntel MCP.
/// Neither an audio excerpt, recognised words nor the focused app/window is included in a request.
struct FuseIntelSpellingClient {
    enum Failure: Error { case invalidEndpoint, unavailable, invalidResponse }
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static let maximumTerms = 100
    static let lifetime: TimeInterval = 900

    static func endpoint(_ value: String) -> URL? {
        guard let c = URLComponents(string: value), let host = c.host?.lowercased(),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.path == "/mcp", value.utf8.count <= 512 else { return nil }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard (c.scheme == "https" && (host.hasSuffix(".ts.net") || local)) ||
              (c.scheme == "http" && local) else { return nil }
        return c.url
    }

    static func terms(at endpoint: URL, now: Date, configuration: URLSessionConfiguration = .ephemeral) async throws -> [String] {
        guard Self.endpoint(endpoint.absoluteString) != nil else { throw Failure.invalidEndpoint }
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 9
        let session = URLSession(configuration: configuration, delegate: SpellingRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var headers: [String: String] = [:]

        func rpc(_ method: String, _ id: Int?, _ params: [String: Any]) async throws -> [String: Any] {
            try Task.checkCancellation()
            var payload: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
            if let id { payload["id"] = id }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.url == endpoint else { throw Failure.unavailable }
            if method == "initialize", let token = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
                guard (1...256).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.invalidResponse }
                headers["Mcp-Session-Id"] = token
            }
            guard let id else { return [:] }
            let sse = response.mimeType == "text/event-stream"
            guard sse || response.mimeType == "application/json", response.expectedContentLength <= 64 * 1024 else { throw Failure.invalidResponse }
            var part = Data(), dataLines: [String] = [], received = 0
            for try await byte in bytes {
                received += 1
                guard received <= 64 * 1024 else { throw Failure.invalidResponse }
                if sse && byte == 10 {
                    guard let line = String(data: part, encoding: .utf8) else { throw Failure.invalidResponse }
                    part.removeAll(keepingCapacity: true)
                    let clean = line.last == "\r" ? String(line.dropLast()) : line
                    if clean.hasPrefix("data:") { dataLines.append(String(clean.dropFirst(5)).trimmingCharacters(in: .whitespaces)) }
                    if clean.isEmpty && !dataLines.isEmpty {
                        if let result = try Self.rpcResult(Data(dataLines.joined(separator: "\n").utf8), id: id) { return result }
                        dataLines.removeAll(keepingCapacity: true)
                    }
                } else { part.append(byte) }
            }
            if !sse, let result = try Self.rpcResult(part, id: id) { return result }
            throw Failure.invalidResponse
        }

        let hello = try await rpc("initialize", 1, ["protocolVersion": versions[0], "capabilities": [:],
            "clientInfo": ["name": "retrace-spelling", "version": "1"]])
        guard let version = hello["protocolVersion"] as? String, versions.contains(version) else { throw Failure.invalidResponse }
        headers["MCP-Protocol-Version"] = version
        _ = try await rpc("notifications/initialized", nil, [:])
        let advertised = try await rpc("tools/list", 2, [:])
        let names = Set((advertised["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        guard names.isSuperset(of: ["intel_freshness", "intel_timeline"]) else { throw Failure.unavailable }
        let freshness = try await toolResult(rpc("tools/call", 3, ["name": "intel_freshness", "arguments": [:]]))
        let sources = freshSources(freshness, now: now)
        guard !sources.isEmpty else { throw Failure.unavailable }
        let interval = DateInterval(start: now.addingTimeInterval(-lifetime), end: now)
        let formatter = ISO8601DateFormatter()
        let timeline = try await toolResult(rpc("tools/call", 4, ["name": "intel_timeline", "arguments": [
            "start_iso": formatter.string(from: interval.start), "end_iso": formatter.string(from: interval.end),
            "sources": sources.sorted().joined(separator: ","), "limit": 24]]))
        return extract(timeline, sources: sources, interval: interval)
    }

    private static func rpcResult(_ bytes: Data, id: Int) throws -> [String: Any]? {
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              object["jsonrpc"] as? String == "2.0" else { throw Failure.invalidResponse }
        guard object["id"] as? Int == id else { return nil }
        guard object["error"] == nil, let result = object["result"] as? [String: Any] else { throw Failure.unavailable }
        return result
    }

    private static func toolResult(_ result: [String: Any]) throws -> [String: Any] {
        guard result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              content.count == 1, content[0]["type"] as? String == "text", let body = content[0]["text"] as? String,
              body.utf8.count <= 32_768,
              let envelope = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              (envelope["answered_by"] as? [String: Any])?["role"] as? String == "primary",
              envelope["error"] == nil else { throw Failure.unavailable }
        return envelope
    }

    private static func date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let f = ISO8601DateFormatter()
        if let date = f.date(from: raw) { return date }
        f.formatOptions.insert(.withFractionalSeconds)
        return f.date(from: raw)
    }

    static func freshSources(_ health: [String: Any], now: Date) -> Set<String> {
        guard let sync = health["synced"] as? [String: Any], sync["snapshot_stale"] as? Bool == false,
              let asOf = date(sync["as_of"] as? String), (-30...1800).contains(now.timeIntervalSince(asOf)),
              let daemon = health["daemon"] as? [String: Any], daemon["error"] == nil,
              let states = sync["sources"] as? [String: [String: Any]] else { return [] }
        var sources: Set<String> = []
        for (prefix, source) in [("outlook_email", "email"), ("teams_chat", "teams_chat"), ("teams_transcript", "teams")] {
            let group = states.filter { key, _ in key == prefix || key.hasPrefix(prefix + "_") }
            if !group.isEmpty && group.values.allSatisfy({ $0["verdict"] as? String == "fresh" }) { sources.insert(source) }
        }
        return sources
    }

    static func extract(_ timeline: [String: Any], sources: Set<String>, interval: DateInterval) -> [String] {
        guard let rows = timeline["events"] as? [[String: Any]], rows.count <= 24 else { return [] }
        let graphUnavailable = (timeline["degraded"] as? [String: Bool])?["neo4j"] == true
        var candidates: [String] = []
        for row in rows {
            guard let source = row["source"] as? String, sources.contains(source),
                  ["email", "teams", "teams_chat"].contains(source), !graphUnavailable || source == "email",
                  let instant = date(row["timestamp"] as? String), interval.contains(instant) else { continue }
            if let people = row["participants"] as? [String] { candidates += people.prefix(24) }
            let title = row["subject"] as? String ?? (source == "email" ? row["summary"] as? String : nil)
            if let title {
                let bounded = String(title.prefix(240))
                let tagger = NLTagger(tagSchemes: [.nameType])
                tagger.string = bounded
                tagger.enumerateTags(in: bounded.startIndex..<bounded.endIndex, unit: .word, scheme: .nameType,
                    options: [.omitPunctuation, .omitWhitespace, .joinNames]) { tag, range in
                    let term = String(bounded[range])
                    if tag == .personalName || tag == .organizationName || tag == .placeName ||
                        ((2...12).contains(term.count) && term.allSatisfy(\.isUppercase)) { candidates.append(term) }
                    return true
                }
            }
        }
        return normalized(candidates)
    }

    static func normalized(_ values: [String]) -> [String] {
        var seen: Set<String> = [], output: [String] = []
        for value in values {
            let term = value.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
            guard (2...48).contains(term.utf8.count), term.split(separator: " ").count <= 2,
                  term.contains(where: \.isLetter), term.first?.isLetter == true,
                  term.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" || $0 == "’" || $0 == " " }),
                  seen.insert(term.lowercased()).inserted else { continue }
            output.append(term)
            if output.count == maximumTerms { break }
        }
        return output
    }
}

private final class SpellingRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
