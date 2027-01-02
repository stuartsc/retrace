import Database
import Foundation
import Metal
import Processing
import Shared
import Storage

public enum ConversationOverlapVerificationError: Error, Sendable {
    case deferred
}

/// A single, local reader-side job. Its cache holds verdicts and immutable identities only.
actor ConversationOverlapVerifier {
    /// One deadline per visible request. Finishing dictation and deferring
    /// fresh decoding share the same first-paint grace period.
    struct StartDelay: Sendable {
        let deadline: ContinuousClock.Instant

        init(now: ContinuousClock.Instant = .now) {
            deadline = now + .milliseconds(80)
        }

        func wait(unlessRecheckingVerifiedEnding: Bool = false) async throws {
            try Task.checkCancellation()
            if !unlessRecheckingVerifiedEnding && ContinuousClock.now < deadline {
                try await ContinuousClock().sleep(until: deadline)
            }
            try Task.checkCancellation()
        }
    }

    struct Evidence: Equatable, Sendable {
        let earlier: AudioTranscription
        let later: AudioTranscription
        let earlierMedia: AudioMediaManifest
        let laterMedia: AudioMediaManifest
    }

    enum CachedResult {
        case verified(ConversationOverlapProof)
        case rejected

        var proof: ConversationOverlapProof? {
            if case .verified(let proof) = self { return proof }
            return nil
        }
    }

    struct Verdict {
        private struct RowRevision: Equatable {
            let createdAt: Date
            let pass: Int
            let status: String
            let language: String?
            let confidence: Double?
            let flagsDigest: String?
            let isFullBatch: Bool

            init(_ row: AudioTranscription) {
                createdAt = row.createdAt
                pass = row.transcriptionPass
                status = row.transcriptStatus
                language = row.detectedLanguage
                confidence = row.confidence
                flagsDigest = row.qualityFlags.map(ConversationOverlapCandidate.textSHA256)
                isFullBatch = row.batchAudioPath != nil
            }
        }

        private let candidate: ConversationOverlapCandidate
        private let earlierMedia: AudioMediaManifest
        private let laterMedia: AudioMediaManifest
        private let earlierBounds: (Date, Date)
        private let laterBounds: (Date, Date)
        private let language: String?
        private let fence: NativeMutationFence
        private let proof: ConversationOverlapProof?
        private let negativeRevisions: [RowRevision]?

        init(candidate: ConversationOverlapCandidate, evidence: Evidence,
             proof: ConversationOverlapProof?, fence: NativeMutationFence) {
            self.candidate = candidate
            earlierMedia = evidence.earlierMedia
            laterMedia = evidence.laterMedia
            earlierBounds = (evidence.earlier.startTime, evidence.earlier.endTime)
            laterBounds = (evidence.later.startTime, evidence.later.endTime)
            language = ConversationOverlapVerifier.trustedLanguage(earlier: evidence.earlier, later: evidence.later)
            self.fence = fence
            self.proof = proof
            negativeRevisions = proof == nil ? [RowRevision(evidence.earlier), RowRevision(evidence.later)] : nil
        }

        func matchesVerifiedShortReading(_ current: ConversationOverlapCandidate, fence: NativeMutationFence) -> Bool {
            current.shortReading != nil && current == candidate && proof != nil && self.fence === fence && current.allowsCurrentComparison
        }

        func reuse(for current: ConversationOverlapCandidate, evidence: Evidence,
                   fence: NativeMutationFence) throws -> CachedResult? {
            guard self.fence === fence, current.sharesEndingGrant(with: candidate), current.allowsCurrentComparison,
                  current.storeID == candidate.storeID, current.source == candidate.source,
                  current.earlierFile == candidate.earlierFile, current.laterFile == candidate.laterFile,
                  current.earlierTextSHA256 == candidate.earlierTextSHA256, current.laterTextSHA256 == candidate.laterTextSHA256,
                  current.samples == candidate.samples, current.verificationWindow == candidate.verificationWindow,
                  current.words == candidate.words, current.shortReading == candidate.shortReading,
                  current.laterFinalSpelling == candidate.laterFinalSpelling,
                  current.earlierWords == candidate.earlierWords, current.laterWords == candidate.laterWords,
                  earlierMedia == evidence.earlierMedia, laterMedia == evidence.laterMedia,
                  earlierBounds == (evidence.earlier.startTime, evidence.earlier.endTime),
                  laterBounds == (evidence.later.startTime, evidence.later.endTime),
                  language == ConversationOverlapVerifier.trustedLanguage(earlier: evidence.earlier, later: evidence.later) else { return nil }

            if let proof {
                // Replacing either row requires both new rows to have agreed on a supported language.
                guard current == candidate || language != nil else { return nil }
                return try fence.withAdmission {
                    ConversationOverlapProof(candidate: current, recognisedSamples: proof.recognisedSamples,
                        checkedEarlierExclusive: proof.checkedEarlierExclusive,
                        checkedLaterExclusive: proof.checkedLaterExclusive).map(CachedResult.verified)
                }
            }
            // Negative results belong to the specific rows, even when a later pass repeats their words.
            guard current == candidate,
                  negativeRevisions == [RowRevision(evidence.earlier), RowRevision(evidence.later)] else { return nil }
            return try fence.withAdmission { .rejected }
        }
    }

    private struct Decoder {
        let url: URL
        let usesMetal: Bool
        let service: WhisperCppTranscriptionService
    }

    private struct Request {
        let id = UUID()
        let candidate: ConversationOverlapCandidate
        let fence: NativeMutationFence
        let page: CheckedRecordingEnding.Identity?
        let task: Task<ConversationOverlapProof?, Error>
        var waiters: Set<UUID>
    }

    private var active: Request?
    private var cache: [Verdict] = []
    private var cacheGeneration = UUID()
    private var pageGeneration = UUID()
    private var pageCache: [CheckedRecordingEnding.Identity: ConversationOverlapProof] = [:]
    private var ownedDecoder: Decoder?
    private var metalFailure: (url: URL, retryAfter: ContinuousClock.Instant)?
    private var closed = false

    func verify(_ candidate: ConversationOverlapCandidate, services: ServiceContainer,
                fence: NativeMutationFence, start: StartDelay) async throws -> ConversationOverlapProof? {
        try await withRequest(candidate, fence: fence, page: nil) {
            try await self.verifyCurrent(candidate, services: services, fence: fence, start: start)
        }
    }

    /// Both the display-time check and background recognition own this same
    /// slot. Dictation and shutdown can therefore interrupt and join either.
    func withRequest(_ candidate: ConversationOverlapCandidate, fence: NativeMutationFence,
                     page: CheckedRecordingEnding.Identity?,
                     work: @escaping @Sendable () async throws -> ConversationOverlapProof?) async throws -> ConversationOverlapProof? {
        try Task.checkCancellation()
        if page == nil { try Self.checkEndingGrant(candidate) }
        try fence.withAdmission {}
        guard !closed else { throw CancellationError() }
        let caller = UUID()
        let generation = cacheGeneration
        let request: Request
        if var current = active {
            guard current.candidate == candidate, current.fence === fence, current.page == page,
                  !current.task.isCancelled else {
                throw ConversationOverlapVerificationError.deferred
            }
            current.waiters.insert(caller)
            active = current
            request = current
        } else {
            let task = Task(priority: .utility) {
                if page == nil { try Self.checkEndingGrant(candidate) }
                return try await work()
            }
            request = Request(candidate: candidate, fence: fence, page: page, task: task, waiters: [caller])
            active = request
        }
        defer { if active?.id == request.id { active = nil } }
        let proof = try await withTaskCancellationHandler {
            try await request.task.value
        } onCancel: {
            Task { await self.removeWaiter(caller, from: request.id) }
        }
        try Task.checkCancellation()
        guard generation == cacheGeneration, !request.task.isCancelled else { throw CancellationError() }
        if page == nil { try Self.checkEndingGrant(candidate) }
        return try fence.withAdmission { proof }
    }

    private func removeWaiter(_ caller: UUID, from id: UUID) {
        guard active?.id == id else { return }
        active?.waiters.remove(caller)
        if active?.waiters.isEmpty == true { active?.task.cancel() }
    }

    func yieldToDictation() async {
        pageGeneration = UUID()
        let request = active
        request?.task.cancel()
        _ = await request?.task.result
    }

    func invalidate(close: Bool = false) async {
        closed = closed || close
        cacheGeneration = UUID()
        pageGeneration = UUID()
        pageCache.removeAll()
        cache.removeAll()
        let request = active
        request?.task.cancel()
        _ = await request?.task.result
        if active?.id == request?.id { active = nil }
        if close {
            await ownedDecoder?.service.cleanup()
            ownedDecoder = nil
        }
    }

    private func verifyCurrent(_ candidate: ConversationOverlapCandidate, services: ServiceContainer,
                               fence: NativeMutationFence, start: StartDelay) async throws -> ConversationOverlapProof? {
        guard Self.hasRecordingWindows(candidate) else { return nil }
        let revalidatingShortReading = cache.contains { $0.matchesVerifiedShortReading(candidate, fence: fence) }
        // Leave first paint and scrolling room. A known closing reading can
        // promptly recheck its current rows and files without starting a decoder.
        try await start.wait(unlessRecheckingVerifiedEnding: revalidatingShortReading)
        try Self.checkEndingGrant(candidate)
        try fence.withAdmission {}
        guard let current = try await evidence(for: candidate, services: services) else { return nil }
        try Self.checkEndingGrant(candidate)
        try fence.withAdmission {}
        let media = try await services.registeredAudioReader()
        for verdict in cache.reversed() {
            guard let result = try verdict.reuse(for: candidate, evidence: current, fence: fence) else { continue }
            _ = try await media.verifiedBytes(for: current.earlierMedia, recordMetrics: false)
            try Self.checkEndingGrant(candidate)
            _ = try await media.verifiedBytes(for: current.laterMedia, recordMetrics: false)
            try Self.checkEndingGrant(candidate)
            guard try await evidence(for: candidate, services: services) == current else { return nil }
            try Self.checkEndingGrant(candidate)
            return try fence.withAdmission { result.proof }
        }

        // A matching candidate is only a reason to look in the cache sooner.
        // If its evidence changed, fresh decoding still waits its turn.
        try await start.wait()
        try Self.checkEndingGrant(candidate)
        let governor = services.backgroundProcessing
        let permit = try await governor.acquire(.conversationOverlap)
        let proof: ConversationOverlapProof?
        do {
            proof = try await withTaskCancellationHandler {
                try await BackgroundProcessingContext.$permit.withValue(permit) {
                    try BackgroundProcessingContext.checkCancellation()
                    try Self.checkEndingGrant(candidate)
                    try fence.withAdmission {}
                    let earlier = try await media.verifiedBytes(for: current.earlierMedia, recordMetrics: false)
                    try Self.checkEndingGrant(candidate)
                    let later = try await media.verifiedBytes(for: current.laterMedia, recordMetrics: false)
                    try Self.checkEndingGrant(candidate)
                    return try await verifyWithLocalModel(candidate, earlierAAC: earlier, laterAAC: later,
                        languageHint: Self.trustedLanguage(earlier: current.earlier, later: current.later),
                        services: services, fence: fence)
                }
            } onCancel: { permit.cancellation.cancel() }
        } catch {
            await governor.release(permit)
            throw error
        }
        await governor.release(permit)
        try Task.checkCancellation()
        guard !permit.cancellation.isCancelled else { throw CancellationError() }

        // Reopen both exact named files and re-read both current rows. A cached certificate
        // cannot survive a replaced file, revised row, or changed privacy generation.
        try Self.checkEndingGrant(candidate)
        _ = try await media.verifiedBytes(for: current.earlierMedia, recordMetrics: false)
        try Self.checkEndingGrant(candidate)
        _ = try await media.verifiedBytes(for: current.laterMedia, recordMetrics: false)
        try Self.checkEndingGrant(candidate)
        guard try await evidence(for: candidate, services: services) == current else { return nil }
        let verdict = Verdict(candidate: candidate, evidence: current, proof: proof, fence: fence)
        try Self.checkEndingGrant(candidate)
        return try fence.withAdmission {
            if cache.count == 24 { cache.removeFirst() }
            cache.append(verdict)
            return proof
        }
    }

    /// Most pages have no matching receipts and perform no extra reads. Even
    /// when timing and words agree, check both rows, the actual audio and the
    /// current privacy decision before projection. No recogniser is started.
    func checkingSavedEndings(rows: [AudioTranscription], anchors: [Int64: ConversationAudioAnchor],
                              services: ServiceContainer, fence: NativeMutationFence) async -> [Int64: ConversationAudioAnchor] {
        await checkingSavedEndings(rows: rows, anchors: anchors, agreement: services.audioPrivacyOutput.readingAgreement,
            fence: fence, evidence: { try await self.evidence(for: $0, services: services) }, bytes: { manifest in
                try await services.registeredAudioReader().verifiedBytes(for: manifest, recordMetrics: false)
            })
    }

    func checkingSavedEndings(rows: [AudioTranscription], anchors: [Int64: ConversationAudioAnchor],
                              agreement: ExcerptReadingAgreement, fence: NativeMutationFence,
                              evidence: @escaping @Sendable (ConversationOverlapCandidate) async throws -> Evidence?,
                              bytes: @escaping @Sendable (AudioMediaManifest) async throws -> Data) async
        -> [Int64: ConversationAudioAnchor] {
        guard !closed, !Task.isCancelled else { return anchors }
        let generation = pageGeneration
        var result = anchors
        let pairs = agreement.endings.pairs(rows: rows, anchors: anchors, fence: fence)
        for pair in pairs {
            guard generation == pageGeneration, !closed, !Task.isCancelled else { return anchors }
            let candidate = pair.candidate
            guard pair.isCurrent() else { continue }
            do {
                let proof = try await withRequest(candidate, fence: fence, page: pair.identity) {
                    try await self.currentEnding(pair, rows: rows, evidence: evidence, bytes: bytes)
                }
                guard generation == pageGeneration, !closed, !Task.isCancelled else { return anchors }
                guard let proof, pair.isCurrent() else { continue }
                result[candidate.laterRowID]?.checkedEnding = CheckedRecordingEnding(proof,
                    identity: pair.identity, available: pair.permitsPresentation)
            } catch {
                // Keep all words and both playback links. Normal governed
                // verification can still make a fresh comparison later.
                continue
            }
        }
        return generation == pageGeneration && !closed && !Task.isCancelled ? result : anchors
    }

    private func currentEnding(_ pair: RecordingEndingAgreement.Pair, rows: [AudioTranscription],
                               evidence: @Sendable (ConversationOverlapCandidate) async throws -> Evidence?,
                               bytes: @Sendable (AudioMediaManifest) async throws -> Data) async throws -> ConversationOverlapProof? {
        let candidate = pair.candidate
        guard pair.isCurrent(), let current = try await evidence(candidate), pair.isCurrent(),
              rows.contains(current.earlier), rows.contains(current.later),
              pair.earlierMedia == current.earlierMedia, pair.laterMedia == current.laterMedia else { return nil }
        // Revalidate both original files on every read, even when a matching
        // receipt lets us skip two decodes. Do not retain either audio buffer.
        let earlier = try await bytes(current.earlierMedia)
        guard pair.isCurrent() else { return nil }
        let later = try await bytes(current.laterMedia)
        guard pair.isCurrent() else { return nil }
        let proof: ConversationOverlapProof
        if let cached = pageCache[pair.identity], cached.candidate == candidate {
            proof = cached
        } else {
            guard try Self.verifyIdenticalEndingAudio(candidate, earlierAAC: earlier, laterAAC: later, pair: pair),
                  let checked = ConversationOverlapProof(candidate: candidate, recognisedSamples: candidate.samples,
                    checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive) else { return nil }
            proof = checked
        }
        guard pair.isCurrent(), try await evidence(candidate) == current, pair.isCurrent() else { return nil }
        if pageCache.count >= 8, pageCache[pair.identity] == nil { pageCache.removeAll() }
        pageCache[pair.identity] = proof
        return proof
    }

    private func evidence(for candidate: ConversationOverlapCandidate, services: ServiceContainer) async throws -> Evidence? {
        let store = try await services.database.activityStoreID()
        guard store == candidate.storeID else { return nil }
        let reader = try await services.getLiveAudioContextReader()
        guard let earlier = try await reader.getContextEntry(id: candidate.earlierRowID),
              let later = try await reader.getContextEntry(id: candidate.laterRowID),
              let earlierPath = Self.recordingPath(earlier, candidate: candidate, earlier: true),
              let laterPath = Self.recordingPath(later, candidate: candidate, earlier: false),
              earlierPath != laterPath else { return nil }
        let markers = try await services.timelineMarkers()
        guard let a = try await markers.audioManifest(relativePath: earlierPath, recordMetrics: false),
              let b = try await markers.audioManifest(relativePath: laterPath, recordMetrics: false), a.id != b.id,
              Self.matches(a, path: earlierPath, file: candidate.earlierFile, candidate: candidate),
              Self.matches(b, path: laterPath, file: candidate.laterFile, candidate: candidate) else { return nil }
        // The exact source clock and the row's UTC bounds are both privacy fences.
        try await services.database.requireAudioPrivacyAccess(from: earlier.startTime.timeIntervalSince1970,
                                                               to: earlier.endTime.timeIntervalSince1970)
        try await services.database.requireAudioPrivacyAccess(from: later.startTime.timeIntervalSince1970,
                                                               to: later.endTime.timeIntervalSince1970)
        try await services.database.requireAudioPrivacyAccess(to: a)
        try await services.database.requireAudioPrivacyAccess(to: b)
        return Evidence(earlier: earlier, later: later, earlierMedia: a, laterMedia: b)
    }

    static func recordingPath(_ row: AudioTranscription, candidate: ConversationOverlapCandidate,
                              earlier: Bool) -> String? {
        guard row.id == (earlier ? candidate.earlierRowID : candidate.laterRowID),
              row.source == candidate.source, row.isConversationOverlapRecording,
              let path = row.audioPath, row.text.utf8.count <= 2_048 else { return nil }
        let textSHA = earlier ? candidate.earlierTextSHA256 : candidate.laterTextSHA256
        let interval = earlier ? candidate.earlierWords : candidate.laterWords
        let text = ConversationOverlapCandidate.normalisedWords(row.text)
        var expected = earlier ? candidate.words : (candidate.shortReading ?? candidate.words)
        if candidate.shortReading != nil {
            guard row.transcriptionPass == 1, interval.upperBound == text.count,
                  candidate.matchesShortReading(row.text, earlier: earlier),
                  earlier ? row.batchAudioPath == nil : row.batchAudioPath == path else { return nil }
        }
        if !earlier, let ending = candidate.laterFinalSpelling {
            expected[expected.count - 1] = ending
        }
        guard ConversationOverlapCandidate.textSHA256(row.text) == textSHA,
              interval.upperBound <= text.count, text[interval].elementsEqual(expected) else { return nil }
        return path
    }

    static func matches(_ manifest: AudioMediaManifest, path: String, file: LiveAudioSampleIdentity,
                                candidate: ConversationOverlapCandidate) -> Bool {
        manifest.nativeStoreID == candidate.storeID && manifest.source == candidate.source &&
            manifest.relativePath == path && manifest.sampleRate == file.sampleRate &&
            manifest.frameCount == file.sampleCount && manifest.sourceRanges == [.init(source: file, batchStartSample: 0)] &&
            manifest.id == MarkerAudioMediaService.manifestID(storeID: candidate.storeID, path: path, hash: manifest.sha256)
    }

    private static func hasRecordingWindows(_ candidate: ConversationOverlapCandidate) -> Bool {
        let bounds: ClosedRange<Int64> = (14 * 16_000)...(16 * 16_000)
        return bounds.contains(candidate.earlierFile.sampleCount) &&
            (bounds.contains(candidate.laterFile.sampleCount) || candidate.shortReading != nil)
    }

    private static func checkEndingGrant(_ candidate: ConversationOverlapCandidate) throws {
        // A grant can share the privacy fence. Check it without holding that
        // fence, or holding any admission across native work.
        guard candidate.allowsCurrentComparison else { throw CancellationError() }
    }

    static func trustedLanguage(earlier: AudioTranscription, later: AudioTranscription) -> String? {
        guard let language = WhisperCppTranscriptionService.conversationLanguage(earlier.detectedLanguage),
              WhisperCppTranscriptionService.conversationLanguage(later.detectedLanguage) == language else { return nil }
        return language
    }

    private func verifyWithLocalModel(_ candidate: ConversationOverlapCandidate, earlierAAC: Data, laterAAC: Data,
                                      languageHint: String?, services: ServiceContainer,
                                      fence: NativeMutationFence) async throws -> ConversationOverlapProof? {
        let installed = await services.conversationOverlapWhisper()
        let settings = LivePreviewDecoderSelection.read(from: .standard,
            configuredPath: installed?.modelPath ?? WhisperConfigLoader.defaultModelPath,
            includedModel: LivePreviewDecoderSelection.includedModelURL)
        let usesMetal = settings.requestsMetal && MTLCreateSystemDefaultDevice() != nil
        let preferred = URL(fileURLWithPath: WhisperConfigLoader.defaultModelPath.expandingTilde)
        var checked = Set<URL>()
        let candidates = [preferred, settings.configuredURL, settings.selectedURL, LivePreviewDecoderSelection.includedModelURL]
            .compactMap { $0?.standardizedFileURL }.filter { checked.insert($0).inserted }
        for url in candidates {
            try BackgroundProcessingContext.checkCancellation()
            guard ["ggml-small", "ggml-base", "ggml-tiny"].contains(where: { url.lastPathComponent.hasPrefix($0) }),
                  LivePreviewDecoderSelection.isLocalModel(url),
                  let bytes = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  (1...512_000_000).contains(bytes) else { continue }
            let metalAllowed = usesMetal && !(metalFailure?.url == url &&
                metalFailure.map { $0.retryAfter > ContinuousClock.now } == true)
            for accelerated in metalAllowed ? [true, false] : [false] {
                try Self.checkEndingGrant(candidate)
                try fence.withAdmission {}
                let service = await decoder(at: url, useMetal: accelerated, installed: installed)
                do {
                    try Self.checkEndingGrant(candidate)
                    try await service.prepareConversationModel()
                    try Self.checkEndingGrant(candidate)
                    return try await Self.verifyRecordedAudio(candidate, earlierAAC: earlierAAC, laterAAC: laterAAC) { pcm in
                        try Self.checkEndingGrant(candidate)
                        try fence.withAdmission {}
                        return try await service.recogniseConversationSegment(pcm, languageHint: languageHint,
                            locatingWords: candidate.verificationWindow != nil)
                    }
                } catch is TranscriptionError {
                    try BackgroundProcessingContext.checkCancellation()
                    if accelerated { metalFailure = (url, ContinuousClock.now + .seconds(60)) }
                }
            }
        }
        return nil
    }

    private func decoder(at url: URL, useMetal: Bool, installed: WhisperCppTranscriptionService?) async -> WhisperCppTranscriptionService {
        if let ownedDecoder, ownedDecoder.url == url, ownedDecoder.usesMetal == useMetal { return ownedDecoder.service }
        await ownedDecoder?.service.cleanup()
        ownedDecoder = nil
        if !useMetal, let installed, URL(fileURLWithPath: installed.modelPath.expandingTilde).standardizedFileURL == url {
            // The saved-audio service already owns this CPU model and its idle lifetime.
            return installed
        }
        let service = WhisperCppTranscriptionService(modelPath: url.path, useGPU: useMetal,
            modelResidency: .onDemand(idleTimeout: .seconds(45)))
        ownedDecoder = Decoder(url: url, usesMetal: useMetal, service: service)
        return service
    }

    /// Checks sample correspondence only. Fold authorization also requires independent
    /// evidence that the saved words belong to this exact shared interval.
    static func verifyIdenticalEndingAudio(_ candidate: ConversationOverlapCandidate,
                                           earlierAAC: Data, laterAAC: Data,
                                           pair: RecordingEndingAgreement.Pair? = nil) throws -> Bool {
        try BackgroundProcessingContext.checkCancellation()
        guard candidate.shortReading != nil else { return false }
        // The short-reading initializer guarantees a five-second suffix/prefix at
        // 16 kHz. The exact decoder requires mono output and the full frame count.
        let earlier = try ExactAudioDecoder.decodeRecording(earlierAAC, expectedFrames: candidate.earlierFile.sampleCount)
        try BackgroundProcessingContext.checkCancellation()
        let later = try ExactAudioDecoder.decodeRecording(laterAAC, expectedFrames: candidate.laterFile.sampleCount)
        try BackgroundProcessingContext.checkCancellation()
        let bytesPerFrame = MemoryLayout<Int16>.size
        guard earlier.count == Int(candidate.earlierFile.sampleCount) * bytesPerFrame,
              later.count == Int(candidate.laterFile.sampleCount) * bytesPerFrame else {
            throw ExactAudioDecodeError.frameCountMismatch
        }
        let sharedBytes = candidate.samples.count * bytesPerFrame
        let shared = later.prefix(sharedBytes)
        // For AAC, compare the original sample signatures at registration
        // and independently require both complete current decodes to match
        // their own reviewed input. No approximate comparison or noise floor.
        let sameAudio: Bool
        if let pair {
            sameAudio = pair.candidate == candidate && pair.isCurrent() && pair.matchesDecodes(earlier, later)
        } else {
            sameAudio = earlier.suffix(sharedBytes) == shared
        }
        let matches = sameAudio && hasVoiceEnergy(shared) && hasVoiceEnergy(earlier.suffix(sharedBytes)) &&
            later.dropFirst(sharedBytes).allSatisfy { $0 == 0 }
        try BackgroundProcessingContext.checkCancellation()
        return matches
    }

    /// Shared by production and the local recorded-audio audit. The caller verifies
    /// manifest authorship and file hashes. AAC priming is accounted for once.
    /// Recovered PCM binds directly to the declared sample count.
    static func verifyRecordedAudio(_ candidate: ConversationOverlapCandidate, earlierAAC: Data, laterAAC: Data,
                                    recognise: @Sendable (Data) async throws -> ConversationSegmentRecognition) async throws -> ConversationOverlapProof? {
        try BackgroundProcessingContext.checkCancellation()
        guard Self.hasRecordingWindows(candidate) else { return nil }
        let earlier = try ExactAudioDecoder.decodeRecording(earlierAAC, expectedFrames: candidate.earlierFile.sampleCount)
        let later = try ExactAudioDecoder.decodeRecording(laterAAC, expectedFrames: candidate.laterFile.sampleCount)
        func slice(_ pcm: Data, _ identity: LiveAudioSampleIdentity, _ samples: Range<Int64>) -> Data {
            pcm.subdata(in: Int((samples.lowerBound - identity.startSample) * 2)..<Int((samples.upperBound - identity.startSample) * 2))
        }
        // The two encoders can render the same edge differently. Retry only an uncertain
        // decode against the other file's exact same sample interval, never a neighbour.
        let interval = candidate.verificationWindow ?? candidate.samples
        let shared = [slice(earlier, candidate.earlierFile, interval),
                      slice(later, candidate.laterFile, interval)]
        if let target = candidate.shortReading {
            return try await verifyShortReading(candidate, target: target, earlier: earlier, later: later,
                                                shared: shared, recognise: recognise)
        }
        var sharedConfirmed = false
        var located: [Range<Int64>]?
        for pcm in shared where hasVoiceEnergy(pcm) {
            try BackgroundProcessingContext.checkCancellation()
            let recognition = try await recognise(pcm)
            guard recognition.hasConfidentSpeech else { continue }
            let words = ConversationOverlapCandidate.normalisedWords(recognition.text)
            if candidate.verificationWindow != nil {
                guard words.count <= 128 else { return nil }
                let occurrences = matches(candidate.words, in: words)
                guard occurrences.count <= 1 else { return nil }
                if occurrences.isEmpty { continue }
                guard let placement = Self.locate(candidate.words, in: recognition, origin: interval.lowerBound,
                                                  count: Int64(interval.count)) else { return nil }
                located = placement
                sharedConfirmed = true
                break
            }
            switch sharedOccurrence(of: candidate.words, in: words, alternate: candidate.laterFinalSpelling) {
            case .ambiguous: return nil
            case .confirmed: sharedConfirmed = true
            case .uncertain: continue
            }
            break
        }
        guard sharedConfirmed else { return nil }
        if candidate.verificationWindow != nil {
            // A repetition can straddle either cut. Read each original intact
            // instead of asking whether either half contains the entire repeat.
            // Use the same two calls as the usual disjoint outside checks.
            guard var common = located else { return nil }
            for (original, file) in [(earlier, candidate.earlierFile), (later, candidate.laterFile)] {
                try BackgroundProcessingContext.checkCancellation()
                let result = try await recognise(original)
                guard let placement = Self.locate(candidate.words, in: result,
                    origin: file.startSample, count: file.sampleCount) else { return nil }
                // A sole match elsewhere in either file could be a repeat
                // which the cropped recogniser never had a chance to hear.
                for index in common.indices {
                    guard common[index].overlaps(placement[index]) else { return nil }
                    common[index] = common[index].clamped(to: placement[index])
                }
            }
            try BackgroundProcessingContext.checkCancellation()
            return .init(candidate: candidate, recognisedSamples: interval,
                         checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
        }
        let early = slice(earlier, candidate.earlierFile, candidate.earlierExclusive)
        let late = slice(later, candidate.laterFile, candidate.laterExclusive)
        for pcm in [early, late] {
            try BackgroundProcessingContext.checkCancellation()
            let recognition = try await recognise(pcm)
            let recognised = ConversationOverlapCandidate.normalisedWords(recognition.text)
            guard recognised.count <= 128, !repeats(candidate.words, in: recognised) else { return nil }
            // An audible exclusive interval that yielded no interpretable reading is uncertain.
            if recognised.isEmpty, hasVoiceEnergy(pcm) { return nil }
        }
        try BackgroundProcessingContext.checkCancellation()
        return .init(candidate: candidate, recognisedSamples: candidate.samples,
                     checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
    }

    /// A sole untimed reading on a short recording can only become a
    /// playback alternative. Check all of its words, not just a matching end.
    private static func verifyShortReading(_ candidate: ConversationOverlapCandidate, target: [String],
                                           earlier: Data, later: Data, shared: [Data],
                                           recognise: @Sendable (Data) async throws -> ConversationSegmentRecognition)
        async throws -> ConversationOverlapProof? {
        func check(_ reading: ConversationSegmentRecognition) -> Bool {
            guard reading.hasConfidentSpeech, reading.text.utf8.count <= 2048 else { return false }
            let fields = reading.text.split(whereSeparator: \.isWhitespace)
            return fields.count == target.count && zip(fields, target).allSatisfy { raw, word in
                let token = raw.last == "." || raw.last == "," ? raw.dropLast() : raw
                return token.lowercased() == word
            }
        }
        // A complete transcript and plausible timestamps cannot rule out
        // an unrecognised second utterance. Inspect every additional decoded
        // sample first. Even one nonzero sample keeps both readings visible.
        guard later.count > shared[1].count,
              later.dropFirst(shared[1].count).allSatisfy({ $0 == 0 }),
              hasVoiceEnergy(shared[0]), hasVoiceEnergy(shared[1]) else { return nil }
        try BackgroundProcessingContext.checkCancellation()
        guard check(try await recognise(shared[1])) else { return nil }
        try BackgroundProcessingContext.checkCancellation()
        let first = try await recognise(earlier)
        guard first.text.utf8.count <= 4096,
              ConversationOverlapCandidate.normalisedWords(first.text).suffix(target.count).elementsEqual(target),
              let placed = locate(target, in: first, origin: candidate.earlierFile.startSample,
                                  count: candidate.earlierFile.sampleCount),
              placed.allSatisfy({ candidate.samples.lowerBound <= $0.lowerBound && $0.upperBound <= candidate.samples.upperBound })
        else { return nil }
        try BackgroundProcessingContext.checkCancellation()
        let last = try await recognise(later)
        guard check(last) else { return nil }
        if let confirmed = locate(target, in: last, origin: candidate.laterFile.startSample,
                                  count: candidate.laterFile.sampleCount) {
            guard zip(placed, confirmed).allSatisfy({ $0.overlaps($1) }),
                  confirmed.allSatisfy({ $0.upperBound <= candidate.samples.upperBound }) else { return nil }
        } else {
            // A clipped onset can leave the short decode with missing times.
            // A byte-identical overlap followed exclusively by digital zero
            // contributes no other audio. Never infer this from an energy
            // threshold or use it to retire any media or stored words.
            guard last.words.count < target.count, shared[0] == shared[1] else { return nil }
        }
        try BackgroundProcessingContext.checkCancellation()
        return .init(candidate: candidate, recognisedSamples: candidate.samples,
                     checkedEarlierExclusive: candidate.earlierExclusive, checkedLaterExclusive: candidate.laterExclusive)
    }

    private static func locate(_ target: [String], in result: ConversationSegmentRecognition,
                               origin: Int64, count: Int64) -> [Range<Int64>]? {
        guard result.hasConfidentSpeech, result.words.count <= 128 else { return nil }
        let words = ConversationOverlapCandidate.normalisedWords(result.text)
        let located = result.words.filter { !ConversationOverlapCandidate.normalisedWord($0.word[...]).isEmpty }
        guard !located.isEmpty, words == located.map({ ConversationOverlapCandidate.normalisedWord($0.word[...]) })
        else { return nil }
        let occurrences = matches(target, in: words)
        guard occurrences.count == 1, let hit = occurrences.first,
              !repeats(target, in: Array(words[..<hit.lowerBound])),
              !repeats(target, in: Array(words[hit.upperBound...])) else { return nil }
        var ranges: [Range<Int64>] = []
        var previousEnd: Int64 = 0
        for word in located[hit] {
            guard let probability = word.confidence, (0.45...1.0).contains(probability),
                  word.start >= 0, word.start < word.end, word.end <= Double(count) / 16_000 else { return nil }
            let start = Int64((word.start * 16_000).rounded()), end = Int64((word.end * 16_000).rounded())
            guard previousEnd <= start, start < end, end <= count else { return nil }
            ranges.append((origin + start)..<(origin + end))
            previousEnd = end
        }
        return ranges
    }

    /// Reject DC shifts and short clicks. Whisper independently assesses whether the signal is speech.
    static func hasVoiceEnergy(_ pcm: Data) -> Bool {
        RecordingEndingAgreement.hasVoiceEnergy(pcm)
    }

    private enum SharedOccurrence { case confirmed, uncertain, ambiguous }

    static func corroborates(_ target: [String], in words: [String]) -> Bool {
        sharedOccurrence(of: target, in: words) == .confirmed
    }

    /// For a long phrase, a short article can change on a fresh decode. Keep
    /// both saved readings exact, require both ends and every content word, and
    /// check for a second occurrence before accepting any shorter anchor.
    private static func matchesLongPhrase(_ target: [String], in words: ArraySlice<String>, alternate: String?) -> Bool {
        let articles = ["a", "an", "the"]
        var changedArticle = false
        for (offset, observed) in words.enumerated() where target[offset] != observed {
            if offset == target.count - 1, observed == alternate { continue }
            guard !changedArticle, offset >= 3, offset < target.count - 3,
                  articles.contains(target[offset]), articles.contains(observed) else { return false }
            changedArticle = true
        }
        return true
    }

    private static func sharedOccurrence(of target: [String], in words: [String], alternate: String? = nil) -> SharedOccurrence {
        guard (2...24).contains(target.count), (target.count - 4...128).contains(words.count) else { return .uncertain }
        if target.count <= 6 {
            switch matches(target, in: words).count {
            case 0: return .uncertain
            case 1: return .confirmed
            default: return .ambiguous
            }
        }
        if target.count >= 10, words.count >= target.count, hasDistinctiveWords(target) {
            var found = false
            for index in 0...(words.count - target.count) where words[index] == target[0] {
                let phrase = words[index..<(index + target.count)]
                guard matchesLongPhrase(target, in: phrase, alternate: alternate) else { continue }
                if found { return .ambiguous }
                found = true
            }
            if found, words.count == target.count { return .confirmed }
        }
        // A new spelling must be heard at the end of the complete, isolated
        // utterance. A match against just its prefix cannot remove a word.
        if alternate != nil { return .uncertain }
        // At seven words a four-token anchor is still distinctive when at least six words agree in order.
        let minimum = target.count == 7 ? 4 : (7 * target.count + 9) / 10
        let anchors = target.indices.dropLast(minimum - 1).flatMap { index -> [Range<Int>] in
            let run = Array(target[index..<(index + minimum)])
            guard hasDistinctiveWords(run) else { return [] }
            return matches(run, in: words)
        }.sorted { $0.lowerBound < $1.lowerBound }
        guard let first = anchors.first else { return .uncertain }
        var upper = first.upperBound
        for anchor in anchors.dropFirst() {
            guard anchor.lowerBound < upper else { return .ambiguous }
            upper = max(upper, anchor.upperBound)
        }
        // Keep ordered agreement close to the verified contiguous anchor.
        let padding = target.count - minimum + 2
        let neighbourhood = Array(words[max(0, first.lowerBound - padding)..<min(words.count, upper + padding)])
        let quantities = target.filter(isQuantity)
        if !quantities.isEmpty {
            let observed = neighbourhood.filter(isQuantity)
            if observed != quantities { return observed.isEmpty ? .uncertain : .ambiguous }
        }
        return 5 * orderedAgreement(target, in: neighbourhood) >= 4 * target.count ? .confirmed : .uncertain
    }

    static func repeats(_ target: [String], in words: [String]) -> Bool {
        if !matches(target, in: words).isEmpty { return true }
        let minimum = max(2, (target.count + 1) / 2)
        if target.count >= 3, target.indices.dropLast(minimum - 1).contains(where: { index in
            let run = Array(target[index..<(index + minimum)])
            return hasDistinctiveWords(run) && !matches(run, in: words).isEmpty
        }) { return true }
        if target.count <= 3 { return false }
        return 5 * orderedAgreement(target, in: words) >= 4 * target.count
    }

    static func matches(_ target: [String], in words: [String]) -> [Range<Int>] {
        guard !target.isEmpty, target.count <= words.count else { return [] }
        return (0...(words.count - target.count)).compactMap { start in
            let range = start..<(start + target.count)
            return words[range].elementsEqual(target) ? range : nil
        }
    }

    private static func orderedAgreement(_ target: [String], in words: [String]) -> Int {
        var best = Array(repeating: 0, count: target.count + 1)
        for word in words {
            var diagonal = 0
            for (index, expected) in target.enumerated() {
                let old = best[index + 1]
                best[index + 1] = expected == word ? diagonal + 1 : max(best[index], old)
                diagonal = old
            }
        }
        return best[target.count]
    }

    private static let commonWords: Set<String> = ["about", "after", "also", "and", "because", "before", "been", "but", "can",
        "could", "from", "have", "here", "into", "just", "like", "more", "only", "should", "some", "than", "that", "them",
        "then", "there", "these", "they", "this", "those", "very", "want", "what", "when", "where", "which", "will", "with", "would", "your"]

    private static let ordinals: Set<String> = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth",
        "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth",
        "eighteenth", "nineteenth", "twentieth"]

    private static func isQuantity(_ word: String) -> Bool {
        ordinals.contains(word) || ((1...8).contains(word.utf8.count) && word.utf8.allSatisfy { (48...57).contains($0) })
    }

    private static func hasDistinctiveWords(_ run: [String]) -> Bool {
        let content = Set(run.filter { $0.count >= 3 && $0.contains(where: { $0.isLetter }) &&
            !commonWords.contains($0) && !isQuantity($0) })
        return content.count >= 2 || (content.count == 1 && run.contains { $0.count >= 2 && isQuantity($0) })
    }
}

private extension String {
    var expandingTilde: String { (self as NSString).expandingTildeInPath }
}
