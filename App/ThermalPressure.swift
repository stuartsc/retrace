import Foundation
import notify

/// How hard macOS is holding the processor back because of heat, read without privileges.
/// `ProcessInfo.thermalState` still reports `.fair` at level 2, when the fast cores are
/// already limited, so it cannot be the only signal for putting work off.
public final class ThermalPressure: Sendable {
    public static let shared = ThermalPressure()
    /// `OSThermalPressureLevel` on a Mac: 0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping.
    static let holdingBackLevel: UInt64 = 2

    private let token: Int32?

    init(notification: String = "com.apple.system.thermalpressurelevel") {
        var registered: Int32 = 0
        token = notify_register_check(notification, &registered) == UInt32(NOTIFY_STATUS_OK) ? registered : nil
    }

    deinit {
        if let token { notify_cancel(token) }
    }

    /// Nil when macOS would not say; unknown never counts as holding back.
    var level: UInt64? {
        var state: UInt64 = 0
        guard let token, notify_get_state(token, &state) == UInt32(NOTIFY_STATUS_OK) else { return nil }
        return state
    }

    public var isHoldingBack: Bool { (level ?? 0) >= Self.holdingBackLevel }
}
