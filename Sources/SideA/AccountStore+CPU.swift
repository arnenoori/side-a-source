import Darwin
import Foundation

/// Foundation's file attributes resolve owner and group names, which can stall on directory services.
func liveFileInfo(_ url: URL) -> (modifiedAt: Date, size: off_t)? {
    var info = stat()
    guard url.withUnsafeFileSystemRepresentation({ path in
        guard let path else { return false }
        return stat(path, &info) == 0
    }) else { return nil }
    let modified = info.st_mtimespec
    return (Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9), info.st_size)
}
