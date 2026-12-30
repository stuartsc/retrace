import Foundation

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

    public func withPublicationAdmission<T>(_ commit: () throws -> T) throws -> T {
        try fence.withJoinedAdmission {
            if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
            return try commit()
        }
    }
}
