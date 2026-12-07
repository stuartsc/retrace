import Foundation
import Shared
import XCTest
@testable import App

final class RetraceOperationsTests: XCTestCase {
    func testReadDoesNotStartOptionalOwnersOrCreateStorageAndUnknownCountsStayUnknown() async throws {
        let services = ServiceContainer(inMemory: true)
        let coordinator = AppCoordinator(services: services)
        let root = await services.storage.getStorageDirectory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let snapshot = await coordinator.operationsSnapshot()
        XCTAssertNil(snapshot.pendingText)
        XCTAssertNil(snapshot.processingText)
        XCTAssertNil(snapshot.pendingSavedAudio)
        XCTAssertNil(snapshot.companion)
        XCTAssertNil(snapshot.voiceMarkers)
        XCTAssertNil(snapshot.previewLatency)
        XCTAssertFalse(snapshot.cpu.isCurrent)
        XCTAssertTrue(snapshot.unavailable.contains(.textQueue))
        XCTAssertTrue(snapshot.unavailable.contains(.savedAudioQueue))
        XCTAssertTrue(snapshot.unavailable.contains(.cpuMeasurement))
        XCTAssertGreaterThanOrEqual(snapshot.observedAt, snapshot.observationStartedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "Reading operations must not initialize a store, model, transport or file scan")
    }

    func testPreviewOperationsSeparateSourcesAndModesAndReportUnmeasuredPaints() throws {
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 16000, sampleRate: 16000, approximateOrigin: Date())
        func receipt(_ source: AudioSource, _ run: LivePreviewRunKind, sample: UInt64?, paint: UInt64?) -> LivePreviewTraceReceipt {
            let timing = LivePreviewRecognitionTiming(tapContinuousNanos: sample, callbackContinuousNanos: 2_000_000,
                appendContinuousNanos: 3_000_000, partialContinuousNanos: 5_000_000, uncertaintyNanos: 30_000)
            let update = VoiceRecognitionUpdate(source: identity, startSample: 0, endSample: 10, text: "private fixture",
                tokens: [], isFinal: false, timing: timing)
            var row = LivePreviewTraceReceipt(id: UUID(), source: source, update: update, run: run)
            row.drawContinuousNanos = paint
            return row
        }
        let groups = LivePreviewLatencyGroup.summarise([
            receipt(.microphone, .warm, sample: 1_000_000, paint: 7_000_000),
            receipt(.microphone, .warm, sample: nil, paint: 9_000_000),
            receipt(.microphone, .warm, sample: 3_000_000, paint: nil),
            receipt(.system, .windowedFallback, sample: 0, paint: nil)])
        let warm = try XCTUnwrap(groups.first)
        XCTAssertEqual(warm.recognised, 3)
        XCTAssertEqual(warm.withoutObservedPaint, 1)
        XCTAssertEqual(warm.sampleToCallback.count, 1)
        XCTAssertEqual(warm.sampleToPaint.count, 1)
        XCTAssertEqual(warm.sampleToPaint.p95Milliseconds, 6)
        XCTAssertEqual(warm.firstPartialToPaint.p95Milliseconds, 4)
        XCTAssertEqual(groups.last?.source, .system)
        XCTAssertEqual(groups.last?.run, .windowedFallback)
        XCTAssertNil(groups.last?.sampleToPaint.p95Milliseconds)
        let encoded = String(decoding: try JSONEncoder().encode(groups), as: UTF8.self)
        XCTAssertFalse(encoded.contains("private fixture"))
        XCTAssertFalse(encoded.contains(identity.recordingGeneration.uuidString))
    }

    func testBacklogReportsActualGovernorPermitAndRequiresOperationsGrant() async throws {
        let services = ServiceContainer(inMemory: true)
        let coordinator = AppCoordinator(services: services)
        // The real governor admits explicit work without native background scheduling.
        let permit = try await BackgroundProcessingContext.$explicitRequest.withValue(true) {
            try await services.backgroundProcessing.acquire(.historicalOCR)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = "operations-reader-token-at-least-32-characters"
        let evidence = "evidence-reader-token-at-least-32-characters"
        let dispatcher = try RetraceCommandDispatcher(directory: root, grants: [
            .init(clientID: "operations", tokenSHA256: RetraceCommandDispatcher.tokenDigest(reader), capabilities: [.operationsRead]),
            .init(clientID: "evidence", tokenSHA256: RetraceCommandDispatcher.tokenDigest(evidence), capabilities: [.evidenceRead])
        ], handlers: RetraceOperationsService.handlers(coordinator: coordinator))
        let denied = await dispatcher.execute(.init(requestID: UUID(), operation: .backlog), bearerToken: evidence)
        XCTAssertEqual(denied.status, .denied)
        let response = await dispatcher.execute(.init(requestID: UUID(), operation: .backlog), bearerToken: reader)
        XCTAssertEqual(response.status, .succeeded)
        let snapshot = try XCTUnwrap(response.data).decode(RetraceOperationsSnapshot.self)
        XCTAssertTrue(snapshot.background.running)
        XCTAssertEqual(snapshot.background.activeKind, "historicalOCR")
        XCTAssertEqual(snapshot.background.waitingCount, 0)
        XCTAssertNil(snapshot.pendingText, "No OCR queue exists; a governor permit is not a pending-frame count")
        await services.backgroundProcessing.release(permit)
        await services.backgroundProcessing.close()
        let stopped = await coordinator.operationsSnapshot()
        XCTAssertTrue(stopped.background.closed)
        XCTAssertFalse(stopped.background.running)
        await dispatcher.close()
    }
}
