import Foundation
import os

private let dockLog = Logger(subsystem: "com.arnenoori.sidea", category: "dock")

/// Pins or removes Side A's tile in macOS's Dock (`com.apple.dock` `persistent-apps`) when the user opts in.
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
            reload: {
                // Reload the Dock off the main thread so onboarding never stalls.
                Task.detached(priority: .utility) {
                    let result = await ProcessRunner.run("/usr/bin/killall", ["Dock"], timeout: 5, priority: .utility)
                    if result.status != 0 {
                        dockLog.error("couldn't refresh Dock (\(result.status))")
                    }
                }
            }
        )
    }

    static let domain = "com.apple.dock"
    static let key = "persistent-apps"

    private let store: Store

    init(store: Store = .system) { self.store = store }

    func isPinned(bundleURL: URL, bundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard let apps = store.read() else { return false }
        let targetPath = Self.normalizedPath(bundleURL)
        return apps.contains { Self.matches($0, path: targetPath, bundleID: bundleID) }
    }

    @discardableResult
    func pin(bundleURL: URL, bundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard bundleURL.pathExtension == "app" else { return false }
        var apps = store.read() ?? []
        let targetPath = Self.normalizedPath(bundleURL)
        if apps.contains(where: { Self.matches($0, path: targetPath, bundleID: bundleID) }) {
            return true
        }
        apps.append(Self.tile(for: bundleURL, bundleID: bundleID))
        guard store.write(apps) else {
            dockLog.error("couldn't write com.apple.dock persistent-apps")
            return false
        }
        store.reload()
        return true
    }

    @discardableResult
    func unpin(bundleURL: URL, bundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard var apps = store.read() else { return false }
        let targetPath = Self.normalizedPath(bundleURL)
        let before = apps.count
        apps.removeAll { Self.matches($0, path: targetPath, bundleID: bundleID) }
        guard apps.count != before else { return false }
        guard store.write(apps) else { return false }
        store.reload()
        return true
    }

    static func tile(for bundleURL: URL, bundleID: String? = nil) -> [String: Any] {
        var urlString = bundleURL.resolvingSymlinksInPath().standardizedFileURL.absoluteString
        if !urlString.hasSuffix("/") { urlString += "/" }
        var tileData: [String: Any] = [
            "file-data": [
                "_CFURLString": urlString,
                "_CFURLStringType": 15
            ] as [String: Any],
            "file-label": bundleURL.deletingPathExtension().lastPathComponent
        ]
        if let bundleID, !bundleID.isEmpty {
            tileData["bundle-identifier"] = bundleID
        }
        return [
            "tile-type": "file-tile",
            "tile-data": tileData
        ]
    }

    static func matches(_ entry: [String: Any], path: String, bundleID: String?) -> Bool {
        guard let tileData = entry["tile-data"] as? [String: Any] else { return false }
        if let bundleID, !bundleID.isEmpty, let tileBundle = tileData["bundle-identifier"] as? String, tileBundle == bundleID {
            return true
        }
        guard let fileData = tileData["file-data"] as? [String: Any],
              let raw = fileData["_CFURLString"] as? String else { return false }
        let entryURL = URL(string: raw) ?? URL(fileURLWithPath: raw)
        return normalizedPath(entryURL) == path
    }

    private static func normalizedPath(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().standardizedFileURL.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
