import CryptoKit
import Foundation
import Processing
import Shared
import Storage
import XCTest
@testable import App
@testable import Database
@testable import Retrace

/// Public test handoff only. Preserve equality without exporting decoder UUIDs.
struct PublicStreamExcerptLink: Codable {
    let lastInput: Int
    let extendsInput: Int?
}

/// Diagnostic replay of one pinned set of public VCTK sentences as a continuous conversation.
/// Never opens a capture device or publishes results to the recording database.
final class PublicStreamReplayTests: XCTestCase {
    private struct Span: Codable, Equatable {
        let start, end: Int64
        let text: String
    }

    private struct Change: Encodable {
        let seenFrames: Int
        let spans: [Span]
    }

    // Transfers the bounded public fixture output to the independent dashboard
    // replay. No file path or live recording store is opened by that test.
    private struct PresentationInput: Encodable {
        struct Row: Encodable {
            let id: Int64
            let text: String
            let startTime, endTime, createdAt: Date
            let path: String
            let status: String
            let qualityFlags: String?
            let original: LiveAudioSampleIdentity
            let excerpt: Excerpt?
        }

        struct Excerpt: Encodable {
            let samples: Range<Int64>
            let windows: [Range<Int64>]
            let lengths: [Int]
            let grant: Int
            let link: PublicStreamExcerptLink?
        }

        struct Preview: Encodable {
            let span: Span
            let source: LiveAudioSampleIdentity
            let trace: UUID?
            let tap: UInt64?
            let final: Bool
            let grant: Int?
        }

        let spacing: String
        let sequenceSHA256: String
        let pcmSHA256: String
        let maxFeedDelayNanos: UInt64
        let storeID: UUID
        let start, end: Date
        let rows: [Row]
        let preview: [Preview]
    }

    private func exportPresentation(spacing: String, pcmSHA256: String, sequenceSHA256: String,
                                    maxFeedDelayNanos: UInt64,
                                    rows: [AudioTranscription], within interval: DateInterval,
                                    storeID: UUID, lineage: ConversationAudioLineage,
                                    originals: [Int64: LiveAudioSampleIdentity],
                                    snapshot: LiveTranscriptionSnapshot) throws {
        XCTAssertEqual(snapshot.nativeStoreID, storeID)
        XCTAssertTrue(snapshot.enabled)
        let track = try XCTUnwrap(snapshot.sources[.microphone])
        XCTAssertEqual(track.state, .windowedPreview)
        let anchors = lineage.anchors(for: rows, storeID: storeID)
        var grants: [ConversationExcerptGrant] = []
        func grantID(_ grant: ConversationExcerptGrant) -> Int {
            if let existing = grants.firstIndex(of: grant) { return existing }
            grants.append(grant)
            return grants.count - 1
        }
        var inputIDs: [UUID: Int] = [:]
        func inputAlias(_ id: UUID) -> Int {
            if let alias = inputIDs[id] { return alias }
            let alias = inputIDs.count
            inputIDs[id] = alias
            return alias
        }
        let saved = try rows.map { row in
            let original = try XCTUnwrap(originals[row.id])
            XCTAssertEqual(row.source, .microphone)
            XCTAssertEqual(row.transcriptionPass, 1)
            XCTAssertEqual(row.audioVariant, "raw")
            XCTAssertNil(row.batchAudioPath)
            XCTAssertNil(row.sessionID)
            XCTAssertNil(row.confidence)
            XCTAssertNil(row.detectedLanguage)
            var excerpt: PresentationInput.Excerpt?
            if !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let anchor = try XCTUnwrap(anchors[row.id])
                let grant = try XCTUnwrap(anchor.excerptGrant)
                XCTAssertEqual(anchor.identity, original)
                XCTAssertTrue(anchor.requiresExactPreviewRange)
                XCTAssertTrue(anchor.nativeUpdateRanges.isEmpty)
                XCTAssertNil(anchor.savedSentenceEnvelope)
                XCTAssertEqual(anchor.sentencePosition, .unknown)
                let link = anchor.excerptLink.map {
                    PublicStreamExcerptLink(lastInput: inputAlias($0.lastInputID),
                                            extendsInput: $0.extendsInputID.map(inputAlias))
                }
                excerpt = .init(samples: anchor.samples, windows: anchor.recognisedRanges,
                                lengths: anchor.recognisedUTF8Lengths, grant: grantID(grant), link: link)
            }
            return try PresentationInput.Row(id: row.id, text: row.text, startTime: row.startTime, endTime: row.endTime,
                createdAt: row.createdAt, path: XCTUnwrap(row.audioPath), status: row.transcriptStatus,
                qualityFlags: row.qualityFlags, original: original, excerpt: excerpt)
        }
        let preview = track.spans.map { update in
            PresentationInput.Preview(span: .init(start: update.startSample, end: update.endSample, text: update.text),
                source: update.source, trace: update.previewTraceID, tap: update.timing?.tapContinuousNanos,
                final: update.isFinal, grant: update.excerptGrant.map(grantID))
        }
        let payload = PresentationInput(spacing: spacing, sequenceSHA256: sequenceSHA256, pcmSHA256: pcmSHA256,
                                        maxFeedDelayNanos: maxFeedDelayNanos, storeID: storeID,
                                        start: interval.start, end: interval.end, rows: saved, preview: preview)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(payload).base64EncodedString()
        fflush(stdout)
        try FileHandle.standardOutput.write(contentsOf: Data("PACED_PRESENTATION_INPUT \(encoded)\n".utf8))
    }

    private func checked(_ url: URL, bytes: Int? = nil, sha: String) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size == (bytes ?? size), size > 0, size < 100_000_000 else {
            throw VoiceRecognitionError.invalidInput
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha else {
            throw VoiceRecognitionError.invalidInput
        }
        return data
    }

    func testPublicContinuousStream() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["RETRACE_RECORDED_PASS_DIR"],
              let modelPath = env["RETRACE_SUSTAINED_PREVIEW_MODEL"] else {
            throw XCTSkip("Supply the pinned public speech pack and local Tiny model to measure paced speech")
        }
        guard env["RETRACE_TEST_DISABLE_FILE_LOGGING"] == "1",
              env["RETRACE_TEST_NONINTERACTIVE"] == "1" else { throw VoiceRecognitionError.invalidInput }
        // The path is only a location. No caller can supply their own digest,
        // length or clip count to this opt-in public replay.
        let corpus: (count: Int, bytes: Int, digest: String)
        switch env["RETRACE_PACED_CORPUS"] ?? "primary" {
        case "primary":
            corpus = (24, 3_235_934, "eeb03b89b2e9cf708135d98e12d0f0295005ea644403a86670ca74bfca0774eb")
        case "additional":
            corpus = (23, 3_693_962, "75421b9c7b2d7172bd51ceff7d6d3fd483e7fc4d2bf2029f5d742f678eff1176")
        default:
            throw VoiceRecognitionError.invalidInput
        }
        let pack = try checked(URL(fileURLWithPath: path).appendingPathComponent("holdout.bin"),
                               bytes: corpus.bytes, sha: corpus.digest)
        var offset = 0, stream = Data()
        let join = env["RETRACE_PACED_SPACING"] ?? "room"
        guard ["room", "adjacent"].contains(join) else { throw VoiceRecognitionError.invalidInput }
        for index in 0..<corpus.count {
            guard offset + 4 <= pack.count else { throw VoiceRecognitionError.invalidInput }
            let length = pack.withUnsafeBytes {
                Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) * 2
            }
            offset += 4
            guard length > 0, offset + length <= pack.count else { throw VoiceRecognitionError.invalidInput }
            if index == 0 || join == "room" { stream.append(Data(count: 6_400 * 2)) }
            stream.append(pack[offset..<(offset + length)])
            offset += length
        }
        guard offset == pack.count else { throw VoiceRecognitionError.invalidInput }
        stream.append(Data(count: 48_000 * 2))
        let modelURL = URL(fileURLWithPath: modelPath)
        _ = try checked(modelURL, sha: "c26419bb99127753009166b219390016d7db37c5c6c1279e3c2cda201639352b")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "io.retrace.test.\(UUID())"))
        let selection = LivePreviewDecoderSelection.read(from: defaults, configuredPath: modelPath, includedModel: modelURL)
        guard selection.modelURL == modelURL else { throw VoiceRecognitionError.invalidInput }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(databasePath: root.appendingPathComponent("test.db").path)
        try await db.initialize()
        let pointer = await db.getConnection()
        let lineage = ConversationAudioLineage()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer), conversationLineage: lineage)
        let storeID = try await db.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        let output = AudioPrivacyOutput()
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID },
            output: output, check: { try await db.requireAudioPrivacyAccess(to: $0) },
            registerClock: { try await db.registerAudioPrivacyClock($0) })
        let ledger = WindowedRecordingExcerpts(storeID: storeID)
        let unavailable = WhisperCppTranscriptionService(modelPath: root.appendingPathComponent("absent.bin").path)
        let model = LocalWindowedPreviewModel(selection: { selection })
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        await governor.updateEnvironment(.init(idleSeconds: 0))
        // History can always commit. Force the quality path to remain unavailable during this preview test.
        let background = BackgroundProcessingGovernor(observeSystem: false)
        await background.updateEnvironment(.init(idleSeconds: 0))
        let manager = AudioProcessingManager(transcriptionService: unavailable,
            transcriptionQueries: queries, audioWriter: AudioSegmentWriter(storageRoot: root), governor: background)
        let registered = await manager.setPersistedBatchRegistration { receipt in
            let manifest = try await media.register(receipt)
            if !receipt.sourceMappingIncomplete { lineage.register(manifest, rawID: receipt.rawBatchID) }
            return manifest
        }
        let connected = await manager.setWindowedExcerptProvider(late: { ledger.awaitWindow(for: $0, originalPCM: $1) }) {
            ledger.take(for: $0, originalPCM: $1)
        }
        XCTAssertTrue(registered && connected)
        do { try await model.acquire() }
        catch {
            await governor.close(); await background.close()
            try await markers.close(); try await db.close()
            throw error
        }
        let mic = LocalWindowedPreviewRecognizer(model: model, governor: governor, source: .microphone)
        let controller = LiveTranscriptionController(savedWindows: ledger, changed: {},
            makeSystemRecognizer: { throw VoiceRecognitionError.missingAssets },
            makeMicrophoneWindowedRecognizer: { mic }, nativeSpeechAssetsInstalled: { false },
            makeRecognizer: { throw VoiceRecognitionError.missingAssets })
        await controller.setEnabled(true)
        await controller.setRecording(true)
        let channel = AsyncStream<CapturedAudio>.makeStream(bufferingPolicy: .bufferingOldest(128))
        let run = Task { await manager.startProcessing(audioStream: channel.stream) }
        do {
            let (start, sequenceSHA256, maxFeedDelayNanos, finalSnapshot) =
                try await replay(stream, through: controller, to: channel.continuation)
            channel.continuation.finish()
            await run.value
            let rows = try await queries.getTranscriptions(from: start.addingTimeInterval(-1),
                to: Date().addingTimeInterval(60), includeActivityRows: true)
            let pending = try await queries.getUntranscribedBatchCount()
            print("PACED_ROWS \(rows.count) PENDING \(pending)")
            XCTAssertGreaterThan(pending, 0)
            XCTAssertEqual(pending, rows.count)
            var indexed = 0
            var originals = 0
            var covered = 0
            var originalSamples: [Int64: LiveAudioSampleIdentity] = [:]
            for row in rows.sorted(by: { $0.startTime < $1.startTime }) {
                let path = try XCTUnwrap(row.audioPath)
                let registered = try await markers.audioManifest(relativePath: path)
                let manifest = try XCTUnwrap(registered)
                let identity = try XCTUnwrap(manifest.sourceRanges.first).source
                originalSamples[row.id] = identity
                let offset = Int(identity.startSample)
                XCTAssertLessThanOrEqual(offset, covered)
                let bytes = try await media.verifiedBytes(for: manifest)
                let samples = try ExactAudioDecoder.decodeRecording(bytes, expectedFrames: manifest.frameCount)
                covered = max(covered, offset + samples.count / 2)
                if AudioRecoveryPath.isRecording(path) {
                    XCTAssertEqual(samples, stream.subdata(in: (offset*2)..<(offset*2 + samples.count)))
                    originals += 1
                }
                guard !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                XCTAssertTrue(AudioPreparationMetadata.isWindowedExcerpt(row.qualityFlags))
                let ranges = try XCTUnwrap(queries.excerptWindows(rowID: row.id, manifest: manifest, saved: row.text))
                let first = try XCTUnwrap(ranges.first), last = try XCTUnwrap(ranges.last)
                let saved = Span(start: identity.startSample + first.lowerBound,
                                 end: identity.startSample + last.upperBound, text: row.text)
                print("PACED_SAVED " + (try JSONEncoder().encode(saved)).base64EncodedString())
                let word = try XCTUnwrap(row.text.split { !$0.isLetter }.max { $0.count < $1.count })
                let hits = try await queries.searchTranscriptions(query: String(word))
                if hits.contains(where: { $0.id == row.id }) { indexed += 1 } else { XCTFail("Draft missing from search") }
            }
            XCTAssertGreaterThan(indexed, 0)
            XCTAssertEqual(covered, stream.count / 2)
            print("PACED_PROOF indexed=\(indexed) verified=\(rows.count) recovery=\(originals) covered=\(covered)")
            if env["RETRACE_PACED_EXPORT_PRESENTATION"] == "1" {
                let interval = DateInterval(start: start.addingTimeInterval(-1),
                    end: start.addingTimeInterval(Double(covered) / 16_000 + 1))
                let page = try await queries.getContextPage(from: interval.start, to: interval.end)
                XCTAssertFalse(page.scanIncomplete)
                XCTAssertNil(page.nextCursor)
                XCTAssertEqual(Set(page.entries.map(\.id)), Set(rows.map(\.id)))
                try exportPresentation(spacing: join, pcmSHA256: corpus.digest,
                    sequenceSHA256: sequenceSHA256, maxFeedDelayNanos: maxFeedDelayNanos,
                    rows: page.entries, within: interval, storeID: storeID, lineage: lineage,
                    originals: originalSamples, snapshot: finalSnapshot)
            }
            fflush(stdout)
            if let folder = env["RETRACE_PACED_REVIEW_MODELS"] {
                let models = URL(fileURLWithPath: folder, isDirectory: true)
                let small = models.appendingPathComponent("ggml-small.bin")
                let turbo = models.appendingPathComponent("ggml-large-v3-turbo.bin")
                try verifyPublicSpeechModel(small, stage: 1)
                try verifyPublicSpeechModel(turbo, stage: 2)
                let interval = DateInterval(start: start.addingTimeInterval(-1),
                    end: start.addingTimeInterval(Double(covered) / 16_000 + 1))
                let review = await PublicReviewReading(interval: interval, store: storeID, sequence: sequenceSHA256,
                    queries: queries, lineage: lineage, originals: rows, markers: markers, media: media,
                    output: output, smallModel: small)
                do {
                    try await review.observe("draft")
                    try await PublicRecordingReviewRun.run(root: root, db: db, queries: queries, lineage: lineage,
                        markers: markers, media: media, output: output, start: interval.start, end: interval.end,
                        small: small, turbo: turbo) { stage in
                            try await review.observe(stage)
                        }
                } catch {
                    await review.close()
                    throw error
                }
                await review.close()
            }
        } catch {
            channel.continuation.finish()
            await manager.stopProcessing()
            await run.value
            await controller.close()
            await model.release()
            await governor.close()
            await background.close()
            try await markers.close(); try await db.close()
            throw error
        }
        await controller.close()
        await model.release()
        await governor.close()
        await background.close()
        try await markers.close(); try await db.close()
    }

    private func replay(_ stream: Data, through controller: LiveTranscriptionController,
                        to channel: AsyncStream<CapturedAudio>.Continuation) async throws -> (Date, String, UInt64, LiveTranscriptionSnapshot) {
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while await controller.snapshot().sources[.microphone]?.state != .windowedPreview {
            if ContinuousClock.now >= limit { throw VoiceRecognitionError.unavailable }
            try await Task.sleep(for: .milliseconds(10))
        }
        var changes: [Change] = []
        var finalSnapshot: LiveTranscriptionSnapshot?
        var maxFeedDelayNanos: UInt64 = 0
        let generation = UUID(), continuity = UUID(), origin = Date()
        let length = stream.count / 2
        let clock = ContinuousClock.now
        let start = AudioCaptureClock.nowNanos()
        for offset in stride(from: 0, to: length + 480, by: 480) {
            let end = min(offset + 480, length), count = end - offset
            if count > 0 {
                try await Task.sleep(until: clock.advanced(by: .nanoseconds(end * 62_500)), clock: .continuous)
                let data = stream.subdata(in: (2 * offset)..<(2 * end))
                let callback = AudioCaptureClock.nowNanos()
                let due = start + UInt64(end) * 62_500
                if callback > due { maxFeedDelayNanos = max(maxFeedDelayNanos, callback - due) }
                let packet = CapturedAudio(timestamp: origin.addingTimeInterval(Double(offset) / 16_000),
                    audioData: data, duration: Double(count) / 16_000, source: .microphone,
                    sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                        startSample: Int64(offset), sampleCount: Int64(count), sampleRate: 16_000, approximateOrigin: origin),
                    clockAnchor: .init(sampleContinuousNanos: start + UInt64(offset) * 62_500,
                        callbackContinuousNanos: callback, uncertaintyNanos: nil,
                        nativePresentationValue: Int64(offset), nativePresentationTimescale: 16_000,
                        nativeSampleRate: 16_000, nativeFrameCount: count))
                controller.input.offer(packet)
                guard case .enqueued = channel.yield(packet) else { throw VoiceRecognitionError.discontinuity }
            } else {
                try await Task.sleep(for: .milliseconds(500))
            }
            let snapshot = await controller.snapshot()
            finalSnapshot = snapshot
            guard let lane = snapshot.sources[.microphone], lane.state == .windowedPreview else {
                throw VoiceRecognitionError.unavailable
            }
            let spans = lane.spans.map { Span(start: $0.startSample, end: $0.endSample, text: $0.text) }
            if changes.last?.spans != spans {
                changes.append(.init(seenFrames: Int((AudioCaptureClock.nowNanos() - start) / 62_500), spans: spans))
            }
        }
        let measurements = await controller.measuredWindowedPreview(source: .microphone)
        let metrics = try XCTUnwrap(measurements)
        print("PACED_METRICS " + String(decoding: try JSONEncoder().encode(metrics), as: UTF8.self))
        print("PACED_DELAY_NS \(maxFeedDelayNanos)")
        let encoded = try changes.map { "PACED_PUBLIC " + (try JSONEncoder().encode($0)).base64EncodedString() + "\n" }
        let snapshots = encoded.joined()
        let digest = SHA256.hash(data: Data(snapshots.utf8)).map { String(format: "%02x", $0) }.joined()
        fflush(stdout)
        try FileHandle.standardOutput.write(contentsOf: Data(("\n" + snapshots + "PACED_SEQUENCE \(encoded.count) \(digest)\n").utf8))
        XCTAssertFalse(changes.last?.spans.isEmpty ?? true)
        return (origin, digest, maxFeedDelayNanos, try XCTUnwrap(finalSnapshot))
    }
}
