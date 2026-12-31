import AVFAudio
import CryptoKit
import Foundation
import Processing
import Shared
import SQLCipher
import XCTest
@testable import App
@testable import Database

final class SustainedLivePreviewTests: XCTestCase {
    func testProductionStartupWithAuthoredPCM() async throws {
        try await AuthoredPreviewReplay().verifyStartup()
    }

    func testWarmedOnDeviceFallbackKeepsSentenceInteriorsAndEndingsOnBothTracks() async throws {
        try await AuthoredPreviewReplay().run(primed: true)
    }
}

/// Run in a fresh test process. A warm-up in the same suite would mask the
/// cost of loading the decoder or discovering that the accelerator is unavailable.
final class ColdLivePreviewTests: XCTestCase {
    func testColdOnDeviceFallbackKeepsSentenceInteriorsAndEndingsOnBothTracks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["RETRACE_COLD_PREVIEW"] == "1", env["RETRACE_SUSTAINED_PREVIEW_FIXTURES"] != nil else {
            throw XCTSkip("Run --cold-preview separately with the pinned two-track WAV fixtures")
        }
        try await AuthoredPreviewReplay().run(primed: false)
    }
}

final class AuthoredPreviewInputTests: XCTestCase {
    func testReplaySelectsNewestMissedAndOldestSpeechWithoutModels() async throws {
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(":memory:", &opened,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        defer { if let opened { XCTAssertEqual(sqlite3_close_v2(opened), SQLITE_OK) } }
        XCTAssertEqual(result, SQLITE_OK)
        let db = try XCTUnwrap(opened)
        try await MigrationRunner(db: db).runMigrations()
        let queue = AudioTranscriptionQueries(db: db)
        let rows = try await AuthoredPreviewReplay.seedPendingQueue(queue)
        let changes = sqlite3_total_changes(db)
        for poll in 1...20 {
            let (selection, expected) = AuthoredPreviewReplay.backlogProbe(
                poll: poll, oldestID: try XCTUnwrap(rows.first), newestID: try XCTUnwrap(rows.last))
            let fresh = try await queue.selectPendingAudio(.fresh(excluding: []))
            let actual = try await queue.selectPendingAudio(selection)
            XCTAssertNil(fresh)
            XCTAssertEqual(actual?.id, poll.isMultiple(of: 4) ? rows.first : rows.last)
            XCTAssertEqual(actual?.id, expected)
        }
        XCTAssertEqual(sqlite3_total_changes(db), changes)
    }

    func testWaitsForEachPublishedAudioRangeWithoutWaitingForCorrectWords() async throws {
        let targets: [AudioSource: Int64] = [.microphone: 96_000, .system: 76_800]
        let origin = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 480, sampleRate: 16_000, approximateOrigin: Date())
        func lane(_ source: AudioSource, _ end: Int64, _ text: String) -> LiveTranscriptionSourceSnapshot {
            .init(source: source, state: .windowedPreview, spans: [
                .init(source: origin, startSample: 0, endSample: end, text: text, tokens: [], isFinal: false)
            ])
        }
        var draft = LiveTranscriptionSnapshot()
        draft.sources[.microphone] = lane(.microphone, 76_800, "s")
        draft.sources[.system] = lane(.system, 96_000, "begins")
        var reads = 0
        let final = try await AuthoredPreviewReplay.settle(draft, targets: targets,
            until: .now.advanced(by: .seconds(1))) {
            reads += 1
            // Even an incorrect ending terminates the wait once it covers
            // the final speech sample. The independent word check must see it.
            var update = draft
            update.sources[.microphone] = lane(.microphone, 96_000, reads == 1 ? "state" : "station")
            return update
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(final.sources[.microphone]?.spans.first?.text, "state")
        let timedOut = try await AuthoredPreviewReplay.settle(draft, targets: targets, until: .now) {
            XCTFail("No further reads after the deadline")
            return final
        }
        XCTAssertEqual(timedOut, draft)
        XCTAssertFalse(AuthoredPreviewReplay.covers(timedOut, targets: targets))
        XCTAssertFalse(AuthoredPreviewReplay.covers(.init(), targets: targets))
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(75))
        let late = try await AuthoredPreviewReplay.settle(draft, targets: targets, until: deadline) {
            try? await Task.sleep(until: deadline, clock: .continuous)
            return final
        }
        XCTAssertEqual(late, draft, "A read that returns after the deadline cannot qualify")
    }

    func testDeliveryTargetIsTheEntireInputEvenForAQuietEndAcrossABlockBoundary() throws {
        for frames in [19_199, 19_200, 19_201, 78_047, 86_274] {
            var pcm = [Int16](repeating: 0, count: frames + 32_000)
            XCTAssertThrowsError(try AuthoredPreviewReplay.originalFrameCount(pcm))
            for i in (frames - 480)..<frames { pcm[i] = 2_000 }
            XCTAssertEqual(try AuthoredPreviewReplay.originalFrameCount(pcm), Int64(frames))
            // The target does not change when only a faint final sample
            // follows a loud word. Only the harness's own padding is excluded.
            for i in (frames - 160)..<frames { pcm[i] = 0 }
            pcm[frames - 1] = 1
            XCTAssertEqual(try AuthoredPreviewReplay.originalFrameCount(pcm), Int64(frames))
            pcm[frames] = 1
            XCTAssertThrowsError(try AuthoredPreviewReplay.originalFrameCount(pcm))
        }
    }

    func testTailRequiresAnActualPublishedSpanAcrossTheFinalSample() {
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 480, sampleRate: 16_000, approximateOrigin: Date())
        let targets: [AudioSource: Int64] = [.system: 78_047]
        func covers(_ start: Int64, _ end: Int64) -> Bool {
            var snapshot = LiveTranscriptionSnapshot()
            snapshot.sources[.system] = .init(source: .system, state: .windowedPreview, spans: [
                .init(source: source, startSample: start, endSample: end, text: "begins", tokens: [], isFinal: false)
            ])
            return AuthoredPreviewReplay.covers(snapshot, targets: targets)
        }
        XCTAssertFalse(covers(0, 78_046))
        XCTAssertFalse(covers(78_047, 96_000), "Later padding cannot stand in for the final recorded sample")
        XCTAssertTrue(covers(76_800, 78_047))
        XCTAssertTrue(covers(76_800, 79_920))
    }

    func testWholeReadinessWavePrecedesTheTailSilence() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/audio_worker/readiness.wav")
        // This fixture is a 44-byte PCM WAV header and 48,000 little-endian mono samples.
        let file = try Data(contentsOf: url)
        XCTAssertEqual(file.count, 44 + 48_000 * 2)
        let speech = try AuthoredPreviewReplay().readSpeech(url)
        XCTAssertEqual(speech.count, 48_000 + 32_000)
        XCTAssertEqual(try AuthoredPreviewReplay.originalFrameCount(speech), 48_000)
        let audio = speech.prefix(48_000).withUnsafeBytes { Data($0) }
        XCTAssertEqual(audio, file.dropFirst(44))
        XCTAssertTrue(speech.suffix(32_000).allSatisfy { $0 == 0 })
    }
}

private final class AuthoredPreviewReplay {
    private static let blockFrames = 19_200
    private static let addedSilence = 32_000

    // All frames in the source WAV count, even a faint trailing consonant.
    // A recogniser can split a block inside the two seconds we append. A
    // silent remainder there needs no new words in the conversation.
    static func originalFrameCount(_ samples: [Int16]) throws -> Int64 {
        let original = samples.dropLast(addedSilence)
        guard original.contains(where: { $0 != 0 }),
              samples.suffix(addedSilence).allSatisfy({ $0 == 0 }) else {
            throw VoiceRecognitionError.invalidInput
        }
        return Int64(original.count)
    }

    static func publishedThrough(_ snapshot: LiveTranscriptionSnapshot, source: AudioSource, target: Int64) -> Int64 {
        guard let lane = snapshot.sources[source], lane.source == source else { return 0 }
        return lane.spans.lazy.filter {
            $0.startSample < target && $0.startSample < $0.endSample && !$0.text.isEmpty
        }.map(\.endSample).max() ?? 0
    }

    static func covers(_ snapshot: LiveTranscriptionSnapshot, targets: [AudioSource: Int64]) -> Bool {
        !targets.isEmpty && targets.allSatisfy { source, end in
            end > 0 && publishedThrough(snapshot, source: source, target: end) >= end
        }
    }

    static func settle(_ initial: LiveTranscriptionSnapshot, targets: [AudioSource: Int64],
                       until deadline: ContinuousClock.Instant,
                       read: () async -> LiveTranscriptionSnapshot) async throws -> LiveTranscriptionSnapshot {
        var snapshot = initial
        while !covers(snapshot, targets: targets), ContinuousClock.now < deadline {
            let nextRead = ContinuousClock.now.advanced(by: .milliseconds(10))
            try await Task.sleep(until: min(deadline, nextRead), clock: .continuous)
            guard ContinuousClock.now < deadline else { break }
            let candidate = await read()
            guard ContinuousClock.now < deadline else { break }
            snapshot = candidate
        }
        return snapshot
    }

    /// Uses only authored, file-rendered Australian speech. The model is supplied
    /// explicitly so ordinary tests never read recordings, request an asset or open a device.
    private func pinnedModel() throws -> LocalWindowedPreviewModel {
        guard let modelPath = ProcessInfo.processInfo.environment["RETRACE_SUSTAINED_PREVIEW_MODEL"] else {
            throw XCTSkip("Supply the pinned local tiny model for the paced two-track sentence replay")
        }
        let modelURL = URL(fileURLWithPath: modelPath)
        let digest = SHA256.hash(data: try Data(contentsOf: modelURL, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
        guard digest == "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b" else {
            throw VoiceRecognitionError.invalidInput
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "io.retrace.test.\(UUID())"))
        let selected = LivePreviewDecoderSelection.read(from: defaults, configuredPath: modelPath, includedModel: modelURL)
        guard selected.modelURL == modelURL, selected.requestsMetal else { throw VoiceRecognitionError.invalidInput }
        return LocalWindowedPreviewModel(selection: { selected })
    }

    /// Exercise the normal selected decoder, startup checks and governed CPU
    /// retry with speech independent of permission to use macOS speech synthesis.
    private func warm(_ model: LocalWindowedPreviewModel, governor: BackgroundProcessingGovernor) async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/audio_worker/readiness.wav")
        let samples = try readSamples(url)
        guard samples.count == 48_000 else { throw VoiceRecognitionError.invalidInput }
        let pcm = samples.withUnsafeBytes { Data($0) }
        let started = ContinuousClock.now
        _ = try await model.withTurn(for: .microphone) {
            try await BackgroundProcessingContext.run(governor: governor, kind: .livePreview) {
                let result = try await model.transcribe(pcm, admission: nil)
                let words = Set(result.text.lowercased().split { !$0.isLetter }.map(String.init))
                let hits = words.intersection(["blue", "proposal", "draft"]).count
                let status = await model.status
                print("PREVIEW_STARTUP requests_metal=\(status?.requestsMetal == true) required_words=\(hits)/3 elapsed=\(started.duration(to: .now))")
                XCTAssertEqual(status?.state, .decoded)
                XCTAssertEqual(hits, 3)
            }
            return nil
        }
    }

    func verifyStartup() async throws {
        let model = try pinnedModel()
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        try await model.acquire()
        do { try await warm(model, governor: governor) }
        catch { await model.release(); await governor.close(); throw error }
        await model.release()
        await governor.close()
    }

    func run(primed: Bool) async throws {
        let model = try pinnedModel()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-sustained-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let references: [AudioSource: String] = [
            .microphone: "On Thursday the courier counted twelve green folders before returning to the railway station.",
            .system: "Please move the copper lantern to the northern balcony before the evening concert begins."
        ]
        var tracks = [AudioSource: [Int16]]()
        let fixtures = ProcessInfo.processInfo.environment["RETRACE_SUSTAINED_PREVIEW_FIXTURES"]
        let binary = try XCTUnwrap(Bundle(for: Self.self).executableURL)
        let binaryDigest = SHA256.hash(data: try Data(contentsOf: binary, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
        for (source, text) in references {
            let name = "\(source.rawValue).wav"
            if let fixtures {
                let url = URL(fileURLWithPath: fixtures, isDirectory: true).appendingPathComponent(name)
                let expected = source == .microphone
                    ? "be77a37682c223cbb00023fc4795e1936a56e46eccdb590cfec401193960687c"
                    : "9ecbe1542c305ed65439804e76921a50241596e691e555700fe04bae884f5351"
                let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
                guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                      (1...640_000).contains(properties.fileSize ?? 0),
                      SHA256.hash(data: try Data(contentsOf: url)).map({ String(format: "%02x", $0) }).joined() == expected else {
                    throw VoiceRecognitionError.invalidInput
                }
                tracks[source] = try readSpeech(url)
            } else {
                tracks[source] = try render(text, to: folder.appendingPathComponent(name))
            }
        }
        // Use the real schema without opening a database owner that can inspect
        // an installed library. The connection outlives the joined selector.
        var opened: OpaquePointer?
        let result = sqlite3_open_v2(":memory:", &opened,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        defer {
            if let opened { XCTAssertEqual(sqlite3_close_v2(opened), SQLITE_OK) }
        }
        guard result == SQLITE_OK else { throw VoiceRecognitionError.invalidInput }
        let db = try XCTUnwrap(opened)
        try await MigrationRunner(db: db).runMigrations()
        let queue = AudioTranscriptionQueries(db: db)
        let seededIDs = try await Self.seedPendingQueue(queue)
        let initial = try await queue.getPendingAudioSummary()
        XCTAssertEqual(initial.pendingCountLowerBound, 500)
        XCTAssertFalse(initial.hasMorePending)
        XCTAssertEqual(initial.pendingBySource, [.microphone: 250, .system: 250])
        let changesBeforeReplay = sqlite3_total_changes(db)
        try await Self.requireQualityModelFailure(in: folder)

        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        do { try await model.acquire() }
        catch { await governor.close(); throw error }
        if primed {
            do { try await warm(model, governor: governor) }
            catch { await model.release(); await governor.close(); throw error }
        } else {
            let status = await model.status
            XCTAssertEqual(status?.state, .selected)
            print("PREVIEW_COLD unprimed=true")
        }
        let microphone = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .microphone,
                                                       windowFrames: Self.blockFrames)
        let mac = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .system,
                                                windowFrames: Self.blockFrames)
        let controller = LiveTranscriptionController(changed: {}, makeSystemRecognizer: { throw VoiceRecognitionError.missingAssets },
            makeWindowedRecognizer: { mac }, makeMicrophoneWindowedRecognizer: { microphone },
            nativeSpeechAssetsInstalled: { false }, makeRecognizer: { throw VoiceRecognitionError.missingAssets })
        await controller.setSystemAudioEnabled(true)
        await controller.setEnabled(true)
        await controller.setRecording(true)
        do {
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            while !(await controller.snapshot().sources.values.allSatisfy { $0.state == .windowedPreview }) {
                if ContinuousClock.now >= limit { throw VoiceRecognitionError.unavailable }
                try await Task.sleep(for: .milliseconds(10))
            }
            let generation = UUID(), micContinuity = UUID(), macContinuity = UUID(), origin = Date()
            let output = NativeMutationFence()
            let targets = try tracks.mapValues(Self.originalFrameCount)
            let clock = ContinuousClock.now
            let authoredStart = AudioCaptureClock.nowNanos()
            let length = try XCTUnwrap(tracks.values.map(\.count).max())
            let oldestID = try XCTUnwrap(seededIDs.first)
            let newestID = try XCTUnwrap(seededIDs.last)
            let feedStart = AsyncStream<ContinuousClock.Instant>.makeStream(bufferingPolicy: .bufferingOldest(1))
            defer { feedStart.continuation.finish() }
            async let selectorReads = Self.exercisePendingSelector(queue, governor: governor,
                oldestID: oldestID, newestID: newestID, startSignal: feedStart.stream)
            var feedBegan: ContinuousClock.Instant?
            var firstWords = [AudioSource: Duration]()
            var openings = [AudioSource: [String]]()
            var latestFeedDelay = [AudioSource: UInt64]()
            var atEnd = LiveTranscriptionSnapshot()
            for offset in stride(from: 0, to: length, by: 480) {
                try await Task.sleep(until: clock.advanced(by: .nanoseconds(min(offset + 480, length) * 62_500)), clock: .continuous)
                for (source, samples) in tracks where offset < samples.count {
                    let end = min(offset + 480, samples.count), count = end - offset
                    let data = samples[offset..<end].withUnsafeBytes { Data($0) }
                    let callback = AudioCaptureClock.nowNanos()
                    let due = authoredStart + UInt64(end) * 62_500
                    if callback > due {
                        latestFeedDelay[source] = max(latestFeedDelay[source] ?? 0, callback - due)
                    }
                    controller.input.offer(.init(timestamp: origin.addingTimeInterval(Double(offset) / 16_000),
                        audioData: data, duration: Double(count) / 16_000, source: source,
                        sampleIdentity: .init(recordingGeneration: generation, continuityID: source == .microphone ? micContinuity : macContinuity,
                            startSample: Int64(offset), sampleCount: Int64(count), sampleRate: 16_000, approximateOrigin: origin),
                        clockAnchor: .init(sampleContinuousNanos: authoredStart + UInt64(offset) * 62_500,
                            callbackContinuousNanos: callback, uncertaintyNanos: nil,
                            nativePresentationValue: Int64(offset), nativePresentationTimescale: 16_000,
                            nativeSampleRate: 16_000, nativeFrameCount: count),
                        systemAudioAdmission: source == .system ? output : nil))
                }
                if feedBegan == nil {
                    let began = ContinuousClock.now
                    feedBegan = began
                    feedStart.continuation.yield(began)
                    feedStart.continuation.finish()
                }
                atEnd = await controller.snapshot()
                for (source, lane) in atEnd.sources where firstWords[source] == nil && !lane.spans.isEmpty {
                    firstWords[source] = clock.duration(to: .now)
                    // Record the very first delivery, including malformed starts.
                    // A fast hallucination followed by a correction is a miss.
                    openings[source] = lane.spans.map(\.text).joined(separator: " ").lowercased()
                        .split { !$0.isLetter && !$0.isNumber }.prefix(2).map(String.init)
                }
            }
            let feedEnded = ContinuousClock.now
            // offer() is asynchronous. Draining an in-flight final window
            // must never extend the first-word clock or alter the feed deadline.
            // The last feed observation is fixed. Every later read belongs to the drain.
            let snapshot = try await Self.settle(atEnd, targets: targets,
                until: feedEnded.advanced(by: .milliseconds(500))) { await controller.snapshot() }
            let drainMS = feedEnded.duration(to: .now) / .milliseconds(1)
            XCTAssertLessThanOrEqual(drainMS, 500, "Snapshot completed outside the drain window")
            XCTAssertTrue(Self.covers(snapshot, targets: targets), "Missing the end of the original input after a bounded drain")
            let traces = await controller.measuredTraces()
            let awaitedStatus = await model.status
            let decoder = try XCTUnwrap(awaitedStatus)
            XCTAssertEqual(decoder.state, .decoded)
            print("PREVIEW_INPUT binary=\(binaryDigest) fixtures=\(fixtures == nil ? "rendered" : "pinned") model=tiny_c26419bb requests_metal=\(decoder.requestsMetal)")
            for (source, reference) in references {
                let statistics = await (source == .microphone ? microphone : mac).metrics
                let target = try XCTUnwrap(targets[source])
                let before = Self.publishedThrough(atEnd, source: source, target: target)
                let after = Self.publishedThrough(snapshot, source: source, target: target)
                print("TAIL_DELIVERY source=\(source.rawValue) target=\(target) at_feed_end=\(before) measured=\(after) drain_ms=\(Int(drainMS))")
                print("PREVIEW_SERVICE source=\(source.rawValue) starts=\(statistics.inferenceStarted) completed=\(statistics.inferenceCompleted) results=\(statistics.submittedResults) displaced=\(statistics.supersededPendingWindows) deferred=\(statistics.admissionDeferred) max_inference_ms=\(Int(statistics.maximumInferenceMilliseconds ?? 0))")
                let trace = try XCTUnwrap(traces.first { $0.source == source })
                let timing = try XCTUnwrap(trace.timing)
                let append = try XCTUnwrap(timing.appendContinuousNanos)
                XCTAssertNil(trace.drawContinuousNanos, "A headless test cannot claim visible UI timing")
                XCTAssertEqual(timing.tapContinuousNanos, authoredStart)
                XCTAssertGreaterThanOrEqual(append, authoredStart)
                XCTAssertGreaterThanOrEqual(timing.partialContinuousNanos, append)
                print("AUTHORED_TIMING source=\(source.rawValue) append_ms=\((append &- authoredStart) / 1_000_000) inference_ms=\((timing.partialContinuousNanos &- append) / 1_000_000) max_feed_late_ms=\((latestFeedDelay[source] ?? 0) / 1_000_000)")
                let spans = try XCTUnwrap(snapshot.sources[source]?.spans)
                let words = spans.map(\.text).joined(separator: " ").lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
                let expected = reference.lowercased().split { !$0.isLetter }.map(String.init)
                let canonical = words.map { $0 == "12" ? "twelve" : $0 }
                let last = try XCTUnwrap(expected.last)
                let terminal = spans.filter { $0.startSample < target && $0.endSample >= target }
                XCTAssertEqual(terminal.count, 1, "The last sample must belong to a single passage")
                if let passage = terminal.first {
                    XCTAssertEqual(passage.source.recordingGeneration, generation)
                    XCTAssertEqual(passage.source.continuityID, source == .microphone ? micContinuity : macContinuity)
                    XCTAssertEqual(passage.text.lowercased().split { !$0.isLetter }.last.map(String.init), last)
                }
                XCTAssertEqual(canonical.filter { $0 == last }.count, 1, "The authored ending occurs once")
                let recall = Self.inOrderMatches(canonical, expected) / Double(expected.count)
                let opening = openings[source] == Array(expected.prefix(2))
                print("PREVIEW_REPLAY source=\(source.rawValue) expected=\(expected.count) recall=\(recall) ending=\(canonical.last == expected.last) opening=\(opening) first_controller=\(String(describing: firstWords[source]))")
                XCTAssertTrue(opening, "\(source.rawValue) first preview must contain the actual opening pair")
                XCTAssertTrue(canonical.starts(with: expected.prefix(2)),
                              "\(source.rawValue) later previews must retain the opening pair")
                XCTAssertGreaterThanOrEqual(recall, 0.75, "\(source.rawValue) sentence word recall: \(recall)")
                XCTAssertEqual(canonical.last, expected.last, "The end of the authored sentence must survive")
                XCTAssertLessThan(try XCTUnwrap(firstWords[source]), .seconds(2), "Onset to Live controller, including leading fixture silence")
            }

            let reads = try await selectorReads
            let began = try XCTUnwrap(feedBegan)
            let duringFeed = reads.selections.filter { $0 >= began && $0 <= feedEnded }.count
            let governed = reads.governed.filter { $0 >= began && $0 <= feedEnded }.count
            XCTAssertEqual(duringFeed, 20)
            XCTAssertEqual(governed, 1)
            let remaining = try await queue.getPendingAudioSummary()
            let remainingIDs = try await queue.getUntranscribedBatches(limit: 501).map(\.id)
            XCTAssertEqual(remainingIDs, seededIDs)
            XCTAssertEqual(remaining.pendingCountLowerBound, 500)
            XCTAssertFalse(remaining.hasMorePending)
            XCTAssertEqual(remaining.pendingBySource, initial.pendingBySource)
            XCTAssertEqual(remaining.repairCountLowerBound, 0)
            let changes = sqlite3_total_changes(db) - changesBeforeReplay
            XCTAssertEqual(changes, 0)
            // Metadata and a read-only selector exercise scheduling without
            // invoking the saved-audio claim, AAC decode or quality inference.
            print("PREVIEW_BACKLOG metadata_only=true quality_model=modelLoadFailed pending_before=\(initial.pendingCountLowerBound) pending_after=\(remaining.pendingCountLowerBound) selector_during_feed=\(duringFeed) governed_during_feed=\(governed) sqlite_changes=\(changes)")
        } catch {
            await controller.close()
            await model.release()
            await governor.close()
            throw error
        }
        await controller.close()
        await model.release()
        await governor.close()
    }

    static func seedPendingQueue(_ queue: AudioTranscriptionQueries) async throws -> [Int64] {
        let start = Date().addingTimeInterval(-172_800)
        var ids: [Int64] = []
        for i in 0..<500 {
            let time = start.addingTimeInterval(Double(i) * 15)
            ids.append(try await queue.insertRawBatch(startTime: time, endTime: time.addingTimeInterval(15),
                source: i.isMultiple(of: 2) ? .microphone : .system,
                audioPath: "audio/batch_authored_backlog_\(i).m4a", audioSize: 1))
        }
        return ids
    }

    private static func requireQualityModelFailure(in folder: URL) async throws {
        let missing = folder.appendingPathComponent("absent-quality-model.bin")
        let quality = WhisperCppTranscriptionService(modelPath: missing.path)
        do {
            try await quality.initialize()
        } catch TranscriptionError.modelLoadFailed {
            await quality.cleanup()
            return
        } catch {
            await quality.cleanup()
            throw error
        }
        await quality.cleanup()
        XCTFail("The deliberately absent quality model unexpectedly loaded")
        throw VoiceRecognitionError.invalidInput
    }

    private struct SelectorReads: Sendable {
        var selections: [ContinuousClock.Instant] = []
        var governed: [ContinuousClock.Instant] = []
    }

    // All 500 candidates are over a day old. Probe both the
    // newest missed speech and the oldest speech during the feed.
    static func backlogProbe(poll: Int, oldestID: Int64, newestID: Int64)
        -> (AudioTranscriptionQueries.PendingAudioSelection, Int64) {
        let recent = !poll.isMultiple(of: 4)
        return (.firstPass(preferRecent: recent, excluding: [], preferSpeech: true),
                recent ? newestID : oldestID)
    }

    private static func exercisePendingSelector(_ queue: AudioTranscriptionQueries,
                                                governor: BackgroundProcessingGovernor,
                                                oldestID: Int64, newestID: Int64,
                                                startSignal: AsyncStream<ContinuousClock.Instant>) async throws -> SelectorReads {
        var iterator = startSignal.makeAsyncIterator()
        guard let start = await iterator.next() else { throw CancellationError() }
        var reads = SelectorReads()
        for poll in 1...20 {
            let (selection, expected) = backlogProbe(poll: poll, oldestID: oldestID, newestID: newestID)
            try await Task.sleep(until: start.advanced(by: .milliseconds(100 * poll)), clock: .continuous)
            let fresh = try await queue.selectPendingAudio(.fresh(excluding: []))
            let candidate = try await queue.selectPendingAudio(selection)
            guard fresh == nil, candidate?.id == expected else {
                XCTFail("Poll \(poll) expected no fresh audio and backlog ID \(expected), got \(String(describing: fresh?.id)) and \(String(describing: candidate?.id))")
                throw VoiceRecognitionError.invalidInput
            }
            reads.selections.append(.now)

            // The production worker inspects the queue before admission, then
            // reselects and validates the row under a first-pass permit.
            guard reads.governed.isEmpty, let permit = try await governor.tryAcquire(.overdueTranscription) else { continue }
            let exact: Bool
            do {
                exact = try await BackgroundProcessingContext.$permit.withValue(permit) {
                    let admission: AudioTranscriptionQueries.PendingAudioSelection = expected == oldestID
                        ? .reservedFirstPass(id: oldestID, excluding: []) : selection
                    let admitted = try await queue.selectPendingAudio(admission)
                    guard let admitted, admitted.id == expected else { return false }
                    return try await queue.automaticPendingRawBatchMatches(admitted, isRepair: false)
                }
            } catch {
                await governor.release(permit)
                if error is CancellationError, !Task.isCancelled { continue }
                throw error
            }
            await governor.release(permit)
            guard exact else {
                XCTFail("The governed selector did not revalidate backlog ID \(expected) on poll \(poll)")
                throw VoiceRecognitionError.invalidInput
            }
            reads.governed.append(.now)
        }
        return reads
    }

    private func render(_ text: String, to url: URL) throws -> [Int16] {
        let synth = Process()
        synth.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        synth.arguments = ["-v", "Karen", "-r", "152", "--file-format=WAVE", "--data-format=LEI16@16000", "-o", url.path, text]
        try synth.run()
        synth.waitUntilExit()
        guard synth.terminationStatus == 0 else { throw VoiceRecognitionError.unavailable }
        return try readSpeech(url)
    }

    fileprivate func readSpeech(_ url: URL) throws -> [Int16] {
        try readSamples(url) + Array(repeating: 0, count: Self.addedSilence)
    }

    private func readSamples(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let length = file.length
        guard file.processingFormat.channelCount == 1, file.processingFormat.sampleRate == 16_000,
              length > 0, length < 320_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192) else {
            throw VoiceRecognitionError.invalidInput
        }
        // AVAudioFile can return a partial buffer before EOF, even for a PCM WAV.
        var samples: [Int16] = []
        samples.reserveCapacity(Int(length))
        while samples.count < Int(length) {
            let request = min(buffer.frameCapacity, AVAudioFrameCount(Int(length) - samples.count))
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: request)
            guard buffer.frameLength > 0, buffer.frameLength <= request,
                  let channel = buffer.int16ChannelData?[0] else {
                throw VoiceRecognitionError.invalidInput
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        guard samples.contains(where: { $0 != 0 }) else {
            XCTFail("macOS rendered digital silence. The sustained preview test did not run.")
            throw VoiceRecognitionError.invalidInput
        }
        return samples
    }

    private static func inOrderMatches(_ words: [String], _ reference: [String]) -> Double {
        var prior = [Int](repeating: 0, count: reference.count + 1)
        for word in words {
            var row = prior
            for (i, wanted) in reference.enumerated() {
                row[i + 1] = word == wanted ? prior[i] + 1 : max(prior[i + 1], row[i])
            }
            prior = row
        }
        return Double(prior[reference.count])
    }
}
