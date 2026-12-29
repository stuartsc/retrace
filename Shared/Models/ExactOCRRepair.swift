import Foundation

/// Process-local authority for one admitted native mutation. Invalidating waits only for
/// a short synchronous commit, never for file reads, decoding or recognition.
public final class NativeMutationFence: @unchecked Sendable {
    private let lock = NSCondition()
    private var valid = true
    private var joinedOperations = 0
    private let expiresAt: Date?
    private let clock: @Sendable () -> Date
    private let requiredAdmission: NativeMutationFence?
    public init(expiresAt: Date? = nil, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.expiresAt = expiresAt; self.clock = clock
        requiredAdmission = nil
    }

    /// A preview interval may end before its hardware route does. Closing
    /// this interval never closes the route. A detached route, however, must
    /// reject the interval's future reservations and join its active commits.
    public init(requiring route: NativeMutationFence?) {
        expiresAt = nil
        clock = { Date() }
        requiredAdmission = route
    }

    /// Close new reservations while replacing the authority under its owner's
    /// lock. The owner must then call invalidate() outside that lock to join
    /// previously admitted commits. Closing alone does not prove quiescence.
    public func closeAdmission() {
        lock.withLock { valid = false }
    }

    /// Once admission is closed the count can only decrease.
    public var hasJoinedOperations: Bool {
        lock.withLock { joinedOperations > 0 }
    }

    public func invalidate() {
        lock.lock()
        valid = false
        while joinedOperations > 0 { lock.wait() }
        lock.unlock()
    }

    /// Reserve a synchronous publication without holding the capture callback lock
    /// over disk I/O. Revocation closes new admissions and joins prior reservations.
    public func withJoinedAdmission<T>(_ operation: () throws -> T) throws -> T {
        try lock.withLock {
            guard valid else { throw CancellationError() }
            try checkDeadline()
            try Task.checkCancellation()
            joinedOperations += 1
        }
        defer {
            lock.withLock {
                joinedOperations -= 1
                if joinedOperations == 0 { lock.broadcast() }
            }
        }
        if let requiredAdmission { return try requiredAdmission.withJoinedAdmission(operation) }
        return try operation()
    }
    /// Checks only the immutable deadline, not mutation authority. Safe to repeat while
    /// admission is already held; it must not recursively acquire the admission lock.
    public func checkDeadline() throws {
        if let expiresAt, expiresAt <= clock() { throw CancellationError() }
    }
    public func withAdmission<T>(_ operation: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw CancellationError() }
        try checkDeadline()
        try Task.checkCancellation()
        if let requiredAdmission { return try requiredAdmission.withJoinedAdmission(operation) }
        return try operation()
    }
}

public enum ExactOCRRepairPhase: String, Codable, Sendable {
    case waitingForCapacity, readingPixels, recognizing, committing
}

public enum ExactOCRRepairError: Error, Sendable {
    case busy, closed, staleTarget, invalidTarget, invalidPixels
}

/// An internal native proof; it is never accepted from an MCP caller or persisted as text.
public struct ExactOCRRepairTarget: Sendable {
    public let snapshot: ScreenEvidenceSnapshot
    public let currentFrame: FrameReference
    public let sourceSequence: Int64
    public let metadataEpoch: Int64
    public init(snapshot: ScreenEvidenceSnapshot, currentFrame: FrameReference,
                sourceSequence: Int64, metadataEpoch: Int64) {
        self.snapshot = snapshot; self.currentFrame = currentFrame
        self.sourceSequence = sourceSequence; self.metadataEpoch = metadataEpoch
    }
}

public struct ExactOCRRepairOutcome: Codable, Equatable, Sendable {
    public let reference: ScreenEvidenceRef
    public init(reference: ScreenEvidenceRef) { self.reference = reference }
}
