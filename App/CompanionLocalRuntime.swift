import CryptoKit
import Foundation
import Shared

/// The signed lock selects a host-local interpreter. Outlook contributes only
/// reviewed adapter source and read-only voice references.
enum CompanionLocalRuntime {
    static func interpreter(scripts: URL, home: URL) -> URL? {
        let file = scripts.appendingPathComponent("audio_worker/runtime-lock.json")
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, (1...131_072).contains(size),
              let lock = try? Data(contentsOf: file), lock.count == size else { return nil }
        let identity = SHA256.hash(data: lock).map { String(format: "%02x", $0) }.joined()
        return home.appendingPathComponent("Library/Application Support/Retrace Workers/runtimes")
            .appendingPathComponent(identity).appendingPathComponent("bin/python")
    }

    static func wrap(_ remote: CompanionHTTPTransport, root: URL, nativeStoreID: UUID,
                     governor: any BackgroundProcessingProtocol) -> any CompanionTransport {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let scripts: URL
        #if DEBUG
        scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts", isDirectory: true)
        #else
        scripts = (Bundle.main.resourceURL ?? Bundle.main.bundleURL)
            .appendingPathComponent("AudioWorker", isDirectory: true)
        #endif
        let executor = CompanionLocalExecutor(python: interpreter(scripts: scripts, home: home),
            scripts: scripts, outlook: home.appendingPathComponent("outlook"), governor: governor)
        return CompanionFallbackTransport(remote: remote, root: root, nativeStoreID: nativeStoreID, local: executor)
    }
}
