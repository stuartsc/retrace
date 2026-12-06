import Foundation

/// A local decoder's untimed excerpt from a particular saved recording. All
/// times exposed to readers belong to the recording. This grants no finalised
/// speech coverage, word positions, speaker attribution or reuse as a full pass.
public struct WindowedRecordingExcerpt: Sendable {
    public let storeID: UUID
    public let recording: NativeFirstPassBatch
    public let text: String
    public let expiresAt: Date
    private let lane: NativeMutationFence
    private let output: NativeMutationFence?
    private let feature: NativeMutationFence?

    public init?(storeID: UUID, recording: NativeFirstPassBatch, text: String, expiresAt: Date,
                 lane: NativeMutationFence, output: NativeMutationFence?, feature: NativeMutationFence? = nil) {
        guard !text.isEmpty, text.utf8.count <= 16_384, !text.contains("\0"),
              (recording.source == .system) == (output != nil), output !== lane,
              feature == nil || (feature !== lane && feature !== output) else { return nil }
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
