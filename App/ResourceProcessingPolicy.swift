import Foundation
import Shared

public enum BackgroundProcessingWaitReason: String, Sendable {
    case audioPacing, measurementsUnavailable, cpuBudget, systemBusy, resourcePressure, activeUse, systemDeferral, closed

    public var summary: String {
        switch self {
        case .audioPacing: return "Preparing older audio gradually"
        case .measurementsUnavailable: return "Waiting for current CPU measurements"
        case .cpuBudget: return "Waiting for CPU usage to fall"
        case .systemBusy: return "Waiting for the Mac to be less busy"
        case .resourcePressure: return "Waiting for memory or temperature to recover"
        case .activeUse: return "Waiting for a quiet moment"
        case .systemDeferral: return "Waiting for macOS background time"
        case .closed: return "Processing stopped"
        }
    }
}

/// Initial responsiveness-first thresholds. They govern automatic admission,
/// not capture or explicit foreground operations, and are not a hard CPU cap.
struct ResourceProcessingPolicy {
    static let hostRecoveryCPUPercent = 70.0

    private struct LoadLimit {
        var exceeded = false
        var recoveryStarted: Double?

        mutating func update(aboveLimit: Bool, belowRecovery: Bool, at time: Double) {
            if aboveLimit { exceeded = true }
            guard exceeded, belowRecovery else {
                recoveryStarted = nil
                return
            }
            let since = recoveryStarted ?? time
            recoveryStarted = since
            if time - since >= 15 {
                exceeded = false
                recoveryStarted = nil
            }
        }
    }
    private var appLoad = LoadLimit()
    private var systemLoad = LoadLimit()
    private var previousSample: Double?
    private(set) var reason: BackgroundProcessingWaitReason?

    mutating func update(_ sample: ResourceUsageSnapshot, idleSeconds: Double) {
        guard sample.isCurrent, let time = sample.sampleUptime, time.isFinite,
              let app = sample.oneMinute.cpuPercent, app.isFinite, app >= 0,
              let system = sample.systemFiveSecondCPUPercent, system.isFinite, system >= 0, system <= 100 else {
            reason = .measurementsUnavailable
            appLoad.recoveryStarted = nil
            systemLoad.recoveryStarted = nil
            previousSample = nil
            return
        }
        if let previousSample, time < previousSample || time - previousSample > 3 {
            appLoad.recoveryStarted = nil
            systemLoad.recoveryStarted = nil
        }
        previousSample = time
        let active = !idleSeconds.isFinite || idleSeconds < 300
        if active { appLoad.update(aboveLimit: app > 20, belowRecovery: app < 20, at: time) }
        else { appLoad = LoadLimit() }
        // Fresh text is allowed over the app-only budget. A past host spike
        // must not block it indefinitely while recording itself exceeds 20%.
        systemLoad.update(aboveLimit: system > 80, belowRecovery: system < Self.hostRecoveryCPUPercent, at: time)
        reason = systemLoad.exceeded ? .systemBusy : (appLoad.exceeded ? .cpuBudget : nil)
    }
}
