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
