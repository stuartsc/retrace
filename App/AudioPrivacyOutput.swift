import Foundation
import Processing
import Shared

/// A captured file reference can outlive the async database read which issued it. The first
/// privacy click revokes existing references and rejects fresh ones until the durable fence exists.
final class AudioPrivacyOutput: @unchecked Sendable {
    let readingAgreement = ExcerptReadingAgreement()
    let wordingSessions = LocalWordingSessions()
    private let lock = NSLock()
    private var current: NativeMutationFence? = NativeMutationFence()

    func block() {
        let prior = lock.withLock { let prior = current; current = nil; return prior }
        prior?.invalidate()
        readingAgreement.clear()
    }

    func allowCheckedReads() {
        lock.withLock { if current == nil { current = NativeMutationFence() } }
    }

    func permit() throws -> NativeMutationFence {
        try lock.withLock { guard let current else { throw CancellationError() }; return current }
    }
}
