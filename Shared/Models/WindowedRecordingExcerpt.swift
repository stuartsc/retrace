import Foundation

/// A local decoder's untimed excerpt from a particular saved recording. All
/// times exposed to readers belong to the recording. This grants no finalised
/// speech coverage, word positions, speaker attribution or reuse as a full pass.
public struct WindowedRecordingExcerpt: Sendable {
    public let storeID: UUID
    public let recording: NativeFirstPassBatch
    public let text: String
    /// Enclosing decoder input for this ephemeral publication, not word timing.
    public let sourceWindows: [Range<Int64>]
    public let expiresAt: Date
    private let lane: NativeMutationFence
    private let output: NativeMutationFence?
    private let feature: NativeMutationFence?

    public init?(storeID: UUID, recording: NativeFirstPassBatch, text: String, expiresAt: Date,
                 lane: NativeMutationFence, output: NativeMutationFence?, feature: NativeMutationFence? = nil,
                 sourceWindows: [Range<Int64>] = []) {
        guard !text.isEmpty, text.utf8.count <= 16_384, !text.contains("\0"),
              (recording.source == .system) == (output != nil), output !== lane,
              feature == nil || (feature !== lane && feature !== output) else { return nil }
        let original = recording.range.source
        guard sourceWindows.count <= 128, sourceWindows.allSatisfy({ !$0.isEmpty && $0.lowerBound >= original.startSample &&
                $0.upperBound <= original.startSample + original.sampleCount }),
              zip(sourceWindows, sourceWindows.dropFirst()).allSatisfy({ $0.upperBound == $1.lowerBound }) else { return nil }
        self.sourceWindows = sourceWindows
        self.storeID = storeID
        self.recording = recording
        self.text = text
        self.expiresAt = expiresAt
        self.lane = lane
        self.output = output
        self.feature = feature
    }

    /// The immutable context registration links this exact store and recording
    /// path to its AAC bytes and complete converted source interval after restart.
    public func matchesRegisteredMedia(_ manifest: AudioMediaManifest) -> Bool {
        manifest.nativeStoreID == storeID && manifest.source == recording.source &&
            manifest.relativePath == recording.relativePath && manifest.sha256 == recording.encodedSHA256 &&
            manifest.sampleRate == recording.range.source.sampleRate && manifest.frameCount == recording.frameCount &&
            manifest.sourceRanges == [recording.range]
    }

    /// Reserve both original grants for commit without blocking ordinary audio callbacks.
    public func withPublicationAdmission<T>(_ operation: () throws -> T) throws -> T {
        try lane.withJoinedAdmission {
            func commit() throws -> T {
                guard Date() < expiresAt else { throw CancellationError() }
                return try operation()
            }
            func withOutput() throws -> T {
                if let output { return try output.withJoinedAdmission(commit) }
                return try commit()
            }
            if let feature { return try feature.withJoinedAdmission(withOutput) }
            return try withOutput()
        }
    }
}

/// One already-registered local result may arrive before this recording's grant
/// expires. Cancellation finishes the waiter and clears its source reservation.
public struct WindowedExcerptArrival: Sendable {
    private let stream: AsyncStream<WindowedRecordingExcerpt>
    private let expiresAt: Date
    public let cancel: @Sendable () -> Void

    public init(stream: AsyncStream<WindowedRecordingExcerpt>, expiresAt: Date, cancel: @escaping @Sendable () -> Void) {
        self.stream = stream
        self.expiresAt = expiresAt
        self.cancel = cancel
    }

    public func result() async -> WindowedRecordingExcerpt? {
        defer { cancel() }
        guard !Task.isCancelled, expiresAt > Date() else { return nil }
        return await withTaskGroup(of: WindowedRecordingExcerpt?.self) { group in
            group.addTask { for await result in stream { return result }; return nil }
            group.addTask {
                try? await Task.sleep(for: .seconds(min(60, max(0, expiresAt.timeIntervalSinceNow))), clock: .continuous)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
