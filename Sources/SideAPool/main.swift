import Foundation
import SideACore

let home = FileManager.default.homeDirectoryForCurrentUser
let sideaRoot = home.appendingPathComponent("Library/Application Support/SideA")

/// Tracks both `CFBundleVersion` and executable modification time so upgrades and LKG rollbacks restart the helper.
func installed() -> String? {
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    guard let path = Bundle.main.executableURL?.path,
          let date = try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date else {
        return build.isEmpty ? nil : build
    }
    return "\(build)@\(date.timeIntervalSince1970)"
}

/// If a newly updated build is crash-looping before passing its startup health heartbeat, trigger atomic LKG rollback
/// via the isolated `SideARecovery` trampoline rather than repeatedly reviving the broken bundle.
func triggerRollbackIfCrashLooping(bundle: URL) -> Bool {
    let updatesRoot = sideaRoot.appendingPathComponent("updates", isDirectory: true)
    let store = UpdateHealthStore(root: updatesRoot)
    guard let sentinel = store.loadSentinel(),
          sentinel.launchCount >= UpdatePolicy.maxStartupCrashes else {
        return false
    }
    let helperSource = bundle.appendingPathComponent("Contents/Helpers/SideARecovery")
    guard FileManager.default.isExecutableFile(atPath: helperSource.path) else { return false }
    let trampolineDir = store.trampolineDirectoryURL
    let trampoline = trampolineDir.appendingPathComponent("SideARecovery-\(UUID().uuidString.prefix(8))")
    do {
        try FileManager.default.createDirectory(at: trampolineDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.copyItem(at: helperSource, to: trampoline)
        let process = Process()
        process.executableURL = trampoline
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.arguments = [
            "--rollback",
            "--app", bundle.path,
            "--updates-root", updatesRoot.path,
            "--bad-build", sentinel.targetBuild,
            "--relaunch", "1",
        ]
        try process.run()
        return true
    } catch {
        FileHandle.standardError.write(Data("couldn't start SideARecovery rollback: \(error.localizedDescription)\n".utf8))
        return false
    }
}

/// The helper runs from inside the app's bundle, so that bundle is the Side A to open. In the background: nobody asked.
func reopen() {
    let bundle = Bundle.main.bundleURL
    guard bundle.pathExtension == "app" else { return }
    if triggerRollbackIfCrashLooping(bundle: bundle) { return }
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-g", bundle.path]
    do { try open.run() } catch {
        FileHandle.standardError.write(Data("couldn't reopen Side A: \(error.localizedDescription)\n".utf8))
    }
}

let helper = PoolHelper(root: sideaRoot, version: installed() ?? "unknown",
                        installed: installed, logs: home.appendingPathComponent("Library/Logs/SideA"),
                        bundle: Bundle.main.bundleURL.path, reopen: reopen)
exit(await helper.run())
