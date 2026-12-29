import Foundation
import Shared

/// Storage-local errors not covered by Shared StorageError.
public enum StorageModuleError: RetraceError {
    case encodingFailed(underlying: String)
    /// The encoder would take no more frames and has stopped. `videoClosed` is false when its file could not be finished.
    case encoderTimedOut(videoClosed: Bool)

    public var errorCode: String {
        switch self {
        case .encodingFailed:
            return "STORAGE_LOCAL_001"
        case .encoderTimedOut:
            return "STORAGE_LOCAL_002"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .encodingFailed(let underlying):
            return "Video encoding failed: \(underlying)"
        case .encoderTimedOut:
            return "Video encoder stopped taking frames"
        }
    }
}

