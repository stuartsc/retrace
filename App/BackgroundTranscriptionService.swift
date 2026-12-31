import Darwin
import Foundation
import Shared

/// Metadata only. A new file at the same path cannot vouch for an already loaded model.
private struct QualityModelFileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let changedSeconds: Int
    let changedNanos: Int
    let modifiedSeconds: Int
    let modifiedNanos: Int

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
    }
}

/// Optional accelerator for the two quality passes. The surrounding governor
/// owns the permit for both attempts. The CPU model stays unloaded until needed.
actor LocalQualityBackend: TranscriptionProtocol {
    private var accelerator: (any TranscriptionProtocol)?
    private let cpu: any TranscriptionProtocol

    init(accelerator: any TranscriptionProtocol, cpu: any TranscriptionProtocol) {
        self.accelerator = accelerator
        self.cpu = cpu
    }

    private func perform<Value: Sendable>(
        _ operation: @Sendable (any TranscriptionProtocol) async throws -> Value
    ) async throws -> Value {
        try BackgroundProcessingContext.checkCancellation()
        if let accelerator {
            do {
                let value = try await operation(accelerator)
                try BackgroundProcessingContext.checkCancellation()
                return value
            } catch let error as TranscriptionError {
                try BackgroundProcessingContext.checkCancellation()
                switch error {
                case .modelLoadFailed, .transcriptionFailed:
                    self.accelerator = nil
                    await accelerator.cleanup()
                    Log.warning("Local quality acceleration unavailable. Retrying on CPU.", category: .processing)
                default: throw error
                }
            }
        }
        try BackgroundProcessingContext.checkCancellation()
        let value = try await operation(cpu)
        try BackgroundProcessingContext.checkCancellation()
        return value
    }

    func initialize() async throws { try await perform { try await $0.initialize() } }
    func cleanup() async {
        await accelerator?.cleanup()
        await cpu.cleanup()
    }
    func transcribe(_ data: Data) async throws -> TranscriptionResult {
        try await perform { try await $0.transcribe(data) }
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?, languageHint: String?) async throws -> DetailedTranscriptionResult {
        try await perform {
            try await $0.transcribeWithTimestamps(data, wordLevel: wordLevel,
                initialPrompt: initialPrompt, languageHint: languageHint)
        }
    }
}

/// Refinement uses the same admission owner as first-pass transcription.
/// Dictation retains the direct service and never waits for quiet-time admission.
actor BackgroundTranscriptionService: TranscriptionProtocol {
    private let service: any TranscriptionProtocol
    private let governor: any BackgroundProcessingProtocol
    private let qualityModelURL: URL?
    private let qualityModelIdentity: QualityModelFileIdentity?
    private let now: @Sendable () -> ContinuousClock.Instant
    private var lastQualityResult: (at: ContinuousClock.Instant, cancellation: BackgroundProcessingCancellation)?
    private var qualityGeneration: UInt64 = 0
    private var qualityFileChanged = false
    private var cleanupsInFlight = 0

    /// Operational status of the shared second and third reading service.
    /// Never retain error strings, paths or text. A working decoder may still
    /// be too slow or produce too little usable speech to vouch for a draft.
    enum ReviewFault: Equatable, Sendable { case model, recognition }
    private(set) var reviewFault: ReviewFault?

    init(service: any TranscriptionProtocol, governor: any BackgroundProcessingProtocol,
         qualityModelURL: URL? = nil, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.service = service
        self.governor = governor
        self.qualityModelURL = qualityModelURL
        self.qualityModelIdentity = qualityModelURL.flatMap(QualityModelFileIdentity.init)
        self.now = now
    }

    /// A cached receipt and one metadata check. Never enters the native model actor.
    func hasRecentUsableQualityResult() -> Bool {
        guard !Task.isCancelled, BackgroundProcessingContext.permit?.cancellation.isCancelled != true,
              cleanupsInFlight == 0, let result = lastQualityResult,
              !result.cancellation.isCancelled, result.at.duration(to: now()) < .seconds(15 * 60) else { return false }
        return qualityModelFileIsCurrent()
    }

    private func qualityModelFileIsCurrent() -> Bool {
        guard !qualityFileChanged, let qualityModelURL, let qualityModelIdentity else { return false }
        guard QualityModelFileIdentity(qualityModelURL) == qualityModelIdentity else {
            // The native service can retain a loaded instance after the path changes.
            qualityFileChanged = true
            invalidateQualityResult()
            return false
        }
        return true
    }

    private func invalidateQualityResult() {
        lastQualityResult = nil
        qualityGeneration &+= 1
    }

    private func observingQuality<Value: Sendable>(
        reading: Bool = false,
        provesQuality: (@Sendable (Value) -> Bool)? = nil,
        operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        guard qualityModelURL != nil else { return try await operation() }
        try BackgroundProcessingContext.checkCancellation()
        let canProve = provesQuality != nil && cleanupsInFlight == 0 && qualityModelFileIsCurrent()
        // A model replacement invalidates readiness before this attempt starts.
        let generation = qualityGeneration
        do {
            let value = try await operation()
            try BackgroundProcessingContext.checkCancellation()
            var proof: (timely: Bool, cancellation: BackgroundProcessingCancellation)?
            if canProve, provesQuality?(value) == true, let permit = BackgroundProcessingContext.permit,
               let owner = governor as? BackgroundProcessingGovernor {
                proof = (await owner.canVouchForShortReview(permit), permit.cancellation)
            }
            // A retry may be revoked while waiting on the governor. Only an
            // uncancelled read from the current worker can announce recovery.
            try BackgroundProcessingContext.checkCancellation()
            guard generation == qualityGeneration, cleanupsInFlight == 0 else { return value }
            if reading { reviewFault = nil }
            if let proof, qualityModelFileIsCurrent() {
                if proof.timely && !BackgroundProcessingContext.explicitRequest {
                    lastQualityResult = (now(), proof.cancellation)
                } else {
                    invalidateQualityResult()
                }
            }
            return value
        } catch is CancellationError {
            throw CancellationError()
        } catch TranscriptionError.audioFormatError {
            try BackgroundProcessingContext.checkCancellation()
            throw TranscriptionError.audioFormatError
        } catch {
            try BackgroundProcessingContext.checkCancellation()
            if generation == qualityGeneration, cleanupsInFlight == 0 {
                switch error {
                case TranscriptionError.modelLoadFailed, TranscriptionError.notInitialized:
                    reviewFault = .model
                default:
                    reviewFault = .recognition
                }
            }
            invalidateQualityResult()
            throw error
        }
    }

    private static func hasTimedSpeech(_ result: DetailedTranscriptionResult) -> Bool {
        result.wordTimingCoverage == .complete &&
            TranscriptDisplayText.spokenWords(result.text) != nil &&
            TranscriptionWordTimingCoverage.comparing(result.text, with: result.words) == .complete &&
            result.words.allSatisfy {
                $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
            }
    }

    func initialize() async throws {
        try await observingQuality { [service] in try await service.initialize() }
    }

    func cleanup() async {
        cleanupsInFlight += 1
        reviewFault = nil
        invalidateQualityResult()
        await service.cleanup()
        cleanupsInFlight -= 1
    }

    func transcribe(_ data: Data) async throws -> TranscriptionResult {
        try await run { [service] in try await service.transcribe(data) }
    }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }

    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?, languageHint: String?) async throws -> DetailedTranscriptionResult {
        let provesQuality: (@Sendable (DetailedTranscriptionResult) -> Bool)?
        if wordLevel && initialPrompt == nil {
            provesQuality = { Self.hasTimedSpeech($0) }
        } else {
            provesQuality = nil
        }
        return try await run(provesQuality: provesQuality) { [service] in
            try await service.transcribeWithTimestamps(data, wordLevel: wordLevel,
                initialPrompt: initialPrompt, languageHint: languageHint)
        }
    }

    private func run<Value: Sendable>(
        provesQuality: (@Sendable (Value) -> Bool)? = nil,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if BackgroundProcessingContext.permit != nil {
            try BackgroundProcessingContext.checkCancellation()
            return try await observingQuality(reading: true, provesQuality: provesQuality, operation: operation)
        }
        return try await BackgroundProcessingContext.run(governor: governor, kind: .refinement) { [self] in
            try await observingQuality(reading: true, provesQuality: provesQuality, operation: operation)
        }
    }
}
