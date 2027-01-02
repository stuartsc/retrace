import Foundation
import XCTest
import Database
import Processing
import Shared
import Storage
@testable import App

final class RollingLiveSpeechRecognizerTests: XCTestCase {
    func testHeldNativePreparationPreservesSmallPacketsAndTheirClocks() async throws {
        let release = AsyncStream<Void>.makeStream()
        let native = WarmupRecognizer(release: release.stream)
        let recognizer = RollingLiveSpeechRecognizer(warmup: LiveSpeechWarmupGate(), makeRecognizer: { native })
        let generation = UUID(), continuity = UUID(), origin = Date(), grant = NativeMutationFence()
        let frames: Int64 = 171
        let packets: [CapturedAudio] = (0..<250).map { index in
            let start = Int64(index) * frames
            let nanos = UInt64(start) * 62_500
            return .init(timestamp: origin.addingTimeInterval(Double(start) / 16_000),
                audioData: Data(repeating: UInt8(index), count: Int(frames) * 2), duration: Double(frames) / 16_000,
                source: .system, sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity,
                    startSample: start, sampleCount: frames, sampleRate: 16_000, approximateOrigin: origin),
                clockAnchor: .init(sampleContinuousNanos: nanos, callbackContinuousNanos: nanos + 500,
                    uncertaintyNanos: 500, nativePresentationValue: start, nativePresentationTimescale: 16_000,
                    nativeSampleRate: 16_000, nativeFrameCount: Int(frames)), systemAudioAdmission: grant)
        }
        let feed = WarmupAudioFeed(packets)
        let input = AsyncStream(unfolding: { await feed.next() })
        let run = Task { try await recognizer.run(input: input) { _ in } }
        defer { release.continuation.finish(); run.cancel() }
        try await wait { await feed.exhausted }
        release.continuation.finish()
        try await run.value

        let received = await native.packets
        XCTAssertEqual(received.map(\.id), packets.map(\.id))
        XCTAssertEqual(received.map(\.sampleIdentity), packets.map(\.sampleIdentity))
        XCTAssertEqual(received.map(\.clockAnchor), packets.map(\.clockAnchor))
        XCTAssertTrue(received.allSatisfy { $0.systemAudioAdmission === grant })
    }

    func testInboxRejectsOversizedBacklogAndDiscardsOnShutdown() async {
        let inbox = LiveSpeechInbox()
        let ids = (UUID(), UUID(), Date())
        for index in 0..<300 {
            let frame = packet(Int64(index * 160), ids: ids)
            XCTAssertTrue(inbox.offer(frame, frames: 160))
        }
        XCTAssertFalse(inbox.offer(packet(48_000, ids: ids), frames: 160))
        inbox.finish(discard: true)
        var iterator = inbox.stream().makeAsyncIterator()
        let afterShutdown = await iterator.next()
        XCTAssertNil(afterShutdown)
    }

    #if DEBUG
    func testRunningMicrophoneRecogniserDrainsTwoSecondsInOrder() async throws {
        let packets = microphonePackets(221)
        let end = try XCTUnwrap(packets.last?.sampleIdentity).endSample
        try await withStalledPreview(through: end) { live, native, release, forwarded in
            let opening = try XCTUnwrap(packets.first)
            live.input.offer(opening)
            _ = try await waitForPreview(live, "opening word") { $0.spans.map(\.text) == ["opening"] }
            try await offerWhileStalled(packets.dropFirst(), to: live, forwarded: forwarded)

            let queued = await native.received
            XCTAssertEqual(queued.map(\.id), [opening.id], "The running recogniser must still be held after its first result")
            release.finish()

            let preview = try await waitForPreview(live, "the full drained preview") { $0.spans.last?.endSample == end }
            let received = await native.received
            XCTAssertEqual(received.map(\.id), packets.map(\.id))
            XCTAssertEqual(received.map(\.sampleIdentity), packets.map(\.sampleIdentity))
            XCTAssertEqual(received.map(\.clockAnchor), packets.map(\.clockAnchor))
            XCTAssertEqual(received.map(\.timestamp), packets.map(\.timestamp))
            XCTAssertEqual(received.map(\.audioData), packets.map(\.audioData))
            XCTAssertEqual(preview.state, .listening)
            XCTAssertEqual(preview.spans.map(\.text), ["opening", "continuation"])
            XCTAssertEqual(preview.spans.map(\.startSample), [0, 170])
            XCTAssertEqual(preview.spans.map(\.endSample), [170, end])
        }
    }

    func testRunningMicrophoneOverflowClearsPreviewAndRestartsWhileOriginalIsSaved() async throws {
        let packets = microphonePackets(283)
        let first = try XCTUnwrap(packets.first), crossing = try XCTUnwrap(packets.last)
        let identity = try XCTUnwrap(first.sampleIdentity), threshold = try XCTUnwrap(crossing.sampleIdentity)
        XCTAssertLessThanOrEqual(threshold.startSample - identity.endSample, 48_000)
        XCTAssertGreaterThan(threshold.endSample - identity.endSample, 48_000)
        let originals = AudioPipelineBufferPolicy.makeStream()
        defer { originals.continuation.finish() }

        try await withStalledPreview(through: nil) { live, native, _, forwarded in
            func offerOriginal(_ packet: CapturedAudio) {
                if case .enqueued = originals.continuation.yield(packet) { return }
                XCTFail("The recording feed must accept every original packet")
            }
            offerOriginal(first)
            live.input.offer(first)
            _ = try await waitForPreview(live, "opening word") { $0.spans.map(\.text) == ["opening"] }
            let pending = packets.dropFirst().dropLast()
            pending.forEach(offerOriginal)
            try await offerWhileStalled(pending, to: live, forwarded: forwarded)
            let listening = await live.snapshot()
            XCTAssertEqual(listening.state, .listening)
            offerOriginal(crossing)
            live.input.offer(crossing)

            let interrupted = try await waitForPreview(live, "the sample-budget interruption") { $0.state == .interrupted }
            XCTAssertTrue(interrupted.spans.isEmpty, "Preview words from the interrupted session must be cleared")
            XCTAssertFalse(live.input.microphone.didDrop, "This must overflow inside the recogniser, after ingress")
            let discarded = await native.received
            XCTAssertEqual(discarded.map(\.id), [first.id])

            let fresh = try XCTUnwrap(microphonePackets(1, generation: identity.recordingGeneration).first)
            let freshIdentity = try XCTUnwrap(fresh.sampleIdentity)
            live.input.offer(fresh)
            let recovered = try await waitForPreview(live, "the restarted preview") { $0.spans.first?.source == freshIdentity }
            XCTAssertEqual(recovered.state, .listening)
            XCTAssertEqual(recovered.spans.map(\.text), ["recovered"])
            XCTAssertEqual(recovered.spans.flatMap(\.tokens).map(\.text), ["recovered"])
            let attempts = await native.attempts
            XCTAssertEqual(attempts, 2)
        }

        originals.continuation.finish()
        let savedIdentity = LiveAudioSampleIdentity(recordingGeneration: identity.recordingGeneration,
            continuityID: identity.continuityID, startSample: 0, sampleCount: threshold.endSample,
            sampleRate: 16_000, approximateOrigin: identity.approximateOrigin)
        try await assertOriginalIsSaved(originals.stream, identity: savedIdentity)
    }

    func testSameMicrophoneRouteSavesSearchableNativeDraftAfterOverflowAndSustainedHostPressure() async throws {
        try await assertSameMicrophoneRouteSavesNativeDraft(delayingAcknowledgement: false)
    }

    func testLateMicrophoneAcknowledgementSavesExactOriginalWithOlderPendingRecordings() async throws {
        try await assertSameMicrophoneRouteSavesNativeDraft(delayingAcknowledgement: true)
    }

    private func assertSameMicrophoneRouteSavesNativeDraft(delayingAcknowledgement: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-overflow-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let services = ServiceContainer(databasePath: root.appendingPathComponent("test.db").path,
            storageConfig: .init(storageRootPath: root.path))
        let database = await services.database
        try await database.initialize()
        addTeardownBlock { try await database.close() }
        let connection = await database.getConnection()
        let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        let backlogCount = delayingAcknowledgement ? 500 : 0
        let backlogStart = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        for index in 0..<backlogCount {
            let start = backlogStart.addingTimeInterval(Double(index * 15))
            _ = try await queries.insertRawBatch(startTime: start, endTime: start.addingTimeInterval(15),
                source: .microphone, audioPath: "audio/batch_backlog_\(index).m4a", audioSize: 1)
        }
        let adapter = DataAdapter(retraceConnection: try await database.makeRecallReadConnection(),
            retraceConfig: .init(dateFormatter: nil, storageRoot: root.path, source: .native, cutoffDate: nil),
            retraceImageExtractor: HEVCStorageExtractor(storageRoot: root.path), database: database)
        try await adapter.initialize()
        addTeardownBlock { await adapter.shutdown() }
        await services.installTranscriptCommandTestAdapter(adapter)
        let coordinator = AppCoordinator(services: services)

        let release = AsyncStream<Void>.makeStream()
        let forwarded = AsyncStream<Int64>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let drained = AsyncStream<Int64>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pressure = PreviewRecoveryPressure()
        let native = PressureRecoveryMicrophone(release: release.stream, drained: drained.continuation,
            delayingAcknowledgement: delayingAcknowledgement)
        let live = LiveTranscriptionController(cpuUsage: { await pressure.usage },
            sourceIdleTimeout: .seconds(60), changed: {}, makeRecognizer: { native })
        addTeardownBlock {
            release.continuation.finish()
            forwarded.continuation.finish()
            drained.continuation.finish()
            await live.close()
        }
        await live.setForwardCheckpointForTesting { _ = forwarded.continuation.yield($0) }
        await live.setNativeFirstPassEnabled(true)
        await live.setEnabled(true)
        await live.setRecording(true)

        let originals = AudioPipelineBufferPolicy.makeStream()
        let receipts = AsyncStream<PersistedAudioBatchReceipt>.makeStream()
        let nativeLookups = AsyncStream<PreviewRecoveryLookup>.makeStream()
        let commits = AsyncStream<CommittedAudioBatchReceipt>.makeStream()
        let batchFrames: Int64 = 15 * 16_000
        let shift: Int64 = 10 * 16_000
        // Both recordings include the five-second overlap. The new analyser
        // is healthy from the start of the second window. The first window
        // still lacks complete coverage and cannot publish a guessed draft.
        let transcriber = PreviewRecoveryTranscriber()
        let manager = AudioProcessingManager(transcriptionService: transcriber,
            transcriptionQueries: queries, audioWriter: AudioSegmentWriter(storageRoot: root),
            governor: PreviewStallRecordingGovernor(), config: .init(),
            onPersistedBatch: { _ = receipts.continuation.yield($0) })
        let registered = await manager.setNativeDraftProvider { proof in
            let reply = try await live.firstPassReply(for: proof)
            _ = nativeLookups.continuation.yield(.init(proof: proof, reply: reply))
            return reply
        }
        XCTAssertTrue(registered)
        let observesCommits = await manager.setCommittedBatchHandler { _ = commits.continuation.yield($0) }
        XCTAssertTrue(observesCommits)
        let recording = Task { await manager.startProcessing(audioStream: originals.stream) }
        addTeardownBlock {
            originals.continuation.finish()
            await manager.stopProcessing()
            await recording.value
            receipts.continuation.finish()
            nativeLookups.continuation.finish()
            commits.continuation.finish()
        }

        let overflowing = microphonePackets(283)
        let opening = try XCTUnwrap(overflowing.first)
        let identity = try XCTUnwrap(opening.sampleIdentity)
        let route = try XCTUnwrap(opening.microphoneRouteAdmission)
        let crossing = try XCTUnwrap(overflowing.last)
        let crossingIdentity = try XCTUnwrap(crossing.sampleIdentity)
        XCTAssertLessThanOrEqual(crossingIdentity.startSample - identity.endSample, LiveSpeechInbox.frameLimit)
        XCTAssertGreaterThan(crossingIdentity.endSample - identity.endSample, LiveSpeechInbox.frameLimit)
        func packets(from start: Int64, to end: Int64) -> [CapturedAudio] {
            stride(from: start, to: end, by: 160).map { offset in
                microphonePacket(start: offset, frames: min(160, end - offset), origin: identity.approximateOrigin,
                    generation: identity.recordingGeneration, continuity: identity.continuityID, route: route, value: 37)
            }
        }
        func save(_ packet: CapturedAudio) {
            if case .enqueued = originals.continuation.yield(packet) { return }
            XCTFail("The original capture stream must keep every packet")
        }
        func capture(_ packet: CapturedAudio) {
            live.input.offer(packet)
            save(packet)
        }

        _ = try await waitForPreview(live, "initial listening") { $0.state == .listening }
        capture(opening)
        _ = try await waitForPreview(live, "interrupted batch's opening words") { $0.text == "Amber guess" }
        try await offerWhileStalled(overflowing.dropFirst().dropLast(), to: live, forwarded: forwarded.stream, save: save)
        capture(crossing)
        let overflow = try await waitForPreview(live, "recogniser inbox overflow") { $0.state == .interrupted }
        XCTAssertTrue(overflow.spans.isEmpty)
        XCTAssertFalse(live.input.microphone.didDrop)
        let drainedBeforeOverflow = await native.initialInput
        XCTAssertEqual(drainedBeforeOverflow.map(\.id), [opening.id])

        let underLoad = packets(from: crossingIdentity.endSample, to: shift)
        capture(try XCTUnwrap(underLoad.first))
        _ = try await waitForPreview(live, "same-route restart before host load") { $0.text == "Violet guess" }
        for _ in 0..<10 {
            await pressure.sample(busy: true)
            await live.checkConditions()
        }
        let briefLoad = await live.snapshot()
        XCTAssertEqual(briefLoad.state, .listening)
        await pressure.sample(busy: true)
        await live.checkConditions()
        let sustainedLoad = await live.snapshot()
        XCTAssertEqual(sustainedLoad.state, .resourcePressure)
        XCTAssertTrue(sustainedLoad.spans.isEmpty)
        let stillRunning = await native.running
        XCTAssertFalse(stillRunning)
        underLoad.dropFirst().forEach(capture)
        await pressure.sample(busy: false)
        await live.checkConditions()
        _ = try await waitForPreview(live, "host pressure recovery") { $0.state == .listening }
        let overlap = packets(from: shift, to: batchFrames)
        try await offerWhileStalled(overlap[...], to: live, forwarded: forwarded.stream, drained: drained.stream, save: save)

        let interrupted = try await waitFor(receipts.stream, "interrupted raw recording") { $0.source == .microphone }
        let rejected = try await waitFor(nativeLookups.stream, "native lookup for interrupted recording") { $0.proof.rawBatchID == interrupted.rawBatchID }
        guard case .immediate(nil) = rejected.reply else {
            return XCTFail("Incomplete microphone coverage must not supply or await a draft")
        }
        try assertSavedWindow(interrupted, start: 0, frames: batchFrames, continuing: identity)

        let remainder = packets(from: batchFrames, to: shift + batchFrames)
        // Let the analyser consume the exact boundary before its original is
        // registered, so an input-pending retry cannot mask an extra request.
        try await offerWhileStalled(remainder.dropLast(), to: live, forwarded: forwarded.stream, drained: drained.stream, save: save)
        let last = try XCTUnwrap(remainder.last)
        try await offerWhileStalled(remainder.suffix(1), to: live, forwarded: forwarded.stream, drained: drained.stream)
        save(last)
        let recovered = try await waitFor(receipts.stream, "recovered raw recording") { $0.rawBatchID != interrupted.rawBatchID }
        try assertSavedWindow(recovered, start: shift, frames: batchFrames, continuing: identity)
        let originalBytes = try Data(contentsOf: recovered.fileURL)
        let lookup = try await waitFor(nativeLookups.stream, "native lookup for recovered recording") { $0.proof.rawBatchID == recovered.rawBatchID }
        XCTAssertEqual(lookup.proof.relativePath, recovered.relativePath)
        XCTAssertEqual(lookup.proof.source, .microphone)
        XCTAssertEqual([lookup.proof.range], recovered.sourceRanges)
        if delayingAcknowledgement {
            guard case .pending = lookup.reply else { return XCTFail("Expected the provider to await an ordered acknowledgement") }
            let pending = try await queries.selectPendingAudio(.reservedFirstPass(id: recovered.rawBatchID, excluding: []))
            XCTAssertEqual(pending?.audioPath, recovered.relativePath)
            let before = try await coordinator.searchAudio(query: .init(text: "Cedar"))
            XCTAssertTrue(before.hits.isEmpty, "Final text alone must not publish the recording")
            let acknowledgements = await native.acknowledgedThrough
            XCTAssertTrue(acknowledgements.isEmpty)
            try await native.acknowledgeRecovery(duplicate: true)
        } else {
            guard case .immediate(let text?) = lookup.reply else { return XCTFail("Expected the immediate native draft") }
            XCTAssertEqual(text.text, "Cedar dispatch")
        }
        let commit = try await waitFor(commits.stream, "recovered native draft commit") { $0.relativePath == recovered.relativePath }
        XCTAssertEqual(commit.source, .microphone)
        XCTAssertEqual(commit.records.map(\.id), [recovered.rawBatchID])
        XCTAssertEqual(commit.firstPassText, "Cedar dispatch")
        XCTAssertEqual(try Data(contentsOf: recovered.fileURL), originalBytes)

        let acknowledged = await native.acknowledgedThrough
        XCTAssertEqual(acknowledged, [shift + batchFrames])
        let requests = await native.recoveredBoundaryRequests
        XCTAssertEqual(requests, [shift + batchFrames], "The ordered result must use the original request")
        let healthy = overlap + remainder
        let consumed = await native.recoveredInput
        XCTAssertEqual(consumed.map(\.id), healthy.map(\.id))
        XCTAssertEqual(consumed.map(\.sampleIdentity), healthy.map(\.sampleIdentity))
        XCTAssertEqual(consumed.map(\.clockAnchor), healthy.map(\.clockAnchor))
        XCTAssertTrue(consumed.allSatisfy { $0.microphoneRouteAdmission === route })
        let attempts = await native.attempts
        XCTAssertEqual(attempts, 3)

        let results = try await coordinator.searchAudio(query: .init(text: "Cedar"))
        XCTAssertEqual(results.hits.count, 1)
        let hit = try XCTUnwrap(results.hits.first)
        XCTAssertEqual(hit.displayText, "Cedar dispatch")
        XCTAssertEqual(hit.transcriptRevision?.provisional, true)
        let exact = try await coordinator.resolveAudioSearchHit(hit)
        XCTAssertEqual(exact.id, recovered.rawBatchID)
        XCTAssertEqual(exact.audioPath, recovered.relativePath)
        XCTAssertEqual(exact.source, .microphone)
        for word in ["Amber", "Violet"] {
            let falseWords = try await coordinator.searchAudio(query: .init(text: word))
            XCTAssertTrue(falseWords.hits.isEmpty)
        }
        let raw = try await queries.selectPendingAudio(.reservedFirstPass(id: interrupted.rawBatchID, excluding: []))
        let repair = try await queries.getOldestRepairBatch()
        XCTAssertEqual(raw?.id, interrupted.rawBatchID)
        XCTAssertEqual(raw?.audioPath, interrupted.relativePath)
        XCTAssertEqual(repair?.id, recovered.rawBatchID)
        let status = try await queries.getPendingAudioSummary()
        XCTAssertEqual(status.pendingCountLowerBound, backlogCount + 1)
        XCTAssertEqual(status.repairCountLowerBound, 1)

        await manager.stopProcessing()
        await recording.value
        commits.continuation.finish()
        for await extra in commits.stream {
            XCTFail("Unexpected second native draft commit for \(extra.relativePath)")
        }
        let inferenceCalls = await transcriber.inferenceCalls
        XCTAssertEqual(inferenceCalls, 0)
    }

    private func assertSavedWindow(_ receipt: PersistedAudioBatchReceipt, start: Int64, frames: Int64,
                                   continuing identity: LiveAudioSampleIdentity) throws {
        let range = LiveAudioSampleIdentity(recordingGeneration: identity.recordingGeneration, continuityID: identity.continuityID,
            startSample: start, sampleCount: frames, sampleRate: identity.sampleRate, approximateOrigin: identity.approximateOrigin)
        XCTAssertEqual(receipt.frameCount, frames)
        XCTAssertFalse(receipt.sourceMappingIncomplete)
        XCTAssertEqual(receipt.sourceRanges, [.init(source: range, batchStartSample: 0)])
        XCTAssertGreaterThan(receipt.fileSize, 0)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: receipt.fileURL)
        XCTAssertEqual(decoded.data.count, Int(frames) * 2)
    }

    private func withStalledPreview(through end: Int64?,
        _ body: (LiveTranscriptionController, StalledMicrophoneRecogniser, AsyncStream<Void>.Continuation, AsyncStream<Int64>) async throws -> Void
    ) async throws {
        let release = AsyncStream<Void>.makeStream()
        let forwarded = AsyncStream<Int64>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let native = StalledMicrophoneRecogniser(release: release.stream, end: end)
        let live = LiveTranscriptionController(sourceIdleTimeout: .seconds(60), changed: {}, makeRecognizer: { native })
        await live.setForwardCheckpointForTesting { _ = forwarded.continuation.yield($0) }
        await live.setEnabled(true)
        await live.setRecording(true)
        defer { forwarded.continuation.finish() }
        do {
            _ = try await waitForPreview(live, "initial listening") { $0.state == .listening }
            try await body(live, native, release.continuation, forwarded.stream)
        } catch {
            release.continuation.finish()
            await live.close()
            throw error
        }
        release.continuation.finish()
        await live.close()
    }

    private func offerWhileStalled(_ packets: ArraySlice<CapturedAudio>, to live: LiveTranscriptionController,
                                   forwarded: AsyncStream<Int64>, drained: AsyncStream<Int64>? = nil,
                                   save: (CapturedAudio) -> Void = { _ in }) async throws {
        // Each burst fits in the upstream 128-packet FIFO. Wait for its last
        // packet to enter the native inbox before offering the next burst.
        for offset in stride(from: packets.startIndex, to: packets.endIndex, by: 110) {
            let batch = packets[offset..<min(offset + 110, packets.endIndex)]
            let end = try XCTUnwrap(batch.last?.sampleIdentity).endSample
            for packet in batch {
                live.input.offer(packet)
                save(packet)
            }
            _ = try await waitFor(forwarded, "forwarded microphone sample \(end)") { $0 == end }
            if let drained {
                _ = try await waitFor(drained, "recognised input through sample \(end)") { $0 == end }
            }
            XCTAssertFalse(live.input.microphone.didDrop)
        }
    }

    private func waitForPreview(_ live: LiveTranscriptionController, _ description: String,
                                matching: @escaping @Sendable (LiveTranscriptionSnapshot) -> Bool) async throws -> LiveTranscriptionSnapshot {
        try await waitFor(await live.updates(), description, matching: matching)
    }

    private func waitFor<Value: Sendable>(_ stream: AsyncStream<Value>, _ description: String,
                                         matching: @escaping @Sendable (Value) -> Bool) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                for await value in stream where matching(value) { return value }
                throw PreviewStallError.streamEnded(description)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw PreviewStallError.deadline(description)
            }
            defer { group.cancelAll() }
            let result = try await group.next()
            return try XCTUnwrap(result)
        }
    }

    private func microphonePackets(_ count: Int, generation: UUID = UUID()) -> [CapturedAudio] {
        let origin = Date(), continuity = UUID(), route = NativeMutationFence()
        var start: Int64 = 0
        return (0..<count).map { index in
            let frames: Int64 = index.isMultiple(of: 2) ? 170 : 171
            defer { start += frames }
            return microphonePacket(start: start, frames: frames, origin: origin, generation: generation,
                continuity: continuity, route: route, value: UInt8(truncatingIfNeeded: index + 1))
        }
    }

    private func microphonePacket(start: Int64, frames: Int64, origin: Date, generation: UUID, continuity: UUID,
                                  route: NativeMutationFence, value: UInt8) -> CapturedAudio {
        let nanos = UInt64(start) * 62_500
        return CapturedAudio(timestamp: origin.addingTimeInterval(Double(start) / 16_000),
            audioData: Data(repeating: value, count: Int(frames) * 2), duration: Double(frames) / 16_000, source: .microphone,
            sampleIdentity: .init(recordingGeneration: generation, continuityID: continuity, startSample: start,
                sampleCount: frames, sampleRate: 16_000, approximateOrigin: origin),
            clockAnchor: .init(sampleContinuousNanos: nanos, callbackContinuousNanos: nanos + 500,
                uncertaintyNanos: 500, nativePresentationValue: start, nativePresentationTimescale: 16_000,
                nativeSampleRate: 16_000, nativeFrameCount: Int(frames)), microphoneRouteAdmission: route)
    }

    private func assertOriginalIsSaved(_ stream: AsyncStream<CapturedAudio>, identity: LiveAudioSampleIdentity) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("retrace-preview-overflow-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DatabaseManager(databasePath: directory.appendingPathComponent("test.db").path)
        try await database.initialize()
        do {
            let connection = await database.getConnection()
            let queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
            let receiptStream = AsyncStream<PersistedAudioBatchReceipt>.makeStream()
            defer { receiptStream.continuation.finish() }
            let manager = AudioProcessingManager(transcriptionService: MockTranscriptionService(), transcriptionQueries: queries,
                audioWriter: AudioSegmentWriter(storageRoot: directory), governor: PreviewStallRecordingGovernor(),
                onPersistedBatch: { _ = receiptStream.continuation.yield($0) })
            await manager.startProcessing(audioStream: stream)
            receiptStream.continuation.finish()
            var receipts = receiptStream.stream.makeAsyncIterator()
            let first = await receipts.next()
            let receipt = try XCTUnwrap(first)
            let extra = await receipts.next()
            XCTAssertNil(extra)
            XCTAssertEqual(receipt.frameCount, identity.sampleCount)
            XCTAssertFalse(receipt.sourceMappingIncomplete)
            XCTAssertEqual(receipt.sourceRanges, [.init(source: identity, batchStartSample: 0)])
            XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.fileURL.path))
            XCTAssertGreaterThan(receipt.fileSize, 0)
            let row = try await queries.getOldestUntranscribedBatch()
            XCTAssertEqual(row?.id, receipt.rawBatchID)
            XCTAssertEqual(row?.audioPath, receipt.relativePath)
        } catch {
            try await database.close()
            throw error
        }
        try await database.close()
    }
    #endif

    func testForcedRolloverPublishesEachSampleRangeOnceAndRecoversSharedWarmSlot() async throws {
        let engines = HandoffEngines()
        let gate = LiveSpeechWarmupGate()
        let recognizer = RollingLiveSpeechRecognizer(warmup: gate, intervalFrames: 320,
            makeRecognizer: { engines.next() })
        let recorder = HandoffReceipt()
        let source = (UUID(), UUID(), Date())
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: pair.stream) { await recorder.record($0) } }
        defer { pair.continuation.finish(); run.cancel() }
        try await wait { await recorder.ready }
        pair.continuation.yield(packet(0, ids: source))
        try await wait { await recorder.values.count == 1 }
        pair.continuation.yield(packet(160, ids: source))
        try await wait { engines.count == 2 && engines.firstStopped }
        pair.continuation.yield(packet(320, ids: source))
        try await wait { await recorder.values.count == 3 }
        pair.continuation.finish()
        try await run.value
        let values = await recorder.values
        XCTAssertEqual(values.map(\.startSample), [0, 160, 320])
        XCTAssertEqual(values.map(\.text), ["engine 1", "engine 1", "engine 2"])
        XCTAssertNotNil(gate.acquire(), "Closing the overlapped session must release the global warm slot")
    }

    func testFirstRolloverFlagWaitsForSpeechAndKeepsCueEvents() async throws {
        let cues = ["…", "[blank_audio]", "(applause)"]
        let engines = HandoffEngines(cuesAfterHandoff: cues)
        let recognizer = RollingLiveSpeechRecognizer(warmup: LiveSpeechWarmupGate(), intervalFrames: 320,
            makeRecognizer: { engines.next() })
        let recorder = HandoffReceipt(), source = (UUID(), UUID(), Date())
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: pair.stream) { await recorder.record($0) } }
        defer { pair.continuation.finish(); run.cancel() }
        try await wait { await recorder.ready }
        pair.continuation.yield(packet(0, ids: source))
        try await wait { await recorder.values.count == 1 }
        pair.continuation.yield(packet(160, ids: source))
        try await wait { engines.count == 2 && engines.firstStopped }
        pair.continuation.yield(packet(320, ids: source))
        try await wait { await recorder.values.count == 3 + cues.count }
        pair.continuation.finish()
        try await run.value
        let afterHandoff = Array((await recorder.values).dropFirst(2))
        XCTAssertEqual(afterHandoff.map(\.text), cues + ["[music] go go"])
        XCTAssertEqual(afterHandoff.map(\.afterRollover), [false, false, false, true])
    }

    func testBufferedCuesRetractOnlyTheMatchingProvisionalHandoffDraft() async throws {
        let engines = HandoffEngines(bufferedRevisions: [
            .init("Keep this draft", 320..<340),
            .init("[music]", 330..<346, final: true),
            .init("Withdraw by final cue", 350..<370),
            .init("(silence)", 350..<370, final: true),
            .init("Withdraw by empty revision", 375..<390),
            .init("", 375..<390),
            .init("Settled words", 400..<420, final: true),
            .init("[blank_audio]", 400..<420, final: true)
        ])
        let recognizer = RollingLiveSpeechRecognizer(warmup: LiveSpeechWarmupGate(), intervalFrames: 320,
            makeRecognizer: { engines.next() })
        let recorder = HandoffReceipt(), source = (UUID(), UUID(), Date())
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: pair.stream) { await recorder.record($0) } }
        defer { pair.continuation.finish(); run.cancel() }
        try await wait { await recorder.ready }
        pair.continuation.yield(packet(0, ids: source))
        try await wait { await recorder.values.count == 1 }
        pair.continuation.yield(packet(160, ids: source))
        try await wait { engines.count == 2 }
        XCTAssertFalse(engines.firstStopped)
        pair.continuation.yield(packet(320, ids: source))
        try await wait { engines.firstStopped }
        pair.continuation.finish()
        try await run.value
        let words = (await recorder.values).filter { $0.startSample >= 320 && TranscriptDisplayText.spokenWords($0.text) != nil }
        XCTAssertEqual(words.map(\.text), ["Keep this draft", "Settled words"])
        XCTAssertEqual(words.map(\.afterRollover), [true, false])
    }

    func testGlobalWarmSlotLeavesPrimaryStreamingWhenAnotherTrackIsWarming() async throws {
        let engines = HandoffEngines()
        let gate = LiveSpeechWarmupGate(), held = UUID()
        let lease = try XCTUnwrap(gate.acquire())
        gate.release(held)
        let recognizer = RollingLiveSpeechRecognizer(warmup: gate, intervalFrames: 160, makeRecognizer: { engines.next() })
        let recorder = HandoffReceipt(), source = (UUID(), UUID(), Date())
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let run = Task { try await recognizer.run(input: pair.stream) { await recorder.record($0) } }
        defer { pair.continuation.finish(); run.cancel(); gate.release(lease) }
        try await wait { await recorder.ready }
        pair.continuation.yield(packet(0, ids: source))
        pair.continuation.yield(packet(160, ids: source))
        try await wait { await recorder.values.count == 2 }
        XCTAssertEqual(engines.count, 1)
        pair.continuation.finish()
        try await run.value
    }

    func testWordBoundaryNeverCutsUntimedOrRepeatedWord() throws {
        let id = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(), startSample: 0,
            sampleCount: 480, sampleRate: 16_000, approximateOrigin: Date())
        let update = VoiceRecognitionUpdate(source: id, startSample: 0, endSample: 480, text: "go go go",
            tokens: [VoiceTimedToken(text: "go", startSample: 0, endSample: 160, hasStartBoundary: true, hasEndBoundary: true),
                     VoiceTimedToken(text: " go", startSample: 160, endSample: 320, hasStartBoundary: true, hasEndBoundary: true),
                     VoiceTimedToken(text: " go", startSample: 320, endSample: 480, hasStartBoundary: true, hasEndBoundary: true)],
            isFinal: true)
        XCTAssertEqual(try RollingLiveSpeechRecognizer.suffix(update, from: 160)?.text, " go go")
        XCTAssertThrowsError(try RollingLiveSpeechRecognizer.suffix(update, from: 170))
        XCTAssertNil(try? RollingLiveSpeechRecognizer.suffix(update, from: 480))
    }
    private func wait(_ check: () async -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await check()) {
            guard ContinuousClock.now < until else { XCTFail("Handoff state did not settle"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private func packet(_ start: Int64, ids: (UUID, UUID, Date)) -> CapturedAudio {
        let id = LiveAudioSampleIdentity(recordingGeneration: ids.0, continuityID: ids.1, startSample: start,
            sampleCount: 160, sampleRate: 16_000, approximateOrigin: ids.2)
        return .init(timestamp: ids.2, audioData: Data(repeating: 1, count: 320), duration: 0.01,
                     source: .microphone, sampleIdentity: id)
    }
}

#if DEBUG
private enum PreviewStallError: Error {
    case deadline(String)
    case streamEnded(String)
}

private extension LiveAudioSampleIdentity {
    var endSample: Int64 { startSample + sampleCount }
}

private struct PreviewRecoveryLookup: Sendable {
    let proof: NativeFirstPassBatch
    let reply: NativeDraftReply
}

private actor PreviewRecoveryPressure {
    private var uptime = 0.0
    private(set) var usage = ResourceUsageSnapshot.unavailable

    func sample(busy: Bool) {
        uptime += 1
        usage = .init(sampleUptime: uptime, systemFiveSecondCPUPercent: busy ? 90 : 65, isCurrent: true)
    }
}

private actor PressureRecoveryMicrophone: VoiceRecognitionProtocol {
    let release: AsyncStream<Void>
    let drained: AsyncStream<Int64>.Continuation
    private let delayingAcknowledgement: Bool
    private var output: (@Sendable (VoiceRecognitionEvent) async throws -> Void)?
    private var recoveryBoundary: LiveAudioSampleIdentity?
    private(set) var attempts = 0
    private(set) var running = false
    private(set) var initialInput: [CapturedAudio] = []
    private(set) var recoveredInput: [CapturedAudio] = []
    private(set) var acknowledgedThrough: [Int64] = []
    private(set) var recoveredBoundaryRequests: [Int64] = []

    init(release: AsyncStream<Void>, drained: AsyncStream<Int64>.Continuation, delayingAcknowledgement: Bool) {
        self.release = release
        self.drained = drained
        self.delayingAcknowledgement = delayingAcknowledgement
    }

    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        attempts += 1
        let attempt = attempts
        running = true
        output = receive
        defer {
            running = false
            output = nil
        }
        try await receive(.ready)
        var firstPacket = true
        for await audio in input {
            try Task.checkCancellation()
            guard let source = audio.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            if attempt == 3 {
                recoveredInput.append(audio)
                drained.yield(source.endSample)
            } else if attempt == 2 {
                if firstPacket {
                    try await receive(update("Violet guess", source: source, through: source.endSample))
                }
            } else {
                initialInput.append(audio)
                try await receive(update("Amber guess", source: source, through: source.endSample))
                for await _ in release {}
                try Task.checkCancellation()
            }
            firstPacket = false
        }
    }

    func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) async throws {
        guard attempts == 3, let output else { throw VoiceRecognitionError.unavailable }
        if source.startSample == recoveredInput.first?.sampleIdentity?.startSample {
            recoveredBoundaryRequests.append(throughSample)
        }
        guard let last = recoveredInput.last?.sampleIdentity, last.endSample >= throughSample else {
            throw VoiceRecognitionError.inputPending
        }
        guard let first = recoveredInput.first?.sampleIdentity, first.startSample == source.startSample,
              first.recordingGeneration == source.recordingGeneration, first.continuityID == source.continuityID,
              first.approximateOrigin == source.approximateOrigin, throughSample == source.endSample else {
            throw VoiceRecognitionError.invalidInput
        }
        try await output(update("Cedar dispatch", source: first, through: last.endSample))
        recoveryBoundary = source
        if !delayingAcknowledgement { try await acknowledgeRecovery() }
    }

    func acknowledgeRecovery(duplicate: Bool = false) async throws {
        let source = try XCTUnwrap(recoveryBoundary)
        let output = try XCTUnwrap(output)
        let event = VoiceRecognitionEvent.finalized(recordingGeneration: source.recordingGeneration,
            continuityID: source.continuityID, throughSample: source.endSample)
        try await output(event)
        acknowledgedThrough.append(source.endSample)
        if duplicate { try await output(event) }
    }

    private func update(_ text: String, source: LiveAudioSampleIdentity, through end: Int64) -> VoiceRecognitionEvent {
        .update(.init(source: source, startSample: source.startSample, endSample: end, text: text, tokens: [], isFinal: true))
    }
}

private actor StalledMicrophoneRecogniser: VoiceRecognitionProtocol {
    let release: AsyncStream<Void>
    let end: Int64?
    private(set) var attempts = 0
    private(set) var received: [CapturedAudio] = []

    init(release: AsyncStream<Void>, end: Int64?) {
        self.release = release
        self.end = end
    }

    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        attempts += 1
        try await receive(.ready)
        var packets = input.makeAsyncIterator()
        guard let first = await packets.next(), let source = first.sampleIdentity else { return }
        received.append(first)
        if attempts == 2 {
            try await receive(update("recovered", source: source, from: source.startSample, to: source.endSample))
            while await packets.next() != nil { try Task.checkCancellation() }
            return
        }
        try await receive(update("opening", source: source, from: source.startSample, to: source.endSample))
        for await _ in release {}
        try Task.checkCancellation()
        while let packet = await packets.next() {
            try Task.checkCancellation()
            received.append(packet)
            if let end, packet.sampleIdentity?.endSample == end {
                try await receive(update("continuation", source: source, from: source.endSample, to: end))
            }
        }
    }

    private func update(_ text: String, source: LiveAudioSampleIdentity, from start: Int64, to end: Int64) -> VoiceRecognitionEvent {
        .update(.init(source: source, startSample: start, endSample: end, text: text,
            tokens: [.init(text: text, startSample: start, endSample: end, hasStartBoundary: true, hasEndBoundary: true)], isFinal: true))
    }
}

private actor PreviewStallRecordingGovernor: BackgroundProcessingProtocol {
    func acquire(_ kind: BackgroundProcessingKind) throws -> BackgroundProcessingPermit { throw CancellationError() }
    func release(_ permit: BackgroundProcessingPermit) {}
}

private actor PreviewRecoveryTranscriber: TranscriptionProtocol {
    private(set) var inferenceCalls = 0

    func initialize() {}
    func cleanup() {}
    func transcribe(_ audioData: Data) throws -> TranscriptionResult {
        inferenceCalls += 1
        throw TranscriptionError.notInitialized
    }

    func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool, initialPrompt: String?) throws -> DetailedTranscriptionResult {
        inferenceCalls += 1
        throw TranscriptionError.notInitialized
    }
}
#endif

private actor WarmupAudioFeed {
    private let packets: [CapturedAudio]
    private var index = 0
    private(set) var exhausted = false

    init(_ packets: [CapturedAudio]) { self.packets = packets }

    func next() -> CapturedAudio? {
        guard index < packets.count else { exhausted = true; return nil }
        defer { index += 1 }
        return packets[index]
    }
}

private actor WarmupRecognizer: VoiceRecognitionProtocol {
    let release: AsyncStream<Void>
    private(set) var packets: [CapturedAudio] = []

    init(release: AsyncStream<Void>) { self.release = release }

    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        for await _ in release {}
        try Task.checkCancellation()
        try await receive(.ready)
        for await packet in input { packets.append(packet) }
    }
}

private struct HandoffRevision: Sendable {
    let text: String
    let range: Range<Int64>
    let final: Bool

    init(_ text: String, _ range: Range<Int64>, final: Bool = false) {
        self.text = text
        self.range = range
        self.final = final
    }
}

private final class HandoffEngines: @unchecked Sendable {
    private let lock = NSLock()
    private var made = 0
    private var stoppedPrimary = false
    private let cuesAfterHandoff: [String]
    private let bufferedRevisions: [HandoffRevision]?
    init(cuesAfterHandoff: [String] = [], bufferedRevisions: [HandoffRevision]? = nil) {
        self.cuesAfterHandoff = cuesAfterHandoff
        self.bufferedRevisions = bufferedRevisions
    }
    var count: Int { lock.withLock { made } }
    var firstStopped: Bool { lock.withLock { stoppedPrimary } }
    func next() -> HandoffRecognizer {
        let index = lock.withLock { made += 1; return made }
        return HandoffRecognizer(label: "engine \(index)", cuesAfterHandoff: index == 2 ? cuesAfterHandoff : [],
            bufferedRevisions: bufferedRevisions.map { index == 2 ? $0 : [] }, stopped: { [self] in
            if index == 1 { lock.withLock { stoppedPrimary = true } }
        })
    }
}

private actor HandoffRecognizer: VoiceRecognitionProtocol {
    let label: String
    let cuesAfterHandoff: [String]
    let bufferedRevisions: [HandoffRevision]?
    let stopped: @Sendable () -> Void
    private var last: LiveAudioSampleIdentity?
    private var deliver: (@Sendable (VoiceRecognitionEvent) async throws -> Void)?
    init(label: String, cuesAfterHandoff: [String], bufferedRevisions: [HandoffRevision]?, stopped: @escaping @Sendable () -> Void) {
        self.label = label
        self.cuesAfterHandoff = cuesAfterHandoff
        self.bufferedRevisions = bufferedRevisions
        self.stopped = stopped
    }
    func requestFinalization(source: LiveAudioSampleIdentity, throughSample: Int64) async throws {
        // The held fixture acknowledges after the overlapping revisions arrive.
        guard bufferedRevisions == nil else { return }
        guard let last, last.startSample + last.sampleCount >= throughSample else { throw VoiceRecognitionError.inputPending }
        try await deliver?(.finalized(recordingGeneration: source.recordingGeneration, continuityID: source.continuityID,
                                      throughSample: throughSample))
    }
    func run(input: AsyncStream<CapturedAudio>, receive: @escaping @Sendable (VoiceRecognitionEvent) async throws -> Void) async throws {
        deliver = receive
        defer { stopped() }
        try await receive(.ready)
        for await frame in input {
            try Task.checkCancellation()
            guard let id = frame.sampleIdentity else { throw VoiceRecognitionError.invalidInput }
            if let bufferedRevisions, id.startSample == 320 {
                for revision in bufferedRevisions {
                    try await receive(.update(.init(source: id, startSample: revision.range.lowerBound, endSample: revision.range.upperBound,
                        text: revision.text, tokens: [], isFinal: revision.final)))
                }
                try await receive(.finalized(recordingGeneration: id.recordingGeneration, continuityID: id.continuityID, throughSample: 320))
                continue
            }
            let texts = id.startSample == 320 && !cuesAfterHandoff.isEmpty ? cuesAfterHandoff + ["[music] go go"] : [label]
            for text in texts {
                try await receive(.update(.init(source: id, startSample: id.startSample, endSample: id.startSample + id.sampleCount,
                                                text: text, tokens: [], isFinal: true)))
            }
            last = id
        }
    }
}

private actor HandoffReceipt {
    var values: [VoiceRecognitionUpdate] = []
    var ready = false
    func record(_ event: VoiceRecognitionEvent) {
        switch event {
        case .update(let update): values.append(update)
        case .ready: ready = true
        default: break
        }
    }
}
