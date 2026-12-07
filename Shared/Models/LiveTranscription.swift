import Foundation

public extension Notification.Name {
    static let retraceAudioTextCommitted = Notification.Name("Retrace.audioTextCommitted")
    static let retraceLiveDraftChanged = Notification.Name("Retrace.liveDraftChanged")
}

/// All values are nanoseconds in the mach_continuous_time domain. The sample
/// refers to the beginning of the recognised range unless an authored fixture
/// independently supplies the true speech onset.
public struct LivePreviewRecognitionTiming: Sendable, Equatable {
    public let tapContinuousNanos: UInt64?
    public let callbackContinuousNanos: UInt64?
    public let appendContinuousNanos: UInt64?
    public let partialContinuousNanos: UInt64
    public let uncertaintyNanos: UInt64?

    public init(tapContinuousNanos: UInt64?, callbackContinuousNanos: UInt64?,
                appendContinuousNanos: UInt64?, partialContinuousNanos: UInt64, uncertaintyNanos: UInt64?) {
        self.tapContinuousNanos = tapContinuousNanos
        self.callbackContinuousNanos = callbackContinuousNanos
        self.appendContinuousNanos = appendContinuousNanos
        self.partialContinuousNanos = partialContinuousNanos
        self.uncertaintyNanos = uncertaintyNanos
    }
}

public enum LivePreviewRunKind: String, Codable, CaseIterable, Sendable { case cold, warm, rollover, windowedFallback }

/// Bounded local diagnostics for a nonempty utterance. A nil draw means the
/// process has no evidence that its words were painted in a visible window.
public struct LivePreviewTraceReceipt: Sendable, Equatable {
    public let id: UUID
    public let source: AudioSource
    public let recordingGeneration: UUID
    public let continuityID: UUID
    public let startSample: Int64
    public let run: LivePreviewRunKind
    public let timing: LivePreviewRecognitionTiming?
    public var drawContinuousNanos: UInt64?

    public init(id: UUID, source: AudioSource, update: VoiceRecognitionUpdate, run: LivePreviewRunKind) {
        self.id = id
        self.source = source
        self.recordingGeneration = update.source.recordingGeneration
        self.continuityID = update.source.continuityID
        self.startSample = update.startSample
        self.run = run
        self.timing = update.timing
    }
}

/// Aggregate the last 128 recognised utterances without revealing text, clocks, device IDs or history anchors.
/// A recognised sample boundary is measured by the decoder; independently annotated speech onset is a separate test.
public struct LivePreviewLatencyGroup: Codable, Sendable {
    public struct Sample: Codable, Sendable {
        public let count: Int
        public let p95Milliseconds: Double?
        init(_ nanos: [UInt64]) {
            count = nanos.count
            guard !nanos.isEmpty else { p95Milliseconds = nil; return }
            // Nearest rank, with no interpolation for small cohorts.
            p95Milliseconds = Double(nanos.sorted()[(nanos.count * 95 + 99) / 100 - 1]) / 1_000_000
        }
    }
    public let source: AudioSource
    public let run: LivePreviewRunKind
    public let recognised: Int
    public let withoutObservedPaint: Int
    public let sampleToCallback: Sample
    public let callbackToAppend: Sample
    public let appendToFirstPartial: Sample
    public let firstPartialToPaint: Sample
    public let sampleToPaint: Sample
    public let clockUncertainty: Sample

    public static func summarise(_ receipts: [LivePreviewTraceReceipt]) -> [Self] {
        let recent = receipts.suffix(128)
        var result: [Self] = []
        for source in [AudioSource.microphone, .system] {
            for run in LivePreviewRunKind.allCases {
                let rows = recent.filter { $0.source == source && $0.run == run }
                guard !rows.isEmpty else { continue }
                func elapsed(_ endpoints: (LivePreviewTraceReceipt) -> (UInt64?, UInt64?)) -> Sample {
                    Sample(rows.compactMap { receipt in
                        let (begin, end) = endpoints(receipt)
                        guard let begin, let end, end >= begin else { return nil }
                        return end - begin
                    })
                }
                result.append(Self(source: source, run: run, recognised: rows.count,
                    withoutObservedPaint: rows.filter { $0.drawContinuousNanos == nil }.count,
                    sampleToCallback: elapsed { ($0.timing?.tapContinuousNanos, $0.timing?.callbackContinuousNanos) },
                    callbackToAppend: elapsed { ($0.timing?.callbackContinuousNanos, $0.timing?.appendContinuousNanos) },
                    appendToFirstPartial: elapsed { ($0.timing?.appendContinuousNanos, $0.timing?.partialContinuousNanos) },
                    firstPartialToPaint: elapsed { ($0.timing?.partialContinuousNanos, $0.drawContinuousNanos) },
                    sampleToPaint: elapsed { ($0.timing?.tapContinuousNanos, $0.drawContinuousNanos) },
                    clockUncertainty: Sample(rows.compactMap { $0.timing?.uncertaintyNanos })))
            }
        }
        return result
    }
}

public enum LiveTranscriptionState: String, Sendable {
    case disabled, waitingForMicrophone, preparing, listening, missingAssets, unavailable, interrupted, resourcePressure, stopped
    case windowedPreview, windowedUnavailable
}

public struct LiveTranscriptionSourceSnapshot: Sendable, Equatable {
    public let source: AudioSource
    public var state: LiveTranscriptionState
    /// Apple assets can be missing while the separate local recogniser is producing words.
    public var speechAssetsNeedPreparation: Bool
    public var spans: [VoiceRecognitionUpdate]
    public var firstUpdateMilliseconds: Double?
    public var traceIDs: [UUID] { spans.compactMap(\.previewTraceID) }
    public init(source: AudioSource, state: LiveTranscriptionState = .disabled, spans: [VoiceRecognitionUpdate] = []) {
        self.source = source
        self.state = state
        self.speechAssetsNeedPreparation = state == .missingAssets
        self.spans = spans
    }

    public var notice: String {
        let name = source == .system ? "Mac audio" : "Microphone"
        switch state {
        case .disabled: return "\(name) live text is off"
        case .waitingForMicrophone: return "Waiting for \(name.lowercased())"
        case .preparing: return "Preparing on-device \(name.lowercased()) recognition"
        case .listening: return "Streaming live words"
        case .windowedPreview: return "Using short local previews while streaming is unavailable"
        case .windowedUnavailable: return "\(name) streaming and short local previews are unavailable"
        case .missingAssets: return "On-device speech files need preparing"
        case .unavailable: return "Live recognition unavailable"
        case .interrupted: return "Live recognition interrupted"
        case .resourcePressure: return "Live recognition paused for system load"
        case .stopped: return "Live recognition stopped"
        }
    }
}

public struct LiveTranscriptionSnapshot: Sendable, Equatable {
    /// Set only after the capture owner establishes the local recording store.
    public var nativeStoreID: UUID?
    public var enabled: Bool = false
    public var nativeFirstPassEnabled: Bool = false
    /// Legacy microphone projection retained for existing settings and clients.
    public var state: LiveTranscriptionState = .disabled
    public var spans: [VoiceRecognitionUpdate] = []
    public var firstUpdateMilliseconds: Double?
    public var sources: [AudioSource: LiveTranscriptionSourceSnapshot] = [:]
    public init() {}
    public var text: String { spans.map(\.text).joined(separator: " ") }
    public var notice: String {
        (sources[.microphone] ?? .init(source: .microphone, state: state)).notice
    }
}
