import Foundation
import SideACore
import SideAProtocol

/// Safe directory browser inside a session's working folder for Side A Remote's File Explorer (#9).
/// Refuses symlink escapes outside the project root, `.git` internals, and known secret filenames.
enum FileExplorer {
    static let maxEntries = 200
    static let hiddenDirs: Set<String> = [".git", "node_modules", ".build", ".DerivedData", "__pycache__", ".venv"]

    enum Failure: Error, Equatable {
        case outside
        case missing
        case notDirectory
    }

    static func list(_ relativeDir: String, in folder: String, files: FileManager = .default) -> Result<DirectoryListing, Failure> {
        let trimmed = relativeDir.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components = trimmed.split(separator: "/").map(String.init)
        if trimmed.contains("\0") || components.contains("..") || components.contains(where: { hiddenDirs.contains($0) || isSecret(name: $0, relativePath: trimmed) }) {
            return .failure(.outside)
        }
        let rootURL = URL(fileURLWithPath: folder).resolvingSymlinksInPath()
        let targetURL = trimmed.isEmpty ? rootURL : rootURL.appendingPathComponent(trimmed).resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard targetURL.path == rootURL.path || targetURL.path.hasPrefix(rootPrefix) else {
            return .failure(.outside)
        }
        var isDir: ObjCBool = false
        guard files.fileExists(atPath: targetURL.path, isDirectory: &isDir) else { return .failure(.missing) }
        guard isDir.boolValue else { return .failure(.notDirectory) }

        guard let children = try? files.contentsOfDirectory(
            at: targetURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            return .success(DirectoryListing(dir: trimmed, entries: [], truncated: false))
        }

        var items: [DirectoryEntry] = []
        for url in children {
            let name = url.lastPathComponent
            if name == ".DS_Store" || hiddenDirs.contains(name) { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if values?.isSymbolicLink == true { continue }
            let dirFlag = values?.isDirectory == true
            let relPath = trimmed.isEmpty ? name : "\(trimmed)/\(name)"
            if !dirFlag && isSecret(name: name, relativePath: relPath) { continue }
            items.append(DirectoryEntry(name: name, path: relPath, isDirectory: dirFlag, bytes: dirFlag ? nil : values?.fileSize))
        }

        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let truncated = items.count > maxEntries
        return .success(DirectoryListing(dir: trimmed, entries: Array(items.prefix(maxEntries)), truncated: truncated))
    }

    private static func isSecret(name: String, relativePath: String) -> Bool {
        let lower = name.lowercased()
        if lower == ".env" || lower.hasPrefix(".env.") { return true }
        if lower.hasSuffix(".pem") || lower.hasSuffix(".key") || lower.hasSuffix(".p12") || lower.hasSuffix(".p8") { return true }
        if lower == "id_rsa" || lower == "id_ed25519" || lower == "credentials.json" { return true }
        return relativePath.split(separator: "/").contains(".git")
    }
}
