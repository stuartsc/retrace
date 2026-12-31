import Foundation
import Shared
import XCTest
@testable import Database

final class CompanionEligibilityTests: XCTestCase {
    func testEnrollmentOnlyAdmitsNewRegistrationsAndRestartRetainsPendingCandidate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let native = UUID(), path = root.appendingPathComponent("context.db").path
        let db = ContextDatabase(databasePath: path, nativeStoreID: native)
        try await db.initialize()
        let old = manifest(native)
        _ = try await db.registerAudioManifest(old)
        let enrollment = try await db.setCompanionEnrollment(enabled: true)
        _ = try await db.registerAudioManifest(old)
        let fresh = manifest(native)
        _ = try await db.registerAudioManifest(fresh)
        let eligible = try await db.companionBatchCandidates(now: Date(), limit: 8)
        XCTAssertEqual(eligible.map(\.manifest.id), [fresh.id])
        XCTAssertEqual(eligible.first?.enrollmentID, enrollment?.id)
        try await db.close()
        let reopened = ContextDatabase(databasePath: path, nativeStoreID: native)
        try await reopened.initialize()
        let resumed = try await reopened.setCompanionEnrollment(enabled: true)
        XCTAssertEqual(resumed, enrollment)
        let pending = try await reopened.companionBatchCandidates(now: Date(), limit: 8)
        XCTAssertEqual(pending.map(\.manifest.id), [fresh.id])
        _ = try await reopened.setCompanionEnrollment(enabled: false)
        let disabled = manifest(native); _ = try await reopened.registerAudioManifest(disabled)
        let next = try await reopened.setCompanionEnrollment(enabled: true)
        XCTAssertNotEqual(next?.id, enrollment?.id)
        let noBackfill = try await reopened.companionBatchCandidates(now: Date(), limit: 8)
        XCTAssertTrue(noBackfill.isEmpty)
        try await reopened.close()
    }
    func testNeverEnrolledRecordingRequiresActiveEnrollmentAndExcludesRetiredCandidates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let native = UUID()
        let db = ContextDatabase(databasePath: root.appendingPathComponent("context.db").path, nativeStoreID: native)
        try await db.initialize()

        let beforePairing = manifest(native)
        _ = try await db.registerAudioManifest(beforePairing)
        let enabled = try await db.setCompanionEnrollment(enabled: true)
        let current = try XCTUnwrap(enabled)
        let enrolled = manifest(native)
        _ = try await db.registerAudioManifest(enrolled)

        let eligible = try await db.neverEnrolledRecording(relativePath: beforePairing.relativePath, enrollmentID: current.id)
        XCTAssertEqual(eligible, beforePairing)
        let wrongEnrollment = try await db.neverEnrolledRecording(relativePath: beforePairing.relativePath, enrollmentID: UUID())
        XCTAssertNil(wrongEnrollment)
        let activeCandidate = try await db.neverEnrolledRecording(relativePath: enrolled.relativePath, enrollmentID: current.id)
        XCTAssertNil(activeCandidate)

        let pending = try await db.companionBatchCandidate(manifestID: enrolled.id)
        try await db.finishCompanionBatch(try XCTUnwrap(pending), disposition: .sourceUnavailable, groupID: nil, retryAfter: nil)
        _ = try await db.setCompanionEnrollment(enabled: false)
        let disabled = try await db.neverEnrolledRecording(relativePath: beforePairing.relativePath, enrollmentID: current.id)
        XCTAssertNil(disabled)

        let reenabled = try await db.setCompanionEnrollment(enabled: true)
        let next = try XCTUnwrap(reenabled)
        let staleEnrollment = try await db.neverEnrolledRecording(relativePath: beforePairing.relativePath, enrollmentID: current.id)
        XCTAssertNil(staleEnrollment)
        let retiredCandidate = try await db.neverEnrolledRecording(relativePath: enrolled.relativePath, enrollmentID: next.id)
        XCTAssertNil(retiredCandidate)
        let stillEligible = try await db.neverEnrolledRecording(relativePath: beforePairing.relativePath, enrollmentID: next.id)
        XCTAssertEqual(stillEligible, beforePairing)

        try await db.close()
        do {
            _ = try await db.neverEnrolledRecording(relativePath: beforePairing.relativePath, enrollmentID: next.id)
            XCTFail("A closed context store returned a recording")
        } catch let error as ContextStoreError {
            XCTAssertEqual(error, .closed)
        }
    }

    func testNeverEnrolledRecordingRejectsRecoveryPrivacyAndAliasedMedia() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let native = UUID()
        let db = ContextDatabase(databasePath: root.appendingPathComponent("context.db").path, nativeStoreID: native)
        try await db.initialize()

        let wave = manifest(native, path: "audio/2027/01/15/batch_1800000000000_microphone_12345678-1234-1234-1234-123456789abc_recovery.wav")
        let recoverySuccessor = manifest(native, recoverySuccessor: true)
        let privacySuccessor = manifest(native, path: "audio/2027/01/15/12345678-1234-1234-1234-123456789abc.m4a")
        let aliased = manifest(native)
        for recording in [wave, recoverySuccessor, privacySuccessor, aliased] {
            _ = try await db.registerAudioManifest(recording)
        }
        let alias = "audio/2027/01/15/batch_1800000000000_microphone_A3_11111111.m4a"
        try await db.run("UPDATE audio_media_manifests SET relative_path=? WHERE id=?", [.text(alias), .text(aliased.id.uuidString)])
        let enabled = try await db.setCompanionEnrollment(enabled: true)
        let current = try XCTUnwrap(enabled)
        for path in [wave.relativePath, recoverySuccessor.relativePath, privacySuccessor.relativePath, aliased.relativePath, alias,
                     "audio/../uncatalogued.m4a", "audio/unknown.m4a\0"] {
            let match = try await db.neverEnrolledRecording(relativePath: path, enrollmentID: current.id)
            XCTAssertNil(match, path)
        }
        try await db.close()
    }

    private func manifest(_ native: UUID, path: String? = nil, recoverySuccessor: Bool = false) -> AudioMediaManifest {
        let id = UUID()
        return .init(id: id, nativeStoreID: native,
            relativePath: path ?? "audio/2027/01/15/batch_1800000000000_microphone_A3_\(id.uuidString.prefix(8)).m4a",
            sha256: String(repeating: "a", count: 64), frameCount: 16000,
            sourceRanges: [.init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: 16000, sampleRate: 16000, approximateOrigin: Date(timeIntervalSince1970: 1_800_000_000)), batchStartSample: 0)],
            recoveryPCMSuccessor: recoverySuccessor)
    }
}
