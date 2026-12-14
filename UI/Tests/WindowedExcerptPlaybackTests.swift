import AVFoundation
import AppKit
import Foundation
import Processing
import Shared
import Storage
import SwiftUI
import XCTest
@testable import App
@testable import Database
@testable import Retrace

@MainActor
final class WindowedExcerptPlaybackTests: XCTestCase {
    func testGrowingConversationShowsPartialTextAndPlaysTheWholeOriginal() async throws {
        let fixture = try await Fixture.make(origin: Date().addingTimeInterval(-30))
        addTeardownBlock {
            try await fixture.close()
            try FileManager.default.removeItem(at: fixture.root)
        }
        let recording = fixture.row, manifest = fixture.manifest
        let identity = try XCTUnwrap(manifest.sourceRanges.first?.source)
        let anchor = try XCTUnwrap(ConversationAudioAnchor(storeID: manifest.nativeStoreID, source: recording.source,
            identity: identity, samples: 0..<16_000, requiresExactPreviewRange: true))
        let (updates, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { writer.finish() }
        let conversation = LiveConversationModel(subscribe: { updates })
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in .init(entries: [recording], nextCursor: nil) },
            loadScreens: { _ in .init(rows: [], hasMore: false) }, readEntry: { $0 == recording.id ? recording : nil },
            readConversationSources: { _ in (manifest.nativeStoreID, [recording.id: anchor]) }, conversation: conversation)
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(coordinator: fixture.coordinator, surface: .live, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false }, openEvidence: { _ in XCTFail("Unexpected navigation") })
        _ = NSApplication.shared
        let content = view.padding(16).environment(\.colorScheme, .dark)
        #if DEBUG
        let controller = NSHostingController(rootView: content.environment(\.observesTranscriptControlActions, true))
        #else
        let controller = NSHostingController(rootView: content)
        #endif
        let size = NSSize(width: 960, height: 420)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless],
                                            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
        defer {
            model.setActive(false); conversation.setActive(false)
            evidence.closeEvidence(); playback.stop(reason: .closed)
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil; window.close()
        }
        let surface = ReadingSurface(host: controller.view)
        model.setActive(true)
        conversation.setActive(true)
        await model.refresh(forceAfterJoin: true)
        try await surface.wait("saved excerpt rendered") { surface.conversationRows.count == 1 }
        let saved = try XCTUnwrap(surface.conversationRows.first)
        let id = saved.id
        let savedWords = try surface.words(in: saved, scroll: XCTUnwrap(surface.transcriptScroll))
        XCTAssertTrue(savedWords.contains("draft excerpt"), savedWords)
        var snapshot = LiveTranscriptionSnapshot()
        snapshot.enabled = true
        snapshot.nativeStoreID = manifest.nativeStoreID
        snapshot.sources[recording.source] = .init(source: recording.source, state: .windowedPreview, spans: [
            .init(source: identity, startSample: 0, endSample: 48_000, text: "Private authored excerpt followed by the afternoon timetable.",
                  tokens: [], isFinal: false, previewTraceID: UUID())])
        writer.yield(snapshot)
        try await surface.wait("growing words and the original playback share one paragraph") {
            guard surface.conversationRows.map(\.id) == [id], let row = surface.conversationRows.first,
                  let scroll = surface.transcriptScroll,
                  let words = try? surface.words(in: row, scroll: scroll) else { return false }
            return words.contains("afternoon timetable") && words.contains("live") && !words.contains("draft excerpt")
        }
        #if DEBUG
        try surface.trigger("live-play-\(id)", in: window)
        try await surface.wait("the full verified recording is playing") { playback.state.phase == .playing }
        let original = try XCTUnwrap(playback.excerptPlayer)
        XCTAssertEqual(original.data, fixture.original)
        XCTAssertEqual(original.duration, 4, accuracy: 0.1)
        XCTAssertEqual(original.volume, 0)
        #endif
    }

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

    func testRevealHandsTheActualFileReferenceToFinderAndRefusesMissingOrReplacedRecordings() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let request = TranscriptAudioRequest(transcription: fixture.row)
        let cold = await fixture.services.existingVoiceMarkerStatus()
        XCTAssertNil(cold)
        let selection = try await TranscriptFinderSelection.resolve(request, coordinator: fixture.coordinator)
        let afterRead = await fixture.services.existingVoiceMarkerStatus()
        XCTAssertNil(afterRead, "A Finder click on saved audio must not start the recording observer")
        let finder = HeadlessFinder()
        try selection.select { TranscriptFinderSelection.sendNativeReference($0, to: finder) }
        let native = try XCTUnwrap(finder.files.first)
        XCTAssertEqual(finder.files.count, 1)
        XCTAssertTrue(native.isFileReferenceURL(), "The actual Objective-C receiver must retain file identity")
        XCTAssertEqual(try Data(contentsOf: native as URL), fixture.original)

        let moved = fixture.root.appendingPathComponent("moved.m4a")
        try FileManager.default.moveItem(at: fixture.url, to: moved)
        XCTAssertThrowsError(try selection.select { _ in XCTFail("Missing original must prevent Finder selection") })
        try fixture.replacement.write(to: fixture.url, options: .atomic)
        XCTAssertEqual(try Data(contentsOf: native as URL), fixture.original,
                       "An item already handed to Finder follows the original inode across a pathname swap")
        XCTAssertThrowsError(try selection.select { _ in XCTFail("A replaced registration must not reach Finder") })
        do { _ = try await TranscriptFinderSelection.resolve(request, coordinator: fixture.coordinator); XCTFail("New click accepted a replacement") }
        catch { }
        XCTAssertEqual(finder.files.count, 1)
        try await fixture.close()
    }

    func testRevealRetriesOneUnrelatedCaptureAndBoundsRacingSelection() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let queries = await fixture.coordinator.getAudioTranscriptionQueries()
        let request = TranscriptAudioRequest(transcription: fixture.row)
        for persistent in [false, true] {
            var reads = 0, selections = 0
            do {
                try await TranscriptFinderSelection.reveal(while: { true }, resolve: {
                    reads += 1
                    let selected = try await TranscriptFinderSelection.resolve(request, coordinator: fixture.coordinator)
                    if persistent || reads == 1 {
                        let later = fixture.row.endTime.addingTimeInterval(Double(3_000 + reads))
                        _ = try await queries?.insertRawBatch(startTime: later, endTime: later.addingTimeInterval(1),
                            source: .microphone, audioPath: "audio/batch_" + UUID().uuidString + ".m4a", audioSize: 100)
                    }
                    return selected
                }, using: { url in XCTAssertTrue(url.isFileReferenceURL()); selections += 1 })
                XCTAssertFalse(persistent)
            } catch CompanionError.staleEvidence { XCTAssertTrue(persistent) }
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(selections, persistent ? 0 : 1)
        }
        try await fixture.close()
    }

    func testRevealRechecksPrivacyAndTheVisibleRowAtSelection() async throws {
        for hide in [false, true] {
            let fixture = try await Fixture.make()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let request = TranscriptAudioRequest(transcription: fixture.row)
            let selection = try await TranscriptFinderSelection.resolve(request, coordinator: fixture.coordinator)
            if hide {
                _ = try await fixture.database.holdFiveMinutesOfAudio(id: UUID(), clickedAt: fixture.row.endTime)
            } else {
                let queries = await fixture.coordinator.getAudioTranscriptionQueries()
                try await queries?.updateTranscriptionText(id: fixture.row.id, text: "Edited words")
            }
            XCTAssertThrowsError(try selection.select { _ in XCTFail("The selected row changed before Finder dispatch") })
            do { _ = try await TranscriptFinderSelection.resolve(request, coordinator: fixture.coordinator); XCTFail("Stale request was accepted") }
            catch { }
            try await fixture.close()
        }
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

    func testOneUnrelatedCaptureCanRetryTheEntireVerifiedReadButRacingReadsAreBounded() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let row = fixture.row, coordinator = fixture.coordinator, owner = try await coordinator.companion()
        for alwaysInvalidate in [false, true] {
            let count = PlaybackReadCount()
            let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable },
                resolveExcerpt: { selection in
                    let observation = TranscriptPublicationGuard(owner: owner)
                    observation.narrow(recordings: [row], speakers: [])
                    let bytes = try await coordinator.verifiedWindowedExcerptAudio(selection)
                    let attempt = await count.increment()
                    if alwaysInvalidate || attempt == 1 {
                        owner.sourceChanged(.init(.init(targets: [.audioRow(row.id + 70)])))
                    }
                    return VerifiedTranscriptAudio(bytes: bytes, publication: observation)
                }, isMuted: true)
            playback.toggle(.init(transcription: row))
            await playback.preparationTask?.value
            let attempts = await count.value
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(playback.state.phase, alwaysInvalidate ? .failed : .playing)
            XCTAssertEqual(playback.excerptPlayer?.data, alwaysInvalidate ? nil : fixture.original)
            playback.stop(reason: .closed)
        }
        try await fixture.close()
    }

    private struct Fixture {
        let root: URL
        let database: DatabaseManager
        let services: ServiceContainer
        let coordinator: AppCoordinator
        let row: AudioTranscription
        let manifest: AudioMediaManifest
        let url: URL
        let original, replacement: Data

        static func make(origin: Date = Date(timeIntervalSince1970: 1_800_000_000)) async throws -> Self {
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
            let media = try await services.registeredAudioReader()
            let manifest = try await media.register(.init(rawBatchID: id, relativePath: encoded.filePath, fileURL: url,
                fileSize: encoded.fileSize, frameCount: 64_000, sampleRate: 16_000, channels: 1, source: .system,
                startTimestamp: origin, endTimestamp: end, sourceRanges: [
                    .init(source: .init(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                        sampleCount: 64_000, sampleRate: 16_000, approximateOrigin: origin), batchStartSample: 0)]))
            return Self(root: root, database: database, services: services, coordinator: coordinator, row: row, manifest: manifest, url: url,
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

private actor PlaybackReadCount {
    private(set) var value = 0
    func increment() -> Int { value += 1; return value }
}

private extension ServiceContainer {
    func installExcerptPlaybackTestAdapter(_ adapter: DataAdapter) { dataAdapter = adapter }
}

private final class HeadlessFinder: NSObject {
    private(set) var files: [NSURL] = []
    @objc(activateFileViewerSelectingURLs:)
    func select(_ items: NSArray) { files.append(contentsOf: items.compactMap { $0 as? NSURL }) }
}
