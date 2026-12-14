import Foundation
import Shared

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

    init(service: any TranscriptionProtocol, governor: any BackgroundProcessingProtocol) {
        self.service = service; self.governor = governor
    }
    func initialize() async throws { try await service.initialize() }
    func cleanup() async { await service.cleanup() }
    func transcribe(_ data: Data) async throws -> TranscriptionResult {
        if BackgroundProcessingContext.permit != nil {
            try BackgroundProcessingContext.checkCancellation()
            return try await service.transcribe(data)
        }
        return try await BackgroundProcessingContext.run(governor: governor, kind: .refinement) { [service] in
            try await service.transcribe(data)
        }
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?) async throws -> DetailedTranscriptionResult {
        try await transcribeWithTimestamps(data, wordLevel: wordLevel, initialPrompt: initialPrompt, languageHint: nil)
    }
    func transcribeWithTimestamps(_ data: Data, wordLevel: Bool, initialPrompt: String?, languageHint: String?) async throws -> DetailedTranscriptionResult {
        if BackgroundProcessingContext.permit != nil {
            try BackgroundProcessingContext.checkCancellation()
            return try await service.transcribeWithTimestamps(data, wordLevel: wordLevel,
                initialPrompt: initialPrompt, languageHint: languageHint)
        }
        return try await BackgroundProcessingContext.run(governor: governor, kind: .refinement) { [service] in
            try await service.transcribeWithTimestamps(data, wordLevel: wordLevel,
                initialPrompt: initialPrompt, languageHint: languageHint)
        }
    }
}
