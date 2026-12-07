import Foundation

public extension Notification.Name {
    /// Posted on the main actor before a privacy action drains playback, and again on cancellation/confirmation.
    static let retraceAudioPrivacyChanged = Notification.Name("Retrace.audioPrivacyChanged")
}


/// Keep the exact command and reply identities together with the checkpoint's returned row.
public struct AudioErasureRemoteReceipt: Sendable {
    public let commandSHA256: String
    public let replySHA256: String
    public let busy: Int
    public let log: Int
    public let checkpointed: Int
    public let walBytes: Int64
    public init(commandSHA256: String, replySHA256: String, busy: Int, log: Int, checkpointed: Int, walBytes: Int64) {
        self.commandSHA256 = commandSHA256
        self.replySHA256 = replySHA256
        self.busy = busy
        self.log = log
        self.checkpointed = checkpointed
        self.walBytes = walBytes
    }
    public var verified: Bool {
        (try? CompanionBounds.digest(commandSHA256)) != nil && (try? CompanionBounds.digest(replySHA256)) != nil &&
            busy == 0 && log >= 0 && log == checkpointed && walBytes == 0
    }
}
