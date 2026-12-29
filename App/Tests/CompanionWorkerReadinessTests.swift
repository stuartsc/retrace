import Foundation
import Shared
import XCTest
@testable import App

final class CompanionWorkerReadinessTests: XCTestCase {
    private let job = String(repeating: "a", count: 64)

    func testLocalClaimRequiresReadyByteAndVerifiedInterpreter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let scripts = root.appendingPathComponent("scripts")
        let resources = scripts.appendingPathComponent("audio_worker")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = resources.appendingPathComponent("runtime-lock.json")
        try Data("authored lock".utf8).write(to: lock)
        let interpreter = try XCTUnwrap(CompanionLocalRuntime.interpreter(scripts: scripts, home: root))
        XCTAssertEqual(interpreter.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent,
                       CompanionWire.digest(Data("authored lock".utf8)))
        let governor = ReadinessTestGovernor()
        let executor = CompanionLocalExecutor(python: interpreter, scripts: scripts, outlook: root, governor: governor)
        let admitted = root.appendingPathComponent("admitted")
        let admission: @Sendable () async throws -> Void = { try Data([1]).write(to: admitted) }
        do {
            _ = try await executeWithinDeadline(executor, root: root, onAdmitted: admission)
            XCTFail("Expected missing isolated runtime")
        } catch let fault as CompanionLocalWorkerFault { XCTAssertEqual(fault, .runtimeMissing) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: admitted.path))
        let before = await governor.releases
        XCTAssertEqual(before, 0)
        try FileManager.default.createDirectory(at: interpreter.deletingLastPathComponent(), withIntermediateDirectories: true)
        func script(_ body: String) throws {
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: interpreter)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: interpreter.path)
        }
        try script("exit 21")
        do {
            _ = try await executeWithinDeadline(executor, root: root, onAdmitted: admission)
            XCTFail("Expected dependency mismatch")
        } catch let fault as CompanionLocalWorkerFault { XCTAssertEqual(fault, .dependencyMismatch) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: admitted.path))
        for reason in [CompanionRepairDeferral.missingEvidence, .changedEvidence] {
            try script("printf R\n/bin/dd bs=1 count=1 >/dev/null 2>/dev/null\nexit \(reason.rawValue)")
            do {
                _ = try await executeWithinDeadline(executor, root: root, onAdmitted: admission)
                XCTFail("Expected a recording-specific repair deferral")
            } catch let deferred as CompanionRepairDeferral { XCTAssertEqual(deferred, reason) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: admitted.path))
            XCTAssertNil(CompanionLocalWorkerFault.exit(reason.rawValue))
        }
        let output = root.appendingPathComponent("execution-results")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let data = Data("authored inference result".utf8)
        try data.write(to: output.appendingPathComponent(job + ".json"))
        try script(#"""
            printf R
            ack=$(/bin/dd bs=1 count=1 2>/dev/null)
            test "$ack" = G
            """#)
        let result = try await executeWithinDeadline(executor, root: root, onAdmitted: admission)
        XCTAssertEqual(result, data)
        XCTAssertTrue(FileManager.default.fileExists(atPath: admitted.path))
        let after = await governor.releases
        XCTAssertEqual(after, 4)
    }

    private func executeWithinDeadline(_ executor: CompanionLocalExecutor, root: URL,
                                       onAdmitted: @escaping @Sendable () async throws -> Void,
                                       file: StaticString = #filePath, line: UInt = #line) async throws -> Data {
        let finished = XCTestExpectation(description: "Local worker execution joined")
        let jobID = job
        let work = Task {
            defer { finished.fulfill() }
            return try await executor.execute(root: root, jobID: jobID, onAdmitted: onAdmitted)
        }
        defer { work.cancel() }
        let status = await XCTWaiter().fulfillment(of: [finished], timeout: 10)
        let joined = try XCTUnwrap(status == .completed ? work : nil,
                                   "Local worker exit and cleanup timed out", file: file, line: line)
        return try await joined.value
    }
}

private actor ReadinessTestGovernor: BackgroundProcessingProtocol {
    private(set) var releases = 0
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        XCTAssertEqual(kind, .refinement)
        return .init(threadCount: 1)
    }
    func release(_ permit: BackgroundProcessingPermit) { releases += 1 }
}
