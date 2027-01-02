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
    public let sourceUTF8Lengths: [Int]
    public let expiresAt: Date
    public let excerptLink: ConversationExcerptLink?
    private let lane: NativeMutationFence
    private let output: NativeMutationFence?
    private let feature: NativeMutationFence?
    package var savedComparison: NativeMutationFence?
    public var conversationGrant: ConversationExcerptGrant {
        var grant = ConversationExcerptGrant(lane: lane, output: output, feature: feature)
        grant.savedComparison = savedComparison
        return grant
    }

    public init?(storeID: UUID, recording: NativeFirstPassBatch, text: String, expiresAt: Date,
                 lane: NativeMutationFence, output: NativeMutationFence?, feature: NativeMutationFence? = nil,
                 sourceWindows: [Range<Int64>] = [], sourceUTF8Lengths: [Int] = [],
                 excerptLink: ConversationExcerptLink? = nil) {
        guard !text.isEmpty, text.utf8.count <= 16_384, !text.contains("\0"),
              (recording.source == .system) == (output != nil), output !== lane,
              feature == nil || (feature !== lane && feature !== output) else { return nil }
        let original = recording.range.source
        guard sourceWindows.count <= 128, sourceWindows.allSatisfy({ !$0.isEmpty && $0.lowerBound >= original.startSample &&
                $0.upperBound <= original.startSample + original.sampleCount }),
              zip(sourceWindows, sourceWindows.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else { return nil }
        guard sourceUTF8Lengths.isEmpty || (sourceUTF8Lengths.count == sourceWindows.count &&
            sourceUTF8Lengths.allSatisfy { (1...16_384).contains($0) } &&
            sourceUTF8Lengths.reduce(0, +) + sourceUTF8Lengths.count - 1 == text.utf8.count) else { return nil }
        if let excerptLink {
            guard !sourceUTF8Lengths.isEmpty, excerptLink.extendsInputID != excerptLink.lastInputID else { return nil }
        }
        self.sourceWindows = sourceWindows
        self.sourceUTF8Lengths = sourceUTF8Lengths
        self.storeID = storeID
        self.recording = recording
        self.text = text
        self.expiresAt = expiresAt
        self.excerptLink = excerptLink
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

    /// Every earlier decoder input must still be represented. A longer revision
    /// starts at the same sample as the earlier passage. Gaps grant no coverage.
    public func extends(_ previous: WindowedRecordingExcerpt) -> Bool {
        storeID == previous.storeID && recording == previous.recording &&
        lane === previous.lane && output === previous.output && feature === previous.feature &&
        !previous.sourceWindows.isEmpty && sourceWindows != previous.sourceWindows &&
        previous.sourceWindows.allSatisfy { earlier in
            sourceWindows.contains { $0.lowerBound == earlier.lowerBound && $0.upperBound >= earlier.upperBound }
        }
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

/// Only windows verified against the original PCM at commit may publish. Each
/// update contains the complete draft available from those windows so far.
public struct WindowedExcerptArrival: Sendable {
    private let stream: AsyncStream<WindowedRecordingExcerpt>
    private let expiresAt: Date
    public let cancel: @Sendable () -> Void

    public init(stream: AsyncStream<WindowedRecordingExcerpt>, expiresAt: Date, cancel: @escaping @Sendable () -> Void) {
        self.stream = stream
        self.expiresAt = expiresAt
        self.cancel = cancel
    }

    public func withResults(_ read: (AsyncStream<WindowedRecordingExcerpt>) async -> Void) async {
        let expiry = Task {
            do { try await Task.sleep(for: .seconds(min(60, max(0, expiresAt.timeIntervalSinceNow))), clock: .continuous) }
            catch { return }
            cancel()
        }
        defer { expiry.cancel(); cancel() }
        await withTaskCancellationHandler { await read(stream) } onCancel: { cancel() }
    }

    public func result() async -> WindowedRecordingExcerpt? {
        var first: WindowedRecordingExcerpt?
        await withResults { updates in
            for await update in updates where !Task.isCancelled && Date() < update.expiresAt {
                first = update
                break
            }
        }
        return first
    }
}
