import AppKit
import AVFAudio
import CryptoKit
import Processing
import Shared
import SQLCipher
import SwiftUI
import XCTest
@testable import App
@testable import Database
@testable import Retrace

@MainActor
final class LiveDraftPresentationLatencyTests: XCTestCase {
    func testBothDraftTracksReachNativeConversationWithFiveHundredSavedRows() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RETRACE_TEST_NATIVE_LIVE_DRAFT_PRESENTATION"] == "1",
                          "Opt in with RETRACE_TEST_NATIVE_LIVE_DRAFT_PRESENTATION=1")

        let origin = Date().addingTimeInterval(-12)
        let history = DraftPresentationHistory(before: origin)
        let (updates, writer) = AsyncStream<LiveTranscriptionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let live = LiveConversationModel(subscribe: { updates }, didPaint: { _, _ in
            XCTFail("A hidden fixture must never acknowledge an on-screen draw")
        })
        let model = LiveContextWorkspaceModel(loadAudio: { _, _, _ in await history.page() },
            loadScreens: { _ in .init(rows: [], hasMore: false) }, conversation: live)
        let (window, surface) = makeHiddenConversationWindow(model)
        defer {
            model.setActive(false)
            live.setActive(false)
            writer.finish()
            history.releaseRefresh()
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil
            window.close()
        }

        model.setIncludesScreens(false)
        model.setActive(true)
        live.setActive(true)
        let initialRefresh = Task { await model.refresh() }
        defer { initialRefresh.cancel() }
        try await waitForNativePresentation(on: surface, "500 saved passages at the newest end") {
            guard let scroll = surface.transcriptScroll else { return false }
            return model.presentationReady && !model.isLoading && model.followingLive &&
                model.conversationReading.savedCount == 500 && NativeLiveTranscriptGeometry.isAtNewestEnd(scroll, tolerance: 1) &&
                surface.conversationRows.contains { $0.id == "recording:microphone:1" && $0.frame.intersects(scroll.documentVisibleRect) }
        }

        history.holdNextRefresh = true
        model.audioTextCommitted()
        try await waitForNativePresentation(on: surface, "the saved refresh to enter its hold") { history.waiting }
        let tracks = [AudioSource.microphone, .system]
        let trackIdentities = tracks.map { _ in
            LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
                sampleCount: 96_000, sampleRate: 16_000, approximateOrigin: origin)
        }
        let traceIDs = tracks.map { _ in UUID() }
        let storeID = UUID()
        let timing = LivePreviewRecognitionTiming(tapContinuousNanos: nil, callbackContinuousNanos: nil,
            appendContinuousNanos: nil, partialContinuousNanos: AudioCaptureClock.nowNanos(), uncertaintyNanos: nil)

        func snapshot(microphone: String, mac: String) -> LiveTranscriptionSnapshot {
            var value = LiveTranscriptionSnapshot()
            value.nativeStoreID = storeID
            value.enabled = true
            for (index, source) in tracks.enumerated() {
                let draft = VoiceRecognitionUpdate(source: trackIdentities[index], startSample: 0, endSample: 64_000,
                    text: source == .microphone ? microphone : mac, tokens: [], isFinal: false,
                    timing: timing, previewTraceID: traceIDs[index])
                value.sources[source] = .init(source: source, state: .listening, spans: [draft])
            }
            return value
        }

        try await publish(snapshot(microphone: "Bring the research notes.", mac: "The harbour office is open."),
            phase: "first", writer: writer, on: surface)
        XCTAssertTrue(history.waiting && model.isLoading)

        // Change the native layout in the same main-actor turn as the first revision.
        try await publish(snapshot(microphone: "Bring the survey notes from the cabinet.", mac: "The harbour office opens soon."),
            phase: "revision", writer: writer, on: surface) {
                window.setContentSize(.init(width: 820, height: 550))
            }
        XCTAssertTrue(history.waiting && model.isLoading)
        XCTAssertEqual(model.conversationReading.savedCount, 500)

        let latest = snapshot(microphone: "Bring the survey notes from the second cabinet.",
                              mac: "The harbour office opens at eight tomorrow.")
        try await publish(latest, phase: "latest", writer: writer, on: surface) { history.releaseRefresh() }
        try await waitForNativePresentation(on: surface, "the saved arrival alongside both latest drafts") {
            let fields = self.visibleDraftFields(on: surface)
            guard let scroll = surface.transcriptScroll else { return false }
            return !model.isLoading && model.conversationReading.savedCount == 500 && fields.count == 2 &&
                surface.conversationRows.contains { $0.id == "recording:system:501" && $0.frame.intersects(scroll.documentVisibleRect) } &&
                self.matches(latest, in: fields, source: .microphone) && self.matches(latest, in: fields, source: .system)
        }
    }

    private func makeHiddenConversationWindow(_ model: LiveContextWorkspaceModel) -> (HiddenTranscriptWindow, ReadingSurface) {
        let evidence = EvidenceViewModel(client: .live(service: { throw EvidenceUnavailableReason.unsupported }))
        let playback = TranscriptAudioPlayback(resolve: { _ in throw TranscriptAudioError.unavailable }, isMuted: true)
        let view = LiveContextWorkspaceView(model: model, evidence: evidence, playback: playback,
            isActive: true, isRecording: true, validateScreen: { _ in false }, openEvidence: { _ in XCTFail() })
        _ = NSApplication.shared
        let host = NSHostingController(rootView: view.padding(16).environment(\.colorScheme, .dark))
        let size = NSSize(width: 980, height: 610)
        let window = HiddenTranscriptWindow(contentRect: .init(origin: .zero, size: size),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = host
        window.setContentSize(size)
        return (window, ReadingSurface(host: host.view))
    }

    private func publish(_ snapshot: LiveTranscriptionSnapshot, phase: String,
                         writer: AsyncStream<LiveTranscriptionSnapshot>.Continuation, on surface: ReadingSurface,
                         afterPublication: () -> Void = {}) async throws {
        let sources: [AudioSource] = [.microphone, .system]
        // Revised recognizer spans retain their original first-partial timing.
        // Timestamp each incoming snapshot separately to measure its own presentation.
        let publishedAt = AudioCaptureClock.nowNanos()
        guard case .enqueued = writer.yield(snapshot) else {
            XCTFail("The fixture must enqueue the \(phase) snapshot without losing a revision")
            throw DraftPresentationError.observationFailed
        }
        afterPublication()
        var observedAt: [AudioSource: UInt64] = [:]
        try await waitForNativePresentation(on: surface,
            "both \(phase) drafts to share the viewport. Missing: \(sources.filter { observedAt[$0] == nil }.map(\.rawValue))") {
            let fields = self.visibleDraftFields(on: surface)
            for source in sources where observedAt[source] == nil && self.matches(snapshot, in: fields, source: source) {
                observedAt[source] = AudioCaptureClock.nowNanos()
            }
            return fields.count == sources.count && sources.allSatisfy { self.matches(snapshot, in: fields, source: $0) }
        }
        for source in sources {
            let elapsed = Double(try XCTUnwrap(observedAt[source]) - publishedAt) / 1_000_000
            print("[LiveDraftNativePresentation] phase=\(phase) source=\(source.rawValue) fixture_rows=500 " +
                  "publication_to_visible_native_text_ms=\(String(format: "%.3f", elapsed))")
        }
    }

    private func visibleDraftFields(on surface: ReadingSurface) -> [LiveDraftTextField] {
        guard let scroll = surface.transcriptScroll, let document = scroll.documentView else { return [] }
        return LiveContextNativeViewTests.nativeDescendants(document).compactMap { $0 as? LiveDraftTextField }.filter { field in
            field.enclosingScrollView === scroll && !field.isHiddenOrHasHiddenAncestor && !field.visibleRect.isEmpty &&
                document.convert(field.bounds, from: field).intersects(scroll.documentVisibleRect)
        }
    }

    private func matches(_ snapshot: LiveTranscriptionSnapshot, in fields: [LiveDraftTextField], source: AudioSource) -> Bool {
        guard let text = snapshot.sources[source]?.spans.first?.text else { return false }
        let label = LiveSourcePresentation.name(source)
        return fields.contains { $0.accessibilityLabel() == label && $0.stringValue == text }
    }

    // Poll the mounted native text and viewport geometry. No pixel capture or screen draw is measured.
    private func waitForNativePresentation(on surface: ReadingSurface, _ description: @autoclosure () -> String,
                                           until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        repeat {
            surface.host.layoutSubtreeIfNeeded()
            if condition(), ContinuousClock.now < deadline { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        XCTFail("Timed out after five seconds waiting for \(description())")
        throw DraftPresentationError.observationFailed
    }
}

private enum DraftPresentationError: Error { case observationFailed }

extension LiveDraftPresentationLatencyTests {
    func testPacedPCMFirstWordsMountOnBothTracksWithPendingBacklog() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["RETRACE_TEST_NATIVE_PACED_DRAFT"] == "1",
                          "Opt in with RETRACE_TEST_NATIVE_PACED_DRAFT=1")
        guard env["RETRACE_TEST_DISABLE_FILE_LOGGING"] == "1", env["RETRACE_TEST_NONINTERACTIVE"] == "1",
              let mode = env["RETRACE_PACED_DRAFT_MODE"], ["cold", "warm"].contains(mode),
              let modelPath = env["RETRACE_SUSTAINED_PREVIEW_MODEL"],
              let fixtures = env["RETRACE_SUSTAINED_PREVIEW_FIXTURES"] else {
            XCTFail("A paced replay needs a cold or warm mode, both pinned fixture paths, and noninteractive logging isolation")
            throw VoiceRecognitionError.invalidInput
        }

        let replay = try PacedDraftReplay(folder: URL(fileURLWithPath: fixtures, isDirectory: true))
        let modelURL = URL(fileURLWithPath: modelPath)
        try PacedDraftReplay.requireDigest(modelURL,
            "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b", limit: 100_000_000)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "io.retrace.test.\(UUID())"))
        let selection = LivePreviewDecoderSelection.read(from: defaults, configuredPath: modelURL.path, includedModel: modelURL)
        guard selection.modelURL == modelURL, selection.requestsMetal else { throw VoiceRecognitionError.invalidInput }
        let readinessURL = env["RETRACE_PACED_DRAFT_READINESS_WAV"].map { URL(fileURLWithPath: $0) }

        let qualityFolder = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-draft-\(UUID())")
        try FileManager.default.createDirectory(at: qualityFolder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: qualityFolder) }
        try await PacedDraftReplay.requireQualityModelFailure(qualityFolder)

        var connection: OpaquePointer?
        let result = sqlite3_open_v2(":memory:", &connection,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        defer { if let connection { XCTAssertEqual(sqlite3_close_v2(connection), SQLITE_OK) } }
        guard result == SQLITE_OK else { throw VoiceRecognitionError.invalidInput }
        let db = try XCTUnwrap(connection)
        try await MigrationRunner(db: db).runMigrations()
        let queue = AudioTranscriptionQueries(db: db)
        let backlogStart = Date().addingTimeInterval(-2 * 86_400)
        var pendingIDs: [Int64] = []
        for index in 0..<500 {
            let start = backlogStart.addingTimeInterval(Double(index) * 15)
            let id = try await queue.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(15),
                source: index.isMultiple(of: 2) ? .microphone : .system,
                audioPath: "audio/batch_paced_draft_\(index).m4a", audioSize: 1)
            pendingIDs.append(id)
        }
        let before = try await queue.getPendingAudioSummary()
        XCTAssertEqual(before.pendingCountLowerBound, 500)
        XCTAssertEqual(before.pendingBySource, [.microphone: 250, .system: 250])
        XCTAssertFalse(before.hasMorePending)
        let changesBefore = sqlite3_total_changes(db)

        let model = LocalWindowedPreviewModel(selection: { selection })
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        do { try await model.acquire() }
        catch { await governor.close(); throw error }
        let microphone = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .microphone)
        let mac = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .system)
        let controller = LiveTranscriptionController(changed: {},
            makeSystemRecognizer: { throw VoiceRecognitionError.missingAssets },
            makeWindowedRecognizer: { mac }, makeMicrophoneWindowedRecognizer: { microphone },
            nativeSpeechAssetsInstalled: { false }, makeRecognizer: { throw VoiceRecognitionError.missingAssets })
        await controller.setSystemAudioEnabled(true)
        await controller.setEnabled(true)
        await controller.setRecording(true)
        do {
            try await observePacedReplay(replay, mode: mode, controller: controller, model: model,
                                         governor: governor, queue: queue, pendingIDs: pendingIDs, readinessURL: readinessURL)
        } catch {
            await controller.close()
            await model.release()
            await governor.close()
            throw error
        }
        await controller.close()
        await model.release()
        await governor.close()

        let after = try await queue.getPendingAudioSummary()
        XCTAssertEqual(after.pendingCountLowerBound, before.pendingCountLowerBound)
        XCTAssertEqual(after.pendingBySource, before.pendingBySource)
        XCTAssertFalse(after.hasMorePending)
        XCTAssertEqual(sqlite3_total_changes(db), changesBefore)
        print("PACED_DRAFT_BACKLOG mode=\(mode) quality_model_preflight=modelLoadFailed " +
              "before=\(before.pendingCountLowerBound) after=\(after.pendingCountLowerBound)")
    }

    private func observePacedReplay(_ replay: PacedDraftReplay, mode: String, controller: LiveTranscriptionController,
                                    model: LocalWindowedPreviewModel, governor: BackgroundProcessingGovernor,
                                    queue: AudioTranscriptionQueries, pendingIDs: [Int64], readinessURL: URL?) async throws {
        let live = LiveConversationModel(subscribe: { await controller.updates() }, didPaint: { _, _ in
            XCTFail("A hidden fixture must never acknowledge an on-screen draw")
        })
        let workspace = LiveContextWorkspaceModel(loadAudio: { scope, cursor, query in
            try await queue.getContextPage(from: scope.start, to: scope.end, before: cursor, query: query)
        }, loadScreens: { _ in .init(rows: [], hasMore: false) }, conversation: live,
           loadSavedWordCandidates: { scope in
               try await queue.getRecentSavedWordCandidates(from: scope.start, to: scope.end)
           })
        let (window, surface) = makeHiddenConversationWindow(workspace)
        defer {
            workspace.setActive(false)
            live.setActive(false)
            XCTAssertFalse(window.isVisible)
            window.contentViewController = nil
            window.close()
        }
        workspace.setIncludesScreens(false)
        workspace.setActive(true)
        live.setActive(true)
        let initialRefresh = Task { await workspace.refresh() }
        defer { initialRefresh.cancel() }
        try await waitForNativePresentation(on: surface, "the SQLite pending head and both production preview lanes") {
            workspace.presentationReady && !workspace.isLoading && workspace.followingLive &&
                !workspace.transcripts.isEmpty && workspace.transcripts.allSatisfy { $0.transcriptStatus == "pending" } &&
                replay.tracks.allSatisfy { live.snapshot?.sources[$0.source]?.state == .windowedPreview }
        }
        if mode == "warm" { try await PacedDraftReplay.warm(model, governor: governor, readinessURL: readinessURL) }
        let startStatus = await model.status
        XCTAssertEqual(startStatus?.state, mode == "warm" ? .decoded : .selected)
        XCTAssertTrue(visibleDraftFields(on: surface).isEmpty)

        let began = ContinuousClock.now
        let sampleClockStart = AudioCaptureClock.nowNanos()
        let generation = UUID()
        async let feed = replay.feed(controller.input, started: began, sampleClockStart: sampleClockStart,
                                     generation: generation)
        // Exercise the real read-only selector during the first two seconds of
        // replay. No capture or quality worker will claim these authored rows.
        async let pendingReads = PacedDraftReplay.probeBacklog(queue, ids: pendingIDs, started: began)
        var first: [AudioSource: (elapsed: Duration, opening: [String])] = [:]
        let observationDeadline = began.advanced(by: .seconds(4))
        while first.count < replay.tracks.count, ContinuousClock.now < observationDeadline {
            surface.host.layoutSubtreeIfNeeded()
            let fields = visibleDraftFields(on: surface)
            let observedAt = ContinuousClock.now
            guard observedAt < observationDeadline else { break }
            for track in replay.tracks where first[track.source] == nil {
                let label = LiveSourcePresentation.name(track.source)
                guard let field = fields.first(where: {
                    $0.accessibilityLabel() == label && !$0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }) else { continue }
                let opening = field.stringValue.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(2).map(String.init)
                first[track.source] = (began.duration(to: observedAt), opening)
            }
            if first.count < replay.tracks.count { try await Task.sleep(for: .milliseconds(10)) }
        }
        let delivered = try await feed
        let selectorReads = try await pendingReads.filter { $0 >= began && $0 <= delivered.ended }.count
        XCTAssertEqual(selectorReads, 20)
        let traces = await controller.measuredTraces()
        let finishStatus = await model.status
        var wrong = 0, missing = 0, late = 0
        for track in replay.tracks {
            let observation = first[track.source]
            let correctOpening = observation.map { $0.opening == track.opening }
            let isLate = observation.map { $0.elapsed >= .seconds(2) }
            if observation == nil { missing += 1 }
            if correctOpening == false { wrong += 1 }
            if isLate == true { late += 1 }
            let milliseconds = observation.map { String(format: "%.3f", $0.elapsed / .milliseconds(1)) } ?? "missing"
            let trace = traces.first { $0.source == track.source && $0.recordingGeneration == generation }
            let firstControllerMilliseconds = trace?.timing.flatMap { timing -> String? in
                guard timing.partialContinuousNanos >= sampleClockStart else { return nil }
                return String(format: "%.3f", Double(timing.partialContinuousNanos - sampleClockStart) / 1_000_000)
            } ?? "missing"
            if observation != nil {
                XCTAssertNotNil(trace, "A mounted draft must come from this replay")
            }
            print("PACED_DRAFT mode=\(mode) source=\(track.source.rawValue) first_observed_mounted_ms=\(milliseconds) " +
                  "first_controller_ms=\(firstControllerMilliseconds) " +
                  "opening_correct=\(correctOpening.map(String.init) ?? "missing") late=\(isLate.map(String.init) ?? "missing")")
        }
        XCTAssertTrue(traces.allSatisfy { $0.drawContinuousNanos == nil })
        print("PACED_DRAFT_RESULT mode=\(mode) wrong=\(wrong) missing=\(missing) late=\(late) " +
              "decoder=\(finishStatus?.state.rawValue ?? "missing") decoder_requests_metal=\(finishStatus?.requestsMetal == true) " +
              "selector_reads_during_feed=\(selectorReads) max_feed_late_ms=\(String(format: "%.3f", Double(delivered.maxDelay) / 1_000_000))")
        XCTAssertEqual(wrong, 0, "The first mounted text must contain the authored opening pair")
        XCTAssertEqual(missing, 0, "Both sources must mount words within the bounded observation")
        XCTAssertEqual(late, 0, "Both sources must mount their first words in strictly less than two seconds")
        XCTAssertEqual(finishStatus?.state, .decoded)
    }
}

private struct PacedDraftReplay: Sendable {
    struct Track: Sendable {
        let source: AudioSource
        let opening: [String]
        let pcm: Data
    }

    let tracks: [Track]

    init(folder: URL) throws {
        tracks = try [
            (.microphone, ["on", "thursday"], "be77a37682c223cbb00023fc4795e1936a56e46eccdb590cfec401193960687c"),
            (.system, ["please", "move"], "9ecbe1542c305ed65439804e76921a50241596e691e555700fe04bae884f5351")
        ].map { (source: AudioSource, opening, digest) in
            let url = folder.appendingPathComponent("\(source.rawValue).wav")
            try Self.requireDigest(url, digest, limit: 640_000)
            var pcm = try Self.readPCM(url)
            pcm.append(Data(count: 32_000 * 2))
            return Track(source: source, opening: opening, pcm: pcm)
        }
    }

    static func requireDigest(_ url: URL, _ digest: String, limit: Int) throws {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .volumeIsLocalKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true, attributes.volumeIsLocal == true,
              (1...limit).contains(attributes.fileSize ?? 0),
              SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
                  .map({ String(format: "%02x", $0) }).joined() == digest else {
            throw VoiceRecognitionError.invalidInput
        }
    }

    static func requireQualityModelFailure(_ folder: URL) async throws {
        let quality = WhisperCppTranscriptionService(modelPath: folder.appendingPathComponent("absent-quality.bin").path)
        do { try await quality.initialize() }
        catch TranscriptionError.modelLoadFailed { await quality.cleanup(); return }
        catch { await quality.cleanup(); throw error }
        await quality.cleanup()
        XCTFail("The deliberately absent quality model loaded")
        throw VoiceRecognitionError.invalidInput
    }

    static func warm(_ model: LocalWindowedPreviewModel, governor: BackgroundProcessingGovernor,
                     readinessURL: URL?) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = readinessURL ?? root.appendingPathComponent("scripts/audio_worker/readiness.wav")
        try requireDigest(url, "219f45e81868debd31b2d248fa6769facdae1f4b069212724421c18ae41ffbed", limit: 128_000)
        let pcm = try readPCM(url)
        _ = try await model.withTurn(for: .microphone) {
            try await BackgroundProcessingContext.run(governor: governor, kind: .livePreview) {
                let result = try await model.transcribe(pcm, admission: nil)
                let words = Set(result.text.lowercased().split { !$0.isLetter }.map(String.init))
                XCTAssertTrue(words.isSuperset(of: ["blue", "proposal", "draft"]))
            }
            return nil
        }
    }

    static func probeBacklog(_ queue: AudioTranscriptionQueries, ids: [Int64],
                             started: ContinuousClock.Instant) async throws -> [ContinuousClock.Instant] {
        let oldest = try XCTUnwrap(ids.first)
        let newest = try XCTUnwrap(ids.last)
        var reads: [ContinuousClock.Instant] = []
        for poll in 1...20 {
            try await Task.sleep(until: started.advanced(by: .milliseconds(100 * poll)), clock: .continuous)
            let recent = !poll.isMultiple(of: 4)
            let fresh = try await queue.selectPendingAudio(.fresh(excluding: []))
            let candidate = try await queue.selectPendingAudio(.firstPass(preferRecent: recent, excluding: [], preferSpeech: true))
            XCTAssertNil(fresh?.id)
            XCTAssertEqual(candidate?.id, recent ? newest : oldest)
            reads.append(.now)
        }
        return reads
    }

    private static func readPCM(_ url: URL) throws -> Data {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == 16_000,
              (1..<320_000).contains(file.length),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192) else {
            throw VoiceRecognitionError.invalidInput
        }
        var pcm = Data(capacity: Int(file.length) * 2)
        while pcm.count / 2 < file.length {
            let request = min(buffer.frameCapacity, AVAudioFrameCount(file.length - Int64(pcm.count / 2)))
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: request)
            guard buffer.frameLength > 0, buffer.frameLength <= request, let channel = buffer.int16ChannelData?[0] else {
                throw VoiceRecognitionError.invalidInput
            }
            pcm.append(Data(bytes: channel, count: Int(buffer.frameLength) * 2))
        }
        guard pcm.contains(where: { $0 != 0 }) else { throw VoiceRecognitionError.invalidInput }
        return pcm
    }

    func feed(_ input: LiveTranscriptionInput, started: ContinuousClock.Instant, sampleClockStart: UInt64,
              generation: UUID) async throws -> (ended: ContinuousClock.Instant, maxDelay: UInt64) {
        let continuities = tracks.map { _ in UUID() }
        let origin = Date()
        let admission = NativeMutationFence()
        let frames = tracks.map { $0.pcm.count / 2 }.max() ?? 0
        var maxDelay: UInt64 = 0
        for offset in stride(from: 0, to: frames, by: 480) {
            try await Task.sleep(until: started.advanced(by: .nanoseconds(min(offset + 480, frames) * 62_500)), clock: .continuous)
            for (track, continuity) in zip(tracks, continuities) where offset * 2 < track.pcm.count {
                let end = min(offset + 480, track.pcm.count / 2)
                let count = end - offset
                let callback = AudioCaptureClock.nowNanos()
                let due = sampleClockStart + UInt64(end) * 62_500
                if callback > due { maxDelay = max(maxDelay, callback - due) }
                input.offer(.init(timestamp: origin.addingTimeInterval(Double(offset) / 16_000),
                    audioData: track.pcm.subdata(in: (offset * 2)..<(end * 2)),
                    duration: Double(count) / 16_000, source: track.source,
                    sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                        startSample: Int64(offset), sampleCount: Int64(count), sampleRate: 16_000, approximateOrigin: origin),
                    clockAnchor: .init(sampleContinuousNanos: sampleClockStart + UInt64(offset) * 62_500,
                        callbackContinuousNanos: callback, uncertaintyNanos: nil,
                        nativePresentationValue: Int64(offset), nativePresentationTimescale: 16_000,
                        nativeSampleRate: 16_000, nativeFrameCount: count),
                    systemAudioAdmission: track.source == .system ? admission : nil))
            }
        }
        return (.now, maxDelay)
    }
}

@MainActor
private final class DraftPresentationHistory {
    private let release = AsyncStream<Void>.makeStream()
    private var rows: [AudioTranscription]
    private let arrival: AudioTranscription
    var holdNextRefresh = false
    private(set) var waiting = false

    init(before origin: Date) {
        func recording(id: Int64, start: Date, source: AudioSource, text: String) -> AudioTranscription {
            let path = "audio/draft-presentation-\(id).m4a"
            let end = start.addingTimeInterval(10)
            return .init(id: id, sessionID: nil, text: text, startTime: start, endTime: end, source: source,
                confidence: nil, createdAt: end, audioPath: path, batchAudioPath: path, transcriptionPass: 2)
        }
        rows = (1...500).map { index in
            let line = "Every crate contains a numbered survey sample. "
            let words = "Survey archive \(index). " + String(repeating: line, count: 1 + index % 4)
            return recording(id: Int64(index), start: origin.addingTimeInterval(-90 * Double(index)),
                             source: .microphone, text: words)
        }
        arrival = recording(id: 501, start: origin.addingTimeInterval(-45), source: .system,
                            text: "The saved reading has a new survey entry.")
    }

    func page() async -> AudioContextPage {
        if holdNextRefresh {
            holdNextRefresh = false
            waiting = true
            for await _ in release.stream {}
            waiting = false
            rows.removeLast()
            rows.insert(arrival, at: 0)
        }
        return .init(entries: rows, nextCursor: nil)
    }

    func releaseRefresh() { release.continuation.finish() }
}
