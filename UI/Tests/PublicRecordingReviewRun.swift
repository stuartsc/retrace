import CryptoKit
import Foundation
import Shared
import Storage
@testable import App
@testable import Database
@testable import Processing

/// Runs the normal automatic workers against the private public-speech replay store.
enum PublicRecordingReviewRun {
    static func run(root: URL, db: DatabaseManager, queries: AudioTranscriptionQueries,
                    lineage: ConversationAudioLineage,
                    markers: TimelineMarkerService, media: MarkerAudioMediaService, output: AudioPrivacyOutput,
                    start: Date, end: Date, small: URL, turbo: URL,
                    observe: @escaping @Sendable (String) async throws -> Void) async throws {
        let pending = try await queries.getUntranscribedBatches(limit: 25)
        guard start < end, (1...24).contains(pending.count),
              pending.allSatisfy({ $0.startTime >= start && $0.endTime <= end && $0.source.isNativeCaptureTrack })
        else { throw Failure.unexpectedFixture }
        let paths = Set(pending.map(\.audioPath))
        guard paths.count == pending.count else { throw Failure.unexpectedFixture }
        let recoveryCount = paths.filter(AudioRecoveryPath.isRecording).count
        let allAAC = paths.allSatisfy { path in
            let file = URL(fileURLWithPath: path)
            return file.lastPathComponent.hasPrefix("batch_") && file.pathExtension == "m4a"
        }
        guard recoveryCount == pending.count || allAAC else { throw Failure.unexpectedFixture }
        let storeID = try await db.activityStoreID()
        let writer = AudioSegmentWriter(storageRoot: root)
        let pendingReader = LiveAudioContextReader(database: db)
        let reviewReader = LiveAudioContextReader(database: db, conversationLineage: lineage)
        let clock = QuietGrantClock()
        let scheduler = ConsumableBackgroundGrant()
        let governor = BackgroundProcessingGovernor(scheduler: scheduler, monotonicNow: { clock.now })
        let firstPass = MeasuredWhisper(service: .init(modelPath: small.path, useGPU: false), architecture: .small)
        let laterPasses = MeasuredWhisper(
            service: .init(modelPath: turbo.path, samplingStrategy: .beamSearch(beamSize: 5), useGPU: false,
                           modelResidency: .onDemand(idleTimeout: .seconds(90))),
            architecture: .largeV3Turbo)
        let inference = BackgroundTranscriptionService(service: laterPasses, governor: governor, qualityModelURL: turbo)
        let manager = AudioProcessingManager(transcriptionService: firstPass, transcriptionQueries: queries,
            audioWriter: writer, governor: governor, automaticQueueReader: pendingReader)
        await manager.setWindowedQualityReader(.init(agreement: output.readingAgreement,
            privacyPermit: { try output.permit() }) { batch in
                guard paths.contains(batch.audioPath) else { throw MarkerAudioMediaError.unavailable }
                return try await WindowedExcerptAudio.readRegistered(batch, storeID: storeID, queries: queries,
                    markers: markers, media: media)
            })
        await manager.setStandaloneExcerptReviewAvailability { _ in
            await inference.hasRecentUsableQualityResult() ? .ready : .warming
        }

        let mediaReader = AudioRefinementMediaReader(agreement: output.readingAgreement,
            privacyPermit: { try output.permit() }) { path, source in
                let fence = try output.permit()
                guard paths.contains(path), let manifest = try await markers.audioManifest(relativePath: path, recordMetrics: false),
                      manifest.nativeStoreID == storeID, manifest.source == source else {
                    throw MarkerAudioMediaError.unavailable
                }
                let bytes = try await media.verifiedBytes(for: manifest, recordMetrics: false)
                try fence.withAdmission {}
                return (manifest, bytes)
            }
        let automaticReader: AutomaticAudioReviewReader = { reviewReader }
        let quality = AudioRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader)
        let context = AudioContextualRefinementManager(transcriptionService: inference, transcriptionQueries: queries,
            audioWriter: writer, storageRoot: root, mediaReader: mediaReader, automaticReader: automaticReader,
            power: { (true, false) })
        await quality.setPass1ActiveCheck { await manager.isTranscribing }

        let outcome: Result<Void, any Error>
        do {
            clock.advance(1)
            await governor.updateEnvironment(quietEnvironment(date: end, uptime: clock.now))
            let remaining = try await finishFirstPass(manager, queries: queries, governor: governor,
                clock: clock, scheduler: scheduler, model: firstPass, end: end)
            let smallCalls = await firstPass.counts
            let processed = remaining == 0 && smallCalls.unprompted > 0
            print("PUBLIC_REVIEW stage=first status=\(processed ? "complete" : "incomplete") "
                + "pending_before=\(pending.count) pending_after=\(remaining) recovery_recordings=\(recoveryCount) "
                + "small_readings=\(smallCalls.unprompted) small_errors=\(smallCalls.errors)")
            guard smallCalls.wrongModel == 0 else { throw Failure.unexpectedModel }
            await firstPass.cleanup()
            try await reportSaved("processed", reader: reviewReader, start: start, end: end, paths: paths)
            try await observe("processed")
            let review = try await finishReview(governor: governor, scheduler: scheduler, clock: clock, reader: reviewReader,
                quality: quality, context: context, inference: inference, model: laterPasses,
                end: end, fixtureLimit: pending.count)
            print("PUBLIC_REVIEW stage=automatic status=\(review.rawValue)")
            try await reportSaved("reviewed", reader: reviewReader, start: start, end: end, paths: paths)
            try await observe("reviewed")
            // Completion here means the requested measurement finished. Keep
            // the full observations even for a stalled worker. The linked CLI
            // check separately requires actual inference and durable reviews.
            outcome = .success(())
        } catch { outcome = .failure(error) }
        await governor.close()
        await firstPass.cleanup()
        await inference.cleanup()
        await pendingReader.close()
        await reviewReader.close()
        try outcome.get()
    }

    private enum Failure: Error {
        case unexpectedFixture
        case reviewTurnTimedOut
        case reviewIncomplete
        case unexpectedModel
    }

    private enum ReviewCompletion: String {
        case exhausted, deferred, timedOut
    }

    private static func quietEnvironment(date: Date, uptime: TimeInterval) -> BackgroundProcessingEnvironment {
        .init(idleSeconds: 300, resourceUsage: .init(observedAt: date, sampleUptime: uptime,
            cpuPercent: 12, systemFiveSecondCPUPercent: 25,
            oneMinute: .init(cpuPercent: 12, sampledSeconds: 60, elapsedSeconds: 60), isCurrent: true))
    }

    private static func reportSaved(_ stage: String, reader: LiveAudioContextReader, start: Date, end: Date,
                                    paths: Set<String>) async throws {
        let rows = try await reader.getTranscriptions(from: start, to: end, limit: 256, includeActivityRows: true)
        guard rows.count < 256 else { throw Failure.unexpectedFixture }
        var first: Set<String> = [], quality: Set<String> = [], context: Set<String> = [], retained: Set<String> = []
        for row in rows {
            guard let path = row.batchAudioPath ?? row.audioPath, paths.contains(path) else { throw Failure.unexpectedFixture }
            let flags = (row.qualityFlags ?? "").split(separator: ",")
            if row.transcriptionPass == 1, !row.text.isEmpty { first.insert(path) }
            if row.transcriptionPass >= 2 || flags.contains(Substring(AudioPreparationMetadata.wordReview)) {
                quality.insert(path)
            }
            if row.transcriptionPass == 3 || flags.contains(Substring(AudioPreparationMetadata.contextReview)) {
                context.insert(path)
            }
            if AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags) { retained.insert(path) }
        }
        print("PUBLIC_REVIEW stage=\(stage) first_pass=\(first.count) quality_checked=\(quality.count) "
            + "context_checked=\(context.count) retained_excerpts=\(retained.count)")
    }

    private static func finishFirstPass(_ manager: AudioProcessingManager, queries: AudioTranscriptionQueries,
                                        governor: BackgroundProcessingGovernor, clock: QuietGrantClock,
                                        scheduler: ConsumableBackgroundGrant, model: MeasuredWhisper,
                                        end: Date) async throws -> Int {
        // An open stream runs the ordinary saved-audio worker without opening a capture device.
        let channel = AsyncStream<CapturedAudio>.makeStream()
        let worker = Task { await manager.startProcessing(audioStream: channel.stream) }
        let outcome: Result<Int, any Error>
        do {
            // Rejected reads can return once for an independent repair. Even
            // a successful CPU run can therefore require two jobs per file.
            let began = ContinuousClock.now
            let deadline = began + .seconds(720)
            var previous = await model.counts
            var pending = try await queries.getUntranscribedBatchCount()
            while pending > 0, ContinuousClock.now < deadline {
                // The injected governor has no system observer. Match the
                // production one-second wake so paced waiters get another
                // admission check after their real-time rest has elapsed.
                try await Task.sleep(for: .seconds(1))
                scheduler.grant()
                await governor.updateEnvironment(quietEnvironment(date: end, uptime: clock.now))
                pending = try await queries.getUntranscribedBatchCount()
                let counts = await model.counts
                if counts != previous {
                    let seconds = began.duration(to: .now).components.seconds
                    print("PUBLIC_WORKER_PROGRESS elapsed=\(seconds) pending=\(pending) "
                        + "reads=\(counts.unprompted) repeated_inputs=\(counts.repeatedInputs) "
                        + "repeated_words=\(counts.repeatedWords) errors=\(counts.errors)")
                    previous = counts
                }
            }
            outcome = .success(pending)
        } catch { outcome = .failure(error) }
        channel.continuation.finish()
        worker.cancel()
        await worker.value
        return try outcome.get()
    }

    private enum Eligibility: String {
        case eligible, exhausted, scanIncomplete

        init(_ selection: AudioTranscriptionQueries.AutomaticRefinementSelection) {
            switch selection {
            case .candidate: self = .eligible
            case .exhausted: self = .exhausted
            case .scanIncomplete: self = .scanIncomplete
            }
        }
    }

    private static func finishReview(governor: BackgroundProcessingGovernor, scheduler: ConsumableBackgroundGrant,
                                     clock: QuietGrantClock, reader: LiveAudioContextReader,
                                     quality: AudioRefinementManager, context: AudioContextualRefinementManager,
                                     inference: BackgroundTranscriptionService, model: MeasuredWhisper,
                                     end: Date, fixtureLimit: Int) async throws -> ReviewCompletion {
        var priority = AudioReviewPriority()
        var previous = await model.counts
        var unchanged = 0
        let deadline = ContinuousClock.now + .seconds(1_200)
        for turn in 1...min(fixtureLimit * 5 + 4, 48) {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return .timedOut }
            // Advance only the inter-turn wait. Native inference takes real time.
            clock.advance(60)
            let environment = quietEnvironment(date: end, uptime: clock.now)
            await governor.updateEnvironment(environment)
            scheduler.grant()
            await governor.updateEnvironment(environment)
            do {
                priority = try await runTurn(priority, governor: governor, quality: quality, context: context,
                    now: end, timeout: min(remaining, .seconds(240)))
            } catch Failure.reviewTurnTimedOut { return .timedOut }
            let recentSince = end.addingTimeInterval(-AudioReviewPriority.recentWindow)
            let qualityRemaining = try await Eligibility(reader.selectAutomaticRefinement(inputPass: 1,
                recentSince: recentSince, before: nil, excluding: [], requireNearbyContext: false))
            let contextRemaining = try await Eligibility(reader.selectAutomaticRefinement(inputPass: 2,
                recentSince: recentSince, before: nil, excluding: [], requireNearbyContext: true))
            let counts = await model.counts
            let ready = await inference.hasRecentUsableQualityResult()
            print("PUBLIC_REVIEW stage=automatic turn=\(turn) turbo_unprompted=\(counts.unprompted) "
                + "turbo_contextual=\(counts.prompted) turbo_errors=\(counts.errors) ready=\(ready) "
                + "quality_remaining=\(qualityRemaining.rawValue) context_remaining=\(contextRemaining.rawValue)")
            guard counts.wrongModel == 0 else { throw Failure.unexpectedModel }
            if qualityRemaining == .exhausted, contextRemaining == .exhausted { return .exhausted }
            unchanged = counts == previous ? unchanged + 1 : 0
            previous = counts
            // Candidate retries use a separate continuous clock. Do not report
            // a stalled queue until a complete cooldown has had time to elapse.
            if unchanged == 2 {
                guard ContinuousClock.now + .seconds(121) < deadline else { return .timedOut }
                try await Task.sleep(for: .seconds(121))
            }
            if unchanged == 3 { break }
        }
        return .deferred
    }

    private static func runTurn(_ initial: AudioReviewPriority, governor: BackgroundProcessingGovernor,
                                quality: AudioRefinementManager, context: AudioContextualRefinementManager,
                                now: Date, timeout: Duration) async throws -> AudioReviewPriority {
        try await withThrowingTaskGroup(of: AudioReviewPriority.self) { group in
            group.addTask {
                var priority = initial
                await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: governor,
                    quality: quality, context: context, now: { now }, authority: .init(.standalone), stillEnabled: { !Task.isCancelled })
                return priority
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Failure.reviewTurnTimedOut
            }
            defer { group.cancelAll() }
            guard let priority = try await group.next() else { throw Failure.reviewIncomplete }
            return priority
        }
    }

    private actor MeasuredWhisper: TranscriptionProtocol {
        struct Counts: Equatable, Sendable {
            var unprompted = 0
            var prompted = 0
            var errors = 0
            var wrongModel = 0
            var repeatedInputs = 0
            var repeatedWords = 0
        }

        private struct Read: Hashable {
            let samples: SHA256.Digest
            let language: String?
            let wordLevel: Bool
        }

        private var previousWords: [Read: SHA256.Digest] = [:]
        private let service: WhisperCppTranscriptionService
        private let architecture: WhisperModelArchitecture
        private(set) var counts = Counts()

        init(service: WhisperCppTranscriptionService, architecture: WhisperModelArchitecture) {
            self.service = service
            self.architecture = architecture
        }

        func initialize() async throws { try await service.initialize() }
        func cleanup() async { await service.cleanup() }
        func transcribe(_ audio: Data) async throws -> TranscriptionResult { try await service.transcribe(audio) }

        func transcribeWithTimestamps(_ audio: Data, wordLevel: Bool, initialPrompt: String?) async throws
            -> DetailedTranscriptionResult {
            try await transcribeWithTimestamps(audio, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
        }

        func transcribeWithTimestamps(_ audio: Data, wordLevel: Bool, initialPrompt: String?, languageHint: String?) async throws
            -> DetailedTranscriptionResult {
            do {
                let result = try await service.transcribeWithTimestamps(audio, wordLevel: wordLevel,
                    initialPrompt: initialPrompt, languageHint: languageHint)
                if result.whisperArchitecture != architecture { counts.wrongModel += 1 }
                if initialPrompt == nil {
                    counts.unprompted += 1
                    let input = Read(samples: SHA256.hash(data: audio), language: languageHint, wordLevel: wordLevel)
                    let words = SHA256.hash(data: Data(result.text.utf8))
                    if let earlier = previousWords.updateValue(words, forKey: input) {
                        counts.repeatedInputs += 1
                        if earlier == words { counts.repeatedWords += 1 }
                    }
                } else { counts.prompted += 1 }
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                counts.errors += 1
                throw error
            }
        }
    }
}
