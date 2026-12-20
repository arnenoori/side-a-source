import Darwin
import Foundation
import Security
import SideACore

/// Minimal, isolated, Ed25519- and Developer-ID-verified out-of-band recovery updater and atomic LKG rollback helper.
/// Completely decoupled from Sparkle's binaries, delegate state machine, and XPC helpers.
enum RecoveryCLI {
    static let expectedTeamID = "NV46KL65S9"
    static let expectedBundleID = "com.arnenoori.sidea"

    enum ArchiveFormat: String {
        case tarXZ = "tar.xz"
        case zip = "zip"
    }

    enum RecoveryError: Error, CustomStringConvertible {
        case usage(String)
        case missingFile(String)
        case signatureInvalid(String)
        case unsafeArchive(String)
        case extractFailed(String)
        case bundleValidationFailed(String)
        case swapFailed(String)

        var description: String {
            switch self {
            case .usage(let msg): return "usage: \(msg)"
            case .missingFile(let msg): return "missing file: \(msg)"
            case .signatureInvalid(let msg): return "signature invalid: \(msg)"
            case .unsafeArchive(let msg): return "unsafe archive: \(msg)"
            case .extractFailed(let msg): return "extract failed: \(msg)"
            case .bundleValidationFailed(let msg): return "bundle validation failed: \(msg)"
            case .swapFailed(let msg): return "swap failed: \(msg)"
            }
        }
    }

    static func run(arguments: [String]) -> Int32 {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        do {
            let parsed = parse(arguments: Array(arguments.dropFirst()))
            if parsed.flags.contains("--rollback") {
                try performRollback(parsed: parsed)
                return 0
            }
            if parsed.flags.contains("--apply") {
                try performApply(parsed: parsed)
                return 0
            }
            if parsed.flags.contains("--watch") {
                try performWatch(parsed: parsed)
                return 0
            }
            throw RecoveryError.usage("specify --apply, --rollback, or --watch")
        } catch {
            logError("SideARecovery error: \(error)")
            return 1
        }
    }

    private struct ParsedArgs {
        var flags: Set<String> = []
        var values: [String: String] = [:]
    }

    private static func parse(arguments: [String]) -> ParsedArgs {
        var out = ParsedArgs()
        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            var isKnownFlag = token == "--apply" || token == "--rollback" || token == "--watch"
            #if DEBUG
            if token == "--skip-team-check-for-tests" {
                isKnownFlag = true
            }
            #endif
            if isKnownFlag {
                out.flags.insert(token)
                index += 1
            } else if token.hasPrefix("--"), index + 1 < arguments.count {
                out.values[token] = arguments[index + 1]
                index += 2
            } else {
                index += 1
            }
        }
        return out
    }

    private static func require(_ key: String, in parsed: ParsedArgs) throws -> String {
        guard let value = parsed.values[key], !value.isEmpty else {
            throw RecoveryError.usage("missing required option \(key)")
        }
        return value
    }

    private static func enforceReleaseTeam(for parsed: ParsedArgs) -> Bool {
        #if DEBUG
        return !parsed.flags.contains("--skip-team-check-for-tests")
        #else
        return true
        #endif
    }

    private static func performApply(parsed: ParsedArgs) throws {
        let artifactURL = URL(fileURLWithPath: try require("--artifact", in: parsed))
        let formatString = try require("--format", in: parsed)
        guard let format = ArchiveFormat(rawValue: formatString.lowercased()) else {
            throw RecoveryError.usage("unsupported --format '\(formatString)' (expected tar.xz or zip)")
        }
        let signature = try require("--signature", in: parsed)
        let expectedLengthString = try require("--expected-length", in: parsed)
        guard let expectedLength = UInt64(expectedLengthString) else {
            throw RecoveryError.usage("invalid --expected-length")
        }
        let publicKey = try require("--public-key", in: parsed)
        let targetBuild = try require("--target-build", in: parsed)
        let targetVersion = try require("--target-version", in: parsed)
        let appURL = URL(fileURLWithPath: try require("--app", in: parsed))
        let updatesRoot = URL(fileURLWithPath: try require("--updates-root", in: parsed))
        let parentPID = parsed.values["--parent-pid"].flatMap(pid_t.init) ?? 0
        let parentStart = parsed.values["--parent-start"].flatMap(Int64.init) ?? 0
        let relaunch = parsed.values["--relaunch"] != "0"
        let enforceTeam = enforceReleaseTeam(for: parsed)

        // 1. Independently verify Ed25519 signature + exact byte length before touching the filesystem.
        let artifactData: Data
        do {
            artifactData = try Data(contentsOf: artifactURL)
        } catch {
            throw RecoveryError.missingFile(artifactURL.path)
        }
        do {
            try SparkleSignature.verifyArtifact(
                artifactData,
                expectedLength: expectedLength,
                signatureBase64: signature,
                publicKeyBase64: publicKey
            )
        } catch {
            throw RecoveryError.signatureInvalid("\(error)")
        }

        let healthStore = UpdateHealthStore(root: updatesRoot)
        let lockFD = try acquireRecoveryLock(in: updatesRoot, failIfBusy: true)
        defer { releaseRecoveryLock(lockFD) }
        let fm = FileManager.default
        let stagingParent = appURL.deletingLastPathComponent()
        let stagingWork = stagingParent.appendingPathComponent(".SideA-recovery-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: stagingWork, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stagingWork) }

        // 2. Extract verified full archive into sibling staging directory on the same APFS volume.
        let stagedApp = try extractArchive(artifactURL, format: format, into: stagingWork)

        // 3. Validate Developer ID code signature (Team NV46KL65S9) & exact expected CFBundleVersion.
        try validateBundle(stagedApp, expectedBuild: targetBuild, enforceReleaseTeam: enforceTeam)

        // 4. Snapshot current bundle to APFS LKG and persist startup health sentinel BEFORE signaling readiness.
        let currentInfo = readBundleInfo(appURL)
        try healthStore.snapshotLKG(from: appURL)
        let sentinel = UpdateHealthSentinel(
            targetBuild: targetBuild,
            targetVersion: targetVersion,
            lkgBuild: currentInfo.build,
            lkgVersion: currentInfo.version,
            launchCount: 0,
            updatedAt: Date().timeIntervalSince1970
        )
        try healthStore.saveSentinel(sentinel)

        // 5. Signal READY to parent so parent only terminates once extraction, signature, and LKG snapshot succeeded.
        signalReady()

        // 6. Wait cleanly for parent process to exit (verifying pid + start time).
        waitForParentExit(pid: parentPID, expectedStartMicros: parentStart, graceSeconds: 12)

        // 7. Atomically replace app bundle and strip quarantine xattrs.
        do {
            _ = try fm.replaceItemAt(appURL, withItemAt: stagedApp, backupItemName: nil, options: [])
        } catch {
            // Parent already exited after READY: clear sentinel and relaunch the untouched original app so user is never stranded.
            healthStore.clearSentinel()
            if relaunch {
                launchApplication(at: appURL, arguments: [])
            }
            throw RecoveryError.swapFailed(error.localizedDescription)
        }
        stripQuarantineRecursively(at: appURL)

        // 8. Relaunch and monitor post-swap startup health independently of SideAPool.
        guard relaunch else { return }
        let launchArgs = parentPID > 0 ? ["--relaunch-replacing-pid", "\(parentPID):\(parentStart)"] : []
        monitorPostSwapHealth(
            appURL: appURL,
            launchArguments: launchArgs,
            healthStore: healthStore,
            targetBuild: targetBuild,
            enforceReleaseTeam: enforceTeam
        )
    }

    private static func performWatch(parsed: ParsedArgs) throws {
        let appURL = URL(fileURLWithPath: try require("--app", in: parsed))
        let updatesRoot = URL(fileURLWithPath: try require("--updates-root", in: parsed))
        let targetBuild = try require("--target-build", in: parsed)
        let parentPID = parsed.values["--parent-pid"].flatMap(pid_t.init) ?? 0
        let parentStart = parsed.values["--parent-start"].flatMap(Int64.init) ?? 0
        let enforceTeam = enforceReleaseTeam(for: parsed)
        let healthStore = UpdateHealthStore(root: updatesRoot)

        // Wait for the old app to exit (Sparkle handles terminating & relaunching the bundle).
        waitForParentExit(pid: parentPID, expectedStartMicros: parentStart, graceSeconds: 90)
        // If Sparkle never installed or aborted and cleared the sentinel, exit quietly.
        guard let sentinel = healthStore.loadSentinel(), sentinel.targetBuild == targetBuild else { return }

        guard let lockFD = try acquireRecoveryLock(in: updatesRoot, failIfBusy: false) else { return }
        defer { releaseRecoveryLock(lockFD) }
        monitorPostSwapHealth(
            appURL: appURL,
            launchArguments: [],
            healthStore: healthStore,
            targetBuild: targetBuild,
            enforceReleaseTeam: enforceTeam,
            launchFirstAttempt: false
        )
    }

    private static func performRollback(parsed: ParsedArgs) throws {
        let appURL = URL(fileURLWithPath: try require("--app", in: parsed))
        let updatesRoot = URL(fileURLWithPath: try require("--updates-root", in: parsed))
        let badBuild = try require("--bad-build", in: parsed)
        let parentPID = parsed.values["--parent-pid"].flatMap(pid_t.init) ?? 0
        let parentStart = parsed.values["--parent-start"].flatMap(Int64.init) ?? 0
        let relaunch = parsed.values["--relaunch"] != "0"
        let enforceTeam = enforceReleaseTeam(for: parsed)

        let healthStore = UpdateHealthStore(root: updatesRoot)
        guard let lockFD = try acquireRecoveryLock(in: updatesRoot, failIfBusy: false) else {
            // Another recovery/rollback instance already holds the exclusive lock.
            return
        }
        defer { releaseRecoveryLock(lockFD) }
        try executeRollback(
            appURL: appURL,
            healthStore: healthStore,
            badBuild: badBuild,
            parentPID: parentPID,
            parentStart: parentStart,
            relaunch: relaunch,
            enforceReleaseTeam: enforceTeam,
            signalReadiness: true
        )
    }

    private static func executeRollback(
        appURL: URL,
        healthStore: UpdateHealthStore,
        badBuild: String,
        parentPID: pid_t,
        parentStart: Int64,
        relaunch: Bool,
        enforceReleaseTeam: Bool,
        signalReadiness: Bool = false
    ) throws {
        let fm = FileManager.default
        let lkgURL = healthStore.lkgBundleURL
        guard fm.fileExists(atPath: lkgURL.path) else {
            throw RecoveryError.missingFile(lkgURL.path)
        }
        let lkgInfo = readBundleInfo(lkgURL)
        try validateBundle(lkgURL, expectedBuild: lkgInfo.build, enforceReleaseTeam: enforceReleaseTeam)

        let stagingCopy = appURL.deletingLastPathComponent().appendingPathComponent(".SideA-rollback-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? fm.removeItem(at: stagingCopy) }
        let cloned = lkgURL.withUnsafeFileSystemRepresentation { src in
            stagingCopy.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return Int32(-1) }
                return clonefile(src, dst, 0)
            }
        }
        if cloned != 0 {
            try fm.copyItem(at: lkgURL, to: stagingCopy)
        }

        // Only signal READY once LKG is verified and staged beside the target app (proving writability).
        if signalReadiness {
            signalReady()
        }

        waitForParentExit(pid: parentPID, expectedStartMicros: parentStart, graceSeconds: 8)
        do {
            _ = try fm.replaceItemAt(appURL, withItemAt: stagingCopy, backupItemName: nil, options: [])
        } catch {
            throw RecoveryError.swapFailed(error.localizedDescription)
        }
        stripQuarantineRecursively(at: appURL)
        healthStore.addBlacklisted(build: badBuild)
        healthStore.clearSentinel()

        if relaunch {
            launchApplication(at: appURL, arguments: ["--rollback-from", badBuild])
        }
    }

    private static func extractArchive(_ archiveURL: URL, format: ArchiveFormat, into directory: URL) throws -> URL {
        switch format {
        case .tarXZ:
            let listing = try captureProcess("/usr/bin/tar", arguments: ["-tf", archiveURL.path])
            for entry in listing.split(whereSeparator: \.isNewline) {
                let path = String(entry)
                if path.hasPrefix("/") || path.split(separator: "/").contains("..") {
                    throw RecoveryError.unsafeArchive("disallowed tar entry: \(path)")
                }
            }
            try runProcess("/usr/bin/tar", arguments: ["-xf", archiveURL.path, "--no-same-owner", "-C", directory.path])
        case .zip:
            let listing = try captureProcess("/usr/bin/zipinfo", arguments: ["-1", archiveURL.path])
            for entry in listing.split(whereSeparator: \.isNewline) {
                let path = String(entry)
                if path.hasPrefix("/") || path.split(separator: "/").contains("..") {
                    throw RecoveryError.unsafeArchive("disallowed zip entry: \(path)")
                }
            }
            try runProcess("/usr/bin/ditto", arguments: ["-x", "-k", archiveURL.path, directory.path])
        }

        let candidate = directory.appendingPathComponent("Side A.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw RecoveryError.extractFailed("archive did not contain Side A.app")
        }
        // Ensure no symlink inside the extracted bundle escapes the bundle root.
        let bundleRoot = candidate.resolvingSymlinksInPath().path + "/"
        if let enumerator = FileManager.default.enumerator(at: candidate, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            while let item = enumerator.nextObject() as? URL {
                if let values = try? item.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                    let resolved = item.resolvingSymlinksInPath().path
                    if !resolved.hasPrefix(bundleRoot) && resolved != candidate.resolvingSymlinksInPath().path {
                        throw RecoveryError.unsafeArchive("escaping symlink: \(item.path)")
                    }
                }
            }
        }
        return candidate
    }

    private static func validateBundle(_ bundleURL: URL, expectedBuild: String, enforceReleaseTeam: Bool) throws {
        let info = readBundleInfo(bundleURL)
        guard !info.build.isEmpty, info.build == expectedBuild else {
            throw RecoveryError.bundleValidationFailed("CFBundleVersion '\(info.build)' != expected '\(expectedBuild)'")
        }
        guard enforceReleaseTeam else { return }

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw RecoveryError.bundleValidationFailed("SecStaticCodeCreateWithPath failed (\(createStatus))")
        }
        let requirementText =
            "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] "
            + "and certificate leaf[field.1.2.840.113635.100.6.1.13] "
            + "and certificate leaf[subject.OU] = \"\(expectedTeamID)\" "
            + "and identifier \"\(expectedBundleID)\""
        var requirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
        guard reqStatus == errSecSuccess, let requirement else {
            throw RecoveryError.bundleValidationFailed("SecRequirementCreateWithString failed (\(reqStatus))")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let validStatus = SecStaticCodeCheckValidity(staticCode, flags, requirement)
        guard validStatus == errSecSuccess else {
            throw RecoveryError.bundleValidationFailed("Developer ID verification failed (\(validStatus))")
        }
    }

    private static func readBundleInfo(_ bundleURL: URL) -> (build: String, version: String) {
        guard let plist = NSDictionary(contentsOf: bundleURL.appendingPathComponent("Contents/Info.plist")) else {
            return ("", "")
        }
        return (
            plist["CFBundleVersion"] as? String ?? "",
            plist["CFBundleShortVersionString"] as? String ?? ""
        )
    }

    private static func signalReady() {
        let message = Array("READY\n".utf8)
        message.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = Darwin.write(STDOUT_FILENO, base, raw.count)
            }
        }
        close(STDOUT_FILENO)
    }

    private static func waitForParentExit(pid: pid_t, expectedStartMicros: Int64, graceSeconds: Double) {
        guard pid > 1 else { return }
        let start = Date()
        let deadline = start.addingTimeInterval(graceSeconds)
        var sentTerm = false
        while Date() < deadline {
            guard isSameProcessAlive(pid: pid, expectedStartMicros: expectedStartMicros) else { return }
            if !sentTerm && Date().timeIntervalSince(start) >= 3.0 {
                kill(pid, SIGTERM)
                sentTerm = true
            }
            usleep(50_000)
        }
    }

    /// Launches the newly swapped app and watches for up to `maxStartupCrashes` immediate crashes
    /// even when `SideAPool` is not running, rolling back atomically to LKG if the new build fails to stay up.
    private static func monitorPostSwapHealth(
        appURL: URL,
        launchArguments: [String],
        healthStore: UpdateHealthStore,
        targetBuild: String,
        enforceReleaseTeam: Bool,
        launchFirstAttempt: Bool = true
    ) {
        let executablePath = appURL.appendingPathComponent("Contents/MacOS/SideA").resolvingSymlinksInPath().path
        for attempt in 1...UpdatePolicy.maxStartupCrashes {
            let beforeCount = healthStore.loadSentinel()?.launchCount ?? 0
            if attempt > 1 || launchFirstAttempt {
                launchApplication(at: appURL, arguments: attempt == 1 ? launchArguments : [])
            }

            // Wait for process startup (longer when waiting for Sparkle's stage-2 relaunch), then monitor for 15s.
            var sawRunning = false
            let appearWindow: TimeInterval = (attempt == 1 && !launchFirstAttempt) ? 20 : 3
            let appearDeadline = Date().addingTimeInterval(appearWindow)
            while Date() < appearDeadline {
                if isExecutableRunning(path: executablePath) { sawRunning = true; break }
                guard let current = healthStore.loadSentinel(), current.targetBuild == targetBuild else { return }
                if current.cleanExit == true { return }
                usleep(100_000)
            }

            let monitorDeadline = Date().addingTimeInterval(15)
            while Date() < monitorDeadline {
                guard let sentinel = healthStore.loadSentinel() else {
                    // Sentinel cleared: new build passed its startup health heartbeat.
                    return
                }
                if sentinel.targetBuild != targetBuild || sentinel.cleanExit == true { return }
                if sentinel.launchCount >= UpdatePolicy.maxStartupCrashes && !isExecutableRunning(path: executablePath) {
                    break
                }
                if sawRunning && !isExecutableRunning(path: executablePath) {
                    // Process exited before confirming health.
                    break
                }
                if !sawRunning && !isExecutableRunning(path: executablePath) {
                    // Crashed immediately on exec (e.g., dyld failure before reaching SideAApp.init).
                    break
                }
                usleep(250_000)
            }

            guard var sentinel = healthStore.loadSentinel(), sentinel.targetBuild == targetBuild else { return }
            if sentinel.cleanExit == true { return }
            // If process is still alive after the 15s monitor window, let its own watchdog finish.
            if isExecutableRunning(path: executablePath) { return }

            // If the binary died before recording startup (e.g., dyld crash), record the crash here.
            if sentinel.launchCount <= beforeCount {
                sentinel.launchCount = max(sentinel.launchCount + 1, attempt)
                // swiftlint:disable:next swallowed_try -- best-effort crash count update before rollback decision
                try? healthStore.saveSentinel(sentinel)
            }
            if sentinel.launchCount >= UpdatePolicy.maxStartupCrashes {
                // swiftlint:disable:next swallowed_try -- best-effort automated rollback on startup crash loop
                try? executeRollback(
                    appURL: appURL,
                    healthStore: healthStore,
                    badBuild: targetBuild,
                    parentPID: 0,
                    parentStart: 0,
                    relaunch: true,
                    enforceReleaseTeam: enforceReleaseTeam
                )
                return
            }
        }
    }

    private static func isExecutableRunning(path: String) -> Bool {
        let canonicalTarget = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard byteCount > 0 else { return false }
        let count = Int(byteCount) / MemoryLayout<pid_t>.stride
        var pids = [pid_t](repeating: 0, count: count)
        let actualBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, byteCount)
        let actualCount = max(Int(actualBytes) / MemoryLayout<pid_t>.stride, 0)
        var pathBuffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(actualCount) where pid > 0 {
            let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard length > 0 else { continue }
            let runningPath = String(decoding: pathBuffer.prefix(Int(length)), as: UTF8.self)
            if runningPath == canonicalTarget || runningPath == path {
                return true
            }
        }
        return false
    }

    private static func isSameProcessAlive(pid: pid_t, expectedStartMicros: Int64) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        let time = info.kp_proc.p_un.__p_starttime
        let actual = Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
        return expectedStartMicros == 0 || actual == expectedStartMicros
    }

    private static func stripQuarantineRecursively(at root: URL) {
        let key = "com.apple.quarantine"
        removexattr(root.path, key, XATTR_NOFOLLOW)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        while let item = enumerator.nextObject() as? URL {
            removexattr(item.path, key, XATTR_NOFOLLOW)
        }
    }

    private static func launchApplication(at appURL: URL, arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", appURL.path] + (arguments.isEmpty ? [] : ["--args"] + arguments)
        // swiftlint:disable:next swallowed_try -- best-effort relaunch via LaunchServices
        try? process.run()
        process.waitUntilExit()
    }

    private static func runProcess(_ path: String, arguments: [String]) throws {
        _ = try captureProcess(path, arguments: arguments)
    }

    private static func captureProcess(_ path: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        // Drain stdout and stderr concurrently to avoid pipe-buffer deadlocks on large outputs.
        let group = DispatchGroup()
        let errBox = DataBox()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        let errData = errBox.get()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RecoveryError.extractFailed("\(path) exited \(process.terminationStatus): \(errText)")
        }
        return String(decoding: outData, as: UTF8.self)
    }

    private static func acquireRecoveryLock(in updatesRoot: URL, failIfBusy: Bool) throws -> Int32? {
        try FileManager.default.createDirectory(at: updatesRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = updatesRoot.appendingPathComponent("recovery.lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        if fd < 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                if failIfBusy {
                    throw RecoveryError.swapFailed("another SideARecovery instance is already active")
                }
                return nil
            }
            throw RecoveryError.swapFailed("couldn't open recovery.lock (errno \(errno))")
        }
        return fd
    }

    private static func releaseRecoveryLock(_ fd: Int32?) {
        guard let fd, fd >= 0 else { return }
        Darwin.close(fd)
    }

    private static func logError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.withLock { data = value } }
    func get() -> Data { lock.withLock { data } }
}

exit(RecoveryCLI.run(arguments: CommandLine.arguments))
