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
        let encoderMode = try EncoderMode.fromEnvironment()
        let turboService: WhisperCppTranscriptionService
        if encoderMode != nil && ProcessInfo.processInfo.environment["RETRACE_CHECK_SCHEDULED_FACTORY"] == "1" {
            turboService = ServiceContainer.scheduledQualityModel(path: turbo.path, useGPU: false,
                reusePreference: encoderMode == .reuse ? nil : false)
        } else {
            turboService = WhisperCppTranscriptionService(
                modelPath: turbo.path, samplingStrategy: .beamSearch(beamSize: 5), useGPU: false,
                modelResidency: .onDemand(idleTimeout: .seconds(90)), reviewEncoder: encoderMode == .reuse ? .trial : .stock)
        }
        #if DEBUG
        if encoderMode != nil {
            await turboService.setReviewEncoderReuseProbeForTesting { reuse in
                EncoderSubmission.current?.record(reuse: reuse)
            }
        }
        #endif
        let laterPasses = MeasuredWhisper(service: turboService, architecture: .largeV3Turbo, encoderMode: encoderMode)
        let inference = BackgroundTranscriptionService(service: laterPasses, governor: governor, qualityModelURL: turbo)
        let manager = AudioProcessingManager(transcriptionService: firstPass, transcriptionQueries: queries,
            audioWriter: writer, governor: governor, automaticQueueReader: pendingReader)
        await manager.setWindowedQualityReader(.init(agreement: output.readingAgreement,
            privacyPermit: { try output.permit() }) { batch in
                guard paths.contains(batch.audioPath) else { throw MarkerAudioMediaError.unavailable }
                return try await WindowedExcerptAudio.readRegistered(batch, storeID: storeID, queries: queries,
                    markers: markers, media: media)
            })
        // One standalone authority covers the whole public run, as it does
        // on the recorder unless ownership switches or review is disabled.
        let authority = LocalReviewAuthority(.standalone)
        defer { authority.retire() }
        await manager.setStandaloneExcerptReviewAccess { _ in
            (await inference.hasRecentUsableQualityResult() ? .ready : .warming, authority.admission)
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
                authority: authority, end: end, fixtureLimit: pending.count)
            #if DEBUG
            try await laterPasses.validateEncoderParity()
            #endif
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
        case invalidEncoderMode
        case encoderParityRequiresDebug
        case encoderParityMissingSubmission
        case encoderParityUnexpectedSubmission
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
        let checks = TranscriptPreparation.loadedChecks(rows)
        var first: Set<String> = [], retained: Set<String> = []
        for row in rows {
            guard let path = row.batchAudioPath ?? row.audioPath, paths.contains(path) else { throw Failure.unexpectedFixture }
            if row.transcriptionPass == 1, !row.text.isEmpty { first.insert(path) }
            if AudioPreparationMetadata.isReviewedWindowedExcerpt(row.qualityFlags) { retained.insert(path) }
        }
        print("PUBLIC_REVIEW stage=\(stage) first_pass=\(first.count) quality_checked=\(checks.checked) "
            + "context_checked=\(checks.withContext) retained_excerpts=\(retained.count)")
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
                                     authority: LocalReviewAuthority, end: Date, fixtureLimit: Int) async throws -> ReviewCompletion {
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
                    now: end, authority: authority, timeout: min(remaining, .seconds(240)))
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
                                now: Date, authority: LocalReviewAuthority,
                                timeout: Duration) async throws -> AudioReviewPriority {
        try await withThrowingTaskGroup(of: AudioReviewPriority.self) { group in
            group.addTask {
                var priority = initial
                await AppCoordinator.runLocalAudioRefinementTurn(priority: &priority, governor: governor,
                    quality: quality, context: context, now: { now }, authority: authority, stillEnabled: { !Task.isCancelled })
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

    private enum EncoderMode: String, Sendable {
        case baseline, reuse

        static func fromEnvironment() throws -> Self? {
            guard let value = ProcessInfo.processInfo.environment["RETRACE_PACED_ENCODER"] else { return nil }
            #if DEBUG
            guard let mode = Self(rawValue: value) else { throw Failure.invalidEncoderMode }
            return mode
            #else
            throw Failure.encoderParityRequiresDebug
            #endif
        }
    }

    #if DEBUG
    /// A synchronous native probe can read the active receipt across the model actor hop.
    private final class EncoderSubmission: @unchecked Sendable {
        @TaskLocal static var current: EncoderSubmission?
        private let lock = NSLock()
        private var submissions: [Bool] = []

        func record(reuse: Bool) { lock.withLock { submissions.append(reuse) } }
        var observed: [Bool] { lock.withLock { submissions } }
    }

    private struct ParityDigest {
        private var hash = SHA256()

        mutating func append(_ value: UInt64) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { hash.update(bufferPointer: $0) }
        }

        mutating func append(_ value: String?) {
            append(UInt64(value == nil ? 0 : 1))
            if let value {
                append(UInt64(value.utf8.count))
                hash.update(data: Data(value.utf8))
            }
        }

        mutating func append(_ value: Double?) {
            append(UInt64(value == nil ? 0 : 1))
            if let value { append(value.bitPattern) }
        }

        mutating func append(_ digest: SHA256.Digest) {
            digest.withUnsafeBytes { hash.update(bufferPointer: $0) }
        }

        var hex: String { Self.hex(hash.finalize()) }

        static func hex(_ digest: SHA256.Digest) -> String {
            digest.map { String(format: "%02x", $0) }.joined()
        }

        static func output(_ result: DetailedTranscriptionResult) -> String {
            var digest = Self()
            digest.append(result.text)
            digest.append(result.language)
            digest.append(result.duration)
            digest.append(result.wordTimingCoverage.rawValue)
            digest.append(result.whisperArchitecture.map { String(describing: $0) })
            digest.append(UInt64(result.words.count))
            for word in result.words {
                digest.append(word.word)
                digest.append(word.start)
                digest.append(word.end)
                digest.append(word.confidence)
            }
            return digest.hex
        }
    }
    #endif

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
        private let encoderMode: EncoderMode?
        #if DEBUG
        private var encoderCalls = 0
        private var completedEligibleRead = false
        private var unexpectedSubmission = false
        #endif
        private(set) var counts = Counts()

        init(service: WhisperCppTranscriptionService, architecture: WhisperModelArchitecture,
             encoderMode: EncoderMode? = nil) {
            self.service = service
            self.architecture = architecture
            self.encoderMode = encoderMode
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
                let result = try await read(audio, wordLevel: wordLevel, initialPrompt: initialPrompt,
                    languageHint: languageHint)
                if result.whisperArchitecture != architecture { counts.wrongModel += 1 }
                #if DEBUG
                // Opt-in diagnostics for the two byte-pinned public speech packs only.
                if ProcessInfo.processInfo.environment["RETRACE_PUBLIC_MEASURE_READINGS"] == "1" {
                    let pcm = SHA256.hash(data: audio)
                    var input = ParityDigest()
                    input.append(pcm)
                    input.append(String(describing: architecture))
                    input.append(UInt64(wordLevel ? 1 : 0))
                    input.append(initialPrompt)
                    input.append(languageHint)
                    let sample: [String: Any] = [
                        "model": String(describing: architecture),
                        "samples": audio.count / 2, "pcm": ParityDigest.hex(pcm), "prompted": initialPrompt != nil,
                        "request": input.hex, "has_language_hint": languageHint != nil,
                        "language": result.language ?? "", "duration": result.duration ?? 0,
                        "word_level": wordLevel, "coverage": result.wordTimingCoverage.rawValue,
                        "text": result.text, "output": ParityDigest.output(result),
                        "words": result.words.map { [$0.word, $0.start, $0.end, $0.confidence ?? -1] as [Any] }
                    ]
                    let receipt = try JSONSerialization.data(withJSONObject: sample, options: [.sortedKeys])
                    print("PUBLIC_READING_SAMPLE " + receipt.base64EncodedString())
                    fflush(stdout)
                }
                #endif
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

        private func read(_ audio: Data, wordLevel: Bool, initialPrompt: String?, languageHint: String?) async throws
            -> DetailedTranscriptionResult {
            #if DEBUG
            if let encoderMode {
                return try await readForParity(audio, wordLevel: wordLevel, initialPrompt: initialPrompt,
                    languageHint: languageHint, mode: encoderMode)
            }
            #endif
            return try await service.transcribeWithTimestamps(audio, wordLevel: wordLevel,
                initialPrompt: initialPrompt, languageHint: languageHint)
        }

        #if DEBUG
        func validateEncoderParity() throws {
            guard encoderMode != nil else { return }
            guard !unexpectedSubmission else { throw Failure.encoderParityUnexpectedSubmission }
            guard completedEligibleRead else { throw Failure.encoderParityMissingSubmission }
        }

        private func readForParity(_ audio: Data, wordLevel: Bool, initialPrompt: String?, languageHint: String?,
                                   mode: EncoderMode) async throws -> DetailedTranscriptionResult {
            let submission = EncoderSubmission()
            encoderCalls += 1
            let call = encoderCalls
            let permit = BackgroundProcessingContext.permit
            let explicit = BackgroundProcessingContext.explicitRequest
            let threads = permit?.threadCount ?? (ProcessInfo.processInfo.isLowPowerModeEnabled ? 2 : 4)
            let eligible = wordLevel && languageHint == nil && permit != nil && !explicit
            let began = ContinuousClock.now
            let result: Result<DetailedTranscriptionResult, any Error>
            do {
                result = .success(try await EncoderSubmission.$current.withValue(submission) {
                    try await service.transcribeWithTimestamps(audio, wordLevel: wordLevel,
                        initialPrompt: initialPrompt, languageHint: languageHint)
                })
            } catch {
                result = .failure(error)
            }
            let elapsed = began.duration(to: .now).components
            let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            let status: String
            let output: String
            switch result {
            case .success(let reading):
                status = "ok"
                output = ParityDigest.output(reading)
            case .failure(let error):
                status = error is CancellationError ? "cancelled" : "error"
                output = "-"
            }
            let native = submission.observed
            let expectedReuse = mode == .reuse && eligible
            if eligible && status == "ok" && native == [expectedReuse] {
                completedEligibleRead = true
            }
            if native.isEmpty ? status == "ok" : native != [expectedReuse] {
                unexpectedSubmission = true
            }
            let pcm = SHA256.hash(data: audio)
            var input = ParityDigest()
            input.append("turbo-cpu-beam5-no-live-preview")
            input.append(pcm)
            input.append(UInt64(threads))
            input.append(UInt64(wordLevel ? 1 : 0))
            input.append(UInt64(permit == nil ? 0 : 1))
            input.append(UInt64(explicit ? 1 : 0))
            input.append(initialPrompt)
            input.append(languageHint)
            let receipt = "RETRACE_REVIEW_PARITY mode=\(mode.rawValue) call=\(call) status=\(status) threads=\(threads) "
                + "word_level=\(wordLevel) prompted=\(initialPrompt != nil) language_hint=\(languageHint != nil) "
                + "reuse=\(native.first.map { String($0) } ?? "-") elapsed_ms=\(milliseconds) "
                + "pcm_sha256=\(ParityDigest.hex(pcm)) input_sha256=\(input.hex) output_sha256=\(output)"
            // Bind each native timing block to the exact same service call on
            // stdout. Both streams are private to this opt-in authored fixture.
            FileHandle.standardError.write(Data((receipt + "\n").utf8))
            print(receipt)
            return try result.get()
        }
        #endif
    }
}
