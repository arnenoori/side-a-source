import Foundation

/// The tile Side A 0.5.76 and earlier could add to the Dock's own list (`com.apple.dock` `persistent-apps`) in their first
/// run. Only Remove Side A takes it out, and only then the Dock restarts: a running Dock doesn't read its list again.
struct DockPin: Sendable {
    struct Store: Sendable {
        let read: @Sendable () -> [[String: Any]]?
        let write: @Sendable ([[String: Any]]) -> Bool
        let reload: @Sendable () -> Void

        static let system = Store(
            read: {
                CFPreferencesAppSynchronize(DockPin.domain as CFString)
                return CFPreferencesCopyAppValue(DockPin.key as CFString, DockPin.domain as CFString) as? [[String: Any]]
            },
            write: { apps in
                CFPreferencesSetAppValue(DockPin.key as CFString, apps as CFArray, DockPin.domain as CFString)
                return CFPreferencesAppSynchronize(DockPin.domain as CFString)
            },
            reload: { Task.detached { _ = await ProcessRunner.run("/usr/bin/killall", ["Dock"], timeout: 5) } }
        )
    }

    private static let domain = "com.apple.dock"
    private static let key = "persistent-apps"

    private let store: Store

    init(store: Store = .system) { self.store = store }

    /// Whether a tile was there and is out of the list now.
    @discardableResult
    func remove(bundleURL: URL, bundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard let apps = store.read() else { return false }
        let path = Self.normalizedPath(bundleURL)
        let kept = apps.filter { !Self.matches($0, path: path, bundleID: bundleID) }
        guard kept.count != apps.count, store.write(kept) else { return false }
        store.reload()
        return true
    }

    private static func matches(_ entry: [String: Any], path: String, bundleID: String?) -> Bool {
        guard let tile = entry["tile-data"] as? [String: Any] else { return false }
        if let bundleID, !bundleID.isEmpty, tile["bundle-identifier"] as? String == bundleID { return true }
        guard let raw = (tile["file-data"] as? [String: Any])?["_CFURLString"] as? String else { return false }
        return normalizedPath(URL(string: raw) ?? URL(fileURLWithPath: raw)) == path
    }

    private static func normalizedPath(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().standardizedFileURL.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
