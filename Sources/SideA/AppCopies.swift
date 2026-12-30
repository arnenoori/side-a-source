import AppKit
import Darwin
import Foundation
import Security
import SideACore

/// Two copies share one Keychain, one data folder and one update installer, so only one may run.
enum AppCopies {
    static let releaseID = "com.arnenoori.sidea"
    static var isRelease: Bool { Bundle.main.bundleIdentifier == releaseID }

    enum BundleLocationStatus: Equatable, Sendable {
        case writable(URL)
        case needsRelocation(reason: RelocationReason)
        case needsAdminAuthorization(URL)
        case unwritableEverywhere

        enum RelocationReason: Equatable, Sendable {
            case translocated
            case readOnlyVolume
            case outsideApplications
        }
    }

    struct RelaunchMarker: Codable, Equatable, Sendable {
        let pid: Int32
        let startedMicros: Int64
        let targetBuild: String
        let isRollback: Bool
        let expiresAt: Double
    }

    private static var relaunchMarkerURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SideA/runtime/relaunching.json")
    }

    /// Writes a short-lived marker before relaunching or rolling back so the incoming instance waits for this PID
    /// to exit instead of treating the dying same-bundle process as a live keeper.
    static func markRelaunching(targetBuild: String, isRollback: Bool = false) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let marker = RelaunchMarker(
            pid: pid,
            startedMicros: processStartMicros(pid) ?? 0,
            targetBuild: targetBuild,
            isRollback: isRollback,
            expiresAt: Date().timeIntervalSince1970 + 60
        )
        guard let data = try? JSONEncoder().encode(marker) else { return }
        // swiftlint:disable:next swallowed_try -- best-effort relaunch coordination marker
        try? PrivateFile.write(text: String(decoding: data, as: UTF8.self), to: relaunchMarkerURL)
    }

    static func clearRelaunchMarker() {
        try? FileManager.default.removeItem(at: relaunchMarkerURL)
    }

    static func claimLaunch() {
        let args = ProcessInfo.processInfo.arguments
        guard !args.contains("--demo") else { return }
        let replacingPID = parseReplacingPID(from: args)
        let isRollbackLaunch = args.contains("--rollback-from")
        let marker = readActiveRelaunchMarker()

        let me = NSRunningApplication.current
        let others = [releaseID, releaseID + ".dev"]
            .flatMap(NSRunningApplication.runningApplications(withBundleIdentifier:))
            .filter { $0.processIdentifier != me.processIdentifier }
        guard !others.isEmpty else {
            clearRelaunchMarker()
            return
        }

        // Identify any departing relauncher PID we must wait for rather than yielding to.
        let departingPIDs: Set<pid_t> = {
            var set: Set<pid_t> = []
            if let replacingPID, matchesStartTime(pid: replacingPID.pid, expectedMicros: replacingPID.started) {
                set.insert(replacingPID.pid)
            }
            if let marker, matchesStartTime(pid: marker.pid, expectedMicros: marker.startedMicros) {
                set.insert(marker.pid)
            }
            return set
        }()

        let nonDeparting = others.filter { !departingPIDs.contains($0.processIdentifier) }
        let mine = build(Bundle.main.bundleURL)

        if !isRollbackLaunch,
           let keeper = nonDeparting.first(where: { $0.bundleURL == Bundle.main.bundleURL || build($0.bundleURL) > mine }) {
            keeper.activate()
            exit(0)
        }

        // Terminate any older/superseded peers and wait for departing relaunchers to exit cleanly.
        for peer in others where !departingPIDs.contains(peer.processIdentifier) {
            peer.terminate()
        }
        let deadline = Date().addingTimeInterval(5)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline {
            usleep(50_000)
        }
        clearRelaunchMarker()
    }

    private static let customFolderKey = "SideACustomInstallFolder"

    /// Evaluates whether the running bundle can be updated in place, requires relocation, or needs admin auth.
    // swiftlint:disable:next user_defaults_standard -- reads persisted user-selected relocation folder when no suite is injected
    static func locationStatus(bundleURL: URL = Bundle.main.bundleURL, defaults: UserDefaults = .standard) -> BundleLocationStatus {
        let resolved = bundleURL.resolvingSymlinksInPath()
        let path = resolved.path
        if path.contains("/AppTranslocation/") {
            return .needsRelocation(reason: .translocated)
        }
        if isReadOnlyVolume(resolved) || path.hasPrefix("/Volumes/") {
            return .needsRelocation(reason: .readOnlyVolume)
        }
        var allowedFolders = [
            URL(fileURLWithPath: "/Applications"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
        if let customPath = defaults.string(forKey: customFolderKey), !customPath.isEmpty {
            allowedFolders.append(URL(fileURLWithPath: customPath).resolvingSymlinksInPath())
        }
        guard allowedFolders.contains(where: { path.hasPrefix($0.path + "/") }) else {
            return .needsRelocation(reason: .outsideApplications)
        }
        if isBundleWritableInPlace(resolved) {
            return .writable(resolved)
        }
        if path.hasPrefix("/Applications/") {
            return .needsAdminAuthorization(resolved)
        }
        return .unwritableEverywhere
    }

    private static let snoozeKey = "SideARelocateSnooze"

    private struct RelocateSnooze: Codable {
        let path: String
        let build: String
        let until: Double
    }

    /// Whether Side A should prompt the user to move into Applications right now (never permanently suppressed).
    static func shouldOfferRelocation(
        defaults: UserDefaults,
        bundleURL: URL = Bundle.main.bundleURL,
        now: Date = Date()
    ) -> Bool {
        guard isRelease else { return false }
        guard case .needsRelocation = locationStatus(bundleURL: bundleURL) else { return false }
        let path = bundleURL.resolvingSymlinksInPath().path
        let currentBuild = String(build(bundleURL))
        if let data = defaults.data(forKey: snoozeKey),
           let snooze = try? JSONDecoder().decode(RelocateSnooze.self, from: data),
           snooze.path == path,
           snooze.build == currentBuild,
           snooze.until > now.timeIntervalSince1970 {
            return false
        }
        return true
    }

    /// Snoozes the relocation prompt for 24 hours for this specific path and build (never permanently).
    static func snoozeRelocation(
        defaults: UserDefaults,
        bundleURL: URL = Bundle.main.bundleURL,
        now: Date = Date()
    ) {
        let snooze = RelocateSnooze(
            path: bundleURL.resolvingSymlinksInPath().path,
            build: String(build(bundleURL)),
            until: now.timeIntervalSince1970 + 24 * 3600
        )
        if let data = try? JSONEncoder().encode(snooze) {
            defaults.set(data, forKey: snoozeKey)
        }
    }

    enum RelocationError: LocalizedError {
        case noWritableDestination
        case invalidSignature(OSStatus)
        case launchFailed(String)

        var errorDescription: String? {
            switch self {
            case .noWritableDestination:
                return "No writable Applications folder is available."
            case .invalidSignature(let status):
                return "The copied app failed signature verification (\(status))."
            case .launchFailed(let message):
                return "Couldn't open the moved copy of Side A: \(message)"
            }
        }
    }

    /// Atomically copies the running app to a writable Applications folder (preferring `/Applications` when both
    /// folder and existing bundle are writable, otherwise `~/Applications`), strips `com.apple.quarantine`,
    /// verifies its code signature, launches the relocated instance, and ONLY then trashes a non-DMG original.
    @MainActor
    // swiftlint:disable:next user_defaults_standard -- persists user-selected relocation folder when no suite is injected
    static func relocateToApplications(
        preferUserApplications: Bool = false,
        customFolder: URL? = nil,
        defaults: UserDefaults = .standard,
        beforeLaunch: (() -> Void)? = nil
    ) async throws {
        let here = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let folder = try chooseWritableApplicationsFolder(preferUserApplications: preferUserApplications, customFolder: customFolder)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let destination = folder.appendingPathComponent("Side A.app")
        let staging = folder.appendingPathComponent(".Side A.app.relocating-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: staging) }

        try fm.copyItem(at: here, to: staging)
        stripQuarantineRecursively(at: staging)
        try verifyCopiedBundle(at: staging)

        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        if let customFolder {
            defaults.set(customFolder.resolvingSymlinksInPath().path, forKey: customFolderKey)
        }

        beforeLaunch?()
        try await openReplacement(at: destination)

        // Only trash the original AFTER the relocated bundle has launched cleanly.
        let path = here.path
        let canTrashOriginal = !path.contains("/AppTranslocation/") && !path.hasPrefix("/Volumes/") && !isReadOnlyVolume(here)
        if canTrashOriginal {
            // swiftlint:disable:next swallowed_try -- best-effort cleanup of old Downloads copy after relocated app launched
            try? fm.trashItem(at: here, resultingItemURL: nil)
        }
        NSApp.terminate(nil)
    }

    /// Quits and opens again, for a permission macOS only tells an app about when it opens.
    @MainActor
    static func reopen() async throws {
        try await openReplacement(at: Bundle.main.bundleURL)
        NSApp.terminate(nil)
    }

    /// Opens a copy that waits for this one to quit.
    @MainActor
    private static func openReplacement(at app: URL) async throws {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let myStart = processStartMicros(myPID) ?? 0
        markRelaunching(targetBuild: String(build(app)))

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--relaunch-replacing-pid", "\(myPID):\(myStart)"] + CommandLine.arguments.filter { $0 == "--demo" }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        } catch {
            clearRelaunchMarker()
            throw RelocationError.launchFailed(error.localizedDescription)
        }
    }

    private static func chooseWritableApplicationsFolder(preferUserApplications: Bool, customFolder: URL?) throws -> URL {
        if let customFolder {
            guard canWriteDirectory(customFolder) else { throw RelocationError.noWritableDestination }
            return customFolder
        }
        let system = URL(fileURLWithPath: "/Applications")
        let user = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let candidates = preferUserApplications ? [user, system] : [system, user]
        for folder in candidates {
            let existing = folder.appendingPathComponent("Side A.app")
            if canWriteDirectory(folder),
               (!FileManager.default.fileExists(atPath: existing.path) || isBundleWritableInPlace(existing)) {
                return folder
            }
        }
        throw RelocationError.noWritableDestination
    }

    static func isBundleWritableInPlace(_ bundleURL: URL) -> Bool {
        let parent = bundleURL.deletingLastPathComponent()
        guard canWriteDirectory(parent) else { return false }
        return access(bundleURL.path, W_OK) == 0
            && access(bundleURL.appendingPathComponent("Contents").path, W_OK) == 0
    }

    private static func canWriteDirectory(_ directory: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) {
            return access(directory.path, W_OK | X_OK) == 0
        }
        let parent = directory.deletingLastPathComponent()
        return fm.fileExists(atPath: parent.path) && access(parent.path, W_OK | X_OK) == 0
    }

    private static func isReadOnlyVolume(_ url: URL) -> Bool {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return false }
        return (Int32(fs.f_flags) & MNT_RDONLY) != 0
    }

    static func stripQuarantineRecursively(at root: URL) {
        let key = "com.apple.quarantine"
        removexattr(root.path, key, XATTR_NOFOLLOW)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        while let item = enumerator.nextObject() as? URL {
            removexattr(item.path, key, XATTR_NOFOLLOW)
        }
    }

    private static func verifyCopiedBundle(at url: URL) throws {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw RelocationError.invalidSignature(createStatus)
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let validStatus = SecStaticCodeCheckValidity(staticCode, flags, nil)
        guard validStatus == errSecSuccess else {
            throw RelocationError.invalidSignature(validStatus)
        }
    }

    private static func build(_ url: URL?) -> Int {
        guard let url, let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) else { return 0 }
        return Int(info["CFBundleVersion"] as? String ?? "") ?? 0
    }

    private static func parseReplacingPID(from args: [String]) -> (pid: pid_t, started: Int64)? {
        guard let index = args.firstIndex(of: "--relaunch-replacing-pid"), index + 1 < args.count else { return nil }
        let parts = args[index + 1].split(separator: ":")
        guard let pid = parts.first.flatMap({ pid_t($0) }), pid > 0 else { return nil }
        let started = parts.count > 1 ? (Int64(parts[1]) ?? 0) : 0
        return (pid, started)
    }

    private static func readActiveRelaunchMarker() -> RelaunchMarker? {
        guard let data = try? Data(contentsOf: relaunchMarkerURL),
              let marker = try? JSONDecoder().decode(RelaunchMarker.self, from: data),
              marker.expiresAt > Date().timeIntervalSince1970 else {
            return nil
        }
        return marker
    }

    private static func matchesStartTime(pid: pid_t, expectedMicros: Int64) -> Bool {
        guard let actual = processStartMicros(pid) else { return false }
        return expectedMicros == 0 || actual == expectedMicros
    }

    static func processStartMicros(_ pid: pid_t) -> Int64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
    }
}
