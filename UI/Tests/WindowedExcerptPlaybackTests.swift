import AVFoundation
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App
@testable import Database
@testable import Retrace

@MainActor
final class WindowedExcerptPlaybackTests: XCTestCase {
    func testLiveAndTimelinePlayTheVerifiedBytesAndWithholdFinderAfterReplacement() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for surface in [TranscriptAudioPlayback.Surface.live, .timeline] {
            try fixture.original.write(to: fixture.url, options: .atomic)
            let playback = TranscriptAudioPlayback(coordinator: fixture.coordinator, surface: surface, isMuted: true)
            let request = TranscriptAudioRequest(transcription: fixture.row)
            playback.toggle(request)
            await playback.preparationTask?.value
            XCTAssertEqual(playback.state.phase, .playing, playback.state.message ?? "")
            let output = try XCTUnwrap(playback.excerptPlayer)
            XCTAssertEqual(output.volume, 0)
            XCTAssertEqual(output.data, fixture.original)
            try fixture.replacement.write(to: fixture.url, options: .atomic)
            XCTAssertEqual(output.data, fixture.original)
            playback.toggle(request)
            XCTAssertEqual(playback.state.phase, .paused)
            playback.toggle(request)
            XCTAssertTrue(playback.excerptPlayer === output)
            playback.retainSelection(in: [])
            XCTAssertNil(playback.excerptPlayer)
            XCTAssertFalse(output.isPlaying)
            playback.toggle(request)
            await playback.preparationTask?.value
            XCTAssertEqual(playback.state.phase, .failed)
            XCTAssertEqual(playback.state.message, TranscriptAudioError.unverifiedExcerpt.message)
            do {
                _ = try await TranscriptAudioFileResolver.resolveURL(request: request, storageRoot: fixture.root)
                XCTFail("Finder cannot guarantee it opens the registered bytes.")
            } catch { XCTAssertEqual(error as? TranscriptAudioError, .excerptReveal) }
            do {
                _ = try await TranscriptAudioFileResolver.resolve(request: request, storageRoot: fixture.root)
                XCTFail("The legacy player must not reopen a tagged recording by path.")
            } catch { XCTAssertEqual(error as? TranscriptAudioError, .unverifiedExcerpt) }
        }
        try await fixture.close()
    }

    func testDurablePrivacyHoldStopsCurrentOutputAndRefusesTheSavedSelection() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let playback = TranscriptAudioPlayback(coordinator: fixture.coordinator, surface: .timeline, isMuted: true)
        let request = TranscriptAudioRequest(transcription: fixture.row)
        playback.toggle(request)
        await playback.preparationTask?.value
        let output = try XCTUnwrap(playback.excerptPlayer)
        XCTAssertTrue(output.isPlaying)
        _ = try await fixture.database.holdFiveMinutesOfAudio(id: UUID(), clickedAt: fixture.row.endTime)
        XCTAssertFalse(output.isPlaying, "A committed privacy hold must synchronously silence the native player")
        let deadline = ContinuousClock.now + .seconds(2)
        while playback.state.phase == .playing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(playback.state.phase, .idle)
        XCTAssertFalse(output.isPlaying)
        playback.toggle(request)
        await playback.preparationTask?.value
        XCTAssertEqual(playback.state.phase, .failed)
        XCTAssertNil(playback.excerptPlayer)
        try await fixture.close()
    }

    func testReplacementAfterVerificationBeforeTheFirstPlayUsesTheOriginalBytes() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let verified = expectation(description: "Original AAC bytes read")
        let gate = PlaybackReadGate()
        let coordinator = fixture.coordinator, row = fixture.row
        let playback = TranscriptAudioPlayback(resolve: { _ in
            XCTFail("A verified excerpt must never use legacy URL playback")
            throw TranscriptAudioError.unavailable
        }, resolveExcerpt: { selection in
            let guardForOutput = try await TranscriptPublicationGuard(owner: coordinator.companion())
            guardForOutput.narrow(recordings: [row], speakers: [])
            let bytes = try await coordinator.verifiedWindowedExcerptAudio(selection)
            await gate.hold(verified)
            return VerifiedTranscriptAudio(bytes: bytes, publication: guardForOutput)
        }, isMuted: true)
        playback.toggle(.init(transcription: row))
        await fulfillment(of: [verified], timeout: 5)
        try fixture.replacement.write(to: fixture.url, options: .atomic)
        await gate.release()
        await playback.preparationTask?.value
        let output = try XCTUnwrap(playback.excerptPlayer)
        XCTAssertEqual(output.volume, 0)
        XCTAssertEqual(output.data, fixture.original)
        XCTAssertNotEqual(output.data, fixture.replacement)
        playback.stop(reason: .closed)
        try await fixture.close()
    }

    private struct Fixture {
        let root: URL
        let database: DatabaseManager
        let services: ServiceContainer
        let coordinator: AppCoordinator
        let row: AudioTranscription
        let url: URL
        let original, replacement: Data

        static func make() async throws -> Self {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
            let services = ServiceContainer(databasePath: root.appendingPathComponent("recordings.db").path,
                                           storageConfig: .init(storageRootPath: root.path))
            // Use the actual source/policy owners and private SQLite. No devices, windows or recognisers.
            await services.setInitializationBoundaryForTesting(remainder: {})
            try await services.initialize()
            let database = await services.database
            let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
                retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
                retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
            try await adapter.initialize()
            await services.installExcerptPlaybackTestAdapter(adapter)
            let coordinator = AppCoordinator(services: services)
            let reader = await coordinator.getAudioTranscriptionQueries()
            let queries = try XCTUnwrap(reader)
            let origin = Date(timeIntervalSince1970: 1_800_000_000)
            let end = origin.addingTimeInterval(4)
            let writer = AudioSegmentWriter(storageRoot: root)
            func recording(_ hertz: Double) async throws -> (filePath: String, fileSize: Int64) {
                let samples: [Int16] = (0..<64_000).map { Int16(8_000 * sin(Double($0) * 2 * .pi * hertz / 16_000)) }
                return try await writer.writeFullBatch(audioData: samples.withUnsafeBytes { Data($0) },
                                                       timestamp: origin, source: .system)
            }
            let encoded = try await recording(620)
            let other = try await recording(860)
            let id = try await queries.insertRawBatch(startTime: origin, endTime: end, source: .system,
                                                       audioPath: encoded.filePath, audioSize: encoded.fileSize)
            try await queries.updateBatchOutcome(id: id, text: "Private authored excerpt", transcriptStatus: "pending",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
            let current = try await queries.getContextEntry(id: id)
            let row = try XCTUnwrap(current)
            let url = root.appendingPathComponent(encoded.filePath)
            let media = try await services.markerMedia()
            try await media.register(.init(rawBatchID: id, relativePath: encoded.filePath, fileURL: url,
                fileSize: encoded.fileSize, frameCount: 64_000, sampleRate: 16_000, channels: 1, source: .system,
                startTimestamp: origin, endTimestamp: end, sourceRanges: [
                    .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                        sampleCount: 64_000, sampleRate: 16_000, approximateOrigin: origin), batchStartSample: 0)]))
            return Self(root: root, database: database, services: services, coordinator: coordinator, row: row, url: url,
                        original: try Data(contentsOf: url), replacement: try Data(contentsOf: root.appendingPathComponent(other.filePath)))
        }

        func close() async throws { try await services.shutdown() }
    }
}

private actor PlaybackReadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func hold(_ reached: XCTestExpectation) async {
        await withCheckedContinuation { continuation = $0; reached.fulfill() }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private extension ServiceContainer {
    func installExcerptPlaybackTestAdapter(_ adapter: DataAdapter) { dataAdapter = adapter }
}
