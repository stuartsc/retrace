import Foundation
import Darwin
import Shared

enum CompanionResultPoll: Sendable, Equatable {
    case pending, deferredRepair(CompanionRepairDeferral), complete(Data)
}

protocol CompanionLeaseTransport: CompanionTransport {
    func grantExecution(id: String, attempt: String) async throws -> Bool
    func revokeExecution(id: String, attempt: String) async throws -> Bool
    func pollResult(id: String) async throws -> CompanionResultPoll
}

extension CompanionLeaseTransport {
    func pollResult(id: String) async throws -> CompanionResultPoll {
        try await result(id: id).map(CompanionResultPoll.complete) ?? .pending
    }
}

/// Durable remote-first audio routing. A lease is issued before any remote job
/// publication; local takeover waits for revocation/join or the bounded grant expiry.
/// Legacy context requests retain their existing remote transport.
public actor CompanionFallbackTransport: CompanionTransport, CompanionWorkerReporting, CompanionQualityCacheRetaining {
    private struct Assignment: Codable {
        let attempt: String
        var submitted = false
        var local = false
        var legacyRemote: Bool?
        var leaseAcknowledged: Bool?
        var knownUnpublished: Bool?
        var publicationAttempted: Bool?
        var provenanceCatalogueID: UUID?
        var provenanceNativeStoreID: UUID?
        var pendingRepairReason: Int32?
        var offerRepairToPeer: Bool?
    }
    typealias Execute = @Sendable (URL, String, @escaping @Sendable () async throws -> Void,
        @escaping @Sendable () throws -> Void) async throws -> Data
    private let remote: any CompanionLeaseTransport
    private let root: URL
    private let execute: Execute
    private let now: @Sendable () -> ContinuousClock.Instant
    private let availableBytes: @Sendable (URL) throws -> UInt64
    private let spool: CompanionSpool
    private var assignments: [String: Assignment] = [:]
    private var leaseDeadlines: [String: ContinuousClock.Instant] = [:]
    private var unavailableSince: ContinuousClock.Instant?
    private var remoteWorker: CompanionWorkerReadiness?
    private var verifiedUntil: ContinuousClock.Instant?
    private var localFault: CompanionLocalWorkerFault?
    private var retryLocalAt: ContinuousClock.Instant?
    private struct RepairWait {
        let reason: CompanionRepairDeferral
        let retryAt: ContinuousClock.Instant
        var remoteSince: ContinuousClock.Instant?
        var returnToPeer = false
        var nextLeaseProof: ContinuousClock.Instant?
    }
    private var repairDeferrals: [String: RepairWait] = [:]
    private var closed = false
    private var ownerLock: Int32?
    private var localWork: (id: String, task: Task<Void, Never>)?
    private var localResults: [String: Data] = [:]
    private var queuedDates: [String: Date] = [:]
    private var unassignedObjects = Set<String>()
    private var phase: CompanionProcessingStatus.Phase = .remotePending
    private var catalogueID: UUID?
    public init(remote: CompanionHTTPTransport, root: URL, nativeStoreID: UUID, local: CompanionLocalExecutor) {
        self.remote = remote; self.root = root
        execute = { root, id, onAdmitted, admission in
            try await local.execute(root: root, jobID: id, onAdmitted: onAdmitted, admission: admission)
        }
        now = { .now }
        availableBytes = { root in
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: root.path)
            return (attributes[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
        }
        spool = CompanionSpool(root: root, nativeStoreID: nativeStoreID)
    }
    init(remote: any CompanionLeaseTransport, root: URL, nativeStoreID: UUID,
         execute: @escaping Execute, now: @escaping @Sendable () -> ContinuousClock.Instant,
         availableBytes: @escaping @Sendable (URL) throws -> UInt64) {
        self.remote = remote; self.root = root; self.execute = execute; self.now = now
        self.availableBytes = availableBytes
        spool = CompanionSpool(root: root, nativeStoreID: nativeStoreID)
    }
    private func initialize() throws {
        guard !closed else { throw CompanionError.closed }; try Task.checkCancellation()
        if ownerLock == nil { ownerLock = try spool.acquire() }
        try spool.initialize()
        for folder in ["assignments", "request-archive", "audio-jobs", "audio-results", "execution-results", "routing-receipts"] {
            let directory = root.appendingPathComponent(folder, isDirectory: true)
            try spool.directory(directory)
        }
    }
    private func path(_ folder: String, _ id: String) -> URL { root.appendingPathComponent(folder).appendingPathComponent(id + ".json") }
    private func assignment(_ id: String) throws -> Assignment {
        if let value = assignments[id] { return value }
        let file = path("assignments", id)
        let value: Assignment
        if FileManager.default.fileExists(atPath: file.path) {
            value = try JSONDecoder().decode(Assignment.self, from: spool.read(file, limit: 4096))
            try CompanionBounds.digest(value.attempt)
            // After a restart do not rely on a persisted wall clock to infer lease expiry.
            if value.submitted { leaseDeadlines[id] = now().advanced(by: .seconds(130)) }
            if let code = value.pendingRepairReason, let reason = CompanionRepairDeferral(rawValue: code) {
                guard let request = try exactRepairRequest(id) else { throw CompanionError.staleEvidence }
                queuedDates[id] = request.observedAt
                let start = now()
                let handBack = value.offerRepairToPeer == true
                repairDeferrals[id] = RepairWait(reason: reason, retryAt: start,
                                                remoteSince: handBack ? nil : start, returnToPeer: handBack)
            }
        } else {
            guard assignments.count < 256 else { throw CompanionError.capacityExceeded }
            value = Assignment(attempt: CompanionWire.digest(Data(UUID().uuidString.utf8)))
        }
        assignments[id] = value; return value
    }
    private func save(_ value: Assignment, id: String) throws {
        // Assignment is the sole mutable owner record; media, requests and results remain immutable.
        let file = path("assignments", id)
        let data = try JSONEncoder().encode(value)
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".assignment-" + UUID().uuidString)
        defer { Darwin.unlink(temporary.path) }
        try spool.publish(data, to: temporary)
        guard Darwin.rename(temporary.path, file.path) == 0 else { throw CompanionError.unsafeStorage }
        let directory = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { throw CompanionError.unsafeStorage }
        defer { Darwin.close(directory) }
        guard fsync(directory) == 0 else { throw CompanionError.unsafeStorage }
        assignments[id] = value
    }
    private func failed() { if unavailableSince == nil { unavailableSince = now() }; phase = .waitingForRemote }
    private var canGrantAudioWork: Bool {
        guard remote is any CompanionWorkerReporting else { return true }
        return remoteWorker == .ready && verifiedUntil.map { now() <= $0 } == true
    }

    func localWorkerFault() async -> CompanionLocalWorkerFault? { localFault }
    func probeWorker() async throws -> CompanionWorkerReadiness {
        guard !closed else { throw CompanionError.closed }
        guard let reporter = remote as? any CompanionWorkerReporting else { return .unsupported }
        do {
            let report = try await reporter.probeWorker()
            try Task.checkCancellation()
            guard !closed else { throw CompanionError.closed }
            if report == .ready {
                if remoteWorker != .ready { unavailableSince = nil }
                verifiedUntil = now().advanced(by: .seconds(5))
            } else {
                verifiedUntil = nil
                failed()
            }
            remoteWorker = report
            return report
        } catch is CancellationError { throw CancellationError() }
        catch {
            if !closed, !Task.isCancelled { remoteWorker = nil; verifiedUntil = nil; failed() }
            throw error
        }
    }
    public func bindCatalogue(_ id: UUID) async throws { try initialize(); catalogueID = id }
    public func registerUnpublishedJob(id: String, data: Data) async throws {
        try initialize(); try CompanionBounds.digest(id)
        guard CompanionWire.digest(data) == id else { throw CompanionError.invalidPayload }
        let request = try CompanionWire.decode(CompanionJobRequest.self, data: data, limit: 768 * 1024)
        try request.validate()
        guard request.kind == .speaker else { return }
        guard request.sourceStoreID == spool.nativeStoreID, let catalogueID else { throw CompanionError.nativeStoreMismatch }
        // Existing ownership, including unknown historical delivery, is never
        // upgraded to "not sent" by replaying a publication callback.
        guard !spool.exists(path("assignments", id)), assignments[id] == nil else { return }
        var owner = try assignment(id)
        owner.knownUnpublished = true; owner.publicationAttempted = false
        owner.provenanceCatalogueID = catalogueID; owner.provenanceNativeStoreID = spool.nativeStoreID
        try save(owner, id: id)
    }
    func retainLocalQualityInputs(qualityID: String, repair: Data) throws {
        try initialize(); try CompanionBounds.digest(qualityID)
        let retry = try CompanionWire.decode(CompanionJobRequest.self, data: repair, limit: 768 * 1024)
        try retry.validate()
        guard retry.kind == .speaker, retry.processingStage == .repair,
              retry.sourceStoreID == spool.nativeStoreID, retry.repairQualityEvidenceSHA256 != nil else { throw CompanionError.invalidPayload }
        let successor = path("request-archive", CompanionWire.digest(repair))
        if spool.exists(successor) {
            guard try spool.read(successor, limit: 768 * 1024) == repair else { throw CompanionError.conflictingPublication }
            return
        }
        let prior = path("request-archive", qualityID)
        guard spool.exists(prior), try assignment(qualityID).local else { return }
        let data = try spool.read(prior, limit: 768 * 1024)
        var expected = try CompanionWire.decode(CompanionJobRequest.self, data: data, limit: 768 * 1024)
        guard CompanionWire.digest(data) == qualityID, expected.processingStage != .repair else { throw CompanionError.staleEvidence }
        expected.processingStage = .repair; expected.repairBaselineSHA256 = retry.repairBaselineSHA256
        expected.repairQualityEvidenceSHA256 = retry.repairQualityEvidenceSHA256
        guard expected == retry else { throw CompanionError.conflictingPublication }
        // The predecessor is still present here. Its acknowledgement retires that one slot.
        guard try FileManager.default.contentsOfDirectory(atPath: prior.deletingLastPathComponent().path).count <= 256 else { throw CompanionError.capacityExceeded }
        try spool.publish(repair, to: successor)
    }
    public func publishObject(sha256: String, data: Data) async throws {
        try initialize(); try CompanionBounds.digest(sha256)
        guard data.count <= 16 * 1024 * 1024, CompanionWire.digest(data) == sha256 else { throw CompanionError.invalidPayload }
        let target = try spool.path("objects", sha256, suffix: ".m4a")
        if !spool.exists(target) {
            let objects = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("objects"), includingPropertiesForKeys: [.fileSizeKey])
            guard objects.count < 4096 else { throw CompanionError.capacityExceeded }
            let bytes = try objects.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            let free = try availableBytes(root)
            guard bytes + data.count <= 1024 * 1024 * 1024, free >= 20 * 1024 * 1024 * 1024 else { throw CompanionError.capacityExceeded }
        }
        try spool.publishObject(.init(sha256: sha256, data: data))
        unassignedObjects.insert(sha256)
    }
    public func publishJob(id: String, data: Data) async throws {
        _ = try await routeJob(id: id, data: data)
    }
    private func routeJob(id: String, data: Data) async throws -> Bool {
        try initialize(); try CompanionBounds.digest(id)
        guard CompanionWire.digest(data) == id else { throw CompanionError.invalidPayload }
        let request = try CompanionWire.decode(CompanionJobRequest.self, data: data, limit: 768 * 1024)
        try request.validate()
        guard request.kind == .speaker else { try await remote.publishJob(id: id, data: data); return true }
        if !FileManager.default.fileExists(atPath: path("request-archive", id).path) {
            guard try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("request-archive").path).count < 256 else { throw CompanionError.capacityExceeded }
        }
        try spool.publish(data, to: path("request-archive", id))
        unassignedObjects.subtract(request.speaker!.media.map(\.sha256))
        queuedDates[id] = request.observedAt
        var owner = try assignment(id)
        if owner.local || repairDeferrals[id]?.remoteSince != nil { return true }
        guard canGrantAudioWork else { failed(); return false }
        do {
            // Persist uncertainty BEFORE the request crosses the network boundary.
            owner.submitted = true; try save(owner, id: id)
            leaseDeadlines[id] = now().advanced(by: .seconds(130))
            let supportsLease = try await remote.grantExecution(id: id, attempt: owner.attempt)
            owner.legacyRemote = !supportsLease
            owner.leaseAcknowledged = supportsLease
            try save(owner, id: id)
            let sourceTransport = remote as? any CompanionSourceUploadTransport
            let usesSource = try await sourceTransport?.prepareSourceUpload(id: id, request: data) == true
            for media in request.speaker!.media {
                let bytes = try spool.read(spool.path("objects", media.sha256, suffix: ".m4a"), limit: 16 * 1024 * 1024)
                if usesSource, let sourceTransport {
                    try await sourceTransport.publishSourceObject(sha256: media.sha256, data: bytes, for: id)
                } else {
                    try await remote.publishObject(sha256: media.sha256, data: bytes)
                }
            }
            guard canGrantAudioWork else { failed(); return false }
            // Record uncertainty before the job payload can reach any peer.
            owner.publicationAttempted = true; try save(owner, id: id)
            try await remote.publishJob(id: id, data: data)
            if repairDeferrals[id]?.returnToPeer == true {
                var resumed = try assignment(id); resumed.offerRepairToPeer = nil; resumed.pendingRepairReason = nil
                try save(resumed, id: id)
                repairDeferrals[id]?.returnToPeer = false
            }
            unavailableSince = nil; phase = .remotePending
            return true
        } catch is CancellationError { throw CancellationError() }
        catch { failed(); return false } // The routing outbox now durably owns the pending job.
    }
    public func result(id: String) async throws -> Data? {
        try initialize(); try CompanionBounds.digest(id)
        guard FileManager.default.fileExists(atPath: path("request-archive", id).path) else { return try await remote.result(id: id) }
        let owner = try assignment(id)
        if !owner.local {
            do {
                // A completed result may still be available on a reachable peer
                // whose worker is being repaired. Never extend its execution lease.
                guard canGrantAudioWork || (owner.submitted && owner.publicationAttempted != false)
                else { throw CompanionError.unavailable }
                let poll = try await remote.pollResult(id: id)
                // Admission may have completed while this network read was suspended.
                if assignments[id]?.local == true { return localResults[id] }
                if case let .complete(bytes) = poll {
                    unavailableSince = nil; repairDeferrals[id] = nil
                    await cancelWaitingLocal(id)
                    return bytes
                }
                if case let .deferredRepair(reason) = poll, repairDeferrals[id]?.returnToPeer != true {
                    try recordRemoteDeferral(reason, id: id)
                }
                if repairDeferrals[id]?.remoteSince == nil {
                    guard canGrantAudioWork else { throw CompanionError.unavailable }
                    await cancelWaitingLocal(id)
                    if owner.legacyRemote == true { return nil }
                    let data = try spool.read(path("request-archive", id), limit: 768 * 1024)
                    if try await routeJob(id: id, data: data) { return nil }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { failed() }
            if repairDeferrals[id]?.remoteSince != nil {
                // A pending receiver cannot prove its child has joined. Revoking here would
                // permanently fence even a job that must later return to that same peer.
                guard try await deferredLeaseExpired(id), waitedForTakeover(id) else { return nil }
            } else {
                let neverPublished = owner.knownUnpublished == true && owner.publicationAttempted == false
                    && catalogueID != nil && owner.provenanceCatalogueID == catalogueID
                    && owner.provenanceNativeStoreID == spool.nativeStoreID
                guard owner.legacyRemote != true || neverPublished else { return nil }
                guard waitedForTakeover(id) else { return nil }
                let expired = owner.leaseAcknowledged == true && leaseDeadlines[id].map { now() >= $0 } == true
                if !neverPublished, !expired {
                    guard (try? await remote.revokeExecution(id: id, attempt: owner.attempt)) == true else { return nil }
                }
            }
        }
        let output = path("execution-results", id)
        if FileManager.default.fileExists(atPath: output.path) { return try spool.read(output, limit: 2 * 1024 * 1024) }
        if let value = localResults[id] { return value }
        guard localWork == nil, retryLocalAt.map({ now() >= $0 }) != false,
              repairDeferrals[id].map({ now() >= $0.retryAt }) != false else { return nil }
        phase = .waitingForQuiet
        let executorOwner = self
        let evidenceAdmission = CompanionTransportAdmission.current
        let task = Task { [execute, root] in
            do {
                let bytes = try await execute(root, id,
                    { try await executorOwner.claimLocal(id) },
                    { if let evidenceAdmission { try evidenceAdmission({}) } })
                await executorOwner.finishedLocal(id, bytes: bytes)
            } catch let reason as CompanionRepairDeferral {
                await executorOwner.deferredLocalRepair(id, reason: reason)
            } catch let fault as CompanionLocalWorkerFault {
                await executorOwner.finishedLocal(id, bytes: nil, fault: fault)
            } catch { await executorOwner.finishedLocal(id, bytes: nil) }
        }
        localWork = (id, task)
        return nil
    }
    private func exactRepairRequest(_ id: String) throws -> CompanionJobRequest? {
        let bytes = try spool.read(path("request-archive", id), limit: 768 * 1024)
        guard CompanionWire.digest(bytes) == id else { throw CompanionError.staleEvidence }
        let request = try CompanionWire.decode(CompanionJobRequest.self, data: bytes, limit: 768 * 1024)
        try request.validate()
        guard request.kind == .speaker, request.processingStage == .repair, request.sourceStoreID == spool.nativeStoreID,
              request.repairBaselineSHA256 != nil, request.repairQualityEvidenceSHA256 != nil else { return nil }
        return request
    }
    private func recordRemoteDeferral(_ reason: CompanionRepairDeferral, id: String) throws {
        guard repairDeferrals[id]?.remoteSince == nil, let request = try exactRepairRequest(id) else { return }
        var owner = try assignment(id)
        // A restart cannot turn the peer's positive receipt into 'never published'.
        owner.publicationAttempted = true; owner.submitted = true
        owner.pendingRepairReason = reason.rawValue; owner.offerRepairToPeer = nil
        try save(owner, id: id)
        let start = now()
        queuedDates[id] = request.observedAt
        repairDeferrals[id] = RepairWait(reason: reason, retryAt: start, remoteSince: start)
    }
    private func waitedForTakeover(_ id: String) -> Bool {
        guard let since = repairDeferrals[id]?.remoteSince ?? unavailableSince else { return false }
        return since.duration(to: now()) >= .seconds(300)
    }
    private func deferredLeaseExpired(_ id: String) async throws -> Bool {
        var owner = try assignment(id)
        guard owner.legacyRemote != true else { return false }
        if owner.leaseAcknowledged == true { return leaseDeadlines[id].map { now() >= $0 } == true }
        guard canGrantAudioWork, repairDeferrals[id]?.nextLeaseProof.map({ now() >= $0 }) != false else { return false }
        let deadline = now().advanced(by: .seconds(130))
        // Recover one receipt for the same durable attempt. A lost reply can also have
        // created a real grant. Wait out its full lifetime before seeking proof again.
        repairDeferrals[id]?.nextLeaseProof = deadline
        leaseDeadlines[id] = deadline
        let supported: Bool
        do { supported = try await remote.grantExecution(id: id, attempt: owner.attempt) }
        catch is CancellationError { throw CancellationError() }
        catch { return false } // Includes an attempt owned by a different publisher.
        guard !closed, repairDeferrals[id]?.remoteSince != nil else { return false }
        owner = try assignment(id); owner.leaseAcknowledged = supported; owner.legacyRemote = !supported
        try save(owner, id: id)
        return supported && now() >= deadline
    }
    private func cancelWaitingLocal(_ id: String) async {
        guard let work = localWork, work.id == id else { return }
        work.task.cancel()
        await work.task.value
        if localWork?.id == id { localWork = nil }
    }
    private func claimLocal(_ id: String) throws {
        guard !closed else { throw CancellationError() }
        try Task.checkCancellation()
        var owner = try assignment(id)
        guard owner.local || waitedForTakeover(id) else { throw CancellationError() }
        owner.local = true; try save(owner, id: id)
        localFault = nil; retryLocalAt = nil
        phase = .improvingTextAndSpeakers
    }
    private func finishedLocal(_ id: String, bytes: Data?, fault: CompanionLocalWorkerFault? = nil) {
        if !closed, let fault { localFault = fault; retryLocalAt = now().advanced(by: .seconds(30)) }
        if !closed, let bytes { localResults[id] = bytes; repairDeferrals[id] = nil }
        if localWork?.id == id { localWork = nil }
        if bytes == nil { phase = .waitingForQuiet }
    }
    private func deferredLocalRepair(_ id: String, reason: CompanionRepairDeferral) {
        guard !closed, localWork?.id == id else { return }
        let handBack = repairDeferrals[id]?.remoteSince != nil
        repairDeferrals[id] = RepairWait(reason: reason, retryAt: now().advanced(by: .seconds(30)), returnToPeer: handBack)
        // The child is joined and published no result. A returning companion
        // can serve the same request through the ordinary fenced remote route.
        if var owner = assignments[id], owner.local || handBack {
            owner.local = false
            owner.pendingRepairReason = handBack ? reason.rawValue : nil
            owner.offerRepairToPeer = handBack ? true : nil
            try? save(owner, id: id)
        }
        localWork = nil
        phase = .waitingForRemote
    }
    public func acknowledge(id: String, resultSHA256: String) async throws {
        try initialize(); try CompanionBounds.digest(resultSHA256)
        // A result can be atomically visible before its executor returns. Join
        // its reader before publishing acknowledgement or collecting any input.
        if let work = localWork, work.id == id {
            work.task.cancel(); await work.task.value
            if localWork?.id == id { localWork = nil }
        }
        let receipt = path("routing-receipts", id)
        if spool.exists(receipt) {
            guard try spool.read(receipt, limit: 64) == Data(resultSHA256.utf8) else { throw CompanionError.conflictingPublication }
            try collectAcknowledged(id); return
        }
        if FileManager.default.fileExists(atPath: path("assignments", id).path) { _ = try assignment(id) }
        if assignments[id]?.local != true { try await remote.acknowledge(id: id, resultSHA256: resultSHA256) }
        else {
            guard CompanionWire.digest(try spool.read(path("execution-results", id), limit: 2 * 1024 * 1024)) == resultSHA256 else { throw CompanionError.conflictingPublication }
        }
        try spool.publish(Data(resultSHA256.utf8), to: receipt)
        try collectAcknowledged(id)
    }
    private func collectAcknowledged(_ id: String) throws {
        // These are transfer copies only. The native delivery catalogue already retained the imported result.
        for folder in ["request-archive", "assignments", "execution-results"] {
            let file = path(folder, id)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        assignments[id] = nil; localResults[id] = nil; queuedDates[id] = nil; leaseDeadlines[id] = nil
        repairDeferrals[id] = nil
        let requests = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("request-archive"), includingPropertiesForKeys: nil)
        guard requests.count <= 256 else { throw CompanionError.capacityExceeded }
        var retained = unassignedObjects
        for file in requests {
            let request = try CompanionWire.decode(CompanionJobRequest.self, data: spool.read(file, limit: 768 * 1024), limit: 768 * 1024)
            retained.formUnion(request.speaker?.media.map(\.sha256) ?? [])
        }
        // A concurrent local worker can hold an AAC reader; collect only while it is joined.
        if localWork == nil {
            for file in try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("objects"), includingPropertiesForKeys: [.fileSizeKey]) {
                let hash = file.deletingPathExtension().lastPathComponent
                if !retained.contains(hash) {
                    let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    try spool.removeObject(.init(sha256: hash, byteCount: size))
                }
            }
            if requests.isEmpty {
                for folder in ["audio-jobs", "audio-results"] {
                    let directory = root.appendingPathComponent(folder)
                    for item in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: item) }
                }
            }
        }
    }
    public func processingStatus() async -> CompanionProcessingStatus? {
        guard !closed, !queuedDates.isEmpty else { return nil }
        let latest = repairDeferrals.values.max { $0.retryAt < $1.retryAt }
        return .init(phase: phase, worker: phase == .waitingForQuiet || phase == .improvingTextAndSpeakers ? .thisMac : .otherMac,
                     oldestQueuedAt: queuedDates.values.min(), repairNotice: latest?.reason.message)
    }
    public func close() async {
        closed = true; let work = localWork; work?.task.cancel(); await work?.task.value
        localWork = nil; await remote.close()
        if let lock = ownerLock { Darwin.close(lock); ownerLock = nil }
    }
}
