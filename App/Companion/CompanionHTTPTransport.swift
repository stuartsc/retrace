import Foundation
import Shared

/// Updated peers bind raw media publication to the source interval before accepting its bytes.
protocol CompanionSourceUploadTransport: Sendable {
    func prepareSourceUpload(id: String, request: Data) async throws -> Bool
    func publishSourceObject(sha256: String, data: Data, for job: String) async throws
}

/// Explicit private transport with bounded responses and generation-fenced task resume.
public actor CompanionHTTPTransport: CompanionLeaseTransport, CompanionWorkerReporting, CompanionSourceUploadTransport {
    public typealias Admission = @Sendable (_ resume: () -> Void) throws -> Void
    private let baseURL: URL
    private let token: String
    private let admission: Admission
    private let receiver: CompanionHTTPReceiver
    private let session: URLSession
    private var closed = false
    private var supportsSourceUploads: Bool?
    public init(baseURL: URL, bearerToken: String, admission: @escaping Admission = { $0() }) throws {
        guard let parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/", "/retrace-companion", "/retrace-companion/"].contains(parts.path), let host = parts.host,
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host)),
              (32...4096).contains(bearerToken.utf8.count),
              bearerToken.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CompanionError.invalidPayload }
        self.baseURL = baseURL; token = bearerToken; self.admission = admission
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        receiver = CompanionHTTPReceiver()
        session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
    }
    public func publishObject(sha256: String, data: Data) async throws {
        guard (1...16 * 1024 * 1024).contains(data.count), CompanionWire.digest(data) == sha256 else { throw CompanionError.invalidPayload }
        _ = try await send("PUT", resource: "objects", id: sha256, body: data, maximum: 4096, accepted: [200])
    }
    func prepareSourceUpload(id: String, request: Data) async throws -> Bool {
        guard request.count <= 768 * 1024, CompanionWire.digest(request) == id else { throw CompanionError.invalidPayload }
        if supportsSourceUploads == nil {
            let (status, bytes) = try await send("GET", resource: "audio-privacy", id: nil, maximum: 1_024, accepted: [200,404])
            if status == 404 { supportsSourceUploads = false }
            else {
                struct Capabilities: Decodable { let version: Int; let sourceBoundUploads: Bool }
                let reply = try JSONDecoder().decode(Capabilities.self, from: bytes)
                guard reply.version == 1, reply.sourceBoundUploads else { throw CompanionError.transportRejected }
                supportsSourceUploads = true
            }
        }
        guard supportsSourceUploads == true else { return false }
        _ = try await send("POST", resource: "source-uploads", id: id, body: request, maximum: 4_096, accepted: [200])
        return true
    }
    func publishSourceObject(sha256: String, data: Data, for job: String) async throws {
        guard (1...16 * 1024 * 1024).contains(data.count), CompanionWire.digest(data) == sha256 else {
            throw CompanionError.invalidPayload
        }
        _ = try await send("PUT", resource: "objects", id: sha256, body: data, sourceJob: job,
                           maximum: 4_096, accepted: [200])
    }
    func sendDeletedInterval(id: UUID, store: UUID, lower: Int64, upper: Int64, ranges: [NativeAudioSampleRange], sourceCoverageComplete: Bool, wholeObjects: [String]) async throws -> AudioErasureRemoteReceipt? {
        struct Cut: Encodable { let track: AudioSource; let generation: UUID; let continuity: UUID; let lo: Int64; let hi: Int64 }
        struct Command: Encodable {
            let version = 1
            let verifiedWholeObjects: [String]
            let verifiedSamples: [Cut]
            let sourceCoverageComplete: Bool
            let intervalID: UUID
            let sourceStoreID: UUID
            let startMilliseconds: Int64
            let endMilliseconds: Int64
        }
        guard wholeObjects.count<=512, wholeObjects.allSatisfy({ (try? CompanionBounds.digest($0)) != nil }),
              ranges.count<=512, ranges.allSatisfy({ $0.nativeStoreID==store && $0.identity.isValid }) else { throw CompanionError.invalidPayload }
        let cuts=ranges.map { Cut(track:$0.source,generation:$0.identity.recordingGeneration,continuity:$0.identity.continuityID,
                                  lo:$0.identity.startSample,hi:$0.identity.startSample+$0.identity.sampleCount) }
        let body = try CompanionWire.encode(Command(verifiedWholeObjects:wholeObjects,verifiedSamples:cuts,sourceCoverageComplete:sourceCoverageComplete,intervalID: id, sourceStoreID: store, startMilliseconds: lower, endMilliseconds: upper))
        let digest = CompanionWire.digest(body)
        let (_, data) = try await send("POST", resource: "deleted-intervals", id: digest,
                                       body: body, maximum: 4_096, accepted: [200])
        return try Self.checkedErasureReceipt(data, id: id, store: store, digest: digest, complete: sourceCoverageComplete)
    }

    static func checkedErasureReceipt(_ data: Data, id: UUID, store: UUID, digest: String, complete: Bool) throws -> AudioErasureRemoteReceipt? {
        struct Checkpoint: Decodable { let busy: Int; let log: Int; let checkpointed: Int; let walBytes: Int64 }
        struct Receipt: Decodable {
            let version: Int; let intervalID: UUID; let sourceStoreID: UUID; let state: String
            let commandSHA256: String; let checkpoint: Checkpoint?
        }
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.version == 1, receipt.intervalID == id, receipt.sourceStoreID == store,
              receipt.commandSHA256 == digest else { throw CompanionError.transportRejected }
        if receipt.state == "cleanupPending" || (receipt.state == "erased" && !complete) { return nil }
        guard receipt.state == "erased", let check = receipt.checkpoint else { throw CompanionError.transportRejected }
        let result = AudioErasureRemoteReceipt(commandSHA256: digest, replySHA256: CompanionWire.digest(data), busy: check.busy,
                                               log: check.log, checkpointed: check.checkpointed, walBytes: check.walBytes)
        guard result.verified else { throw CompanionError.transportRejected }
        return result
    }
    public func publishJob(id: String, data: Data) async throws {
        guard data.count <= 768 * 1024, CompanionWire.digest(data) == id else { throw CompanionError.invalidPayload }
        _ = try await send("POST", resource: "jobs", id: id, body: data, maximum: 4096, accepted: [200])
    }
    public func result(id: String) async throws -> Data? {
        if case let .complete(bytes) = try await pollResult(id: id) { return bytes }
        return nil
    }
    func pollResult(id: String) async throws -> CompanionResultPoll {
        let (status, data) = try await send("GET", resource: "results", id: id, maximum: 2 * 1024 * 1024, accepted: [200, 202])
        if status == 200 { return .complete(data) }
        return Self.pendingResult(data, id: id)
    }
    static func pendingResult(_ data: Data, id: String) -> CompanionResultPoll {
        struct Pending: Decodable {
            let jobID: String
            let state: String
            let attempts: Int
            let reason: String
            // A required null distinguishes the peer's pending receipt from an incomplete envelope.
            let resultSHA256: RequiredJSONNull
        }
        guard data.count <= 1_024, (try? CompanionBounds.digest(id)) != nil,
              let value = try? JSONDecoder().decode(Pending.self, from: data),
              value.jobID == id, value.state == "pending", value.attempts > 0 else { return .pending }
        switch value.reason {
        case "repair_baseline_unavailable": return .deferredRepair(.missingEvidence)
        case "repair_baseline_mismatch": return .deferredRepair(.changedEvidence)
        default: return .pending
        }
    }
    public func acknowledge(id: String, resultSHA256: String) async throws {
        try CompanionBounds.digest(resultSHA256)
        _ = try await send("POST", resource: "acks", id: id, body: CompanionWire.encode(["sha256": resultSHA256]), maximum: 4096, accepted: [200])
    }
    public func grantExecution(id: String, attempt: String) async throws -> Bool {
        struct Grant: Codable { let attempt: String; let issuedAt: Double; let seconds: Int }
        struct Reply: Decodable { let attempt: String; let seconds: Int; let joinAllowance: Int; let clockAllowance: Int; let `protocol`: Int }
        let (status, data) = try await send("POST", resource: "grants", id: id,
            body: CompanionWire.encode(Grant(attempt: attempt, issuedAt: Date().timeIntervalSince1970, seconds: 120)), maximum: 4096, accepted: [200, 404])
        if status == 404 { return false }
        let value = try JSONDecoder().decode(Reply.self, from: data)
        guard value.attempt == attempt, value.seconds == 120, value.joinAllowance <= 5,
              value.clockAllowance <= 5, value.protocol == 1 else { throw CompanionError.transportRejected }
        return true
    }
    public func revokeExecution(id: String, attempt: String) async throws -> Bool {
        let (_, data) = try await send("POST", resource: "revocations", id: id,
            body: CompanionWire.encode(["attempt": attempt]), maximum: 4096, accepted: [200])
        struct Reply: Decodable { let joined: Bool; let attempt: String }
        let value = try JSONDecoder().decode(Reply.self, from: data)
        guard value.attempt == attempt else { throw CompanionError.transportRejected }
        return value.joined
    }
    public func close() { closed = true; session.invalidateAndCancel() }
    func probeWorker() async throws -> CompanionWorkerReadiness {
        // An idle timeout can be extended by individual response bytes. Keep the
        // whole health request bounded, including DNS, handshake and receipt.
        try await withThrowingTaskGroup(of: CompanionWorkerReadiness.self) { group in
            group.addTask {
                do {
                    let (status, bytes) = try await self.send("GET", resource: "audio-worker", id: nil,
                        maximum: 1_024, accepted: [200, 401, 403, 404])
                    return .read(status: status, data: bytes)
                } catch CompanionError.invalidPayload { return .invalid }
                catch CompanionError.transportRejected { return .invalid }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(1))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
    private func send(_ method: String, resource: String, id: String?, body: Data? = nil, sourceJob: String? = nil,
                      maximum: Int, accepted: Set<Int>) async throws -> (Int, Data) {
        guard !closed else { throw CompanionError.closed }; try Task.checkCancellation()
        var url = baseURL.appendingPathComponent("v1").appendingPathComponent(resource)
        if let id {
            try CompanionBounds.digest(id)
            url.appendPathComponent(id)
        } else if method != "GET" || !["audio-worker","audio-privacy"].contains(resource) {
            throw CompanionError.invalidPayload
        }
        var request = URLRequest(url: url); request.httpMethod = method; request.httpBody = body
        if let sourceJob {
            try CompanionBounds.digest(sourceJob)
            request.setValue(sourceJob, forHTTPHeaderField: "X-Retrace-Upload-Job")
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(resource == "objects" ? "application/octet-stream" : "application/json", forHTTPHeaderField: "Content-Type")
        let cancellation = CompanionHTTPCancellation()
        // Capture the request's evidence revision before crossing the URLSession boundary.
        let evidenceAdmission = CompanionTransportAdmission.current
        let value: (Int, Data) = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                receiver.register(task: task, maximum: maximum, accepted: accepted, continuation: continuation)
                do {
                    try cancellation.bind(task)
                    var rejected: (any Error)?
                    try admission {
                        if let evidenceAdmission {
                            do { try evidenceAdmission { cancellation.resume(task) } }
                            catch { rejected = error }
                        } else { cancellation.resume(task) }
                    }
                    if let rejected { throw rejected }
                } catch { receiver.reject(task: task, error: error); task.cancel() }
            }
        }, onCancel: { cancellation.cancel() })
        try Task.checkCancellation(); return value
    }
}
private struct RequiredJSONNull: Decodable {
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard value.decodeNil() else { throw CompanionError.invalidPayload }
    }
}
private final class CompanionHTTPCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false
    func bind(_ task: URLSessionTask) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }; self.task = task
    }
    func resume(_ task: URLSessionTask) {
        lock.lock(); defer { lock.unlock() }
        if cancelled { task.cancel() } else { task.resume() }
    }
    func cancel() {
        lock.lock(); cancelled = true; let task = task; lock.unlock(); task?.cancel()
    }
}
private final class CompanionHTTPReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Transfer {
        let maximum: Int
        let accepted: Set<Int>
        let continuation: CheckedContinuation<(Int, Data), Error>
        var status: Int?
        var data = Data()
        var failure: (any Error)?
    }
    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    func register(task: URLSessionTask, maximum: Int, accepted: Set<Int>, continuation: CheckedContinuation<(Int, Data), Error>) {
        lock.lock(); defer { lock.unlock() }
        transfers[task.taskIdentifier] = Transfer(maximum: maximum, accepted: accepted, continuation: continuation)
    }
    func reject(task: URLSessionTask, error: any Error) {
        lock.lock(); let transfer = transfers.removeValue(forKey: task.taskIdentifier); lock.unlock()
        transfer?.continuation.resume(throwing: error)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        guard var transfer = transfers[dataTask.taskIdentifier] else { lock.unlock(); completionHandler(.cancel); return }
        guard let response = response as? HTTPURLResponse, transfer.accepted.contains(response.statusCode),
              response.expectedContentLength <= transfer.maximum else {
            transfer.failure = CompanionError.transportRejected; transfers[dataTask.taskIdentifier] = transfer
            lock.unlock(); completionHandler(.cancel); return
        }
        transfer.status = response.statusCode; transfers[dataTask.taskIdentifier] = transfer
        lock.unlock(); completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard var transfer = transfers[dataTask.taskIdentifier] else { lock.unlock(); dataTask.cancel(); return }
        if data.count > transfer.maximum - transfer.data.count {
            transfer.failure = CompanionError.invalidPayload; transfers[dataTask.taskIdentifier] = transfer
            lock.unlock(); dataTask.cancel(); return
        }
        transfer.data.append(data); transfers[dataTask.taskIdentifier] = transfer; lock.unlock()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock(); let transfer = transfers.removeValue(forKey: task.taskIdentifier); lock.unlock()
        guard let transfer else { return }
        if let error = transfer.failure ?? error { transfer.continuation.resume(throwing: error) }
        else if let status = transfer.status { transfer.continuation.resume(returning: (status, transfer.data)) }
        else { transfer.continuation.resume(throwing: CompanionError.transportRejected) }
    }
}
