import Foundation
import CryptoKit
import XCTest
@testable import Database
import Shared
@testable import Storage
@testable import Processing

final class NativeDraftProofReceiptTests: XCTestCase {
    func testVerifiedReadFailureDoesNotMisreportContentionAsBadAudio() {
        let cases: [(any Error, NativeDraftReceipt.Save)] = [
            (CancellationError(), .cancelled),
            (AudioContextReadError.connectionBusy, .readerBusy),
            (AudioContextReadError.budgetExceeded, .readBudget),
            (AudioContextReadError.closed, .readerMissing),
            (AudioPrivacyIntervalError.unavailable, .privacyCheck),
            (AudioPrivacyIntervalError.conflict, .privacyCheck),
            (PendingAudioCompletionError.staleRow, .staleRow),
            (ExactAudioDecodeError.invalidInput, .decodeFailed),
            (AudioContextReadError.invalidContinuation, .verificationFailed),
        ]
        for (error, expected) in cases {
            XCTAssertEqual(AudioProcessingManager.nativeReadFailure(error), expected)
        }
    }

    func testCheckedProofDistinguishesAbsentSplitAndIncompleteSampleMapping() {
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let first = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 8_000, sampleRate: 16_000, approximateOrigin: origin)
        let second = LiveAudioSampleIdentity(recordingGeneration: first.recordingGeneration, continuityID: UUID(),
            startSample: 0, sampleCount: 8_000, sampleRate: 16_000, approximateOrigin: origin)
        let full = LiveAudioSampleIdentity(recordingGeneration: first.recordingGeneration, continuityID: first.continuityID,
            startSample: 0, sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: origin)
        let leading = AudioBatchSourceRange(source: first, batchStartSample: 0)
        let trailing = AudioBatchSourceRange(source: second, batchStartSample: 8_000)
        let continuous = AudioBatchSourceRange(source: full, batchStartSample: 0)

        let cases: [([AudioBatchSourceRange], Bool, NativeDraftReceipt.Proof)] = [
            ([], false, .mappingMissing),
            ([], true, .mappingIncomplete),
            ([leading], false, .mappingIncomplete),
            ([leading, trailing], false, .mappingSplit),
            ([continuous], false, .eligible)
        ]
        for source in [AudioSource.microphone, .system] {
            for (ranges, incomplete, expected) in cases {
                let batch = AudioBatch(audioData: Data(count: 32_000), source: source,
                    startTimestamp: origin, endTimestamp: origin.addingTimeInterval(1), duration: 1,
                    sampleRate: 16_000, channels: 1, sourceRanges: ranges, sourceMappingIncomplete: incomplete)
                let (outcome, proof) = AudioProcessingManager.nativeDraftProof(for: batch,
                    providerAvailable: true, enabled: { true }, rawBatchID: 1, savedPath: "fixture.m4a",
                    audioDigest: { String(repeating: "0", count: 64) })
                XCTAssertEqual(outcome, expected)
                XCTAssertEqual(proof?.source, expected == .eligible ? source : nil)
            }
        }
    }

    func testProofDistinguishesInaccessibleAudioFromAnUncommittedRecording() {
        let now = Date()
        let batch = AudioBatch(audioData: Data(), source: .microphone, startTimestamp: now,
            endTimestamp: now, duration: 0, sampleRate: 16_000, channels: 1)
        let unsaved = AudioProcessingManager.nativeDraftProof(for: batch, providerAvailable: true,
            enabled: { true }, rawBatchID: nil, savedPath: nil, audioDigest: {
                XCTFail("An unsaved recording cannot reach the media read")
                return nil
            })
        XCTAssertEqual(unsaved.0, .saveMissing)
        XCTAssertNil(unsaved.1)

        let missingAudio = AudioProcessingManager.nativeDraftProof(for: batch, providerAvailable: true,
            enabled: { true }, rawBatchID: 1, savedPath: "fixture.m4a", audioDigest: { nil })
        XCTAssertEqual(missingAudio.0, .audioMissing)
        XCTAssertNil(missingAudio.1)
    }
}

/// Controlled recognizer output, the real audio writer/decoder and private SQLite.
/// These validate publication/durability, not Apple model quality or speed.
final class NativeFirstPassPersistenceTests: XCTestCase {
    private var database: DatabaseManager!
    private var queries: AudioTranscriptionQueries!
    private var root: URL!
    private var media: NativeReuseMedia!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("native_first_pass_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: root.appendingPathComponent("private.db").path)
        try await database.initialize()
        let connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
        media = NativeReuseMedia(root: root, storeID: try await database.activityStoreID())
    }
    override func tearDown() async throws {
        try await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    func testNativeCoveredAudioIsSearchableWithoutCPUAndCorrectionRemainsDurableAcrossReopen() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            await probe.receive(batch)
            return .init(batch: batch, text: "Stuart confirmed twelve dollars.")
        })
        // Age the fixture beyond the week of missed repairs before exercising a historical restart.
        run.continuation.yield(sample(origin: Date().addingTimeInterval(-8 * 86_400)))
        try await wait { ((try? await self.queries.getOldestRepairBatch()) != nil) }
        let capturedProof = await probe.batch
        let proof = try XCTUnwrap(capturedProof)
        let savedValue = try await queries.getContextEntry(id: proof.rawBatchID)
        let saved = try XCTUnwrap(savedValue)
        XCTAssertEqual(saved.text, "Stuart confirmed twelve dollars.")
        XCTAssertEqual(saved.transcriptStatus, "needs_repair")
        XCTAssertTrue(saved.qualityFlags?.contains(AudioPreparationMetadata.firstPassRepairPending) == true)
        let calls = await cpu.calls, initialized = await cpu.initializations
        XCTAssertEqual(calls, 0); XCTAssertEqual(initialized, 0)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(proof.relativePath))
        XCTAssertEqual(decoded.data.count, Int(proof.frameCount) * 2)
        let results = try await queries.searchTranscriptions(query: "Stuart")
        XCTAssertTrue(results.contains { $0.id == proof.rawBatchID })
        await stop(run)
        try await reopenDatabase()
        let pending = try await queries.getOldestRepairBatch()
        let recent = try await queries.getNewestRepairBatch(recentAt: Date())
        XCTAssertEqual(pending?.id, proof.rawBatchID)
        XCTAssertEqual(pending?.retainedFirstPass?.text, saved.text)
        XCTAssertNil(recent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(proof.relativePath).path))
        // No in-memory proof survives restart. The retained text is corrected
        // by the existing historical lane, never reclassified as a fresh job.
        let secondGovernor = NativeReuseGovernor()
        let resumed = await start(cpu: cpu, governor: secondGovernor, provider: nil)
        await secondGovernor.grantOne()
        try await wait { await secondGovernor.releases == 1 }
        let resumedCalls = await cpu.calls, kinds = await secondGovernor.kinds
        XCTAssertGreaterThan(resumedCalls, 0)
        XCTAssertEqual(kinds.first, .ambientSpeech)
        await stop(resumed)
    }

    func testNativeProofBindsFinalMediaBeforeSearchablePublication() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let run = await start(cpu: cpu, governor: governor, compactContainerPadding: true, provider: { batch in
            await probe.receive(batch)
            return .init(batch: batch, text: "Compacted audio retained its native text.")
        })
        let recording = sample()
        run.continuation.yield(recording)
        try await wait { ((try? await self.queries.getOldestRepairBatch()) != nil) }
        let captured = await probe.batch
        let proof = try XCTUnwrap(captured)
        let url = root.appendingPathComponent(proof.relativePath)
        let bytes = try Data(contentsOf: url)
        if AudioRecoveryPath.isRecording(proof.relativePath) {
            XCTAssertEqual(try AudioFileDecoder.decodeRecoveryPCM(bytes).data, recording.audioData)
        } else {
            XCTAssertEqual(url.pathExtension, "m4a")
            XCTAssertNil(AACContainerCompactor.compact(bytes), "The AAC was compacted before proof registration")
        }
        XCTAssertEqual(proof.encodedSHA256, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: url).data.count, Int(proof.frameCount) * 2)
        let pending = try await queries.getOldestRepairBatch()
        XCTAssertEqual(pending?.id, proof.rawBatchID)
        XCTAssertEqual(pending?.audioSize, Int64(bytes.count), "The durable row records the final file size")
        let matches = try await queries.searchTranscriptions(query: "Compacted")
        XCTAssertTrue(matches.contains { $0.id == proof.rawBatchID })
        let calls = await cpu.calls
        XCTAssertEqual(calls, 0)
        await stop(run)
    }

    func testMissingCoverageAndLegacyUnmappedSystemSourceUseCPUFallback() async throws {
        for source in [AudioSource.microphone, .system] {
            let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
            let run = await start(cpu: cpu, governor: governor, provider: { batch in
                await probe.receive(batch)
                return nil
            })
            run.continuation.yield(sample(source: source))
            try await grantAfterPersisted(governor)
            try await wait { await governor.releases == 1 }
            let calls = await cpu.calls, observed = await probe.batch
            XCTAssertGreaterThan(calls, 0)
            if source == .system { XCTAssertNil(observed, "Never manufacture system-audio sample identity") }
            else { XCTAssertNotNil(observed) }
            await stop(run)
        }
    }

    func testSavedMacAudioDraftIsSearchableWithItsOwnSourceAndMedia() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            guard batch.source == .system else { return nil }
            await probe.receive(batch)
            return .init(batch: batch, text: "Headphone conversation fixture.")
        })
        run.continuation.yield(sample(source: .system, mappedSystem: true))
        try await wait { ((try? await self.queries.getOldestRepairBatch()) != nil) }
        let candidate = await probe.batch
        let proof = try XCTUnwrap(candidate)
        let rows = try await queries.getContextBatchEntries(batchAudioPath: proof.relativePath)
        XCTAssertEqual(rows.map(\.source), [.system])
        let matches = try await queries.searchTranscriptions(query: "Headphone")
        XCTAssertEqual(matches.map(\.id), [proof.rawBatchID])
        let calls = await cpu.calls
        XCTAssertEqual(calls, 0)
        await stop(run)
    }

    func testCancellationDuringNativeWaitKeepsRecordingPendingAndJoined() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            await probe.receive(batch)
            while true { try BackgroundProcessingContext.checkCancellation(); try await Task.sleep(for: .milliseconds(10)) }
        })
        run.continuation.yield(sample())
        try await wait { await probe.batch != nil }
        await stop(run)
        let capturedProof = await probe.batch
        let proof = try XCTUnwrap(capturedProof)
        let rowValue = try await queries.getContextEntry(id: proof.rawBatchID)
        let row = try XCTUnwrap(rowValue)
        XCTAssertTrue(row.text.isEmpty)
        XCTAssertEqual(row.transcriptStatus, "pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(proof.relativePath).path))
        let calls = await cpu.calls
        XCTAssertEqual(calls, 0)
    }

    func testDifferentProofCannotPublishNativeText() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor()
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            let different = NativeFirstPassBatch(rawBatchID: batch.rawBatchID + 1, relativePath: batch.relativePath,
                encodedSHA256: batch.encodedSHA256, frameCount: batch.frameCount, source: .microphone,
                sampleRate: 16_000, channels: 1, ranges: [batch.range], mappingIncomplete: false)!
            return .init(batch: different, text: "Wrong source text")
        })
        run.continuation.yield(sample())
        try await grantAfterPersisted(governor)
        try await wait { await governor.releases == 1 }
        let calls = await cpu.calls
        XCTAssertGreaterThan(calls, 0)
        let wrong = try await queries.searchTranscriptions(query: "Wrong")
        XCTAssertTrue(wrong.isEmpty)
        await stop(run)
    }

    func testDeletedPendingRowCannotBeRecreatedByLateNativeText() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let queries = try XCTUnwrap(self.queries)
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            await probe.receive(batch)
            let deleted = try await queries.deleteTranscription(id: batch.rawBatchID)
            XCTAssertTrue(deleted)
            return .init(batch: batch, text: "Late deleted transcript")
        })
        run.continuation.yield(sample())
        try await wait { await probe.batch != nil }
        try await wait {
            guard let id = await probe.batch?.rawBatchID else { return false }
            return (try? await queries.getContextEntry(id: id)) == nil
        }
        let captured = await probe.batch
        let proof = try XCTUnwrap(captured)
        let row = try await queries.getContextEntry(id: proof.rawBatchID)
        XCTAssertNil(row)
        let results = try await queries.searchTranscriptions(query: "Late")
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(proof.relativePath).path))
        await stop(run)
    }

    func testChangedMediaWhileWaitingCannotAcceptNativeText() async throws {
        let cpuText = "The invoice total is twelve dollars."
        let cpu = NativeReuseCPU(text: cpuText), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let root = try XCTUnwrap(self.root)
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            let path = root.appendingPathComponent(batch.relativePath)
            let handle = try FileHandle(forWritingTo: path)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0]))
            await probe.receive(batch)
            return .init(batch: batch, text: "Untrusted native text")
        })
        // A newly started manager probes its empty repair queue. Finish that admission
        // before recording so its release cannot stand in for a CPU fallback.
        try await wait { await governor.kinds == [.ambientSpeech] }
        await governor.grantOne()
        try await wait { await governor.releases == 1 }
        run.continuation.yield(sample())
        try await wait { await governor.kinds.count == 2 }
        let kinds = await governor.kinds, captured = await probe.batch
        XCTAssertEqual(kinds.last, .freshTranscription)
        let proof = try XCTUnwrap(captured)
        let pending = try await queries.getContextEntry(id: proof.rawBatchID)
        XCTAssertEqual(pending?.transcriptStatus, "pending")
        XCTAssertEqual(pending?.text, "", "The changed file must invalidate the native draft before CPU admission")

        let url = root.appendingPathComponent(proof.relativePath)
        let changedBytes = try Data(contentsOf: url)
        XCTAssertEqual(changedBytes.last, 0)
        let originalBytes = Data(changedBytes.dropLast())
        XCTAssertEqual(NativeReuseMedia.digest(originalBytes), proof.encodedSHA256)
        // The CPU reader now verifies AAC as well as recovery PCM. A changed
        // file is never a sound basis for replacement words. Restore the exact
        // original only after the native result was demonstrably rejected.
        try originalBytes.write(to: url, options: .atomic)
        await governor.grantOne()
        try await wait {
            let rows = try? await self.queries.getContextBatchEntries(batchAudioPath: proof.relativePath)
            return rows?.contains { $0.text == cpuText } == true
        }
        await stop(run)
        try await reopenDatabase()
        let calls = await cpu.calls
        XCTAssertEqual(calls, 1)
        let rows = try await queries.getContextBatchEntries(batchAudioPath: proof.relativePath)
        XCTAssertEqual(rows.map(\.text), [cpuText])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.source, .microphone)
        XCTAssertEqual(row.audioPath, proof.relativePath)
        XCTAssertEqual(row.batchAudioPath, proof.relativePath)
        XCTAssertEqual(row.transcriptStatus, "transcribed")
        let matches = try await queries.searchTranscriptions(query: "invoice")
        XCTAssertEqual(matches.map(\.id), [row.id])
        let untrusted = try await queries.searchTranscriptions(query: "Untrusted")
        XCTAssertTrue(untrusted.isEmpty)

        XCTAssertEqual(try Data(contentsOf: url), originalBytes)
        XCTAssertEqual(try AudioFileDecoder.decodeToPCM(fileURL: url).data.count, Int(proof.frameCount) * 2)
    }

    func testNativeRetainedTextStillGetsRawCPUComparisonAndSurvivesEmptyCorrection() async throws {
        let cpu = NativeReuseCPU(text: "")
        let pcm = sample().audioData
        let retained = DetailedTranscriptionResult(text: "Stuart confirmed twelve dollars.", words: [], language: "en", duration: 1)
        let decision = try await AudioTranscriptionRetryPipeline.transcribeBest(audioData: pcm,
            sampleRate: 16_000, channels: 1, transcriptionService: cpu, wordLevel: false,
            initialPrompt: nil, profile: .deferredFirstPassRepair, retainedFirstPass: retained,
            retainedFirstPassRequiresRawInference: true)
        let calls = await cpu.calls
        XCTAssertGreaterThan(calls, 0, "Readable native text still requires the promised raw CPU comparison")
        XCTAssertEqual(decision.transcription.text, retained.text, "Empty correction cannot erase retained native text")
    }

    func testDivergentFullTranscriptionKeepsSavedWindowedWordsThroughAutomaticRepair() async throws {
        let draft = "Please file the revised invoice under the Brisbane project today."
        let candidate = "We should order replacement fittings for the garage door before the weekend."
        let fixture = try await seedWindowedDraft(draft)
        let governor = NativeReuseGovernor()
        let run = await start(cpu: NativeReuseCPU(text: candidate), governor: governor, provider: nil)
        await governor.grantOne()
        try await wait { await governor.releases == 1 }
        let queued = try await queries.getContextEntry(id: fixture)
        XCTAssertEqual(queued?.text, draft)
        XCTAssertEqual(queued?.transcriptStatus, "needs_repair")
        XCTAssertEqual(queued?.qualityFlags, AudioPreparationMetadata.windowedExcerpt)

        await governor.grantOne()
        try await wait { await governor.releases == 2 }
        await stop(run)
        let reviewed = try await queries.getContextEntry(id: fixture)
        XCTAssertEqual(reviewed?.text, draft)
        XCTAssertEqual(reviewed?.transcriptStatus, "needs_review")
        XCTAssertEqual(reviewed?.qualityFlags, AudioPreparationMetadata.reviewedWindowedExcerpt)
        let matches = try await queries.searchTranscriptions(query: "Brisbane")
        XCTAssertEqual(matches.map(\.id), [fixture])
        let unrelated = try await queries.searchTranscriptions(query: "garage")
        XCTAssertTrue(unrelated.isEmpty)
        let pending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pending, 0)
    }

    func testManualFirstPassKeepsNegationInSavedWindowedWords() async throws {
        let draft = "Please do not approve the invoice for the Brisbane project."
        let fixture = try await seedWindowedDraft(draft)
        let model = NativeReuseCPU(text: "Please do approve the invoice for the Brisbane project.")
        let backfill = AudioBackfillManager(transcriptionService: model, transcriptionQueries: queries,
            audioWriter: AudioSegmentWriter(storageRoot: root), storageRoot: root, windowedQualityReader: media.reader(queries: queries, database: database))
        for _ in 0..<2 {
            let result = await backfill.processAllPendingBatches(maxBatches: 1)
            XCTAssertEqual(result.processedCount, 0)
        }
        let reviewed = try await queries.getContextEntry(id: fixture)
        XCTAssertEqual(reviewed?.text, draft)
        XCTAssertEqual(reviewed?.transcriptStatus, "needs_review")
        let pending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pending, 0)
    }

    func testFullTranscriptionAddsWordsAroundACompatibleWindowedDraft() async throws {
        let draft = "File the revised invoice under the Brisbane project."
        let full = "When the client confirms, file the revised invoice under the Brisbane project before lunch."
        let fixture = try await seedWindowedDraft(draft)
        let governor = NativeReuseGovernor()
        let run = await start(cpu: NativeReuseCPU(text: full), governor: governor, provider: nil)
        await governor.grantOne()
        try await wait { await governor.releases == 1 }
        await stop(run)
        let prior = try await queries.getContextEntry(id: fixture)
        XCTAssertNil(prior)
        let matches = try await queries.searchTranscriptions(query: "lunch")
        XCTAssertEqual(matches.map(\.text), [full])
        XCTAssertEqual(matches.first?.transcriptionPass, 1)
        XCTAssertEqual(matches.first?.batchAudioPath, matches.first?.audioPath)
    }

    func testNativeDraftSurvivesDivergentCPURepair() async throws {
        try await checkNativeDraftSurvivesDivergentCPURepair(forceRecoveryPCM: false)
    }

    #if DEBUG
    func testForcedRecoveryPCMNativeDraftSurvivesDivergentCPURepair() async throws {
        try await checkNativeDraftSurvivesDivergentCPURepair(forceRecoveryPCM: true)
    }
    #endif

    private func checkNativeDraftSurvivesDivergentCPURepair(forceRecoveryPCM: Bool) async throws {
        let draft = "Please file the revised invoice under the Brisbane project today."
        let cpu = NativeReuseCPU(text: "We should order replacement fittings for the garage door before the weekend.")
        let governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let run = await start(cpu: cpu, governor: governor, forceRecoveryPCM: forceRecoveryPCM, provider: { batch in
            await probe.receive(batch)
            return .init(batch: batch, text: draft)
        })
        let captured = sample()
        run.continuation.yield(captured)
        try await wait { (try? await self.queries.getOldestRepairBatch()) != nil }
        let proofValue = await probe.batch
        let proof = try XCTUnwrap(proofValue)
        let nativeWords = try await queries.searchTranscriptions(query: "Brisbane")
        XCTAssertEqual(nativeWords.map(\.id), [proof.rawBatchID])
        let callsBeforeRepair = await cpu.calls
        XCTAssertEqual(callsBeforeRepair, 0)
        if forceRecoveryPCM {
            XCTAssertTrue(AudioRecoveryPath.isRecording(proof.relativePath))
            let decoded = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(proof.relativePath))
            XCTAssertEqual(decoded.data, captured.audioData)
        }
        await governor.grantOne()
        try await wait { await governor.releases == 1 }
        await stop(run)
        try await reopenDatabase()
        let reviewed = try await queries.getContextEntry(id: proof.rawBatchID)
        XCTAssertEqual(reviewed?.text, draft)
        XCTAssertEqual(reviewed?.transcriptStatus, "needs_review")
        XCTAssertEqual(reviewed?.audioPath, proof.relativePath)
        XCTAssertNil(reviewed?.batchAudioPath, "Retained native words keep their original sample evidence")
        let visible = try await queries.searchTranscriptions(query: "Brisbane")
        XCTAssertEqual(visible.map(\.id), [proof.rawBatchID])
        if forceRecoveryPCM {
            let firstInference = await cpu.firstAudio
            XCTAssertEqual(firstInference, captured.audioData)
        }
        let pending = try await queries.getUntranscribedBatchCount()
        XCTAssertEqual(pending, 0)
    }

    func testNativeDraftPublishesWithoutWhisperModelOrGovernorGrant() async throws {
        let governor = NativeReuseGovernor()
        let fence = NativeMutationFence()
        let run = await start(cpu: MockTranscriptionService(), governor: governor, provider: { batch in
            NativeFirstPassText(batch: batch, text: "Draft words remain available without a CPU model.")
                .admitted(by: fence)
        })
        run.continuation.yield(sample())
        try await wait { ((try? await self.queries.getOldestRepairBatch()) != nil) }
        let matches = try await queries.searchTranscriptions(query: "available")
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.transcriptStatus, "needs_repair")
        fence.invalidate()
        let releases = await governor.releases
        XCTAssertEqual(releases, 0, "Native publication is not an expensive inference job")
        await stop(run)
    }

    #if DEBUG
    func testMicrophoneGrantRevokedAfterNativeUpdateRollsBackWordsAndPreservesRecording() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let fence = NativeMutationFence()
        let reachedCommit = expectation(description: "SQLite has staged the draft")
        await queries.setPendingTransactionWillCommitForTesting {
            fence.invalidate()
            reachedCommit.fulfill()
        }
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            await probe.receive(batch)
            return NativeFirstPassText(batch: batch, text: "Revokednative fixture.")
                .admitted(by: fence)
        })
        run.continuation.yield(sample())
        await fulfillment(of: [reachedCommit], timeout: 6)
        await queries.setPendingTransactionWillCommitForTesting(nil)
        await stop(run)
        let savedProof = await probe.batch
        let proof = try XCTUnwrap(savedProof)
        try await reopenDatabase()
        let pending = try await queries.getUntranscribedBatchCount()
        let repair = try await queries.getOldestRepairBatch()
        let hits = try await queries.searchTranscriptions(query: "Revokednative")
        XCTAssertEqual(pending, 1)
        XCTAssertNil(repair)
        XCTAssertTrue(hits.isEmpty)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(proof.relativePath))
        XCTAssertEqual(decoded.data.count, Int(proof.frameCount) * 2)
        let calls = await cpu.calls
        XCTAssertEqual(calls, 0)
    }
    #endif

    func testHeldNativePublicationCannotBlockLaterCaptureWrites() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativeReuseProbe()
        let run = await start(cpu: cpu, governor: governor, provider: { batch in
            await probe.receive(batch)
            while true { try Task.checkCancellation(); try await Task.sleep(for: .milliseconds(10)) }
        })
        run.continuation.yield(sample())
        try await wait { await probe.batch != nil }
        run.continuation.yield(sample())
        run.continuation.yield(sample())
        try await wait { ((try? await self.queries.getUntranscribedBatchCount()) ?? 0) >= 3 }
        await stop(run)
        let pending = try await queries.getUntranscribedBatchCount()
        XCTAssertGreaterThanOrEqual(pending, 3)
        let calls = await cpu.calls
        XCTAssertEqual(calls, 0)
    }

    func testPendingNativeDraftPublishesAfterLaterImmediateLookupWithoutCPU() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativePendingDraftProbe()
        let fence = NativeMutationFence()
        let run = await start(cpu: cpu, governor: governor, provider: nil, draftProvider: { batch in
            if batch.source == .microphone { return await probe.pending(batch) }
            return .immediate(.init(batch: batch, text: "Headphone fixture arrived immediately."))
        })
        run.continuation.yield(sample())
        let pending = try await pendingDraft(from: probe, governor: governor)
        let original = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(original?.transcriptStatus, "pending")
        XCTAssertEqual(original?.text, "")

        run.continuation.yield(sample(source: .system, mappedSystem: true))
        try await wait { try await self.queries.searchTranscriptions(query: "Headphone").count == 1 }
        pending.yield("Deferrednative fixture arrived later.", fence: fence)
        try await wait { try await self.queries.searchTranscriptions(query: "Deferrednative").count == 1 }
        await assertNativeUsedNoCPU(cpu, governor)
        await stop(run)
        try await reopenDatabase()

        let durable = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(durable?.text, "Deferrednative fixture arrived later.")
        XCTAssertEqual(durable?.transcriptStatus, "needs_repair")
        XCTAssertEqual(durable?.audioPath, pending.batch.relativePath)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(pending.batch.relativePath))
        XCTAssertEqual(decoded.data.count, Int(pending.batch.frameCount) * 2)
        let hits = try await queries.searchTranscriptions(query: "Deferrednative")
        XCTAssertEqual(hits.map(\.id), [pending.batch.rawBatchID])
    }

    #if DEBUG
    func testPendingNativeDraftPublishesForForcedRecoveryPCM() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativePendingDraftProbe()
        let run = await start(cpu: cpu, governor: governor, forceRecoveryPCM: true, provider: nil,
                              draftProvider: { await probe.pending($0) })
        let captured = sample()
        run.continuation.yield(captured)
        let pending = try await pendingDraft(from: probe, governor: governor)
        XCTAssertTrue(AudioRecoveryPath.isRecording(pending.batch.relativePath))
        pending.yield("Recoverydraft fixture from saved PCM.", fence: NativeMutationFence())
        try await wait { try await self.queries.searchTranscriptions(query: "Recoverydraft").count == 1 }

        let durable = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(durable?.transcriptStatus, "needs_repair")
        XCTAssertEqual(durable?.audioPath, pending.batch.relativePath)
        let decoded = try AudioFileDecoder.decodeToPCM(fileURL: root.appendingPathComponent(pending.batch.relativePath))
        XCTAssertEqual(decoded.data, captured.audioData)
        await assertNativeUsedNoCPU(cpu, governor)
        await stop(run)
    }

    func testPendingNativeGrantRevokedAtCommitRollsBackSearchableWords() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativePendingDraftProbe()
        let fence = NativeMutationFence()
        let staged = expectation(description: "SQLite stages the late draft before revocation")
        await queries.setPendingTransactionWillCommitForTesting {
            fence.invalidate()
            staged.fulfill()
        }
        let run = await start(cpu: cpu, governor: governor, provider: nil,
                              draftProvider: { await probe.pending($0) })
        run.continuation.yield(sample())
        let pending = try await pendingDraft(from: probe, governor: governor)
        pending.yield("Revokedlate fixture text.", fence: fence)
        await fulfillment(of: [staged], timeout: 5)
        // The actor turn after the hook observes the transaction's final outcome.
        await queries.setPendingTransactionWillCommitForTesting(nil)
        let saved = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(saved?.transcriptStatus, "pending")
        XCTAssertEqual(saved?.text, "")
        let hits = try await queries.searchTranscriptions(query: "Revokedlate")
        XCTAssertTrue(hits.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(pending.batch.relativePath).path))
        await assertNativeUsedNoCPU(cpu, governor)
        await stop(run)
    }
    #endif

    func testPendingNativeDraftCannotReplaceChangedOriginal() async throws {
        try await checkPendingDraftDoesNotPublish { pending in
            let url = self.root.appendingPathComponent(pending.batch.relativePath)
            let original = try Data(contentsOf: url)
            try (original + Data([0])).write(to: url, options: .atomic)
        }
    }

    func testPendingNativeDraftCannotReplaceEditedPendingRow() async throws {
        try await checkPendingDraftDoesNotPublish { pending in
            try await self.queries.updateBatchOutcome(id: pending.batch.rawBatchID, text: "Edited fixture words.",
                transcriptStatus: "pending", detectedLanguage: nil, audioVariant: "raw", qualityFlags: nil)
        } verify: { saved in
            XCTAssertEqual(saved, "Edited fixture words.")
        }
    }

    func testPendingNativeDraftCannotPublishAlongsideCompletedSibling() async throws {
        try await checkPendingDraftDoesNotPublish { pending in
            let origin = pending.batch.range.source.approximateOrigin
            _ = try await self.queries.insertTranscription(sessionID: nil, text: "Completed fixture words.",
                startTime: origin, endTime: origin.addingTimeInterval(1), source: pending.batch.source,
                confidence: nil, words: [], batchAudioPath: pending.batch.relativePath)
        }
        let siblings = try await queries.searchTranscriptions(query: "Completed")
        XCTAssertEqual(siblings.map(\.text), ["Completed fixture words."])
    }

    func testPendingNativeDraftTimeoutLeavesRecordingForCPUFallback() async throws {
        let cpuText = "CPU fallback recovered the retained recording."
        let lateText = "Expirednative fixture words must remain unpublished."
        let cpu = NativeReuseCPU(text: cpuText), governor = NativeReuseGovernor(), probe = NativePendingDraftProbe()
        let expired = expectation(description: "Unfinished native response is released at its deadline")
        let committed = expectation(description: "CPU fallback publishes the retained recording exactly once")
        committed.assertForOverFulfill = true
        let run = await start(cpu: cpu, governor: governor, provider: nil, draftProvider: { batch in
            await probe.pending(batch) { elapsed in
                XCTAssertGreaterThanOrEqual(elapsed, .seconds(4))
                XCTAssertLessThan(elapsed, .seconds(5), "Allow one second for fixture setup and scheduling")
                expired.fulfill()
            }
        }, onCommit: { receipt in
            XCTAssertFalse(receipt.firstPassText.contains(lateText), "Expired native text cannot commit")
            XCTAssertEqual(receipt.firstPassText, cpuText)
            committed.fulfill()
        })
        run.continuation.yield(sample())
        let pending = try await pendingDraft(from: probe, governor: governor)
        await fulfillment(of: [expired], timeout: 6)
        // The cancellation callback can run before AsyncStream rejects new values.
        // Offer a valid late draft here, then check stream closure after joining the worker.
        _ = pending.send(lateText, fence: NativeMutationFence())
        let saved = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(saved?.transcriptStatus, "pending")
        XCTAssertEqual(saved?.text, "")
        await assertNativeUsedNoCPU(cpu, governor)

        await governor.grantOne()
        // The test must not compete with admission by polling the writer.
        await fulfillment(of: [committed], timeout: 5)
        let savedHits = try await queries.searchTranscriptions(query: "recovered")
        XCTAssertEqual(savedHits.count, 1)
        let calls = await cpu.calls
        XCTAssertGreaterThan(calls, 0)
        await stop(run)
        pending.assertTerminated()
        let lateHits = try await queries.searchTranscriptions(query: "Expirednative")
        XCTAssertTrue(lateHits.isEmpty)
    }

    func testStoppingCancelsPendingNativeDraftAndLeavesOriginal() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativePendingDraftProbe()
        let released = expectation(description: "Stop releases the unfinished response")
        let run = await start(cpu: cpu, governor: governor, provider: nil,
                              draftProvider: { await probe.pending($0) { _ in released.fulfill() } })
        run.continuation.yield(sample())
        let pending = try await pendingDraft(from: probe, governor: governor)
        await stop(run)
        await fulfillment(of: [released], timeout: 1)
        pending.assertTerminated()
        let saved = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(saved?.transcriptStatus, "pending")
        XCTAssertEqual(saved?.text, "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(pending.batch.relativePath).path))
        await assertNativeUsedNoCPU(cpu, governor)
    }

    func testCPUClaimReleasesPendingNativeDraftAndCompletesFullPass() async throws {
        let releaseCPU = AsyncStream<Void>.makeStream()
        defer { releaseCPU.continuation.finish() }
        let cpu = NativeReuseCPU(text: "Fullpass fixture completed the recording.") {
            for await _ in releaseCPU.stream {}
        }
        let governor = NativeReuseGovernor(), probe = NativePendingDraftProbe()
        let lostClaim = expectation(description: "CPU claim releases the competing native response")
        let run = await start(cpu: cpu, governor: governor, provider: nil,
                              draftProvider: { await probe.pending($0) { _ in lostClaim.fulfill() } })
        run.continuation.yield(sample())
        let pending = try await pendingDraft(from: probe, governor: governor)
        await governor.grantOne()
        try await wait { await cpu.calls == 1 }
        await fulfillment(of: [lostClaim], timeout: 1)
        let duringCPU = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(duringCPU?.transcriptStatus, "pending")
        XCTAssertEqual(duringCPU?.text, "")

        releaseCPU.continuation.finish()
        try await wait { try await self.queries.searchTranscriptions(query: "Fullpass").count == 1 }
        await stop(run)
        pending.assertTerminated()
    }

    private func pendingDraft(from probe: NativePendingDraftProbe,
                              governor: NativeReuseGovernor) async throws -> NativePendingDraftProbe.Candidate {
        // The fresh lane only requests a permit after the initial lookup releases the row.
        try await wait { await governor.kinds.contains(.freshTranscription) }
        let candidate = await probe.candidate
        return try XCTUnwrap(candidate)
    }

    private func assertNativeUsedNoCPU(_ cpu: NativeReuseCPU, _ governor: NativeReuseGovernor) async {
        let calls = await cpu.calls, initializations = await cpu.initializations, releases = await governor.releases
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(initializations, 0)
        XCTAssertEqual(releases, 0)
    }

    private func checkPendingDraftDoesNotPublish(
        change: (NativePendingDraftProbe.Candidate) async throws -> Void,
        verify: (String?) -> Void = { XCTAssertEqual($0, "") }
    ) async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor(), probe = NativePendingDraftProbe()
        let published = expectation(description: "Invalid late response must never commit")
        published.isInverted = true
        let run = await start(cpu: cpu, governor: governor, provider: nil,
                              draftProvider: { await probe.pending($0) }, onCommit: { _ in published.fulfill() })
        run.continuation.yield(sample())
        let pending = try await pendingDraft(from: probe, governor: governor)
        try await change(pending)
        pending.yield("Invalidlate fixture text.", fence: NativeMutationFence())
        await fulfillment(of: [published], timeout: 1)
        let saved = try await queries.getContextEntry(id: pending.batch.rawBatchID)
        XCTAssertEqual(saved?.transcriptStatus, "pending")
        verify(saved?.text)
        let hits = try await queries.searchTranscriptions(query: "Invalidlate")
        XCTAssertTrue(hits.isEmpty)
        await assertNativeUsedNoCPU(cpu, governor)
        await stop(run)
    }

    func testCompanionOwnedRepairsDoNotHideLaterUnownedWork() async throws {
        let cpu = NativeReuseCPU(), governor = NativeReuseGovernor()
        let writer = AudioSegmentWriter(storageRoot: root)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let (path, size) = try await writer.writeFullBatch(audioData: sample().audioData,
            sampleRate: 16_000, channels: 1, timestamp: origin, source: .microphone)
        var ownedIDs = Set<Int64>()
        for index in 0..<66 {
            let from = origin.addingTimeInterval(Double(index) * 2)
            let to = from.addingTimeInterval(1)
            let id = try await queries.insertRawBatch(startTime: from, endTime: to,
                source: .microphone, audioPath: path, audioSize: size)
            let pending = UntranscribedBatch(id: id, startTime: from, endTime: to,
                source: .microphone, audioPath: path, audioSize: size)
            let updated = try await queries.updatePendingRawBatchOutcome(pending, text: "Original draft words.",
                transcriptStatus: "needs_repair", detectedLanguage: "en", audioVariant: "raw",
                qualityFlags: AudioPreparationMetadata.nativeFirstPassPending + "," + AudioPreparationMetadata.firstPassRepairPending)
            XCTAssertTrue(updated)
            if index < 65 { ownedIDs.insert(id) }
        }
        let owned = ownedIDs
        let run = await start(cpu: cpu, governor: governor, repairOwner: { owned.contains($0) }, provider: nil)
        await governor.grantOne(); await governor.grantOne()
        try await wait { await governor.releases >= 2 }
        let calls = await cpu.calls
        XCTAssertGreaterThan(calls, 0, "An unowned repair after 65 owned rows must make progress")
        let first = try await queries.getOldestRepairBatch()
        XCTAssertEqual(first?.id, owned.min(), "Owned draft rows remain unchanged")
        await stop(run)
    }

    private func start(cpu: any TranscriptionProtocol, governor: NativeReuseGovernor,
                       compactContainerPadding: Bool = false,
                       forceRecoveryPCM: Bool = false,
                       repairOwner: AudioProcessingManager.DeferredRepairOwner? = nil,
                       provider: AudioProcessingManager.NativeFirstPassProvider?,
                       draftProvider: (@Sendable (NativeFirstPassBatch) async throws -> NativeDraftReply)? = nil,
                       onCommit: AudioProcessingManager.CommittedBatchHandler? = nil) async -> NativeReuseRun {
        let writer = AudioSegmentWriter(storageRoot: root, compactContainerPadding: compactContainerPadding)
        #if DEBUG
        if forceRecoveryPCM { await writer.simulateUnsupportedAACForTesting() }
        #endif
        let manager = AudioProcessingManager(transcriptionService: cpu, transcriptionQueries: queries,
            audioWriter: writer, governor: governor, config: .init(minimumConfidence: 0, maxBufferDuration: 1))
        let media = self.media!, database = self.database!, queries = self.queries!
        let registrationInstalled = await manager.setPersistedBatchRegistration { receipt in
            try await media.register(receipt, queries: queries, database: database)
        }
        XCTAssertTrue(registrationInstalled)
        await manager.setWindowedQualityReader(media.reader(queries: queries, database: database))
        let ownershipInstalled = await manager.setDeferredRepairOwner(repairOwner)
        XCTAssertTrue(ownershipInstalled)
        let callbackInstalled = await manager.setCommittedBatchHandler(onCommit)
        XCTAssertTrue(callbackInstalled)
        let installed: Bool
        if let draftProvider { installed = await manager.setNativeDraftProvider(draftProvider) }
        else { installed = await manager.setNativeFirstPassProvider(provider) }
        XCTAssertTrue(installed)
        let pair = AsyncStream<CapturedAudio>.makeStream()
        let task = Task { await manager.startProcessing(audioStream: pair.stream) }
        let run = NativeReuseRun(manager: manager, continuation: pair.continuation, task: task)
        addTeardownBlock { await self.stop(run) }
        return run
    }

    private func seedWindowedDraft(_ draft: String) async throws -> Int64 {
        let governor = NativeReuseGovernor()
        let run = await start(cpu: NativeReuseCPU(), governor: governor, provider: nil)
        run.continuation.yield(sample())
        try await wait { try await self.queries.getOldestUntranscribedBatch() != nil }
        await stop(run)
        let pending = try await queries.getOldestUntranscribedBatch()
        let row = try XCTUnwrap(pending)
        try await queries.updateBatchOutcome(id: row.id, text: draft, transcriptStatus: "pending", detectedLanguage: nil,
            audioVariant: "raw", qualityFlags: AudioPreparationMetadata.windowedExcerpt)
        return row.id
    }
    private func sample(source: AudioSource = .microphone, mappedSystem: Bool = false, origin: Date = Date()) -> CapturedAudio {
        let pcm = (0..<16_000).map { Int16(sin(Double($0) * 0.08) * 4_000) }
        let identity = LiveAudioSampleIdentity(recordingGeneration: UUID(), continuityID: UUID(),
            startSample: 0, sampleCount: 16_000, sampleRate: 16_000, approximateOrigin: origin)
        return .init(timestamp: origin, audioData: pcm.withUnsafeBytes { Data($0) }, duration: 1,
            source: source, sampleIdentity: source == .microphone || mappedSystem ? identity : nil)
    }
    private func stop(_ run: NativeReuseRun) async {
        await run.manager.stopProcessing(); run.continuation.finish(); await run.task.value
    }
    private func reopenDatabase() async throws {
        try await database.close()
        database = DatabaseManager(databasePath: root.appendingPathComponent("private.db").path)
        try await database.initialize()
        let connection = await database.getConnection()
        queries = AudioTranscriptionQueries(db: try XCTUnwrap(connection))
    }
    private func grantAfterPersisted(_ governor: NativeReuseGovernor) async throws {
        try await wait { ((try? await self.queries.getUntranscribedBatchCount()) ?? 0) > 0 }
        await governor.grantOne()
    }
    private func wait(_ condition: () async throws -> Bool, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeReuseFixtureError.timeout(line)
    }
}

private enum NativeReuseFixtureError: Error {
    case invalidRecording, timeout(UInt)
}

/// Processing tests do not link the App catalogue. Use its real staged recording
/// and database checks, with private manifests retained across fixture DB reopens.
private actor NativeReuseMedia {
    private let root: URL
    private let storeID: UUID
    private let privacy = NativeMutationFence()
    private var manifests: [String: AudioMediaManifest] = [:]

    init(root: URL, storeID: UUID) {
        self.root = root
        self.storeID = storeID
    }

    nonisolated static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func register(_ receipt: PersistedAudioBatchReceipt, queries: AudioTranscriptionQueries,
                  database: DatabaseManager) async throws -> AudioMediaManifest {
        let bytes = try Data(contentsOf: receipt.fileURL)
        guard receipt.fileURL == root.appendingPathComponent(receipt.relativePath),
              Int64(bytes.count) == receipt.fileSize, receipt.sampleRate == 16_000, receipt.channels == 1 else {
            throw NativeReuseFixtureError.invalidRecording
        }
        let digest = Self.digest(bytes)
        if AudioRecoveryPath.isRecording(receipt.relativePath) {
            let staged = try AudioSegmentWriter.stagedRecoveryRecording(storageRoot: root, relativePath: receipt.relativePath)
            let row = try await queries.getRetainedFirstPassEntry(id: receipt.rawBatchID)
            guard let staged, staged.sha256 == digest, staged.bytes == receipt.fileSize,
                  staged.source == receipt.source, staged.frameCount == receipt.frameCount,
                  staged.start == receipt.startTimestamp, staged.end == receipt.endTimestamp,
                  staged.sourceRanges == receipt.sourceRanges,
                  staged.sourceMappingIncomplete == receipt.sourceMappingIncomplete,
                  staged.privacySampleMap == receipt.privacySampleMap,
                  row?.transcriptStatus == "awaiting_media", row?.audioPath == receipt.relativePath else {
                throw NativeReuseFixtureError.invalidRecording
            }
        }
        let manifest = AudioMediaManifest(nativeStoreID: storeID, source: receipt.source,
            relativePath: receipt.relativePath, sha256: digest, frameCount: receipt.frameCount,
            sourceRanges: receipt.sourceRanges, privacySampleMap: receipt.privacySampleMap)
        try await database.requireAudioPrivacyAccess(to: manifest)
        try await database.registerAudioPrivacyClock(manifest)
        manifests[receipt.relativePath] = manifest
        return manifest
    }

    private func manifest(at path: String) -> AudioMediaManifest? { manifests[path] }

    nonisolated func reader(queries: AudioTranscriptionQueries, database: DatabaseManager) -> WindowedExcerptQualityReader {
        WindowedExcerptQualityReader(privacyPermit: { self.privacy }, registeredOriginal: { path in
            await self.manifest(at: path) != nil
        }) { row in
            guard let manifest = await self.manifest(at: row.audioPath),
                  try await queries.pendingRawBatchMatches(row) else {
                throw NativeReuseFixtureError.invalidRecording
            }
            let bytes = try Data(contentsOf: self.root.appendingPathComponent(row.audioPath))
            guard Self.digest(bytes) == manifest.sha256 else { throw NativeReuseFixtureError.invalidRecording }
            if manifest.hasRecoveryPCMOrigin {
                guard try await queries.pendingRecoveryMediaMatches(row, manifest: manifest) else {
                    throw NativeReuseFixtureError.invalidRecording
                }
            }
            try await database.requireAudioPrivacyAccess(to: manifest)
            return (manifest, bytes)
        }
    }
}

private struct NativeReuseRun {
    let manager: AudioProcessingManager
    let continuation: AsyncStream<CapturedAudio>.Continuation
    let task: Task<Void, Never>
}
private actor NativeReuseProbe {
    var batch: NativeFirstPassBatch?
    func receive(_ batch: NativeFirstPassBatch) { self.batch = batch }
}
private actor NativePendingDraftProbe {
    struct Candidate: Sendable {
        let batch: NativeFirstPassBatch
        let continuation: AsyncStream<NativeFirstPassText>.Continuation

        func send(_ text: String, fence: NativeMutationFence) -> AsyncStream<NativeFirstPassText>.Continuation.YieldResult {
            let range = batch.range.source.startSample..<(batch.range.source.startSample + batch.frameCount)
            let draft = NativeFirstPassText(batch: batch, text: text, recognisedRanges: [range])
            return continuation.yield(draft.admitted(by: fence))
        }

        func yield(_ text: String, fence: NativeMutationFence) {
            guard case .enqueued = send(text, fence: fence) else {
                XCTFail("The pending draft must still be accepted by the response stream")
                return
            }
        }

        func assertTerminated(file: StaticString = #filePath, line: UInt = #line) {
            guard case .terminated = send("Closed stream fixture.", fence: NativeMutationFence()) else {
                XCTFail("A discarded response cannot receive later values", file: file, line: line)
                return
            }
        }
    }

    private(set) var candidate: Candidate?

    func pending(_ batch: NativeFirstPassBatch, onCancellation: (@Sendable (Duration) -> Void)? = nil) -> NativeDraftReply {
        let pair = AsyncStream<NativeFirstPassText>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let requestedAt = ContinuousClock.now
        pair.continuation.onTermination = { termination in
            guard let onCancellation else { return }
            guard case .cancelled = termination else {
                XCTFail("The unfinished native response must be cancelled")
                return
            }
            onCancellation(requestedAt.duration(to: .now))
        }
        candidate = Candidate(batch: batch, continuation: pair.continuation)
        return .pending(pair.stream)
    }
}

private actor NativeReuseGovernor: BackgroundProcessingProtocol {
    private var grants = 0
    var releases = 0
    var kinds: [BackgroundProcessingKind] = []
    func grantOne() { grants += 1 }
    func acquire(_ kind: BackgroundProcessingKind) async throws -> BackgroundProcessingPermit {
        kinds.append(kind)
        while grants == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try Task.checkCancellation(); grants -= 1
        return .init(threadCount: 2)
    }
    func release(_ permit: BackgroundProcessingPermit) { releases += 1 }
}
private actor NativeReuseCPU: TranscriptionProtocol {
    private let text: String
    var calls = 0
    var initializations = 0
    var firstAudio: Data?
    private let beforeReturn: (@Sendable () async -> Void)?
    init(text: String = "Stuart confirmed twelve dollars.", beforeReturn: (@Sendable () async -> Void)? = nil) {
        self.text = text
        self.beforeReturn = beforeReturn
    }
    func initialize() { initializations += 1 }
    func cleanup() {}
    func transcribe(_ audioData: Data) async throws -> TranscriptionResult { .init(text: "CPU fallback") }
    func transcribeWithTimestamps(_ audioData: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        calls += 1
        if firstAudio == nil { firstAudio = audioData }
        XCTAssertFalse(audioData.isEmpty)
        await beforeReturn?()
        return .init(text: text, words: text.isEmpty ? [] : [
            .init(word: text, start: 0, end: 1, confidence: 0.99)
        ], language: "en", duration: 1)
    }
}
