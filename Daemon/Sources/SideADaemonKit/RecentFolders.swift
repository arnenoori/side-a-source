import Foundation

/// The folders Claude Code was used in lately, so a phone can start a session where the work is and not only in the home folder.
/// The Mac reads them from its index of every conversation; the daemon keeps none, so it reads where the newest transcript of
/// each project began. A Claude folder's `projects` holds one folder per project, whose name can't be turned back into a path.
struct RecentFolders: Sendable {
    static let days = 60.0, limit = 50, tries = 5, head = 256 * 1024

    let claudeFolders: @Sendable () -> [URL]

    /// Newest first, only those that still exist.
    func list(now: Date = Date()) -> [(path: String, at: Double)] {
        let files = FileManager.default
        var newest: [(files: [URL], at: Date)] = []
        for folder in claudeFolders() {
            let projects = (try? files.contentsOfDirectory(at: folder.appendingPathComponent("projects"), includingPropertiesForKeys: nil)) ?? []
            for project in projects {
                let transcripts = (try? files.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                let dated = transcripts.filter { $0.pathExtension == "jsonl" }.compactMap { file in
                    (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (file: file, at: $0) }
                }
                    .sorted { $0.at > $1.at }
                if let last = dated.first, now.timeIntervalSince(last.at) < Self.days * 86_400 { newest.append((dated.prefix(Self.tries).map(\.file), last.at)) }
            }
        }
        var seen: Set<String> = []
        var found: [(path: String, at: Double)] = []
        for (transcripts, at) in newest.sorted(by: { $0.at > $1.at }) where found.count < Self.limit {
            // One with only a title, or whose first line is a pasted photo, names no folder.
            guard let path = transcripts.lazy.compactMap(Self.start).first, seen.insert(path).inserted else { continue }
            var isFolder: ObjCBool = false
            guard files.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            found.append((path, at.timeIntervalSince1970))
        }
        return found
    }

    /// The folder on the first line of a transcript that names one.
    static func start(of transcript: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: head) else { return nil }
        for line in data.split(separator: 0x0A) {
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            if let cwd = entry["cwd"] as? String, cwd.hasPrefix("/") { return cwd }
        }
        return nil
    }
}
