import Foundation

/// Decrypted push payloads by request id, in the App Group, so the Live Activity and the app can put
/// words to an id that arrived without them. The Service Extension writes; anyone reads. A day old, gone.
public enum PushCache {
    private static var folder: URL? { SharedStorage.container?.appendingPathComponent("push", isDirectory: true) }

    public static func store(_ payload: Data, for requestID: String) {
        guard let folder, let file = file(requestID) else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try payload.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            RemoteLog.error(.push, "couldn't keep a push payload: \(error.localizedDescription)")
        }
        prune()
    }

    public static func load(_ requestID: String) -> Data? { file(requestID).flatMap { try? Data(contentsOf: $0) } }

    /// The payload under `requestID`, and each notification's own copy of one (`<id>_<digest>`, see `PushOpener.fill`).
    public static func remove(_ requestID: String) {
        guard let file = file(requestID) else { return }
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: file)
        let stem = file.deletingPathExtension().lastPathComponent + "_"
        guard let folder, let names = try? fileManager.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where ownCopy(name, of: stem) { try? fileManager.removeItem(at: folder.appendingPathComponent(name)) }
    }

    /// A digest is 16 bytes in base64url: exactly 22 characters, so another id that only starts the same isn't taken.
    private static func ownCopy(_ name: String, of stem: String) -> Bool {
        guard name.hasPrefix(stem), name.hasSuffix(".json") else { return false }
        let digest = name.dropFirst(stem.count).dropLast(".json".count)
        return digest.count == 22 && digest.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Request ids are random base64url, but a name from the wire never leaves the folder.
    private static func file(_ requestID: String) -> URL? {
        let safe = requestID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !safe.isEmpty else { return nil }
        return folder?.appendingPathComponent(safe + ".json")
    }

    private static func prune(olderThan age: TimeInterval = 86_400) {
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date.now.timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: file) }
        }
    }
}
