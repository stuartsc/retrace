import Foundation
import Darwin
import Dispatch
import Shared

enum CompanionRepairDeferral: Int32, Error, Sendable {
    case missingEvidence = 25
    case changedEvidence = 26

    var message: String {
        switch self {
        case .missingEvidence: return "Further review is waiting for the original transcript and speaker timings."
        case .changedEvidence: return "Further review is waiting for matching transcript and speaker timings."
        }
    }
}

public enum CompanionLocalWorkerFault: String, Error, Sendable {
    case runtimeMissing = "runtime_missing"
    case dependencyMismatch = "dependency_mismatch"
    case embeddingMismatch = "embedding_mismatch"
    case modelMismatch = "model_mismatch"
    case fixtureFailed = "fixture_failed"

    static func exit(_ code: Int32) -> Self? {
        switch code {
        case 20: return .runtimeMissing
        case 21: return .dependencyMismatch
        case 22: return .embeddingMismatch
        case 23: return .modelMismatch
        case 24: return .fixtureFailed
        default: return nil
        }
    }
}

public struct CompanionLocalExecutor: Sendable {
    public let python: URL?
    public let scripts: URL
    public let outlook: URL
    public let governor: any BackgroundProcessingProtocol
    public init(python: URL?, scripts: URL, outlook: URL, governor: any BackgroundProcessingProtocol) {
        self.python = python
        self.scripts = scripts
        self.outlook = outlook
        self.governor = governor
    }

    public func execute(root: URL, jobID: String, onAdmitted: @escaping @Sendable () async throws -> Void = {},
                        admission: @escaping @Sendable () throws -> Void = {}) async throws -> Data {
        try CompanionBounds.digest(jobID)
        guard let python, FileManager.default.isExecutableFile(atPath: python.path) else {
            throw CompanionLocalWorkerFault.runtimeMissing
        }
        return try await BackgroundProcessingContext.run(governor: governor, kind: .refinement) {
            let permit = BackgroundProcessingContext.permit!
            try BackgroundProcessingContext.checkCancellation()
            let task = Task.detached(priority: .utility) {
                let child = Process()
                child.executableURL = python
                child.arguments = ["-sP", "-m", "retrace_companion.local_job", "--root", root.path,
                    "--job", jobID, "--outlook", outlook.path, "--threads", String(permit.threadCount), "--wait-for-claim"]
                var environment = ProcessInfo.processInfo.environment
                environment.removeValue(forKey: "PYTHONHOME")
                environment["PYTHONPATH"] = scripts.path
                environment["PYTHONNOUSERSITE"] = "1"
                environment["HF_HUB_OFFLINE"] = "1"
                environment["TRANSFORMERS_OFFLINE"] = "1"
                child.environment = environment
                let commands = Pipe(), status = Pipe()
                child.standardInput = commands.fileHandleForReading
                child.standardOutput = status.fileHandleForWriting
                child.standardError = FileHandle.nullDevice
                let statusFD = status.fileHandleForReading.fileDescriptor
                let commandFD = commands.fileHandleForWriting.fileDescriptor
                guard fcntl(statusFD, F_SETFL, O_NONBLOCK) == 0,
                      fcntl(commandFD, F_SETNOSIGPIPE, 1) == 0 else { throw CompanionError.unavailable }
                try admission()
                do { try child.run() } catch { throw CompanionLocalWorkerFault.runtimeMissing }
                try? commands.fileHandleForReading.close()
                try? status.fileHandleForWriting.close()
                defer {
                    try? commands.fileHandleForWriting.close()
                    try? status.fileHandleForReading.close()
                }
                let pid = child.processIdentifier
                guard pid > 1 else { throw CompanionError.unavailable }
                var claimed = false
                let deadline = ContinuousClock.now.advanced(by: .seconds(180))
                do {
                    while child.isRunning {
                        try admission()
                        if permit.cancellation.isCancelled || Task.isCancelled { throw CancellationError() }
                        if !claimed {
                            if ContinuousClock.now >= deadline { throw CompanionLocalWorkerFault.fixtureFailed }
                            var signal: UInt8 = 0
                            let count = Darwin.read(statusFD, &signal, 1)
                            if count == 1 {
                                guard signal == 82 else { throw CompanionLocalWorkerFault.fixtureFailed }
                                try await onAdmitted()
                                try admission()
                                guard !permit.cancellation.isCancelled, !Task.isCancelled else { throw CancellationError() }
                                var go: UInt8 = 71
                                guard Darwin.write(commandFD, &go, 1) == 1 else { throw CompanionError.unavailable }
                                claimed = true
                            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                                throw CompanionLocalWorkerFault.fixtureFailed
                            }
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                } catch {
                    await Self.join(child, pid: pid, stop: true)
                    throw error
                }
                await Self.join(child, pid: pid, stop: false)
                if let fault = CompanionLocalWorkerFault.exit(child.terminationStatus) { throw fault }
                if claimed, let deferral = CompanionRepairDeferral(rawValue: child.terminationStatus) { throw deferral }
                guard claimed, child.terminationStatus == 0 else {
                    if !claimed { throw CompanionLocalWorkerFault.fixtureFailed }
                    throw CompanionError.unavailable
                }
                let result = root.appendingPathComponent("execution-results/\(jobID).json")
                let info = try result.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
                guard info.isSymbolicLink != true, info.isRegularFile == true, let size = info.fileSize,
                      size > 0, size <= 2 * 1024 * 1024 else { throw CompanionError.unsafeStorage }
                return try Data(contentsOf: result)
            }
            return try await withTaskCancellationHandler { try await task.value }
                onCancel: { permit.cancellation.cancel(); task.cancel() }
        }
    }

    private static func join(_ process: Process, pid: pid_t, stop: Bool) async {
        if stop && process.isRunning {
            _ = Darwin.kill(-pid, SIGTERM)
            process.terminate()
            let grace = ContinuousClock.now.advanced(by: .seconds(1))
            while process.isRunning && ContinuousClock.now < grace { await tick() }
            if process.isRunning {
                _ = Darwin.kill(-pid, SIGKILL)
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        // Foundation reaps the child and updates isRunning. waitUntilExit drives a
        // thread-local run loop and can hang when an async task resumes on a different thread.
        while process.isRunning { await tick() }
        if Darwin.kill(-pid, 0) == 0 {
            _ = Darwin.kill(-pid, SIGTERM)
            let grace = ContinuousClock.now.advanced(by: .seconds(1))
            while Darwin.kill(-pid, 0) == 0 && ContinuousClock.now < grace { await tick() }
            while Darwin.kill(-pid, 0) == 0 {
                _ = Darwin.kill(-pid, SIGKILL)
                await tick()
            }
        }
    }

    private static func tick() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(20)) { continuation.resume() }
        }
    }
}
