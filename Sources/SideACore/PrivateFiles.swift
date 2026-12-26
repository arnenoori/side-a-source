import Foundation

public enum PrivateFiles {
    public static func writePrivate(_ data: Data, to file: URL) throws {
        try PrivateFile.write(data: data, to: file)
    }

    public static func makeScratchDirectory(prefix: String) throws -> URL {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }
}

/// What a store remembers of the file it last read, to notice when another process has replaced it.
struct FileStamp: Equatable {
    private let modified: Date?
    private let size: UInt64?
    private let inode: UInt64?

    /// Nil when there is no file to read.
    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        modified = attributes[.modificationDate] as? Date
        size = (attributes[.size] as? NSNumber)?.uint64Value
        inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}
