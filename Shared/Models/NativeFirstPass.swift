import Foundation

/// One content-free outcome at each reached boundary. A matching lookup
/// is not evidence of a durable write. Only the completed save records one.
package enum NativeDraftReceipt {
    package enum Proof: String, Sendable {
        case disabled, ineligible, eligible
        case providerMissing = "provider_missing"
        case saveMissing = "save_missing"
        case audioMissing = "audio_missing"
        case mappingMissing = "mapping_missing"
        case mappingSplit = "mapping_split"
        case mappingIncomplete = "mapping_incomplete"
    }

    package enum Lookup: String, Sendable {
        case disabled, windowed, unavailable, pressure, interrupted, cancelled, unsliceable, empty, covered
        case noAdmission = "no_admission"
        case requestFailed = "request_failed"
        case inputTimeout = "input_timeout"
        case ackTimeout = "ack_timeout"
        case intervalGap = "interval_gap"
    }

    package enum Save: String, Sendable {
        case windowed
        case proofExpired = "proof_expired"
        case mediaChanged = "media_changed"
        case readerMissing = "reader_missing"
        case readerBusy = "reader_busy"
        case readBudget = "read_budget"
        case privacyCheck = "privacy_check"
        case verificationFailed = "verification_failed"
        case decodeFailed = "decode_failed"
        case providerFailed = "provider_failed"
        case noResult = "no_result"
        case staleRow = "stale_row"
        case writeFailed = "write_failed"
        case empty, invalid, cancelled, committed
    }

    package static func proof(_ outcome: Proof, source: AudioSource) {
        record("proof", outcome.rawValue, source)
    }

    package static func lookup(_ outcome: Lookup, source: AudioSource) {
        record("lookup", outcome.rawValue, source)
    }

    package static func save(_ outcome: Save, source: AudioSource) {
        record("save", outcome.rawValue, source)
    }

    package static func queueFull(source: AudioSource) {
        record("queue", "full", source)
    }

    package static func finalisationFailed(source: AudioSource) {
        record("analyser", "finalise_failed", source)
    }

    private static func record(_ stage: String, _ outcome: String, _ source: AudioSource) {
        guard source.isNativeCaptureTrack else { return }
        Log.info("[NativeDraft] source=\(source.rawValue) stage=\(stage) outcome=\(outcome)", category: .processing)
    }
}

/// Ephemeral proof created only after the canonical AAC file and pending row
/// commit. Restart loses this optimisation, never the pending recording.
public struct NativeFirstPassBatch: Sendable, Equatable {
    public let rawBatchID: Int64
    public let relativePath: String
    public let encodedSHA256: String
    public let frameCount: Int64
    public let source: AudioSource
    public let range: AudioBatchSourceRange
    public init?(rawBatchID: Int64, relativePath: String, encodedSHA256: String,
                 frameCount: Int64, source: AudioSource, sampleRate: Int, channels: Int,
                 ranges: [AudioBatchSourceRange], mappingIncomplete: Bool) {
        guard rawBatchID > 0, !relativePath.isEmpty, (source == .microphone || source == .system),
              sampleRate == 16_000, channels == 1, !mappingIncomplete,
              frameCount > 0, frameCount <= 16_000 * 60,
              ranges.count == 1, let range = ranges.first,
              range.batchStartSample == 0, range.source.isValid,
              range.source.sampleCount == frameCount,
              encodedSHA256.utf8.count == 64,
              encodedSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.rawBatchID = rawBatchID; self.relativePath = relativePath
        self.encodedSHA256 = encodedSHA256; self.frameCount = frameCount; self.range = range
        self.source = source
    }
}

/// The original stream may still be pulling input or finalising a boundary
/// when the active wait ends. Only an ordered acknowledgement from that
/// stream can supply the late answer. Never start another request for it.
package enum NativeDraftReply: Sendable {
    case immediate(NativeFirstPassText?)
    case pending(AsyncStream<NativeFirstPassText>)
}

/// Native finalization is sufficient for an unrefined first pass, not a claim
/// that recognition is accurate. CPU correction remains independently pending.
public struct NativeFirstPassText: Sendable {
    public let batch: NativeFirstPassBatch
    public let text: String
    public let recognisedRanges: [Range<Int64>]
    /// Complete mixed native results. Match these by exact bounds only, since
    /// the interval can also include sound labels between the spoken runs.
    public let nativeUpdateRanges: [Range<Int64>]
    /// Ephemeral permission for this exact draft, checked again at the SQLite
    /// commit boundary. Never persist this grant or infer it from media on disk.
    public private(set) var publicationGrant: NativeFirstPassGrant?
    public var publicationFence: NativeMutationFence? { publicationGrant?.fence }
    public init(batch: NativeFirstPassBatch, text: String, recognisedRanges: [Range<Int64>] = [],
                nativeUpdateRanges: [Range<Int64>] = []) {
        self.batch = batch; self.text = text; self.recognisedRanges = recognisedRanges
        self.nativeUpdateRanges = nativeUpdateRanges
    }

    public func admitted(by fence: NativeMutationFence, until deadline: ContinuousClock.Instant? = nil) -> Self {
        var copy = self
        copy.publicationGrant = NativeFirstPassGrant(fence: fence, deadline: deadline)
        return copy
    }
}

/// A grant can expire while SQLite waits for a writer, even if no new
/// packets arrive and the preview controller is suspended.
public struct NativeFirstPassGrant: Sendable {
    fileprivate let fence: NativeMutationFence
    fileprivate let deadline: ContinuousClock.Instant?
    fileprivate var lateValidation: (@Sendable () -> Bool)?

    package var requiresUntouchedRecording: Bool { lateValidation != nil }

    /// A late answer is a strict subset of the recogniser's original grant.
    /// Check the file identity again inside the short database commit.
    package func checkingLateOriginal(_ current: @escaping @Sendable () -> Bool) -> Self {
        var copy = self
        copy.lateValidation = current
        return copy
    }

    public func withPublicationAdmission<T>(_ commit: () throws -> T) throws -> T {
        try fence.withJoinedAdmission {
            if let lateValidation {
                try Task.checkCancellation()
                guard lateValidation() else { throw CancellationError() }
            }
            if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
            return try commit()
        }
    }
}
