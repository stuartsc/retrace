import Foundation

/// A path marked by the capture writer must have a catalogue receipt even if
/// the first query races registration or the app restarts. The suffix conveys
/// that requirement only. It never verifies a file or grants access.
package enum RegisteredAACPath {
    package static let suffix = "_bound1.m4a"

    package static func requiresManifest(_ path: String) -> Bool { path.hasSuffix(suffix) }

    /// Full IDs distinguish the journalled writer from earlier bound AAC paths.
    package static func journalID(_ path: String) -> UUID? {
        AudioRecoveryPath.recordingID(path, suffix: "bound1.m4a")
    }
}

/// Only native batches created when the AAC encoder is unavailable are eligible.
/// This is a name check, never a substitute for the media digest or frame count.
public enum AudioRecoveryPath {
    public static func isRecording(_ path: String) -> Bool {
        recordingID(path, suffix: "recovery.wav") != nil
    }

    fileprivate static func recordingID(_ path: String, suffix: String) -> UUID? {
        guard path.utf8.count <= 160 else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 1 || (components.count == 5 && components[0] == "audio"
            && components[1].utf8.count == 4 && components[2].utf8.count == 2 && components[3].utf8.count == 2
            && components[1...3].allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } })),
              let name = components.last else { return nil }
        let fields = name.split(separator: "_", omittingEmptySubsequences: false)
        guard fields.count == 5, fields[0] == "batch", fields[4] == suffix,
              let timestamp = Int64(fields[1]), timestamp > 0, String(timestamp) == fields[1],
              AudioSource(rawValue: String(fields[2]))?.isNativeCaptureTrack == true,
              let id = UUID(uuidString: String(fields[3])) else { return nil }
        return id.uuidString.lowercased() == fields[3] ? id : nil
    }
}

/// Privacy replacement names are reserved for local ALAC survivors.
package enum AudioPrivacySuccessorPath {
    package static func generation(_ path: String) -> UUID? {
        guard path.utf8.count == 57, path.hasSuffix(".m4a") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "audio",
              parts[1].utf8.count == 4, parts[2].utf8.count == 2, parts[3].utf8.count == 2,
              parts[1...3].allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let name = parts[4].dropLast(4)
        guard let id = UUID(uuidString: String(name)), id.uuidString.lowercased() == name else { return nil }
        return id
    }
}
