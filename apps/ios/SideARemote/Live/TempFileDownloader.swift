import Foundation

/// Writes downloaded host files into an isolated, file-protected temp subfolder and sweeps copies older than an hour.
enum TempFileDownloader {
    static func save(_ data: Data, originalPath: String, now: Date = .now) throws -> URL {
        let files = FileManager.default.temporaryDirectory.appendingPathComponent("files", isDirectory: true)
        let old = (try? FileManager.default.contentsOfDirectory(at: files, includingPropertiesForKeys: [.creationDateKey])) ?? []
        let cutoff = now.addingTimeInterval(-3600)
        for folder in old where ((try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast) < cutoff {
            try? FileManager.default.removeItem(at: folder)
        }
        let name = (originalPath as NSString).lastPathComponent
        let folder = files.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name.isEmpty || name == "." || name == ".." ? "file" : name)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }
}
