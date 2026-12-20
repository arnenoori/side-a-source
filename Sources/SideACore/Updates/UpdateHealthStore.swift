import Foundation
#if os(macOS)
import Darwin
#endif

/// On-disk store for post-update startup health verification, crash-loop blacklisting, and APFS LKG snapshots.
public struct UpdateHealthStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var sentinelURL: URL { root.appendingPathComponent("health-sentinel.json") }
    public var blacklistURL: URL { root.appendingPathComponent("blacklist.json") }
    public var lkgDirectoryURL: URL { root.appendingPathComponent("lkg", isDirectory: true) }
    public var lkgBundleURL: URL { lkgDirectoryURL.appendingPathComponent("Side A.app", isDirectory: true) }
    public var trampolineDirectoryURL: URL { root.appendingPathComponent("trampoline", isDirectory: true) }

    public func loadSentinel() -> UpdateHealthSentinel? {
        guard let data = try? Data(contentsOf: sentinelURL) else { return nil }
        return try? JSONDecoder().decode(UpdateHealthSentinel.self, from: data)
    }

    public func saveSentinel(_ sentinel: UpdateHealthSentinel) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(sentinel)
        try PrivateFile.write(text: String(decoding: data, as: UTF8.self), to: sentinelURL)
    }

    public func clearSentinel() {
        try? FileManager.default.removeItem(at: sentinelURL)
    }

    /// Removes stale `SideARecovery` trampoline binaries older than `minAgeSeconds`.
    public func pruneTrampolines(minAgeSeconds: TimeInterval = 300, now: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: trampolineDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) >= minAgeSeconds {
                try? fm.removeItem(at: file)
            }
        }
    }

    /// Increments the sentinel's `launchCount` on startup of `installedBuild`.
    /// Returns `.rollbackRequired(sentinel)` once `launchCount >= UpdatePolicy.maxStartupCrashes` without a healthy heartbeat.
    public enum StartupCheckResult: Equatable, Sendable {
        case clean
        case monitoring(UpdateHealthSentinel)
        case rollbackRequired(UpdateHealthSentinel)
    }

    /// Records startup of `installedBuild` under a pending health sentinel.
    /// Unified threshold across store, FSM, SideAPool, and SideARecovery:
    /// if `launchCount >= UpdatePolicy.maxStartupCrashes` prior launches already failed to confirm health,
    /// triggers `.rollbackRequired(sentinel)` immediately; otherwise increments `launchCount` and monitors.
    public func recordStartup(installedBuild: String) -> StartupCheckResult {
        guard var sentinel = loadSentinel() else { return .clean }
        guard sentinel.targetBuild == installedBuild else {
            // Running a different build than the sentinel targeted: clear stale sentinel.
            clearSentinel()
            return .clean
        }
        if sentinel.launchCount >= UpdatePolicy.maxStartupCrashes {
            return .rollbackRequired(sentinel)
        }
        sentinel.cleanExit = false
        sentinel.launchCount += 1
        // swiftlint:disable:next swallowed_try -- best-effort persistence before startup watchdog check
        try? saveSentinel(sentinel)
        return .monitoring(sentinel)
    }

    /// Records a clean user-initiated quit during the startup health window so intentional early quits never trigger rollback.
    public func markCleanExit(installedBuild: String) {
        guard var sentinel = loadSentinel(),
              sentinel.targetBuild == installedBuild,
              sentinel.cleanExit != true else { return }
        sentinel.cleanExit = true
        if sentinel.launchCount > 0 { sentinel.launchCount -= 1 }
        // swiftlint:disable:next swallowed_try -- best-effort persistence during app termination
        try? saveSentinel(sentinel)
    }

    public func loadBlacklist() -> Set<String> {
        guard let data = try? Data(contentsOf: blacklistURL),
              let builds = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(builds)
    }

    public func addBlacklisted(build: String) {
        var set = loadBlacklist()
        set.insert(build)
        guard let data = try? JSONEncoder().encode(set.sorted()) else { return }
        // swiftlint:disable:next swallowed_try -- best-effort blacklist persistence
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // swiftlint:disable:next swallowed_try -- best-effort blacklist persistence
        try? PrivateFile.write(text: String(decoding: data, as: UTF8.self), to: blacklistURL)
    }

    #if os(macOS)
    /// Creates an atomic APFS zero-copy clone (`clonefile`) of `bundleURL` into `updates/lkg/Side A.app`,
    /// falling back to `FileManager.copyItem` across filesystems.
    public func snapshotLKG(from bundleURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: lkgDirectoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = lkgDirectoryURL.appendingPathComponent(".Side A.app.lkg-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: temp) }

        let cloned = bundleURL.withUnsafeFileSystemRepresentation { src in
            temp.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return Int32(-1) }
                return clonefile(src, dst, 0)
            }
        }
        if cloned != 0 {
            try fm.copyItem(at: bundleURL, to: temp)
        }
        if fm.fileExists(atPath: lkgBundleURL.path) {
            _ = try fm.replaceItemAt(lkgBundleURL, withItemAt: temp, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: temp, to: lkgBundleURL)
        }
    }
    #endif
}
