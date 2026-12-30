import Foundation
import SideACore
import SideAProtocol

/// Safe directory browser inside a session's working folder for Side A Remote's File Explorer (#9).
/// Lists nothing the file viewer would refuse to open (`FileReads`): no link out of the folder, no secret, no sign-in folder or
/// `~/Library`, and nothing hidden when the folder is the home folder or above it.
enum FileExplorer {
    static let maxEntries = 200
    static let hiddenDirs: Set<String> = ["node_modules", ".build", ".DerivedData", "__pycache__", ".venv"]

    enum Failure: Error, Equatable {
        case outside
        case missing
        case notDirectory
    }

    static func list(_ relativeDir: String, in folder: String, files: FileManager = .default,
                     home: String? = FileReads.real(NSHomeDirectory())) -> Result<DirectoryListing, Failure> {
        let trimmed = relativeDir.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components = trimmed.split(separator: "/").map(String.init)
        if trimmed.contains("\0") || components.contains("..") || components.contains(where: hiddenDirs.contains) || FileReads.secret(components) {
            return .failure(.outside)
        }
        guard let root = FileReads.real(folder), let target = FileReads.real(trimmed.isEmpty ? root : (root as NSString).appendingPathComponent(trimmed)) else {
            return .failure(.missing)
        }
        let prefix = root == "/" ? root : root + "/", wide = FileReads.wide(root, home: home)
        guard target == root || target.hasPrefix(prefix) else { return .failure(.outside) }
        // By where a link led too: `x -> .ssh` stays inside the folder.
        func refused(_ path: String) -> Bool {
            let parts = path.dropFirst(prefix.count).split(separator: "/").map(String.init)
            return FileReads.secret(parts) || FileReads.personal(path + "/", home: home) || (wide && parts.contains { $0.hasPrefix(".") })
        }
        guard target == root || !refused(target) else { return .failure(.outside) }
        let targetURL = URL(fileURLWithPath: target, isDirectory: true)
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
            if refused((target as NSString).appendingPathComponent(name)) { continue }
            items.append(DirectoryEntry(name: name, path: relPath, isDirectory: dirFlag, bytes: dirFlag ? nil : values?.fileSize))
        }

        items.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let truncated = items.count > maxEntries
        return .success(DirectoryListing(dir: trimmed, entries: Array(items.prefix(maxEntries)), truncated: truncated))
    }
}
