import SwiftUI
import Combine
import Shared
import App

/// MainActor wrapper for AppCoordinator to make it compatible with SwiftUI's @StateObject
/// Since AppCoordinator is an actor, we need this Observable wrapper for SwiftUI integration
@MainActor
public class AppCoordinatorWrapper: ObservableObject {

    // MARK: - Properties

    /// The underlying actor-based coordinator
    public let coordinator: AppCoordinator

    // Published state for UI updates
    @Published public var isRunning = false
    @Published public var pipelineStatus: PipelineStatus?
    @Published public var lastError: String?
    @Published public var showAccessibilityPermissionWarning = false

    // MARK: - Initialization

    public init() {
        self.coordinator = AppCoordinator()
    }

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    // MARK: - Lifecycle

    public func initialize() async throws {
        try Task.checkCancellation()
        Log.debug("[AppCoordinatorWrapper] initialize() called - starting coordinator.initialize()", category: .app)
        try await coordinator.initialize()
        try Task.checkCancellation()
        Log.debug("[AppCoordinatorWrapper] coordinator.initialize() completed", category: .app)

        // Set up accessibility permission warning callback
        await coordinator.setupAccessibilityWarningCallback { [weak self] in
            Task { @MainActor in
                self?.showAccessibilityPermissionWarning = true
            }
        }
        try Task.checkCancellation()

        let hasCompletedOnboarding = await coordinator.onboardingManager.hasCompletedOnboarding
        try Task.checkCancellation()
        if !hasCompletedOnboarding {
            Log.debug("[AppCoordinatorWrapper] Skipping auto-start: onboarding not completed", category: .app)
            return
        }

        // Auto-start recording if it was previously running
        let shouldAutoStart = AppCoordinator.shouldAutoStartRecording()
        Log.debug("[AppCoordinatorWrapper] shouldAutoStartRecording() = \(shouldAutoStart)", category: .app)
        if shouldAutoStart {
            Log.debug("[AppCoordinatorWrapper] Auto-starting recording based on previous state", category: .app)
            do {
                try await coordinator.startPipeline()
                try Task.checkCancellation()
                await updateStatus()
                try Task.checkCancellation()
                Log.debug("[AppCoordinatorWrapper] Auto-start recording succeeded", category: .app)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                Log.error("[AppCoordinatorWrapper] Auto-start recording failed: \(error)", category: .app)
            }
        } else {
            Log.debug("[AppCoordinatorWrapper] Not auto-starting (shouldAutoStart=false)", category: .app)
        }
    }

    public func startPipeline() async throws {
        try await coordinator.startPipeline()
        await updateStatus()
    }

    // MARK: - Manual Refinement Trigger

    enum RefinementState: Equatable {
        case ready(String?)
        case running
        case stopping

        var buttonText: String? {
            switch self {
            case .ready(let result): return result
            case .running: return "Stop"
            case .stopping: return "Stopping…"
            }
        }

        var controlLabel: String {
            switch self {
            case .ready: return "Check recent speech"
            case .running: return "Stop checking recent speech"
            case .stopping: return "Stopping transcript check"
            }
        }

        var canActivate: Bool { self != .stopping }
    }

    @Published private(set) var refinementState: RefinementState = .ready(nil)
    private var refinementTask: Task<Void, Never>?
    private var refinementMessageDismissal: Task<Void, Never>?

    func refineNow() {
        guard case .ready = refinementState else { return }
        refinementMessageDismissal?.cancel()
        refinementMessageDismissal = nil
        refinementState = .running

        refinementTask = Task { @MainActor [weak self, coordinator] in
            let status = await coordinator.triggerRefinementNow()
            self?.finishRefinement(status)
        }
    }

    func stopRefinement() {
        guard refinementState == .running else { return }
        refinementState = .stopping
        refinementTask?.cancel()
    }

    private func finishRefinement(_ status: AppCoordinator.RefinementRunStatus) {
        refinementTask = nil
        refinementState = .ready(Self.refinementMessage(for: status))

        refinementMessageDismissal = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.refinementState = .ready(nil)
            self?.refinementMessageDismissal = nil
        }
    }

    static func refinementMessage(for status: AppCoordinator.RefinementRunStatus) -> String {
        let updates = status.pass2Refined + status.pass3Refined
        let parts: [String?] = [
            status.interrupted ? "Refresh interrupted" : nil,
            status.failed > 0 ? "\(status.failed.formatted()) failed" : nil,
            status.backfillProcessed > 0 ? "\(status.backfillProcessed.formatted()) transcribed" : nil,
            updates > 0 ? (updates == 1 ? "1 update" : "\(updates.formatted()) updates") : nil,
            status.retained > 0 ? "Original wording kept" : nil,
            status.deferred > 0 ? "\(status.deferred.formatted()) deferred" : nil,
            status.skipped > 0 ? "\(status.skipped.formatted()) skipped" : nil
        ]
        let message = parts.compactMap { $0 }.joined(separator: ", ")
        return message.isEmpty ? "No transcript changes" : message
    }

    deinit {
        refinementTask?.cancel()
        refinementMessageDismissal?.cancel()
    }

    public func dismissAccessibilityWarning() {
        showAccessibilityPermissionWarning = false
    }

    public func stopPipeline() async throws {
        try await coordinator.stopPipeline()
        await updateStatus()
    }

    public func prepareForShutdown() async {
        await coordinator.prepareForShutdown()
    }

    public func shutdown() async throws {
        do {
            try await coordinator.shutdown()
            await updateStatus()
        } catch {
            // A failed shutdown may have stopped only part of the pipeline.
            // Refresh actual state and expose the failure; do not imply rollback.
            await updateStatus()
            lastError = "Quit did not complete. Services may be partially stopped."
            throw error
        }
    }

    // MARK: - Status Updates

    private func updateStatus() async {
        let status = await coordinator.getStatus()
        self.isRunning = status.isRunning
        self.pipelineStatus = status
    }

    public func refreshStatus() async {
        await updateStatus()
    }
}
