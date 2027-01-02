import CryptoKit
@testable import Database
import Foundation
import os
import Processing
import Shared
import Storage
import XCTest
@testable import App

final class WindowedRecordingExcerptTests: XCTestCase {
    func testBothFallbackTracksReachGrantedSearchAndFullRawQualityWith500Waiting() async throws {
        try await exerciseBothTracksWith500Waiting(forceRecoveryPCM: false)
    }

    #if DEBUG
    func testBothTracksRecoverFromAACRefusalAndReachGrantedSearchAndFullRawQualityWith500Waiting() async throws {
        try await exerciseBothTracksWith500Waiting(forceRecoveryPCM: true)
    }
    #endif

    private func exerciseBothTracksWith500Waiting(forceRecoveryPCM: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-excerpt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let services = ServiceContainer(databasePath: root.appendingPathComponent("test.db").path, storageConfig: .init(storageRootPath: root.path))
        let db = await services.database
        try await db.initialize()
        let adapter = DataAdapter(retraceConnection: try await db.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: db)
        try await adapter.initialize()
        await services.installTranscriptCommandTestAdapter(adapter)
        let coordinator = AppCoordinator(services: services)
        let queriesValue = await coordinator.getAudioTranscriptionQueries()
        let queries = try XCTUnwrap(queriesValue)
        let origin = Date().addingTimeInterval(-4)
        for i in 0..<500 {
            let time = origin.addingTimeInterval(-100_000 + Double(i))
            _ = try await queries.insertRawBatch(startTime: time, endTime: time.addingTimeInterval(1),
                source: i.isMultiple(of: 2) ? .microphone : .system, audioPath: "audio/batch_backlog_\(i).m4a", audioSize: 1)
        }
        let backlog = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(backlog, 500)
        let missing = WhisperCppTranscriptionService(modelPath: root.appendingPathComponent("absent-quality-model.bin").path)
        do { try await missing.initialize(); XCTFail("The absent test quality model loaded") }
        catch TranscriptionError.modelLoadFailed { }
        let storeID = try await db.activityStoreID()
        let registeredAudio = ExcerptRegisteredAudio(root: root, storeID: storeID, database: db)
        let ledger = WindowedRecordingExcerpts(storeID: storeID)
        let previewGovernor = ExcerptGovernor(open: true)
        let mac = LocalWindowedPreviewRecognizer(service: ExcerptModel("Burgundy recording"), governor: previewGovernor,
            source: .system, windowFrames: 8_000)
        let mic = LocalWindowedPreviewRecognizer(service: ExcerptModel("Marigold recording"), governor: previewGovernor,
            source: .microphone, windowFrames: 8_000)
        let preview = LiveTranscriptionController(savedWindows: ledger, changed: {},
            makeSystemRecognizer: { ExcerptRefused() }, makeWindowedRecognizer: { mac },
            makeMicrophoneWindowedRecognizer: { mic }, makeRecognizer: { ExcerptRefused() })
        await preview.setSystemAudioEnabled(true)
        await preview.setEnabled(true)
        await preview.setRecording(true)
        try await wait { (await preview.snapshot()).sources.values.allSatisfy { $0.state == .windowedPreview } }
        let governor = ExcerptGovernor(open: false)
        let writer = AudioSegmentWriter(storageRoot: root)
        #if DEBUG
        if forceRecoveryPCM { await writer.simulateUnsupportedAACForTesting() }
        #endif
        let manager = AudioProcessingManager(transcriptionService: missing, transcriptionQueries: queries,
            audioWriter: writer, governor: governor, config: .init(maxBufferDuration: 2))
        await manager.setWindowedQualityReader(registeredAudio.qualityReader(queries))
        let registeredMedia = await manager.setPersistedBatchRegistration { try await registeredAudio.media.register($0) }
        XCTAssertTrue(registeredMedia)
        let registered = await manager.setWindowedExcerptProvider { proof, original in ledger.take(for: proof, originalPCM: original) }
        XCTAssertTrue(registered)
        let stream = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { await manager.startProcessing(audioStream: stream.stream) }
        let token = UUID().uuidString
        let commands = RetraceTranscriptCommands(coordinator: coordinator)
        let dispatcher = try RetraceCommandDispatcher(directory: root, grants: [
            .init(clientID: "authorised-test", tokenSHA256: RetraceCommandDispatcher.tokenDigest(token), capabilities: [.evidenceRead])
        ], handlers: [.init(operation: .transcript) { try await commands.read($0) }])
        let tracks: [AudioSource] = [.microphone, .system]
        let output = NativeMutationFence()
        let common = (UUID(), UUID()) // The track must still distinguish identical clocks.
        var hits: [AudioSearchHit] = []
        var originals: [(pcm: Data, isRecovery: Bool)] = []
        do {
            for source in tracks {
                let first = packet(source, start: 0, origin: origin, ids: common, output: output)
                preview.input.offer(first)
                stream.continuation.yield(first)
                try await wait { (await preview.snapshot()).sources[source]?.spans.count == 1 }
                for i in 1..<4 {
                    stream.continuation.yield(self.packet(source, start: Int64(i * 8_000), origin: origin, ids: common, output: output))
                }
                let term = source == .microphone ? "marigold" : "burgundy"
                let query = SearchQuery(text: term, filters: .init(startDate: origin.addingTimeInterval(-1), endDate: origin.addingTimeInterval(3)), limit: 4)
                try await wait { try await coordinator.searchAudio(query: query).hits.count == 1 }
                let matches = try await coordinator.searchAudio(query: query)
                let hit = try XCTUnwrap(matches.hits.first)
                XCTAssertEqual(hit.record.transcriptStatus, "pending")
                XCTAssertEqual(hit.record.qualityFlags, AudioPreparationMetadata.windowedExcerpt)
                XCTAssertEqual(hit.transcriptRevision?.provisional, true)
                let exact = try await coordinator.resolveAudioSearchHit(hit)
                XCTAssertEqual(exact.source, source)
                XCTAssertEqual(exact.startTime.timeIntervalSince(origin), 0, accuracy: 0.002)
                XCTAssertEqual(exact.endTime.timeIntervalSince(origin), 2, accuracy: 0.002)
                let path = try XCTUnwrap(exact.audioPath)
                let pcm = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(path)).data
                XCTAssertEqual(pcm.count, 64_000, "The selected recording contains two seconds, including the unrecognised tail")
                let isRecovery = AudioRecoveryPath.isRecording(path)
                if forceRecoveryPCM { XCTAssertTrue(isRecovery, source.rawValue) }
                if isRecovery {
                    var expected = Data()
                    for _ in 0..<4 { expected.append(first.audioData) }
                    XCTAssertEqual(pcm, expected, "The fallback saves every original sample")
                }
                originals.append((pcm, isRecovery))
                hits.append(hit)
                let arguments = RetraceJSON.object(["query": .string(term), "source": .string(source.rawValue),
                    "from": .number(origin.addingTimeInterval(-1).timeIntervalSince1970 * 1_000),
                    "to": .number(origin.addingTimeInterval(3).timeIntervalSince1970 * 1_000)])
                let response = await dispatcher.execute(.init(requestID: UUID(), operation: .transcript, arguments: arguments), bearerToken: token)
                XCTAssertEqual(response.status, .succeeded)
                let encoded = try RetraceWire.encoder().encode(XCTUnwrap(response.data))
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                let rows = try XCTUnwrap(body["entries"] as? [[String: Any]])
                XCTAssertEqual(rows.count, 1)
                XCTAssertEqual(rows.first?["text"] as? String, hit.displayText)
                XCTAssertEqual(rows.first?["preparation"] as? String, "Draft excerpt · full transcript pending")
                XCTAssertEqual(rows.first?["provisional"] as? Bool, true)
                XCTAssertEqual(rows.first?["speakerStatus"] as? String, "unassigned")
                let companion = try await queries.getContextBatchEntries(batchAudioPath: path)
                XCTAssertTrue(companion.isEmpty)
            }
            let pending = try await queries.getUntranscribedBatchCount()
            XCTAssertEqual(pending, 502)
            let quality = ExcerptModel("Marigold recording confirms the final delivery tomorrow.",
                                       next: "Burgundy recording confirms the final delivery tomorrow.")
            await manager.updateTranscriptionService(quality)
            await governor.grant(2)
            try await wait { try await queries.searchTranscriptions(query: "delivery").count == 2 }
            let inputs = await quality.inputs
            XCTAssertEqual(inputs.count, 2)
            for (expected, isRecovery) in originals {
                // Independent AVAudioConverter reads can dither Int16 rounding.
                let matching = inputs.filter { actual in
                    if isRecovery { return actual == expected }
                    guard actual.count == expected.count else { return false }
                    return expected.withUnsafeBytes { a in actual.withUnsafeBytes { b in
                        zip(a.bindMemory(to: Int16.self), b.bindMemory(to: Int16.self))
                            .allSatisfy { abs(Int($0) - Int($1)) <= 3 }
                    } }
                }
                XCTAssertEqual(matching.count, 1, "One full raw inference matches every decoded frame of this track")
            }
            for hit in hits {
                do { _ = try await coordinator.resolveAudioSearchHit(hit); XCTFail("A replaced draft should expire") }
                catch AudioSearchError.changed {}
            }
            let remaining = try await queries.getUntranscribedBatchCount()
            XCTAssertEqual(remaining, 500)
        } catch {
            stream.continuation.finish(); await run.value
            await preview.close(); await dispatcher.close(); try await registeredAudio.markers.close(); await adapter.shutdown(); try await db.close()
            throw error
        }
        stream.continuation.finish(); await run.value
        await preview.close(); await dispatcher.close(); try await registeredAudio.markers.close(); await adapter.shutdown(); try await db.close()
    }

    func testAACClosingFlushAfterStoppingLiveCanCheckTheSavedExcerpt() async throws {
        try await verifyClosingFlushAfterStoppingLive(forceRecoveryPCM: false)
    }

    #if DEBUG
    func testRecoveryPCMClosingFlushAfterStoppingLiveCanCheckTheSavedExcerpt() async throws {
        try await verifyClosingFlushAfterStoppingLive(forceRecoveryPCM: true)
    }
    #endif

    private func verifyClosingFlushAfterStoppingLive(forceRecoveryPCM: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-closing-flush-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: root.appendingPathComponent("fixture.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let lineage = ConversationAudioLineage()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection), conversationLineage: lineage)
        let storeID = try await database.activityStoreID()
        let registered = ExcerptRegisteredAudio(root: root, storeID: storeID, database: database)
        addTeardownBlock { try await registered.markers.close() }
        let agreement = registered.privacy.readingAgreement
        let fence = try registered.privacy.permit()
        let reviewAuthority = NativeMutationFence()

        let opening = "We expect a big crowd."
        let ending = "2.5 million people have died."
        let saved = opening + " " + ending
        let short = "crowd. Two and a half million people have died."
        let small = ClosingExcerptSmall(fullText: "We expect a big " + short, shortText: short)
        let previewModel = ExcerptModel(opening, recognize: { pcm in
            let hasEndingTone = pcm.withUnsafeBytes {
                $0.bindMemory(to: Int16.self).contains(where: { $0 > 5_000 })
            }
            return hasEndingTone ? ending : opening
        })
        let local = LocalWindowedPreviewRecognizer(service: previewModel, governor: ExcerptGovernor(open: true),
            source: .microphone, windowFrames: 8_000)
        let ledger = WindowedRecordingExcerpts(storeID: storeID)
        let live = LiveTranscriptionController(savedWindows: ledger, sourceIdleTimeout: .seconds(30), changed: {},
            makeMicrophoneWindowedRecognizer: { local }, makeRecognizer: { ExcerptRefused() })
        addTeardownBlock { await live.close() }
        let writer = AudioSegmentWriter(storageRoot: root)
        #if DEBUG
        if forceRecoveryPCM { await writer.simulateUnsupportedAACForTesting() }
        #endif
        let governor = ExcerptGovernor(open: false)
        let manager = AudioProcessingManager(transcriptionService: small, transcriptionQueries: queries,
            audioWriter: writer, governor: governor, config: .init(maxBufferDuration: 15))
        await manager.setWindowedQualityReader(registered.qualityReader(queries))
        await manager.setStandaloneExcerptReviewAccess { _ in (.ready, reviewAuthority) }
        let registeredMedia = await manager.setPersistedBatchRegistration { receipt in
            let manifest = try await registered.media.register(receipt)
            lineage.register(manifest, rawID: receipt.rawBatchID)
            return manifest
        }
        XCTAssertTrue(registeredMedia)
        let submitted = OSAllocatedUnfairLock<WindowedRecordingExcerpt?>(initialState: nil)
        let registeredExcerpt = await manager.setWindowedExcerptProvider(when: { ledger.isEnabled }) { proof, pcm in
            let excerpt = ledger.take(for: proof, originalPCM: pcm)
            if let excerpt { submitted.withLock { $0 = excerpt } }
            return excerpt
        }
        XCTAssertTrue(registeredExcerpt)
        await live.setEnabled(true)
        await live.setRecording(true)
        try await wait { (await live.snapshot()).state == .windowedPreview }

        let origin = Date().addingTimeInterval(-20)
        let generation = UUID(), continuity = UUID()
        let pcm = (0..<240_000).map { sample -> Int16 in
            if sample < 8_000 { return Int16(3_500 * sin(Double(sample) * 0.12)) }
            if (176_000..<200_000).contains(sample) { return Int16(6_000 * sin(Double(sample) * 0.19)) }
            // Leave quiet samples inside the shared ending for AAC's transform boundary.
            return 0
        }.withUnsafeBytes { Data($0) }
        func packet(start: Int64, bytes: Data) -> CapturedAudio {
            let count = Int64(bytes.count / 2)
            return CapturedAudio(timestamp: origin.addingTimeInterval(Double(start) / 16_000),
                audioData: bytes, duration: Double(count) / 16_000, source: .microphone,
                sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: start, sampleCount: count, sampleRate: 16_000, approximateOrigin: origin))
        }
        let stream = AsyncStream<CapturedAudio>.makeStream()
        let capture = Task { await manager.startProcessing(audioStream: stream.stream) }
        addTeardownBlock { stream.continuation.finish(); await capture.value }
        for offset in stride(from: 0, to: 240_000, by: 8_000) {
            let audio = packet(start: Int64(offset), bytes: Data(pcm[(offset * 2)..<((offset + 8_000) * 2)]))
            live.input.offer(audio)
            if offset == 0 {
                try await wait { (await live.snapshot()).spans.contains { $0.text == opening } }
            } else if offset == 192_000 {
                // Join the returned Live window before letting the 15-second save select it.
                try await wait { (await live.snapshot()).spans.contains { $0.text == ending && $0.endSample == 200_000 } }
            }
            stream.continuation.yield(audio)
        }
        try await wait { try await queries.getFreshPendingBatch()?.windowedExcerpt?.text == saved }
        let publication = try XCTUnwrap(submitted.withLock { $0 })
        let earlierID = publication.recording.rawBatchID
        XCTAssertEqual(publication.sourceWindows.count, 2)
        try publication.withPublicationAdmission {}
        try await wait { await governor.requestedKind == .freshTranscription }
        await governor.grant(1)
        try await wait { await governor.releasedKinds.count == 1 }
        let retained = try await queries.getContextEntry(id: earlierID)
        let earlier = try XCTUnwrap(retained)
        XCTAssertEqual(earlier.text, saved)
        XCTAssertEqual(earlier.transcriptStatus, "needs_review")
        XCTAssertEqual(earlier.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
        let firstReads = await small.inputs
        XCTAssertEqual(firstReads.map(\.count), [480_000])

        stream.continuation.yield(packet(start: 240_000, bytes: Data(count: 32_000)))
        await ServiceContainer.pauseAudioRecognition(live: live, markers: nil)
        let stopped = await live.snapshot()
        XCTAssertTrue(stopped.spans.isEmpty)
        XCTAssertThrowsError(try publication.withPublicationAdmission {})
        stream.continuation.finish()
        await capture.value

        let pending = try await queries.getFreshPendingBatch()
        let closing = try XCTUnwrap(pending)
        XCTAssertNotEqual(closing.id, earlierID)
        XCTAssertNil(closing.windowedExcerpt)
        let beforePath = try XCTUnwrap(earlier.audioPath)
        let beforeManifest = try await registered.markers.audioManifest(relativePath: beforePath, recordMetrics: false)
        let afterManifest = try await registered.markers.audioManifest(relativePath: closing.audioPath, recordMetrics: false)
        let earlierMedia = try XCTUnwrap(beforeManifest)
        let closingMedia = try XCTUnwrap(afterManifest)
        XCTAssertEqual(earlierMedia.frameCount, 240_000)
        XCTAssertEqual(closingMedia.frameCount, 96_000)
        XCTAssertEqual(closingMedia.sourceRanges.first?.source.startSample, 160_000)
        if forceRecoveryPCM {
            XCTAssertTrue(AudioRecoveryPath.isRecording(earlierMedia.relativePath))
            XCTAssertTrue(AudioRecoveryPath.isRecording(closingMedia.relativePath))
        } else {
            XCTAssertTrue(earlierMedia.relativePath.hasSuffix(".m4a"))
            XCTAssertTrue(closingMedia.relativePath.hasSuffix(".m4a"))
        }

        // Stopping ingestion joins the automatic worker. Reopen its queue without starting Live again.
        let idle = AsyncStream<CapturedAudio>.makeStream()
        let worker = Task { await manager.startProcessing(audioStream: idle.stream) }
        addTeardownBlock { idle.continuation.finish(); await worker.value }
        try await wait { await governor.requestedKind == .freshTranscription }
        await governor.grant(1)
        try await wait { await governor.releasedKinds.count == 2 }
        idle.continuation.finish()
        await worker.value
        let sentences = try await queries.getContextBatchEntries(batchAudioPath: closing.audioPath)
        XCTAssertEqual(sentences.count, 1)
        let later = try XCTUnwrap(sentences.first)
        XCTAssertNotEqual(later.id, closing.id)
        XCTAssertEqual(later.text, short)
        XCTAssertEqual(later.transcriptStatus, "transcribed")
        let inputs = await small.inputs
        let beforeBytes = try await registered.media.verifiedBytes(for: earlierMedia, recordMetrics: false)
        let afterBytes = try await registered.media.verifiedBytes(for: closingMedia, recordMetrics: false)
        let decodedBefore = try ExactAudioDecoder.decodeRecording(beforeBytes, expectedFrames: 240_000)
        let decodedAfter = try ExactAudioDecoder.decodeRecording(afterBytes, expectedFrames: 96_000)
        XCTAssertEqual(inputs, [decodedBefore, decodedAfter])

        let rows = [earlier, later]
        let anchors = lineage.anchors(for: rows, storeID: storeID)
        XCTAssertEqual(anchors[earlier.id]?.recognisedRanges, publication.sourceWindows)
        XCTAssertEqual(anchors[later.id]?.sentencePosition, .only)
        let verifier = ConversationOverlapVerifier()
        func checkedPage() async -> [Int64: ConversationAudioAnchor] {
            await verifier.checkingSavedEndings(rows: rows, anchors: anchors, agreement: agreement, fence: fence,
                evidence: { candidate in
                    guard let first = try await queries.getContextEntry(id: candidate.earlierRowID),
                          let second = try await queries.getContextEntry(id: candidate.laterRowID),
                          let firstPath = ConversationOverlapVerifier.recordingPath(first, candidate: candidate, earlier: true),
                          let secondPath = ConversationOverlapVerifier.recordingPath(second, candidate: candidate, earlier: false),
                          let a = try await registered.markers.audioManifest(relativePath: firstPath, recordMetrics: false),
                          let b = try await registered.markers.audioManifest(relativePath: secondPath, recordMetrics: false),
                          ConversationOverlapVerifier.matches(a, path: firstPath, file: candidate.earlierFile, candidate: candidate),
                          ConversationOverlapVerifier.matches(b, path: secondPath, file: candidate.laterFile, candidate: candidate)
                    else { return nil }
                    return .init(earlier: first, later: second, earlierMedia: a, laterMedia: b)
                }, bytes: { try await registered.media.verifiedBytes(for: $0, recordMetrics: false) })
        }
        let verified = await checkedPage()
        let check = try XCTUnwrap(verified[later.id]?.checkedEnding)
        let candidate = try XCTUnwrap(check.candidate)
        XCTAssertEqual(candidate.earlierRowID, earlier.id)
        XCTAssertEqual(candidate.laterRowID, later.id)
        XCTAssertEqual(candidate.verificationWindow, 160_000..<240_000)
        await live.setEnabled(false)
        XCTAssertNil(check.candidate)
        let optedOut = await checkedPage()
        XCTAssertNil(optedOut[later.id]?.checkedEnding)
    }

    func testWholeWindowsIncludeEveryVerifiedRunAcrossPausesAndKeepExactRanges() throws {
        let store = UUID(), lane = NativeMutationFence(), now = Date()
        let ledger = WindowedRecordingExcerpts(storeID: store)
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 100, sampleRate: 16_000, approximateOrigin: now)
        let pcm = Data(repeating: 12, count: 200)
        func receive(_ a: Int64, _ b: Int64, _ text: String, audio: UInt8 = 12) {
            ledger.receive(.init(source: identity, startSample: a, endSample: b, text: text, tokens: [], isFinal: false),
                pcm: Data(repeating: audio, count: Int(b - a) * 2), source: .microphone, lane: lane, output: nil)
        }
        func proof(_ start: Int64 = 0, _ count: Int64 = 100, source: AudioSource = .microphone) throws -> NativeFirstPassBatch {
            try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/batch_fixture.m4a",
                encodedSHA256: String(repeating: "a", count: 64), frameCount: count, source: source,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: .init(recordingGeneration: identity.recordingGeneration,
                    continuityID: identity.continuityID, startSample: start, sampleCount: count, sampleRate: 16_000,
                    approximateOrigin: now), batchStartSample: 0)], mappingIncomplete: false))
        }
        receive(0, 8, "cut left"); receive(10, 30, "outdated"); receive(10, 30, "Current")
        receive(30, 50, "revision"); receive(50, 65, "masked", audio: 22)
        receive(70, 85, "disjoint"); receive(85, 98, "cut right")
        XCTAssertNil(ledger.take(for: try proof(source: .system), originalPCM: pcm))
        XCTAssertNil(ledger.take(for: try proof(), originalPCM: pcm, now: now.addingTimeInterval(61)))
        let result = try XCTUnwrap(ledger.take(for: try proof(5, 85), originalPCM: Data(pcm[10..<180])))
        XCTAssertEqual(result.text, "Current revision disjoint")
        XCTAssertEqual(result.sourceWindows, [10..<30, 30..<50, 70..<85])
        XCTAssertEqual(result.sourceUTF8Lengths, [7, 8, 8])
        XCTAssertEqual(result.storeID, store)
        receive(22, 40, "Late replacement")
        let overlapping = try XCTUnwrap(ledger.take(for: try proof(), originalPCM: pcm))
        XCTAssertEqual(overlapping.text, "cut right")
        XCTAssertEqual(overlapping.sourceWindows, [85..<98])
        XCTAssertNil(ledger.take(for: try proof(), originalPCM: pcm))
        lane.invalidate()
        XCTAssertThrowsError(try result.withPublicationAdmission {})
    }

    func testOverlappingOriginalsRetainAReadyPrefixAndItsLaterCrossingRevision() throws {
        let origin = Date(), lane = NativeMutationFence()
        let ledger = WindowedRecordingExcerpts(storeID: UUID())
        let generation = UUID(), continuity = UUID()
        func identity(_ start: Int64, _ count: Int64) -> LiveAudioSampleIdentity {
            .init(recordingGeneration: generation, continuityID: continuity, startSample: start,
                  sampleCount: count, sampleRate: 16_000, approximateOrigin: origin)
        }
        func recording(_ id: Int64, starting start: Int64) throws -> NativeFirstPassBatch {
            try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: "audio/batch_\(id).m4a",
                encodedSHA256: String(repeating: "a", count: 64), frameCount: 160, source: .microphone,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: identity(start, 160), batchStartSample: 0)],
                mappingIncomplete: false))
        }
        let stream = identity(0, 240)
        func send(through end: Int64) throws -> WindowedRecordingExcerpts.Completion {
            try XCTUnwrap(ledger.submit(identity: stream, samples: 100..<end,
                pcm: Data(repeating: 7, count: Int(end - 100) * 2), source: .microphone, lane: lane, output: nil))
        }
        func words(through end: Int64, _ text: String) -> VoiceRecognitionUpdate {
            .init(source: stream, startSample: 100, endSample: end, text: text, tokens: [], isFinal: false)
        }
        let pcm = Data(repeating: 7, count: 320)
        let first = try recording(1, starting: 0), next = try recording(2, starting: 80)
        try send(through: 145)(words(through: 145, "first words"))
        let finish = try send(through: 185)
        XCTAssertNil(ledger.awaitWindow(for: first, originalPCM: pcm))
        XCTAssertEqual(ledger.take(for: first, originalPCM: pcm)?.sourceWindows, [100..<145])
        finish(words(through: 185, "first words and the ending"))
        XCTAssertEqual(ledger.take(for: next, originalPCM: pcm)?.text, "first words and the ending")
        XCTAssertNil(ledger.take(for: next, originalPCM: pcm))
    }

    func testAlreadyDecodingEndingJoinsItsOwnDraftWhileOtherSpeechIsAvailableImmediately() async throws {
        let provisional = "We went to the office for the meeting here."
        let completed = "We went to the office for the meeting, it was reported."
        for (draft, result, expected) in [
            ("The sea was", "The sea was calm.", "The sea was calm."),
            ("The sea was", "refused", "The sea was"),
            ("The sea was", "stalls", "The sea was"),
            (provisional, completed, completed),
            ("Do not send it.", "Do send it today.", "Do not send it."),
            ("The total is -5.", "The total is 5 dollars.", "The total is -5."),
            ("We went to the office for the meeting Monday.", completed, "We went to the office for the meeting Monday."),
            ("We have agreed to meet the director Anna.", "We have agreed to meet the director Alice at noon.",
             "We have agreed to meet the director Anna."),
            (provisional, "We went to the office for the meeting yesterday at noon.", provisional),
            (provisional, "We went to the office for the meeting, it was reported reported reported.", provisional)
        ] {
            let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
                startSample: 0, sampleCount: 240_000, sampleRate: 16_000, approximateOrigin: Date())
            let recording = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 1, relativePath: "audio/batch_1.m4a",
                encodedSHA256: String(repeating: "b", count: 64), frameCount: 240_000, source: .microphone,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: source, batchStartSample: 0)], mappingIncomplete: false))
            let ledger = WindowedRecordingExcerpts(storeID: UUID())
            let lane = NativeMutationFence()
            func register(_ samples: Range<Int64>) throws -> (String?) -> Void {
                let receipt = try XCTUnwrap(ledger.submit(identity: source, samples: samples,
                    pcm: Data(repeating: 7, count: 2 * samples.count), source: .microphone, lane: lane, output: nil))
                return { text in
                    receipt(text.map { .init(source: source, startSample: samples.lowerBound,
                        endSample: samples.upperBound, text: $0, tokens: [], isFinal: false) })
                }
            }
            try register(0..<64_000)("First sentence.")
            try register(159_000..<225_000)(draft)
            let finish = try register(159_000..<238_000)
            let arrival = try XCTUnwrap(ledger.awaitWindow(for: recording,
                originalPCM: Data(repeating: 7, count: 480_000)))
            let start = ContinuousClock.now
            await arrival.withResults { stream in
                var it = stream.makeAsyncIterator()
                let first = await it.next()
                XCTAssertEqual(first?.text, "First sentence.")
                guard first?.text == "First sentence." else { return }
                if result != "stalls" { finish(result == "refused" ? nil : result) }
                let next = await it.next()
                XCTAssertEqual(next?.text, "First sentence. " + expected)
                XCTAssertEqual(next?.sourceWindows.last?.upperBound, expected == draft ? 225_000 : 238_000)
                XCTAssertLessThan(start.duration(to: .now), .seconds(1))
            }
        }
    }

    func testExactConstituentsHandleUnicodeAndRejectUnprovenBoundaries() throws {
        let source = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 100, sampleRate: 16_000, approximateOrigin: Date())
        let parts = ["café", "two  words", "🦘"]
        let anchor = try XCTUnwrap(ConversationAudioAnchor(storeID: UUID(), source: .microphone, identity: source,
            samples: 0..<90, recognisedRanges: [0..<20, 25..<38, 70..<90], requiresExactPreviewRange: true,
            recognisedUTF8Lengths: parts.map { $0.utf8.count }))
        let stored = parts.joined(separator: " ")
        for index in parts.indices { XCTAssertEqual(anchor.recognisedText(at: index, in: stored), parts[index]) }
        XCTAssertNil(anchor.recognisedText(at: 0, in: "café two  words-🦘"))
        XCTAssertNil(anchor.recognisedText(at: 2, in: "café two words 🦘"))
        XCTAssertNil(anchor.recognisedText(at: 3, in: stored))
    }

    func testPendingWindowsExtendOneSearchableDraftWithoutOverwritingAnEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(databasePath: ":memory:")
        try await db.initialize()
        let connection = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let store = try await db.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store })
        let ledger = WindowedRecordingExcerpts(storeID: store), lane = NativeMutationFence()
        let manager = AudioProcessingManager(transcriptionService: MockTranscriptionService(),
            transcriptionQueries: queries, audioWriter: AudioSegmentWriter(storageRoot: root),
            governor: ExcerptGovernor(open: false), config: .init(maxBufferDuration: 0.5))
        _ = await manager.setPersistedBatchRegistration { try await media.register($0) }
        _ = await manager.setWindowedExcerptProvider(late: { ledger.awaitWindow(for: $0, originalPCM: $1) }) {
            ledger.take(for: $0, originalPCM: $1)
        }
        let packet = packet(.microphone, start: 0, origin: Date(), ids: (UUID(), UUID()), output: .init())
        let identity = try XCTUnwrap(packet.sampleIdentity)
        func prepare(_ range: Range<Int64>, _ words: String) throws -> () -> Void {
            let pcm = packet.audioData.subdata(in: (Int(range.lowerBound) * 2)..<(Int(range.upperBound) * 2))
            let finish = try XCTUnwrap(ledger.submit(identity: identity, samples: range, pcm: pcm,
                                                     source: .microphone, lane: lane, output: nil))
            return { finish(.init(source: identity, startSample: range.lowerBound, endSample: range.upperBound,
                                  text: words, tokens: [], isFinal: false)) }
        }
        try prepare(0..<1_000, "Send")()
        let reversal = try prepare(0..<1_500, "Don't send")
        let longer = try prepare(0..<2_500, "Send it.")
        let afterPause = try prepare(3_500..<5_000, "The courier is waiting across the street by the front gate.")
        let afterEdit = try prepare(6_000..<7_500, "Later words.")
        let input = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { await manager.startProcessing(audioStream: input.stream) }
        do {
            input.continuation.yield(packet)
            try await wait { try await queries.searchTranscriptions(query: "Send").count == 1 }
            let matches = try await queries.searchTranscriptions(query: "Send")
            let row = try XCTUnwrap(matches.first)
            XCTAssertEqual(row.text, "Send")
            reversal()
            // Wait across several reader ticks after the rejected producer update.
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(10))
                let retained = try await queries.getContextEntry(id: row.id)
                XCTAssertEqual(retained?.text, "Send")
            }
            longer()
            try await wait { try await queries.getContextEntry(id: row.id)?.text == "Send it." }
            afterPause()
            try await wait { try await queries.searchTranscriptions(query: "courier").map(\.id) == [row.id] }
            let revised = try await queries.getContextEntry(id: row.id)
            XCTAssertEqual(revised?.text, "Send it. The courier is waiting across the street by the front gate.")
            XCTAssertEqual(revised?.transcriptStatus, "pending")
            try await queries.updateTranscriptionText(id: row.id, text: "My correction.")
            afterEdit()
            input.continuation.finish(); await run.value
            let edited = try await queries.getContextEntry(id: row.id)
            XCTAssertEqual(edited?.text, "My correction.")
            XCTAssertEqual(edited?.audioPath, row.audioPath)
        } catch {
            input.continuation.finish(); await manager.stopProcessing(); await run.value
            try await markers.close(); try await db.close()
            throw error
        }
        try await markers.close(); try await db.close()
    }

    func testLiveSettingFencesOutstandingWindowsWithoutRestartingNativeOrLocalRecognition() async throws {
        let suite = "retrace-window-preference-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        XCTAssertTrue(ServiceContainer.windowedSavedExcerptsEnabled(in: preferences))
        preferences.set(false, forKey: WindowedRecordingExcerpts.preferenceKey)
        XCTAssertFalse(ServiceContainer.windowedSavedExcerptsEnabled(in: preferences))
        let inactive = ServiceContainer(databasePath: ":memory:")
        await inactive.setWindowedSavedExcerptsEnabled(true, in: preferences)
        XCTAssertTrue(ServiceContainer.windowedSavedExcerptsEnabled(in: preferences))
        let inactiveSnapshot = await inactive.liveTranscriptionSnapshot()
        XCTAssertFalse(inactiveSnapshot.enabled, "Changing publication permission cannot start recording or preview")

        let waiting = AsyncStream<Void>.makeStream(), released = AsyncStream<Void>.makeStream()
        let localModel = ExcerptModel("Private preview", first: {
            waiting.continuation.finish()
            for await _ in released.stream {}
        })
        let local = LocalWindowedPreviewRecognizer(service: localModel, governor: ExcerptGovernor(open: true),
            source: .microphone, windowFrames: 8_000)
        let native = ExcerptNative()
        let ledger = WindowedRecordingExcerpts(storeID: UUID())
        let owner = LiveTranscriptionController(savedWindows: ledger, changed: {}, makeSystemRecognizer: { native },
            makeMicrophoneWindowedRecognizer: { local }, makeRecognizer: { ExcerptRefused() })
        await owner.setSystemAudioEnabled(true)
        await owner.setEnabled(true)
        await owner.setRecording(true)
        try await wait { let view = await owner.snapshot()
            return view.state == .windowedPreview && view.sources[.system]?.state == .listening
        }
        let now = Date(), ids = (UUID(), UUID())
        let first = packet(.microphone, start: 0, origin: now, ids: ids, output: .init())
        owner.input.offer(first)
        for await _ in waiting.stream {}
        ledger.setEnabled(false); await owner.useSavedWindows(ledger)
        ledger.setEnabled(true); await owner.useSavedWindows(ledger)
        released.continuation.finish()
        try await wait { (await owner.snapshot()).spans.count == 1 }
        func proof(_ sound: CapturedAudio) throws -> NativeFirstPassBatch {
            try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 2, relativePath: "audio/batch_setting.m4a",
                encodedSHA256: String(repeating: "b", count: 64), frameCount: 8_000, source: .microphone,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: try XCTUnwrap(sound.sampleIdentity), batchStartSample: 0)],
                mappingIncomplete: false))
        }
        XCTAssertNil(ledger.take(for: try proof(first), originalPCM: first.audioData))
        let fresh = packet(.microphone, start: 8_000, origin: now, ids: ids, output: .init())
        owner.input.offer(fresh)
        try await wait { (await owner.snapshot()).spans.count == 2 }
        let borrowed = try XCTUnwrap(ledger.take(for: try proof(fresh), originalPCM: fresh.audioData))
        ledger.setEnabled(false); await owner.useSavedWindows(ledger)
        XCTAssertThrowsError(try borrowed.withPublicationAdmission {})
        let calls = await native.starts
        let localCount = await local.metrics.submittedResults
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(localCount, 2)
        await owner.close()
    }

    func testPreviewPressureKeepsReturnedWordsAndExactRecordingGrantsUntilRecordingStops() async throws {
        let pressure = ExcerptPressure()
        let releaseDecode = AsyncStream<Void>.makeStream()
        let model = ExcerptModel("An authorised opening", next: "The next passage", second: {
            for await _ in releaseDecode.stream {}
            XCTAssertTrue(BackgroundProcessingContext.permit?.cancellation.isCancelled == true)
        })
        let governor = BackgroundProcessingGovernor(observeSystem: false)
        let local = LocalWindowedPreviewRecognizer(service: model, governor: governor, source: .microphone, windowFrames: 8_000)
        let ledger = WindowedRecordingExcerpts(storeID: UUID())
        let owner = LiveTranscriptionController(savedWindows: ledger, cpuUsage: { await pressure.usage }, changed: {},
            makeMicrophoneWindowedRecognizer: { local }, makeRecognizer: { ExcerptRefused() })
        let now = Date().addingTimeInterval(-2), ids = (UUID(), UUID())
        let first = packet(.microphone, start: 0, origin: now, ids: ids, output: .init())
        let cancelled = packet(.microphone, start: 8_000, origin: now, ids: ids, output: .init())
        let pausedHead = packet(.microphone, start: 16_000, origin: now, ids: ids, output: .init())
        let pausedTail = packet(.microphone, start: 24_000, origin: now, ids: ids, output: .init())
        let resumed = packet(.microphone, start: 32_000, origin: now, ids: ids, output: .init())
        do {
            await owner.setEnabled(true)
            await owner.setRecording(true)
            try await wait { (await owner.snapshot()).state == .windowedPreview }
            owner.input.offer(first)
            try await wait { (await owner.snapshot()).spans.count == 1 }
            let original = await owner.snapshot().spans
            owner.input.offer(cancelled)
            try await wait { await model.inputs.count == 2 }
            await pressure.set(true)
            await owner.checkConditions()
            let paused = await owner.snapshot()
            XCTAssertEqual(paused.state, .resourcePressure)
            XCTAssertEqual(paused.spans, original)
            releaseDecode.continuation.finish()
            try await wait { await local.metrics.governorCancelled == 1 }
            owner.input.offer(pausedHead)
            owner.input.offer(pausedTail)
            try await wait { await local.metrics.pausedFrames == 16_000 }
            let decodeCountUnderPressure = await model.inputs.count
            XCTAssertEqual(decodeCountUnderPressure, 2)

            await pressure.set(false)
            await owner.checkConditions()
            owner.input.offer(resumed)
            try await wait { (await owner.snapshot()).spans.count == 2 }
            let identity = LiveAudioSampleIdentity(recordingGeneration: ids.0, continuityID: ids.1, startSample: 0,
                sampleCount: 40_000, sampleRate: 16_000, approximateOrigin: now)
            let recording = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: 3, relativePath: "audio/batch_pressure.m4a",
                encodedSHA256: String(repeating: "3", count: 64), frameCount: 40_000, source: .microphone,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: identity, batchStartSample: 0)], mappingIncomplete: false))
            var originalPCM = first.audioData
            for packet in [cancelled, pausedHead, pausedTail, resumed] { originalPCM.append(packet.audioData) }
            let verified = try XCTUnwrap(ledger.take(for: recording, originalPCM: originalPCM))
            XCTAssertEqual(verified.text, "An authorised opening The next passage")
            XCTAssertEqual(verified.sourceWindows, [0..<8_000, 25_600..<33_600])
            try verified.withPublicationAdmission {}
            await owner.setRecording(false)
            let stopped = await owner.snapshot()
            XCTAssertTrue(stopped.spans.isEmpty)
            XCTAssertThrowsError(try verified.withPublicationAdmission {})
        } catch {
            releaseDecode.continuation.finish()
            await owner.close()
            await governor.close()
            throw error
        }
        await owner.close()
        await governor.close()
    }

    func testSQLitePublicationReservationLeavesCaptureAdmissionAvailableAndRevocationJoins() throws {
        let capture = NativeMutationFence(), admitted = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0), published = DispatchSemaphore(value: 0)
        let revoked = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            try? capture.withJoinedAdmission {
                admitted.signal()
                _ = finish.wait(timeout: .now() + 3)
            }
            published.signal()
        }
        XCTAssertEqual(admitted.wait(timeout: .now() + 1), .success)
        let callback = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            try? capture.withAdmission { callback.signal() }
        }
        XCTAssertEqual(callback.wait(timeout: .now() + 0.5), .success)
        DispatchQueue.global(qos: .utility).async { capture.invalidate(); revoked.signal() }
        XCTAssertEqual(revoked.wait(timeout: .now() + 0.02), .timedOut)
        finish.signal()
        XCTAssertEqual(published.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(revoked.wait(timeout: .now() + 1), .success)
        XCTAssertThrowsError(try capture.withJoinedAdmission {})
    }

    func testUnsubmittedLateWindowCannotReopenSavedOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let pointer = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let storeID = try await database.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        let ledger = WindowedRecordingExcerpts(storeID: storeID)
        let manager = AudioProcessingManager(transcriptionService: MockTranscriptionService(),
            transcriptionQueries: queries, audioWriter: AudioSegmentWriter(storageRoot: root), governor: ExcerptGovernor(open: false),
            config: .init(maxBufferDuration: 0.5))
        let registration = await manager.setPersistedBatchRegistration { try await media.register($0) }
        XCTAssertTrue(registration)
        let attempted = OSAllocatedUnfairLock(initialState: false)
        let installed = await manager.setWindowedExcerptProvider(late: { ledger.awaitWindow(for: $0, originalPCM: $1) }) { proof, original in
            defer { attempted.withLock { $0 = true } }
            return ledger.take(for: proof, originalPCM: original)
        }
        XCTAssertTrue(installed)
        let input = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { await manager.startProcessing(audioStream: input.stream) }
        let sound = packet(.microphone, start: 0, origin: Date(), ids: (UUID(), UUID()), output: .init())
        input.continuation.yield(sound)
        input.continuation.finish()
        await run.value
        // Ingestion joins accepted writes and publications. If encoding failed
        // the callback will never arrive, so waiting here can never recover.
        XCTAssertTrue(attempted.withLock { $0 }, "Expected the saved recording to reach the excerpt provider")
        let sample = try XCTUnwrap(sound.sampleIdentity)
        ledger.receive(.init(source: sample, startSample: 0, endSample: sample.sampleCount,
            text: "Afterwards", tokens: [], isFinal: false), pcm: sound.audioData, source: .microphone, lane: .init(), output: nil)
        let matches = try await queries.searchTranscriptions(query: "Afterwards")
        let remaining = try await queries.getOldestUntranscribedBatch()
        XCTAssertTrue(matches.isEmpty)
        XCTAssertNotNil(remaining)
        XCTAssertNil(remaining?.windowedExcerpt)
        try await markers.close(); try await database.close()
    }

    func testPublicationRequiresCurrentStoreUneditedVisibleRowMediaAndGrants() async throws {
        let database = DatabaseManager(databasePath: ":memory:")
        try await database.initialize()
        let pointer = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let realStore = try await database.activityStoreID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = AudioSegmentWriter(storageRoot: root)
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { realStore })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { realStore })
        let now = Date()
        let recording = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 800, sampleRate: 16_000, approximateOrigin: now)
        for reason in ["store", "edited", "newer", "removed", "changed-media", "output", "expired", "privacy"] {
            let start = now.addingTimeInterval(Double(-100 * reason.count))
            let (path, size) = try await writer.writeFullBatch(audioData: Data(count: 1_600), sampleRate: 16_000,
                channels: 1, timestamp: start, source: .system)
            let id = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(0.05),
                source: .system, audioPath: path, audioSize: size)
            let original = UntranscribedBatch(id: id, startTime: start, endTime: start.addingTimeInterval(0.05),
                source: .system, audioPath: path, audioSize: size)
            let manifest = try await media.registerAuthoredBatch(.init(rawBatchID: id, relativePath: path, fileURL: root.appendingPathComponent(path),
                fileSize: size, frameCount: 800, sampleRate: 16_000, channels: 1, source: .system, startTimestamp: start,
                endTimestamp: start.addingTimeInterval(0.05), sourceRanges: [.init(source: recording, batchStartSample: 0)]))
            let proof = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: path,
                encodedSHA256: manifest.sha256, frameCount: 800, source: .system,
                sampleRate: 16_000, channels: 1, ranges: [.init(source: recording, batchStartSample: 0)], mappingIncomplete: false))
            let output = NativeMutationFence()
            let excerpt = try XCTUnwrap(WindowedRecordingExcerpt(storeID: reason == "store" ? UUID() : realStore,
                recording: proof, text: "Forbidden draft", expiresAt: reason == "expired" ? .distantPast : .distantFuture,
                lane: NativeMutationFence(), output: output))
            switch reason {
            case "edited": try await queries.updateTranscriptionText(id: id, text: "Retained edit")
            case "newer":
                _ = try await queries.insertTranscription(sessionID: nil, text: "Quality wins", startTime: start,
                    endTime: start.addingTimeInterval(0.05), source: .system, confidence: nil, words: [],
                    audioPath: path, transcriptionPass: 2, batchAudioPath: path)
            case "removed": try await queries.deleteTranscription(id: id)
            case "output": await queries.setPendingTransactionWillCommitForTesting { output.invalidate() }
            case "privacy": _ = try await database.holdFiveMinutesOfAudio(id: UUID(), clickedAt: start.addingTimeInterval(1))
            default: break
            }
            do {
                let saved = try await queries.publishWindowedExcerpt(excerpt, for: original, registeredMedia: manifest, mediaIsCurrent: { reason != "changed-media" })
                XCTAssertFalse(saved, reason)
            } catch is CancellationError { XCTAssertTrue(["output", "expired"].contains(reason)) }
            await queries.setPendingTransactionWillCommitForTesting(nil)
            let matches = try await queries.searchTranscriptions(query: "Forbidden")
            XCTAssertTrue(matches.isEmpty, reason)
            if reason == "edited" {
                let edit = try await queries.getContextEntry(id: id)
                XCTAssertEqual(edit?.text, "Retained edit")
            }
        }
        try await markers.close(); try await database.close()
    }

    func testAbsentFailedAndWrongSourceRegistrationsLeaveRealAACPending() async throws {
        for mode in ["missing", "failed", "wrong"] {
            // A new store per mode prevents the startup scan from replaying a
            // different mode's deliberately held WAVE.
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let db = DatabaseManager(databasePath: ":memory:")
            try await db.initialize()
            let pointer = await db.getConnection()
            let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
            let store = try await db.activityStoreID()
            let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
            let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store })
            let ledger = WindowedRecordingExcerpts(storeID: store)
            let sound = packet(.microphone, start: 0, origin: Date(), ids: (UUID(), UUID()), output: .init())
            let identity = try XCTUnwrap(sound.sampleIdentity)
            ledger.receive(.init(source: identity, startSample: 0, endSample: identity.sampleCount,
                text: "Rejected excerpt", tokens: [], isFinal: false), pcm: sound.audioData, source: .microphone,
                lane: .init(), output: nil)
            let writer = AudioSegmentWriter(storageRoot: root)
            let manager = AudioProcessingManager(transcriptionService: MockTranscriptionService(), transcriptionQueries: queries,
                audioWriter: writer, governor: ExcerptGovernor(open: false), config: .init(maxBufferDuration: 0.5))
            _ = await manager.setWindowedExcerptProvider { ledger.take(for: $0, originalPCM: $1) }
            if mode == "failed" {
                _ = await manager.setPersistedBatchRegistration { _ in throw ExcerptTestError.timeout }
            } else if mode == "wrong" {
                _ = await manager.setPersistedBatchRegistration { receipt in
                    try await media.register(Self.withRegistrationTrackAndRanges(receipt, source: .system, ranges: receipt.sourceRanges))
                }
            }
            let input = AsyncStream<CapturedAudio> { $0.yield(sound); $0.finish() }
            await manager.startProcessing(audioStream: input)
            let pending = try await queries.getUntranscribedBatches()
            let journal = try await writer.pendingRecoveryRecordings()
            let rawCount = try await queries.getTranscriptionCount()
            let matches = try await queries.searchTranscriptions(query: "Rejected")
            XCTAssertEqual(rawCount, 1, mode)
            XCTAssertTrue(matches.isEmpty, mode)
            XCTAssertFalse(journal.incomplete, mode)
            if let recording = journal.ready.first {
                // Some Macs refuse AAC for this format. The actual native
                // fallback must keep the raw row held and the PCM intact.
                XCTAssertEqual(journal.ready.count, 1, mode)
                XCTAssertTrue(AudioRecoveryPath.isRecording(recording.relativePath), mode)
                XCTAssertEqual(recording.source, .microphone, mode)
                XCTAssertEqual(recording.sourceRanges, [.init(source: identity, batchStartSample: 0)], mode)
                XCTAssertTrue(pending.isEmpty, mode)
                let held = await manager.recoveryRegistrationPending
                XCTAssertTrue(held, mode)
                let manifest = try await markers.audioManifest(relativePath: recording.relativePath)
                XCTAssertNil(manifest, mode)
                let pcm = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(recording.relativePath)).data
                XCTAssertEqual(pcm, sound.audioData, mode)
            } else {
                XCTAssertEqual(pending.count, 1, mode)
                let row = try XCTUnwrap(pending.first)
                XCTAssertEqual(row.source, .microphone, mode)
                XCTAssertNil(row.windowedExcerpt, mode)
                let file = root.appendingPathComponent(row.audioPath)
                XCTAssertEqual(file.pathExtension, "m4a", mode)
                XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: file).data.count, 16_000, mode)
            }
            try await markers.close()
            try await db.close()
        }
    }

    #if DEBUG
    func testRecoveryWAVEDeniesWrongTrackAndWrongRangeBeforeRegisteringExactPCMOnRestart() async throws {
        try await exerciseRejectedRecoveryRegistration(changeTrack: true)
        try await exerciseRejectedRecoveryRegistration(changeTrack: false)
    }

    func testRegisteredAACRetriesExactlyOnceAfterRejectedTrackOrRangeAndRestart() async throws {
        try await exerciseRejectedRecoveryRegistration(changeTrack: true, aac: true)
        try await exerciseRejectedRecoveryRegistration(changeTrack: false, aac: true)
    }

    private func exerciseRejectedRecoveryRegistration(changeTrack: Bool, aac: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let databasePath = root.appendingPathComponent("recordings.sqlite").path
        let firstDB = DatabaseManager(testingUnencryptedDatabasePath: databasePath)
        try await firstDB.initialize()
        let pointer = await firstDB.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let store = try await firstDB.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { store })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { store })
        let writer = AudioSegmentWriter(storageRoot: root)
        if !aac { await writer.simulateUnsupportedAACForTesting() }

        let sound = packet(.microphone, start: 0, origin: Date(), ids: (UUID(), UUID()), output: .init())
        let identity = try XCTUnwrap(sound.sampleIdentity)
        let wrongTrack: AudioSource = changeTrack ? .system : .microphone
        let wrongIdentity = changeTrack ? identity : LiveAudioSampleIdentity(recordingGeneration: identity.recordingGeneration,
            continuityID: identity.continuityID, startSample: identity.startSample + identity.sampleCount,
            sampleCount: identity.sampleCount, sampleRate: identity.sampleRate, approximateOrigin: identity.approximateOrigin)
        let originalRange = NativeAudioSampleRange(nativeStoreID: store, source: .microphone, identity: identity)
        let wrongRange = NativeAudioSampleRange(nativeStoreID: store, source: wrongTrack, identity: wrongIdentity)
        let rule = KeywordRule(phrase: "forbidden", name: "Fixture", meaning: "", enabled: true)
        let wrongCoverage: [VoiceMarkerCaptureSpan] = changeTrack ? [] : [
            .init(source: wrongIdentity, rules: [.init(rule)])
        ]
        let initialReceipts = OSAllocatedUnfairLock(initialState: [PersistedAudioBatchReceipt]())
        let manager = AudioProcessingManager(transcriptionService: MockTranscriptionService(), transcriptionQueries: queries,
            audioWriter: writer, governor: ExcerptGovernor(open: false), config: .init(maxBufferDuration: 0.5))
        if aac {
            await manager.setWindowedQualityReader(.init { _ in
                XCTFail("No recognition while awaiting a valid receipt")
                throw MarkerAudioMediaError.unavailable
            })
        }
        let installed = await manager.setPersistedBatchRegistration { receipt in
            initialReceipts.withLock { $0.append(receipt) }
            let wrong = Self.withRegistrationTrackAndRanges(receipt, source: wrongTrack,
                ranges: [.init(source: wrongIdentity, batchStartSample: 0)])
            let digest = CompanionWire.digest(try Data(contentsOf: receipt.fileURL))
            do {
                _ = try await media.register(wrong, markerCoverage: wrongCoverage)
                XCTFail("The alternate mapping must be denied before it can enter the marker catalogue")
            } catch {
                XCTAssertEqual(error as? MarkerAudioMediaError, .invalidMedia)
            }
            // The capture owner must independently reject a callback response
            // that returns the correct bytes with a different source mapping.
            return AudioMediaManifest(id: MarkerAudioMediaService.manifestID(storeID: store, path: wrong.relativePath, hash: digest),
                nativeStoreID: store, source: wrong.source, relativePath: wrong.relativePath, sha256: digest,
                frameCount: wrong.frameCount, sourceRanges: wrong.sourceRanges, privacySampleMap: wrong.privacySampleMap)
        }
        XCTAssertTrue(installed)
        let ledger = WindowedRecordingExcerpts(storeID: store)
        ledger.receive(.init(source: identity, startSample: identity.startSample, endSample: identity.startSample + identity.sampleCount,
            text: "Forbidden draft", tokens: [], isFinal: false), pcm: sound.audioData, source: .microphone, lane: .init(), output: nil)
        let drafts = OSAllocatedUnfairLock(initialState: 0)
        let installedDrafts = await manager.setWindowedExcerptProvider { proof, pcm in
            drafts.withLock { $0 += 1 }
            return ledger.take(for: proof, originalPCM: pcm)
        }
        XCTAssertTrue(installedDrafts)
        let input = AsyncStream<CapturedAudio> { $0.yield(sound); $0.finish() }
        await manager.startProcessing(audioStream: input)

        let originalReceipts = initialReceipts.withLock { $0 }
        XCTAssertEqual(originalReceipts.count, 1)
        let receipt = try XCTUnwrap(originalReceipts.first)
        let journal = try await writer.pendingRecoveryRecordings()
        XCTAssertFalse(journal.incomplete)
        XCTAssertEqual(journal.ready.count, 1)
        let recording = try XCTUnwrap(journal.ready.first)
        if aac, AudioRecoveryPath.isRecording(recording.relativePath) {
            throw XCTSkip("Native AAC encoder unavailable, exercised by the recovery WAVE test")
        }
        XCTAssertEqual(recording.isRegisteredAAC, aac)
        XCTAssertEqual(AudioRecoveryPath.isRecording(recording.relativePath), !aac)
        XCTAssertEqual(recording.relativePath, receipt.relativePath)
        XCTAssertEqual(recording.sha256, CompanionWire.digest(try Data(contentsOf: receipt.fileURL)))
        XCTAssertEqual(recording.source, .microphone)
        XCTAssertEqual(recording.sourceRanges, [.init(source: identity, batchStartSample: 0)])
        let held = await manager.recoveryRegistrationPending
        XCTAssertTrue(held)
        XCTAssertEqual(drafts.withLock { $0 }, 0)
        let staged = try await queries.getRetainedFirstPassEntry(id: receipt.rawBatchID)
        XCTAssertEqual(staged?.transcriptStatus, "awaiting_media")
        XCTAssertEqual(staged?.text, "")
        XCTAssertEqual(staged?.audioPath, receipt.relativePath)
        let waiting = try await queries.getUntranscribedBatches()
        XCTAssertTrue(waiting.isEmpty)
        let falseManifest = try await markers.audioManifest(relativePath: receipt.relativePath)
        XCTAssertNil(falseManifest)
        let falseLinks = try await markers.audioManifests(intersecting: wrongRange)
        XCTAssertTrue(falseLinks.isEmpty)
        let beforeSearch = try await queries.searchTranscriptions(query: "forbidden")
        XCTAssertTrue(beforeSearch.isEmpty)
        let expected = try aac ? AudioFileDecoder.decodeOriginalAAC(Data(contentsOf: receipt.fileURL),
            expectedFrames: recording.frameCount).data : sound.audioData
        XCTAssertEqual(expected.count, sound.audioData.count)
        if !aac { XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: receipt.fileURL).data, sound.audioData) }
        try await markers.close()
        try await firstDB.close()

        let reopened = DatabaseManager(testingUnencryptedDatabasePath: databasePath)
        try await reopened.initialize()
        let reopenedStore = try await reopened.activityStoreID()
        XCTAssertEqual(reopenedStore, store)
        let reopenedPointer = await reopened.getConnection()
        let reopenedQueries = AudioTranscriptionQueries(db: try XCTUnwrap(reopenedPointer))
        let reopenedMarkers = TimelineMarkerService(storageRoot: root, nativeStoreID: { reopenedStore })
        let reopenedMedia = MarkerAudioMediaService(storageRoot: root, markers: reopenedMarkers, nativeStoreID: { reopenedStore })
        // Simulate a missing journal entry. The DB row alone cannot authorise
        // publication, and its outstanding registration must remain visible.
        try await writer.finishRecoveryRecording(recording)
        let withoutReceipt = AudioProcessingManager(transcriptionService: MockTranscriptionService(),
            transcriptionQueries: reopenedQueries, audioWriter: AudioSegmentWriter(storageRoot: root),
            governor: ExcerptGovernor(open: false))
        await withoutReceipt.startProcessing(audioStream: AsyncStream { $0.finish() })
        let stillPending = await withoutReceipt.recoveryRegistrationPending
        XCTAssertTrue(stillPending)
        let stillHeld = try await reopenedQueries.getRetainedFirstPassEntry(id: receipt.rawBatchID)
        XCTAssertEqual(stillHeld?.transcriptStatus, "awaiting_media")
        try await writer.beginRecoveryRecordingForTesting(recording)

        let replayed = OSAllocatedUnfairLock(initialState: [PersistedAudioBatchReceipt]())
        for _ in 0..<2 {
            let restart = AudioProcessingManager(transcriptionService: MockTranscriptionService(), transcriptionQueries: reopenedQueries,
                audioWriter: AudioSegmentWriter(storageRoot: root), governor: ExcerptGovernor(open: false))
            let installed = await restart.setPersistedBatchRegistration { exact in
                replayed.withLock { $0.append(exact) }
                return try await reopenedMedia.register(exact)
            }
            XCTAssertTrue(installed)
            await restart.startProcessing(audioStream: AsyncStream { $0.finish() })
            let pending = await restart.recoveryRegistrationPending
            XCTAssertFalse(pending)
        }

        let retries = replayed.withLock { $0 }
        XCTAssertEqual(retries.map(\.rawBatchID), [receipt.rawBatchID])
        XCTAssertEqual(retries.map(\.relativePath), [receipt.relativePath])
        XCTAssertEqual(retries.map(\.source), [receipt.source])
        XCTAssertEqual(retries.map(\.sourceRanges), [receipt.sourceRanges])
        let completedJournal = try await writer.pendingRecoveryRecordings()
        XCTAssertTrue(completedJournal.ready.isEmpty)
        XCTAssertFalse(completedJournal.incomplete)
        let eligible = try await reopenedQueries.getUntranscribedBatches()
        XCTAssertEqual(eligible.map(\.id), [receipt.rawBatchID])
        XCTAssertNil(eligible.first?.windowedExcerpt)
        let rowCount = try await reopenedQueries.getTranscriptionCount()
        XCTAssertEqual(rowCount, 1)
        let recoveredRow = try await reopenedQueries.getRetainedFirstPassEntry(id: receipt.rawBatchID)
        XCTAssertEqual(recoveredRow?.text, "")
        XCTAssertEqual(recoveredRow?.source, .microphone)
        let recoveredSearch = try await reopenedQueries.searchTranscriptions(query: "forbidden")
        XCTAssertTrue(recoveredSearch.isEmpty)
        let correctLinks = try await reopenedMarkers.audioManifests(intersecting: originalRange)
        XCTAssertEqual(correctLinks.count, 1)
        let manifest = try XCTUnwrap(correctLinks.first)
        XCTAssertEqual(manifest.relativePath, receipt.relativePath)
        XCTAssertEqual(manifest.sha256, recording.sha256)
        let recoveredBytes = try await reopenedMedia.verifiedBytes(for: manifest)
        XCTAssertEqual(manifest.hasRecoveryPCMOrigin, !aac)
        if aac {
            XCTAssertEqual(try AudioFileDecoder.decodeOriginalAAC(recoveredBytes,
                expectedFrames: recording.frameCount).data, expected)
        } else {
            XCTAssertEqual(try AudioFileDecoder.decodeRecoveryPCM(recoveredBytes).data, sound.audioData)
        }
        let wrongLinks = try await reopenedMarkers.audioManifests(intersecting: wrongRange)
        XCTAssertTrue(wrongLinks.isEmpty)
        let recoveryCoverage = try await reopenedMarkers.recoveryCaptureSpans(for: manifest.id)
        XCTAssertTrue(recoveryCoverage.isEmpty)
        let markersAfterRestart = try await reopenedMarkers.listMarkers()
        XCTAssertTrue(markersAfterRestart.markers.isEmpty)
        try await reopenedMarkers.close()
        try await reopened.close()
    }
    #endif

    private static func withRegistrationTrackAndRanges(_ receipt: PersistedAudioBatchReceipt, source: AudioSource,
                                                       ranges: [AudioBatchSourceRange]) -> PersistedAudioBatchReceipt {
        .init(rawBatchID: receipt.rawBatchID, relativePath: receipt.relativePath, fileURL: receipt.fileURL,
            fileSize: receipt.fileSize, frameCount: receipt.frameCount, sampleRate: receipt.sampleRate,
            channels: receipt.channels, source: source, startTimestamp: receipt.startTimestamp, endTimestamp: receipt.endTimestamp,
            sourceRanges: ranges, sourceMappingIncomplete: receipt.sourceMappingIncomplete,
            originalZeroCoverage: receipt.originalZeroCoverage, privacySampleMap: receipt.privacySampleMap)
    }

    func testRawUncertaintyAndEmptyRepairKeepTheOriginalExcerpt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: root.appendingPathComponent("fixture.db").path)
        try await database.initialize()
        let pointer = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let writer = AudioSegmentWriter(storageRoot: root)
        let storeID = try await database.activityStoreID()
        let registeredAudio = ExcerptRegisteredAudio(root: root, storeID: storeID, database: database)
        for (index, outcome) in ["uncertain", "blank"].enumerated() {
            let now = Date().addingTimeInterval(Double(-9 + index * 3))
            let sound = packet(.microphone, start: 0, origin: now, ids: (UUID(), UUID()), output: .init())
            let audio = outcome == "blank" ? Data(count: 16_000) : sound.audioData
            let media = try await writer.writeFullBatch(audioData: audio, sampleRate: 16_000, channels: 1, timestamp: now, source: .microphone)
            let id = try await queries.insertRawBatch(startTime: now, endTime: now.addingTimeInterval(0.5),
                source: .microphone, audioPath: media.filePath, audioSize: media.fileSize)
            let batch = UntranscribedBatch(id: id, startTime: now, endTime: now.addingTimeInterval(0.5),
                source: .microphone, audioPath: media.filePath, audioSize: media.fileSize)
            let proof = try XCTUnwrap(NativeFirstPassBatch(rawBatchID: id, relativePath: media.filePath,
                encodedSHA256: CompanionWire.digest(try Data(contentsOf: root.appendingPathComponent(media.filePath))),
                frameCount: 8_000, source: .microphone, sampleRate: 16_000, channels: 1,
                ranges: [.init(source: try XCTUnwrap(sound.sampleIdentity), batchStartSample: 0)], mappingIncomplete: false))
            let excerpt = try XCTUnwrap(WindowedRecordingExcerpt(storeID: storeID, recording: proof, text: "Retained partial words",
                expiresAt: .distantFuture, lane: .init(), output: nil))
            let manifest = try await registeredAudio.media.registerAuthoredBatch(.init(rawBatchID: id, relativePath: media.filePath,
                fileURL: root.appendingPathComponent(media.filePath), fileSize: media.fileSize, frameCount: 8_000,
                sampleRate: 16_000, channels: 1, source: .microphone, startTimestamp: now, endTimestamp: now.addingTimeInterval(0.5),
                sourceRanges: [proof.range]))
            let saved = try await queries.publishWindowedExcerpt(excerpt, for: batch, registeredMedia: manifest, mediaIsCurrent: { true })
            XCTAssertTrue(saved)
            let raw = try await queries.getFreshPendingBatch()
            let job = try XCTUnwrap(raw)
            XCTAssertNil(job.retainedFirstPass, "A window is never the already completed raw pass")
            XCTAssertEqual(job.windowedExcerpt?.rawAttempted, false)
            let failed = try await queries.updatePendingRawBatchOutcome(job, text: "", transcriptStatus: "decode_failed",
                detectedLanguage: nil, audioVariant: "raw", qualityFlags: "decode_error")
            XCTAssertFalse(failed, "Failing before decode cannot complete a raw pass")
            let governor = ExcerptGovernor(open: false)
            let model = ExcerptModel(outcome == "uncertain" ? "Kia" : "", language: "und")
            let manager = AudioProcessingManager(transcriptionService: model, transcriptionQueries: queries,
                audioWriter: writer, governor: governor)
            await manager.setWindowedQualityReader(registeredAudio.qualityReader(queries))
            let input = AsyncStream<CapturedAudio>.makeStream()
            let task = Task { await manager.startProcessing(audioStream: input.stream) }
            await governor.grant(1)
            try await wait { try await queries.getContextEntry(id: id)?.transcriptStatus == "needs_repair" }
            let stage = try await queries.getContextEntry(id: id)
            if outcome == "uncertain" {
                XCTAssertEqual(stage?.text, "Retained partial words")
                XCTAssertEqual(stage?.qualityFlags, AudioPreparationMetadata.windowedExcerpt)
                let repair = try await queries.getOldestRepairBatch()
                XCTAssertEqual(repair?.windowedExcerpt?.text, "Retained partial words")
                try await queries.deleteTranscription(id: id)
            } else {
                XCTAssertEqual(stage?.text, "Retained partial words")
                await governor.grant(1)
                try await wait { try await queries.getContextEntry(id: id)?.qualityFlags == AudioPreparationMetadata.reviewedWindowedExcerpt }
                let reviewed = try await queries.getContextEntry(id: id)
                XCTAssertEqual(reviewed?.text, "Retained partial words")
                XCTAssertEqual(reviewed?.transcriptStatus, "needs_review")
                let pending = try await queries.getUntranscribedBatchCount()
                let calls = await model.inputs.count
                XCTAssertEqual(pending, 0)
                XCTAssertGreaterThan(calls, 2, "Contradictory silence receives raw plus an enhanced comparison")
            }
            input.continuation.finish(); await task.value
        }
        try await registeredAudio.markers.close(); try await database.close()
    }

    func testBlankRawReadingOnFaintSpeechExtendsTheSavedExcerptWithOneQuietVoiceAttempt() async throws {
        try await exerciseFaintExcerptRepair(.better, forceRecoveryPCM: false)
    }

    #if DEBUG
    func testBlankRawReadingOnFaintRecoveryPCMExtendsTheSavedExcerptWithOneQuietVoiceAttempt() async throws {
        try await exerciseFaintExcerptRepair(.better, forceRecoveryPCM: true)
    }
    #endif

    func testFaintSpeechRepairKeepsTheSavedExcerptWhenTheBoostedReadingIsBlankWorseOrUnchanged() async throws {
        for outcome in [FaintExcerptResult.blank, .worse, .same] {
            try await exerciseFaintExcerptRepair(outcome, forceRecoveryPCM: false)
        }
    }

    func testLateExcerptAfterFaintBlankRetainsTheOneQuietVoiceRepair() async throws {
        try await exerciseFaintExcerptRepair(.better, forceRecoveryPCM: false, publication: .afterRaw)
    }

    #if DEBUG
    func testLateExcerptAfterBothFaintReadsAreBlankIsSearchableWithoutAnotherDecode() async throws {
        try await exerciseFaintExcerptRepair(.blank, forceRecoveryPCM: true, publication: .afterQuietRepair)
    }

    func testManualEditDuringQuietRepairCannotBecomeTheLiveComparisonBaseline() async throws {
        try await exerciseFaintExcerptRepair(.better, forceRecoveryPCM: true, publication: .editedDuringQuietRepair)
    }

    func testLateExcerptDuringQuietRepairComparesTheInFlightReadingWithoutAnotherDecode() async throws {
        for outcome in [FaintExcerptResult.better, .blank] {
            try await exerciseFaintExcerptRepair(outcome, forceRecoveryPCM: true, publication: .duringQuietRepair)
        }
    }
    #endif

    func testPrivacyHoldRejectsLateExcerptAfterFaintBlankWithoutChangingTheOriginal() async throws {
        try await exerciseFaintExcerptRepair(.better, forceRecoveryPCM: false, publication: .afterPrivacyHold)
    }

    private enum FaintExcerptResult {
        case better, blank, worse, same
    }

    private enum FaintExcerptPublication {
        case beforeRaw, afterRaw, duringQuietRepair, editedDuringQuietRepair, afterQuietRepair, afterPrivacyHold
    }

    private func exerciseFaintExcerptRepair(_ outcome: FaintExcerptResult, forceRecoveryPCM: Bool,
                                           publication: FaintExcerptPublication = .beforeRaw) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-faint-excerpt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let database = DatabaseManager(databasePath: root.appendingPathComponent("fixture.db").path)
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let storeID = try await database.activityStoreID()
        let registeredAudio = ExcerptRegisteredAudio(root: root, storeID: storeID, database: database)
        addTeardownBlock { try await registeredAudio.markers.close() }

        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Processing/Tests/Fixtures/WhisperTimedWords/authored.wav")
        XCTAssertEqual(CompanionWire.digest(try Data(contentsOf: fixture)),
            "271a49fc227c083978627f4ea436d4f5c155514542d9089390a6885182c3cd00")
        var speech = try AudioFileDecoder.decodeToPCM(fileURL: fixture).data
        if speech.count < 480_000 { speech.append(Data(count: 480_000 - speech.count)) }
        // Include speech above the silence floor but below the background ceiling.
        let divisor: Int16 = publication == .afterRaw ? 35 : 100
        let faintSamples = speech.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { (Int16(littleEndian: $0) / divisor).littleEndian }
        }
        let quietPCM = faintSamples.withUnsafeBytes { Data($0) }
        let frames = Int64(faintSamples.count)
        let duration = Double(frames) / 16_000
        let origin = Date().addingTimeInterval(-duration - 4)
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: frames, sampleRate: 16_000, approximateOrigin: origin)
        let previewWords = "The blue proposal"
        let finishedWords = "The blue proposal is still a draft."
        let windowEnd: Int64 = 32_000
        let ledger = WindowedRecordingExcerpts(storeID: storeID)
        let completion = try XCTUnwrap(ledger.submit(identity: identity, samples: 0..<windowEnd,
            pcm: Data(quietPCM.prefix(Int(windowEnd) * 2)), source: .microphone, lane: .init(), output: nil))
        let draft = VoiceRecognitionUpdate(source: identity, startSample: 0, endSample: windowEnd,
            text: previewWords, tokens: [], isFinal: false)
        if publication == .beforeRaw { completion(draft) }

        let writer = AudioSegmentWriter(storageRoot: root)
        #if DEBUG
        if forceRecoveryPCM { await writer.simulateUnsupportedAACForTesting() }
        #endif
        let governor = ExcerptGovernor(open: false)
        let rawModel = ExcerptModel("")
        let manager = AudioProcessingManager(transcriptionService: rawModel, transcriptionQueries: queries,
            audioWriter: writer, governor: governor, config: .init(maxBufferDuration: duration))
        await manager.setWindowedQualityReader(registeredAudio.qualityReader(queries))
        let mediaRegistration = await manager.setPersistedBatchRegistration { try await registeredAudio.media.register($0) }
        XCTAssertTrue(mediaRegistration)
        let reservation = OSAllocatedUnfairLock(initialState: Optional<Bool>.none)
        let reserveLateWindow: AudioProcessingManager.AwaitWindowedExcerpt?
        if publication == .beforeRaw {
            reserveLateWindow = nil
        } else {
            reserveLateWindow = { proof, pcm in
                let arrival = ledger.awaitWindow(for: proof, originalPCM: pcm)
                reservation.withLock { $0 = arrival != nil }
                return arrival
            }
        }
        let excerptProvider = await manager.setWindowedExcerptProvider(late: reserveLateWindow) { ledger.take(for: $0, originalPCM: $1) }
        XCTAssertTrue(excerptProvider)
        let input = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { await manager.startProcessing(audioStream: input.stream) }
        addTeardownBlock {
            completion(nil)
            input.continuation.finish()
            await run.value
        }
        input.continuation.yield(.init(timestamp: origin, audioData: quietPCM, duration: duration, source: .microphone,
            sampleIdentity: identity))

        if publication == .beforeRaw {
            try await wait { try await queries.getFreshPendingBatch()?.windowedExcerpt?.text == previewWords }
        } else {
            try await wait {
                guard reservation.withLock({ $0 != nil }) else { return false }
                return try await queries.getFreshPendingBatch() != nil
            }
            XCTAssertEqual(reservation.withLock { $0 }, true, "The delayed window was matched against the saved recording")
        }
        let original = try await queries.getFreshPendingBatch()
        let pending = try XCTUnwrap(original)
        XCTAssertEqual(pending.windowedExcerpt?.text, publication == .beforeRaw ? previewWords : nil)
        let manifestValue = try await registeredAudio.markers.audioManifest(relativePath: pending.audioPath)
        let manifest = try XCTUnwrap(manifestValue)
        let originalBytes = try await registeredAudio.media.verifiedBytes(for: manifest)
        let isRecovery = AudioRecoveryPath.isRecording(pending.audioPath)
        if forceRecoveryPCM { XCTAssertTrue(isRecovery) }
        let exactPCM = try AudioFileDecoder.decodeVerified(originalBytes, expectedFrames: frames).data
        XCTAssertEqual(exactPCM.count, quietPCM.count)
        if isRecovery {
            XCTAssertEqual(exactPCM, quietPCM, "Recovery must preserve every original sample")
        } else {
            XCTAssertEqual(URL(fileURLWithPath: pending.audioPath).pathExtension, "m4a")
        }
        let activity = AudioSpeechActivityPolicy.evaluate(exactPCM, sampleRate: 16_000, channels: 1)
        XCTAssertEqual(activity.isProbablySilence, publication != .afterRaw)
        XCTAssertTrue(activity.isBackgroundNoiseLevel)
        XCTAssertTrue(AudioSpeechActivityPolicy.hasQuietVoicePattern(exactPCM, sampleRate: 16_000, channels: 1, activity: activity))
        let raisedSamples = exactPCM.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { Int16(clamping: Int($0) * 4) }
        }
        let raised = raisedSamples.withUnsafeBytes { Data($0) }
        XCTAssertNotEqual(raised, exactPCM)

        let beforeFirstPermit = await rawModel.inputs
        XCTAssertTrue(beforeFirstPermit.isEmpty)
        await governor.grant(1)
        try await wait { await governor.releasedKinds.count == 1 }
        let rawInputs = await rawModel.inputs
        XCTAssertEqual(rawInputs.map(\.count), [quietPCM.count], "The fresh permit runs only the complete raw recording")
        if publication == .beforeRaw || isRecovery { XCTAssertEqual(rawInputs, [exactPCM]) }
        let freshKind = await governor.releasedKinds
        XCTAssertEqual(freshKind, [.freshTranscription])

        let repairWords: String
        switch outcome {
        case .better: repairWords = finishedWords
        case .blank: repairWords = ""
        case .worse: repairWords = "Different words replace the original passage."
        case .same: repairWords = previewWords
        }
        let repairRelease = AsyncStream<Void>.makeStream()
        let holdRepair = publication == .duringQuietRepair || publication == .editedDuringQuietRepair
        let manual = "The blue proposal is still"
        let repairModel = ExcerptModel("", recognize: { $0 == raised ? repairWords : "" }, first: {
            if holdRepair { for await _ in repairRelease.stream {} }
        })
        func runQuietRepair() async throws {
            await manager.updateTranscriptionService(repairModel)
            await governor.grant(1)
            if holdRepair {
                defer { repairRelease.continuation.finish() }
                try await wait { await repairModel.inputs.count == 1 }
                completion(draft)
                try await wait { try await queries.getContextEntry(id: pending.id)?.text == previewWords }
                if publication == .editedDuringQuietRepair {
                    try await queries.updateTranscriptionText(id: pending.id, text: manual)
                }
            }
            try await wait { await governor.releasedKinds.count == 2 }
        }

        if publication != .beforeRaw {
            let retainedBlank = try await queries.getRetainedFirstPassEntry(id: pending.id)
            XCTAssertEqual(retainedBlank?.text, "")
            XCTAssertEqual(retainedBlank?.transcriptStatus, "needs_repair")
            XCTAssertEqual(retainedBlank?.qualityFlags, AudioPreparationMetadata.faintBlankPending)
            if publication == .afterPrivacyHold {
                let hold = try await database.holdFiveMinutesOfAudio(id: UUID(), clickedAt: Date())
                completion(draft)
                input.continuation.finish()
                await run.value
                let hidden = try await queries.searchTranscriptions(query: previewWords)
                XCTAssertTrue(hidden.isEmpty)
                do {
                    _ = try await registeredAudio.media.verifiedBytes(for: manifest)
                    XCTFail("The held recording must be inaccessible, even with its exact media manifest")
                } catch AudioPrivacyIntervalError.conflict {}
                _ = try await database.cancelAudioPrivacyHold(id: hold.id)
                let afterHold = try await queries.getRetainedFirstPassEntry(id: pending.id)
                XCTAssertEqual(afterHold, retainedBlank, "Undo cannot reveal or replay the rejected late draft")
                let repair = try await queries.getOldestRepairBatch()
                XCTAssertEqual(repair?.id, pending.id)
                XCTAssertNil(repair?.windowedExcerpt)
                let restored = try await registeredAudio.media.verifiedBytes(for: manifest)
                XCTAssertEqual(restored, originalBytes)
                let released = await governor.releasedKinds
                XCTAssertEqual(released, [.freshTranscription])
                return
            }
            if publication == .afterQuietRepair {
                try await runQuietRepair()
                let completedBlank = try await queries.getRetainedFirstPassEntry(id: pending.id)
                XCTAssertEqual(completedBlank?.text, "")
                let outstanding = try await queries.getUntranscribedBatchCount()
                XCTAssertEqual(outstanding, 0, "The quiet repair must finish before Live returns")
                let beforeLive = try await queries.searchTranscriptions(query: previewWords)
                XCTAssertTrue(beforeLive.isEmpty)
            }
            if holdRepair {
                try await runQuietRepair()
            } else {
                completion(draft)
                if publication == .afterQuietRepair {
                    try await wait { try await queries.searchTranscriptions(query: previewWords).contains { $0.id == pending.id } }
                } else {
                    try await wait { try await queries.getOldestRepairBatch()?.windowedExcerpt?.text == previewWords }
                }
            }
        }

        if publication == .afterQuietRepair {
            // Open one more automatic turn so a wrongly requeued decode fails
            // on its actual input count, even if it would leave no visible text.
            await governor.grant(1)
            try await wait { await governor.releasedKinds.count == 3 }
        } else if !holdRepair {
            let retainedDraft = try await queries.getContextEntry(id: pending.id)
            XCTAssertEqual(retainedDraft?.transcriptStatus, "needs_repair")
            XCTAssertTrue(AudioPreparationMetadata.isWindowedExcerpt(retainedDraft?.qualityFlags))
            let selection = try XCTUnwrap(WindowedExcerptAudioSelection(try XCTUnwrap(retainedDraft)))
            let playable = try await WindowedExcerptAudio.read(selection, storeID: storeID,
                queries: queries, markers: registeredAudio.markers, media: registeredAudio.media)
            XCTAssertEqual(playable, originalBytes)
            let repairPending = try await queries.getOldestRepairBatch()
            XCTAssertEqual(repairPending?.id, pending.id)
            XCTAssertEqual(repairPending?.windowedExcerpt?.rawAttempted, true)
            XCTAssertEqual(repairPending?.windowedExcerpt?.text, previewWords)
            try await runQuietRepair()
        }

        let repairInputs = await repairModel.inputs
        XCTAssertEqual(repairInputs, [raised], "The repair permit spends one inference on exactly four times the decoded PCM")
        let admittedKinds = await governor.releasedKinds
        let expectedKinds: [BackgroundProcessingKind] = publication == .afterQuietRepair
            ? [.freshTranscription, .recentTranscription, .ambientSpeech] : [.freshTranscription, .recentTranscription]
        XCTAssertEqual(admittedKinds, expectedKinds)
        if publication == .editedDuringQuietRepair {
            let edited = try await queries.getContextEntry(id: pending.id)
            XCTAssertEqual(edited?.text, manual)
            let full = try await queries.getContextBatchEntries(batchAudioPath: pending.audioPath)
            XCTAssertTrue(full.isEmpty)
            return
        }
        let pendingCount = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pendingCount, 0)
        let currentBytes = try Data(contentsOf: root.appendingPathComponent(pending.audioPath))
        XCTAssertEqual(currentBytes, originalBytes)

        let verifiedBytes = try await registeredAudio.media.verifiedBytes(for: manifest)
        XCTAssertEqual(verifiedBytes, originalBytes)
        let fullRows = try await queries.getContextBatchEntries(batchAudioPath: pending.audioPath)
        if outcome == .better {
            XCTAssertEqual(fullRows.map(\.text), [finishedWords])
            XCTAssertEqual(fullRows.map(\.audioVariant), ["quietVoice"])
            XCTAssertEqual(fullRows.first?.batchAudioPath, pending.audioPath)
            let replacedDraft = try await queries.getContextEntry(id: pending.id)
            XCTAssertNil(replacedDraft)
        } else {
            XCTAssertTrue(fullRows.isEmpty)
            let retained = try await queries.getContextEntry(id: pending.id)
            XCTAssertEqual(retained?.text, previewWords)
            XCTAssertEqual(retained?.transcriptStatus, "needs_review")
            XCTAssertEqual(retained?.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
            let hits = try await queries.searchTranscriptions(query: previewWords)
            XCTAssertEqual(hits.map(\.id), [pending.id])
            let retainedSelection = try XCTUnwrap(WindowedExcerptAudioSelection(try XCTUnwrap(retained)))
            let playback = try await WindowedExcerptAudio.read(retainedSelection, storeID: storeID,
                queries: queries, markers: registeredAudio.markers, media: registeredAudio.media)
            XCTAssertEqual(playback, originalBytes)
            let reviewable = try await queries.getCompanionFirstPassEntries(batchAudioPath: pending.audioPath)
            XCTAssertEqual(reviewable.map(\.id), [pending.id], "An unchanged or worse reading still leaves the excerpt available for review")
        }
    }

    func testSubmittedWindowCanReachBothTracksAfterShortRecordingFlush() async throws {
        try await exerciseLateWindow(.microphone, outcome: .publish)
        try await exerciseLateWindow(.system, outcome: .publish)
        try await exerciseLateWindow(.microphone, outcome: .failedQuality)
    }

    #if DEBUG
    func testRecoveryPCMQualityCanFailOrWinBeforeTheLateWindow() async throws {
        try await exerciseLateWindow(.microphone, outcome: .failedQuality, forceRecoveryPCM: true)
        try await exerciseLateWindow(.system, outcome: .quality, forceRecoveryPCM: true)
    }
    #endif

    func testLatePublicationExpiresOrLosesOriginalPermissionAndStopsJoined() async throws {
        for outcome in [LateOutcome.expired, .optOut, .stop, .outputRevoked] {
            try await exerciseLateWindow(.system, outcome: outcome)
        }
    }

    func testFullQualityEditsExclusionsDeletionAndReplacedAACDefeatLateWindow() async throws {
        for outcome in [LateOutcome.quality, .edited, .excluded, .deleted, .replaced] {
            try await exerciseLateWindow(.microphone, outcome: outcome)
        }
    }

    func testContinuousTracksKeepLateWindowWithFirstOfThreeOverlappingRecordings() async throws {
        for source in [AudioSource.microphone, .system] { try await continuingRecording(source) }
    }

    private func continuingRecording(_ source: AudioSource) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(databasePath: root.appendingPathComponent("test.db").path)
        try await db.initialize()
        let pointer = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer)), storeID = try await db.activityStoreID()
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID })
        let media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID })
        let ledger = WindowedRecordingExcerpts(storeID: storeID)
        let released = AsyncStream<Void>.makeStream(), captures = ExcerptRecordingLog()
        let model = ExcerptModel("Juniper opening", next: "Apricot later", first: { for await _ in released.stream {} })
        let local = LocalWindowedPreviewRecognizer(service: model, governor: ExcerptGovernor(open: true), source: source, windowFrames: 8_000)
        let live = LiveTranscriptionController(savedWindows: ledger, changed: {}, makeSystemRecognizer: { ExcerptRefused() },
            makeWindowedRecognizer: { local }, makeMicrophoneWindowedRecognizer: { local }, makeRecognizer: {
                if source == .microphone { return ExcerptRefused() }; return ExcerptNative()
            })
        let manager = AudioProcessingManager(transcriptionService: MockTranscriptionService(), transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), governor: ExcerptGovernor(open: false), config: .init(maxBufferDuration: 15))
        _ = await manager.setPersistedBatchRegistration { try await media.register($0) }
        _ = await manager.setWindowedExcerptProvider(late: { recording, pcm in
            captures.add(recording)
            return ledger.awaitWindow(for: recording, originalPCM: pcm)
        }) { ledger.take(for: $0, originalPCM: $1) }
        await live.setSystemAudioEnabled(source == .system); await live.setEnabled(true); await live.setRecording(true)
        let stream = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { await manager.startProcessing(audioStream: stream.stream) }
        do {
            try await wait { await live.snapshot().sources[source]?.state == .windowedPreview }
            let output = NativeMutationFence(), origin = Date(), ids = (UUID(), UUID())
            for i in 0..<90 {
                let frame = packet(source, start: Int64(i * 8_000), origin: origin, ids: ids, output: output)
                let speech = i == 24 || i == 74
                let replay = CapturedAudio(timestamp: frame.timestamp, audioData: speech ? frame.audioData : Data(count: frame.audioData.count),
                    duration: frame.duration, source: source, sampleIdentity: frame.sampleIdentity, systemAudioAdmission: frame.systemAudioAdmission)
                live.input.offer(replay); stream.continuation.yield(replay)
                if i == 24 { try await wait { await model.inputs.count == 1 } }
                if i == 69 {
                    try await wait { captures.recordings.count == 3 }
                    XCTAssertEqual(captures.recordings.map { $0.range.source.startSample }, [0, 160_000, 320_000])
                    let early = try await queries.searchTranscriptions(query: "Juniper")
                    XCTAssertTrue(early.isEmpty, "The held window falls in the first and second fifteen-second files")
                    released.continuation.finish()
                    try await wait { try await queries.searchTranscriptions(query: "Juniper").count == 1 }
                }
                if i == 74 { try await wait { await live.snapshot().sources[source]?.spans.contains(where: { $0.text.contains("Apricot") }) == true } }
                try await Task.sleep(for: .milliseconds(2))
            }
            stream.continuation.finish(); await run.value
            let registrations = captures.recordings
            XCTAssertEqual(registrations.count, 4)
            let opening = try await queries.searchTranscriptions(query: "Juniper"), ending = try await queries.searchTranscriptions(query: "Apricot")
            XCTAssertEqual(opening.map(\.id), [registrations.first?.rawBatchID].compactMap { $0 })
            XCTAssertEqual(ending.map(\.id), [registrations.last?.rawBatchID].compactMap { $0 })
            XCTAssertEqual(opening.first?.audioPath, registrations.first?.relativePath)
            XCTAssertEqual(ending.first?.audioPath, registrations.last?.relativePath)
            let pending = try await queries.getUntranscribedBatchCount()
            XCTAssertEqual(pending, 4, "All full originals stay on the normal queue")
        } catch {
            released.continuation.finish(); stream.continuation.finish(); await manager.stopProcessing(); await run.value
            await live.close(); try await markers.close(); try await db.close(); throw error
        }
        await live.close(); try await markers.close(); try await db.close()
    }

    private enum LateOutcome { case publish, failedQuality, expired, optOut, stop, outputRevoked, quality, edited, excluded, deleted, replaced }

    private func exerciseLateWindow(_ source: AudioSource, outcome: LateOutcome, forceRecoveryPCM: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let db = DatabaseManager(databasePath: root.appendingPathComponent("test.db").path)
        try await db.initialize()
        let pointer = await db.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(pointer))
        let storeID = try await db.activityStoreID()
        let registeredAudio = ExcerptRegisteredAudio(root: root, storeID: storeID, database: db)
        let ledger = WindowedRecordingExcerpts(storeID: storeID, enabled: true, lifetime: outcome == .expired ? 0.3 : 60)
        let released = AsyncStream<Void>.makeStream()
        let model = ExcerptModel("Juniper window", first: { for await _ in released.stream {} })
        let local = LocalWindowedPreviewRecognizer(service: model, governor: ExcerptGovernor(open: true), source: source, windowFrames: 8_000)
        let live = LiveTranscriptionController(savedWindows: ledger, changed: {}, makeSystemRecognizer: { ExcerptRefused() },
            makeWindowedRecognizer: { local }, makeMicrophoneWindowedRecognizer: { local }, makeRecognizer: {
                if source == .microphone { return ExcerptRefused() }; return ExcerptNative()
            })
        let qualityGovernor = ExcerptGovernor(open: false), qualityRelease = AsyncStream<Void>.makeStream()
        let quality = ExcerptModel("Confirmed full recording delivery today.", fail: outcome == .failedQuality, first: {
            if outcome == .failedQuality { for await _ in qualityRelease.stream {} }
        })
        let writer = AudioSegmentWriter(storageRoot: root)
        #if DEBUG
        if forceRecoveryPCM { await writer.simulateUnsupportedAACForTesting() }
        #endif
        let manager = AudioProcessingManager(transcriptionService: quality,
            transcriptionQueries: queries, audioWriter: writer, governor: qualityGovernor,
            config: .init(maxBufferDuration: [.quality, .failedQuality].contains(outcome) ? 0.5 : 2))
        await manager.setWindowedQualityReader(registeredAudio.qualityReader(queries))
        let registration = await manager.setPersistedBatchRegistration { try await registeredAudio.media.register($0) }
        XCTAssertTrue(registration)
        let captured = OSAllocatedUnfairLock(initialState: Optional<Bool>.none)
        let installed = await manager.setWindowedExcerptProvider(when: { ledger.isEnabled }, late: { recording, pcm in
            let pending = ledger.awaitWindow(for: recording, originalPCM: pcm)
            captured.withLock { if $0 == nil { $0 = pending != nil } }
            return pending
        }) { ledger.take(for: $0, originalPCM: $1) }
        XCTAssertTrue(installed)
        await live.setSystemAudioEnabled(source == .system)
        await live.setEnabled(true); await live.setRecording(true)
        let stream = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { await manager.startProcessing(audioStream: stream.stream) }
        do {
            try await wait { await live.snapshot().sources[source]?.state == .windowedPreview }
            let output = NativeMutationFence(), origin = Date()
            let sound = packet(source, start: 0, origin: origin, ids: (UUID(), UUID()), output: output)
            live.input.offer(sound)
            try await wait { await model.inputs.count == 1 }
            stream.continuation.yield(sound)
            if ![.quality, .failedQuality].contains(outcome) { stream.continuation.finish() } // Natural short flush with live permission.
            // An unregistered recording never submits a window. Use the bounded wait
            // so the catch path can release the model and join both streams.
            try await wait { captured.withLock { $0 != nil } }
            let waiting = captured.withLock { $0 }
            XCTAssertEqual(waiting, true, "The actual submitted window matched the original PCM before inference finished")
            let original = try await queries.getOldestUntranscribedBatch()
            let row = try XCTUnwrap(original)
            if forceRecoveryPCM {
                XCTAssertTrue(AudioRecoveryPath.isRecording(row.audioPath), source.rawValue)
            }
            let noEarlyWords = try await queries.searchTranscriptions(query: "Juniper")
            XCTAssertTrue(noEarlyWords.isEmpty)
            switch outcome {
            case .publish: break
            case .failedQuality:
                await qualityGovernor.grant(1)
                try await wait { await quality.inputs.count == 1 }
                released.continuation.finish()
                try await wait { await live.snapshot().sources[source]?.spans.contains(where: { $0.text == "Juniper window" }) == true }
                try await wait { try await !queries.searchTranscriptions(query: "Juniper").isEmpty }
                qualityRelease.continuation.finish()
                try await wait { try await !queries.searchTranscriptions(query: "Juniper").isEmpty }
            case .expired: try await Task.sleep(for: .milliseconds(350))
            case .optOut: ledger.setEnabled(false); await live.useSavedWindows(ledger); ledger.setEnabled(true); await live.useSavedWindows(ledger)
            case .stop: await manager.stopProcessing()
            case .outputRevoked: output.invalidate()
            case .quality:
                await qualityGovernor.grant(1)
                try await wait { try await !queries.searchTranscriptions(query: "delivery").isEmpty }
            case .edited: try await queries.updateTranscriptionText(id: row.id, text: "Manual correction")
            case .excluded: _ = try await db.holdFiveMinutesOfAudio(id: UUID(), clickedAt: origin.addingTimeInterval(0.5))
            case .deleted: _ = try await queries.deleteTranscription(id: row.id)
            case .replaced:
                let file = root.appendingPathComponent(row.audioPath)
                let sameBytes = try Data(contentsOf: file)
                try sameBytes.write(to: file, options: .atomic)
            }
            released.continuation.finish()
            stream.continuation.finish()
            await run.value
            if forceRecoveryPCM {
                let firstQualityInput = await quality.inputs.first
                XCTAssertEqual(firstQualityInput, sound.audioData)
            }
            let hits = try await queries.searchTranscriptions(query: "Juniper")
            if outcome == .publish || outcome == .failedQuality {
                XCTAssertEqual(hits.count, 1)
                let hit = try XCTUnwrap(hits.first)
                XCTAssertEqual(hit.id, row.id); XCTAssertEqual(hit.audioPath, row.audioPath); XCTAssertEqual(hit.source, source)
                XCTAssertEqual(hit.qualityFlags, AudioPreparationMetadata.windowedExcerpt); XCTAssertEqual(hit.transcriptStatus, "pending")
                let originalPCM = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(row.audioPath)).data
                XCTAssertEqual(originalPCM.count, sound.audioData.count)
            } else {
                XCTAssertTrue(hits.isEmpty, "Late words must not reappear after \(outcome)")
            }
        } catch {
            qualityRelease.continuation.finish(); released.continuation.finish(); stream.continuation.finish(); await manager.stopProcessing(); await run.value
            await live.close(); try await registeredAudio.markers.close(); try await db.close(); throw error
        }
        await live.close(); try await registeredAudio.markers.close(); try await db.close()
    }

    private func packet(_ source: AudioSource, start: Int64, origin: Date, ids: (UUID, UUID), output: NativeMutationFence) -> CapturedAudio {
        let frequencies = source == .system ? 0.09 : 0.12
        let values = (0..<8_000).map { Int16(6_000 * sin(Double($0) * frequencies)) }
        return .init(timestamp: origin.addingTimeInterval(Double(start) / 16_000),
            audioData: values.withUnsafeBytes { Data($0) }, duration: 0.5, source: source,
            sampleIdentity: .init(recordingGeneration: ids.0, continuityID: ids.1, startSample: start,
                sampleCount: 8_000, sampleRate: 16_000, approximateOrigin: origin),
            systemAudioAdmission: source == .system ? output : nil)
    }

    private func wait(_ condition: () async throws -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(6))
        while ContinuousClock.now < end {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw ExcerptTestError.timeout
    }
}

private enum ExcerptTestError: Error { case timeout }

private struct ExcerptRegisteredAudio: Sendable {
    let markers: TimelineMarkerService
    let media: MarkerAudioMediaService
    private let storeID: UUID
    let privacy: AudioPrivacyOutput

    init(root: URL, storeID: UUID, database: DatabaseManager) {
        self.storeID = storeID
        let privacy = AudioPrivacyOutput()
        self.privacy = privacy
        let markers = TimelineMarkerService(storageRoot: root, nativeStoreID: { storeID },
            privacyWindows: { from, to in try await database.audioPrivacyIntervals(from: from, to: to) },
            privacyFence: { try privacy.permit() })
        self.markers = markers
        self.media = MarkerAudioMediaService(storageRoot: root, markers: markers, nativeStoreID: { storeID },
            output: privacy, check: { try await database.requireAudioPrivacyAccess(to: $0) },
            registerClock: { try await database.registerAudioPrivacyClock($0) })
    }

    func qualityReader(_ queries: AudioTranscriptionQueries) -> WindowedExcerptQualityReader {
        WindowedExcerptQualityReader(agreement: privacy.readingAgreement, privacyPermit: { try privacy.permit() },
            registeredOriginal: { path in
                let permit = try privacy.permit()
                let present = try await markers.audioManifest(relativePath: path, recordMetrics: false) != nil
                return try permit.withAdmission { present }
            }) { batch in
                try await WindowedExcerptAudio.readRegistered(batch, storeID: storeID, queries: queries,
                    markers: markers, media: media)
            }
    }
}

private actor ExcerptPressure {
    private var time = 0.0
    private(set) var usage = ResourceUsageSnapshot.unavailable
    func set(_ value: Bool) {
        time += 1
        usage = .init(sampleUptime: time, systemFiveSecondCPUPercent: value ? 90 : 65, isCurrent: true)
    }
}
private actor ExcerptRefused: VoiceRecognitionProtocol {
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        throw VoiceRecognitionError.missingAssets
    }
}
private actor ExcerptModel: TranscriptionProtocol {
    private let text: String
    private let next: String?
    private let fail: Bool
    private let language: String?
    private(set) var inputs: [Data] = []
    private let first: (@Sendable () async -> Void)?
    private let second: (@Sendable () async -> Void)?
    private let recognize: (@Sendable (Data) -> String)?
    init(_ text: String, language: String? = "en", next: String? = nil, fail: Bool = false,
         recognize: (@Sendable (Data) -> String)? = nil,
         second: (@Sendable () async -> Void)? = nil, first: (@Sendable () async -> Void)? = nil) {
        self.text = text; self.language = language; self.next = next; self.fail = fail; self.first = first; self.second = second
        self.recognize = recognize
    }
    func initialize() {}
    func cleanup() {}
    func transcribe(_ audioData: Data) throws -> TranscriptionResult { throw ExcerptTestError.timeout }
    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        inputs.append(pcm)
        if inputs.count == 1 { await first?() }
        if inputs.count == 2 { await second?() }
        if fail { throw ExcerptTestError.timeout }
        let recognized = recognize?(pcm) ?? (inputs.count == 1 ? text : (next ?? text))
        return .init(text: recognized, words: [], language: language, duration: Double(pcm.count) / 32_000)
    }
}
private actor ClosingExcerptSmall: TranscriptionProtocol {
    private let fullText: String
    private let shortText: String
    private(set) var inputs: [Data] = []

    init(fullText: String, shortText: String) {
        self.fullText = fullText
        self.shortText = shortText
    }

    func initialize() {}
    func cleanup() {}
    func transcribe(_ audioData: Data) throws -> TranscriptionResult { throw ExcerptTestError.timeout }
    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?) throws -> DetailedTranscriptionResult {
        throw ExcerptTestError.timeout
    }

    func transcribeWithTimestamps(_ pcm: Data, wordLevel: Bool, initialPrompt: String?,
                                  languageHint: String?) throws -> DetailedTranscriptionResult {
        inputs.append(pcm)
        let full = pcm.count == 480_000
        XCTAssertEqual(pcm.count, full ? 480_000 : 192_000)
        XCTAssertEqual(wordLevel, full)
        XCTAssertEqual(languageHint, "en")
        XCTAssertNil(initialPrompt)
        let words: [TranscriptionWord] = full ? fullText.split(separator: " ").enumerated().map { index, word in
            let start = index < 4 ? 0.02 + Double(index) * 0.1 : 11.03 + Double(index - 4) * 0.145
            return TranscriptionWord(word: String(word), start: start, end: start + 0.07, confidence: 0.96)
        } : []
        return .init(text: full ? fullText : shortText, words: words, language: "en",
            duration: Double(pcm.count) / 32_000, wordTimingCoverage: full ? .complete : .unavailable,
            whisperArchitecture: .small, hasUnpromptedSmallSpeech: true)
    }
}

private actor ExcerptGovernor: BackgroundProcessingProtocol {
    private let open: Bool
    private var available = 0
    private var acquiredKind: BackgroundProcessingKind?
    private(set) var requestedKind: BackgroundProcessingKind?
    private(set) var releasedKinds: [BackgroundProcessingKind] = []
    init(open: Bool) { self.open = open }
    func grant(_ count: Int) { available += count }
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        requestedKind = kind
        defer { requestedKind = nil }
        while !open, available == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try Task.checkCancellation()
        if !open {
            available -= 1
            acquiredKind = kind
        }
        return .init(threadCount: 1)
    }
    func release(_ permit: BackgroundProcessingPermit) {
        if let kind = acquiredKind {
            releasedKinds.append(kind)
            acquiredKind = nil
        }
    }
}

private actor ExcerptNative: VoiceRecognitionProtocol {
    private(set) var starts = 0
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        starts += 1
        try await receive(.ready)
        for await _ in input { try Task.checkCancellation() }
    }
}

private extension WindowedRecordingExcerpts {
    func receive(_ update: VoiceRecognitionUpdate, pcm: Data, source: AudioSource, lane: NativeMutationFence, output: NativeMutationFence?) {
        let finish = submit(identity: update.source, samples: update.startSample..<update.endSample,
                            pcm: pcm, source: source, lane: lane, output: output)
        finish?(update)
    }
}

private final class ExcerptRecordingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [NativeFirstPassBatch] = []
    var recordings: [NativeFirstPassBatch] { lock.withLock { items } }
    func add(_ item: NativeFirstPassBatch) { lock.withLock { items.append(item) } }
}
