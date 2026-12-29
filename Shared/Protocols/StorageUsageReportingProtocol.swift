import Foundation

public protocol StorageUsageReportingProtocol: Sendable {
    /// For a screen showing the total: begins a background scan only when the cached
    /// measurement is old, and returns without waiting. Construction is inert.
    func refreshIfStale() async
    /// Returns cached metadata only; never traverses a filesystem.
    func snapshot() async -> StorageUsageSnapshot
    /// Concurrent callers join one scan. Cancelling a waiter does not cancel shared work.
    @discardableResult func refresh() async -> StorageUsageSnapshot
    /// Terminal cancellation joins any requested scan before returning.
    func close() async
}
