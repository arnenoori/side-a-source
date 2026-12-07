import Foundation
import SideAProtocol

#if canImport(Network)
import Darwin

/// The app serves the pool while it runs; the helper serves it on the same port and key while it doesn't, so a session
/// started through the pool keeps working after Side A quits or crashes.
public struct PoolFiles: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }

    /// "url key pid", read by the shell hook.
    public var pool: URL { root.appendingPathComponent("runtime/pool") }
    /// Kept across launches: running sessions hold it.
    public var key: URL { root.appendingPathComponent("runtime/pool-key") }
    public var app: URL { root.appendingPathComponent("runtime/pool-app") }
    /// Gone when pool mode is off.
    public var plan: URL { root.appendingPathComponent("runtime/pool-plan.json") }

    /// "pid started", started being the process's start time, so a pid the system gave to another process since doesn't
    /// count; then, on its own line, the bundle that wrote it, so a helper reopens only its own copy of Side A.
    public static func claim(pid: Int32 = ProcessInfo.processInfo.processIdentifier, bundle: String = Bundle.main.bundleURL.path) -> String {
        "\(pid) \(started(pid).map { String($0) } ?? "0")\n\(bundle)\n"
    }

    public var appRunning: Bool {
        guard let text = try? String(contentsOf: app, encoding: .utf8) else { return false }
        let parts = (text.split(separator: "\n").first ?? "").split(whereSeparator: \.isWhitespace)
        guard let pid = parts.first.flatMap({ Int32($0) }), pid > 0, let started = Self.started(pid) else { return false }
        return parts.count < 2 || parts[1] == "0" || parts[1] == Substring(String(started))
    }

    /// The claim of an app that no longer runs, as written. A quit removes its claim, so this one's app crashed, was
    /// killed, or went down with the Mac.
    public var orphaned: (text: String, started: Int64, bundle: String?)? {
        guard !appRunning, let text = try? String(contentsOf: app, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n")
        let parts = (lines.first ?? "").split(whereSeparator: \.isWhitespace)
        guard parts.first.flatMap({ Int32($0) }) != nil else { return nil }
        return (text, parts.count > 1 ? Int64(parts[1]) ?? 0 : 0, lines.count > 1 ? String(lines[1]) : nil)
    }

    /// When this Mac started, in microseconds since 1970.
    public static var booted: Int64 {
        var time = timeval()
        var size = MemoryLayout<timeval>.stride
        var name: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&name, 2, &time, &size, nil, 0) == 0 else { return 0 }
        return Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
    }

    /// Microseconds since 1970, or nil when no such process runs.
    static func started(_ pid: Int32) -> Int64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let time = info.kp_proc.p_un.__p_starttime
        return Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
    }
}
#endif

public struct PoolPlan: Codable, Equatable, Sendable {
    public struct Member: Codable, Equatable, Sendable {
        public let id: String
        public let provider: AgentProvider
        public let name: String
        public let priority: AccountPriority?
        /// A window past its reset no longer counts, so a full account comes back on its own.
        public let usage: AccountUsage?
        public init(id: String, provider: AgentProvider, name: String, priority: AccountPriority?, usage: AccountUsage?) {
            self.id = id; self.provider = provider; self.name = name; self.priority = priority; self.usage = usage
        }
    }

    public let python: String
    public let bridge: String
    public let members: [Member]
    /// Autopilot's "full", in percent.
    public let full: Double

    public init(python: String, bridge: String, members: [Member], full: Double) {
        self.python = python; self.bridge = bridge; self.members = members; self.full = full
    }
}

public enum PoolBridge {
    public struct Failure: LocalizedError, BridgeError, Sendable {
        public let message: String
        public var kind: BridgeErrorKind = .other
        public var replacedBy: String?
        public var errorDescription: String? { message }
        public init(message: String, kind: BridgeErrorKind = .other) { self.message = message; self.kind = kind }
        public init(stderr: String) { (kind, message, replacedBy) = BridgeErrorKind.details(stderr) }
    }

    public static func run(python: String, bridge: String, root: URL, _ args: [String], timeout: TimeInterval = 60) async throws -> Data {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [bridge, "--root", root.path] + args
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            // The bridge leads its own process group; stopping the group also stops a hung child.
            let watchdog = DispatchWorkItem { if process.isRunning { kill(-process.processIdentifier, SIGTERM); process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            defer { watchdog.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw Failure(stderr: message.flatMap { $0.isEmpty ? nil : $0 } ?? "The bridge stopped (\(process.terminationStatus)).")
            }
            return data
        }.value
    }
}

#if canImport(Network)
@MainActor public final class PoolFallback: PoolDecisions {
    public private(set) var plan: PoolPlan
    private let root: URL
    private let bridge: ([String]) async throws -> Data
    private let log: (String) -> Void
    private let clock: () -> Double
    private var router = PoolRouter()
    private var blocked: [String: Double] = [:]
    private let tokens = PoolTokenCache()

    public init(plan: PoolPlan, root: URL, log: @escaping (String) -> Void,
                bridge: (([String]) async throws -> Data)? = nil, clock: @escaping () -> Double = { Date().timeIntervalSince1970 }) {
        self.plan = plan
        self.root = root
        self.log = log
        self.clock = clock
        self.bridge = bridge ?? { args in try await PoolBridge.run(python: plan.python, bridge: plan.bridge, root: root, args) }
    }

    public func update(_ plan: PoolPlan) {
        self.plan = plan
    }

    private func members(_ provider: AgentProvider) -> [PoolPlan.Member] {
        // Stable: equal priorities keep the app's order.
        plan.members.enumerated().filter { $0.element.provider == provider }
            .sorted { (($0.element.priority ?? .normal).rank, $0.offset) < (($1.element.priority ?? .normal).rank, $1.offset) }
            .map(\.element)
    }

    public func poolAccount(_ provider: AgentProvider, session: String?, excluding: Set<String>) -> String? {
        let now = clock()
        let full = plan.full
        let open = members(provider).filter { !excluding.contains($0.id) && (blocked[$0.id] ?? 0) <= now }
        let usable = { (id: String) in
            open.first { $0.id == id }.map { member in member.usage.map { Planner.hasHeadroom($0, full: full, now: now) } ?? true } ?? false
        }
        let chosen = router.route(session: session, now: now, usable: usable) {
            open.first { usable($0.id) }?.id
                // Unread usage may be stale; Codex serves a full account from its credits.
                ?? (provider == .codex ? open.first?.id : nil)
        }
        if chosen != nil, let session {
            do { try HelperRefusals(root: root).served(session) } catch { log("couldn't update the stopped sessions: \(error.localizedDescription)") }
        }
        return chosen
    }

    public func poolToken(_ account: String, refused: PoolCredential?) async throws -> PoolCredential {
        let codex = plan.members.first { $0.id == account }?.provider == .codex
        return try await tokens.token(account, refused: refused, codex: codex, now: clock(), bridge: bridge)
    }

    public func poolTokenFailed(_ account: String, _ error: any Error) {
        let message = error.localizedDescription
        tokens.forget(account)
        // Offline, every account fails alike, and blocking them would outlast the network's return.
        if !PoolProxy.networkAway(error) { blocked[account] = clock() + (BridgeErrorKind(error) == .signIn ? 600 : 120) }
        log("\(name(account))'s login couldn't be read: \(message)")
    }

    public func poolAnswered(_ account: String, status: Int, headers: HTTPHeaders) {
        let now = clock()
        let codex = plan.members.first { $0.id == account }?.provider == .codex
        switch status {
        case 429:
            blocked[account] = codex ? Pool.codexRetryAt(headers, now: now) : Pool.retryAt(headers, now: now)
            log("\(name(account)) is at its limit; new requests go to another account.")
        case 401, 403:
            if status == 401 { tokens.forget(account) }
            blocked[account] = now + 600
            log("\(name(account)) refused a request (\(status)); trying it again in 10 minutes.")
        default:
            blocked[account] = nil
        }
    }

    public func poolRefused(_ provider: AgentProvider?, session: String?, status: Int, message: String) {
        log("answered \(status): \(message)")
        // The app asks it to carry on once it runs again and an account has room.
        guard let provider, let session else { return }
        do { try HelperRefusals(root: root).refuse(session, provider, at: clock()) } catch { log("couldn't note the stopped session: \(error.localizedDescription)") }
    }

    public func poolHealthReport() -> [String: Int] {
        let now = clock()
        let full = plan.full
        var health: [String: Int] = [:]
        for provider in AgentProvider.allCases {
            health[provider.rawValue] = members(provider).filter { member in
                (blocked[member.id] ?? 0) <= now && (provider == .codex || member.usage.map { Planner.hasHeadroom($0, full: full, now: now) } ?? true)
            }.count
        }
        return health
    }

    private func name(_ account: String) -> String { plan.members.first { $0.id == account }?.name ?? account }
}

/// Side A's pool while the app isn't running (SideAPool, a launchd agent the app registers with pool mode on).
@MainActor public final class PoolHelper {
    private let files: PoolFiles
    private var cachedPlan: (stamp: PlanStamp, state: PlanState)?
    private let version: String
    private let installed: () -> String?
    /// Replies the proxy is still streaming finish within this of a handback, before an updated helper restarts.
    private let drain: TimeInterval
    private var stoppedAt: Date?
    private let logFile: URL
    private var proxy: PoolProxy?
    private var decisions: PoolFallback?
    /// The proxy holds its decisions weakly; replies still streaming after a handback need theirs.
    private var handedBack: [(decisions: PoolFallback, at: Date)] = []
    private var lastFailure: String?
    private let port: UInt16
    private let bridge: (([String]) async throws -> Data)?
    private let reopen: (() -> Void)?
    /// The Side A this helper belongs to. Another copy's claim (Side A Dev beside the installed one) is its helper's to act on.
    private let bundle: String?
    /// When Side A was last reopened: at most `revivals` times an hour, so an app that can't stay up is left alone.
    private var reopened: [Date] = []
    public static let revivals = 3

    /// `version`: what this process runs; `installed`: what's on disk now, read afresh each time.
    public init(root: URL, version: String, installed: @escaping () -> String?, logs: URL, port: UInt16 = PoolProxy.preferredPort,
                drain: TimeInterval = 600, bridge: (([String]) async throws -> Data)? = nil, bundle: String? = nil,
                reopen: (() -> Void)? = nil) {
        files = PoolFiles(root: root)
        self.version = version
        self.installed = installed
        self.drain = drain
        self.port = port
        self.bridge = bridge
        self.reopen = reopen
        self.bundle = bundle
        logFile = logs.appendingPathComponent("pool-helper.log")
    }

    public var serving: Bool { proxy != nil }

    /// Returns the process's exit status once it should leave.
    public func run() async -> Int32 {
        log("started, version \(version)")
        while true {
            if let status = await tick() { return status }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// One look at the files; an exit status once an updated helper should take over. It never leaves on its own
    /// otherwise: pool mode off unregisters it, and leaving with a status launchd doesn't restart would leave nobody to
    /// serve if pool mode came back on.
    public func tick() async -> Int32? {
        let updated = installed().map { $0 != version } ?? false
        switch readPlan() {
        case .ready(let plan):
            if files.appRunning { stop("Side A is serving the pool") } else {
                revive()
                if let decisions { decisions.update(plan) } else { await start(plan) }
            }
        case .invalid:
            // A plan from a newer app: the updated helper reads it.
            stop("the plan can't be read")
            failed("Side A's plan can't be read by this version")
        case .unavailable:
            stop("pool mode is off")
            // Still here for Remote: a phone can't reach a Mac whose Side A crashed.
            revive()
        }
        guard updated, proxy == nil else { return nil }
        if let stoppedAt, Date().timeIntervalSince(stoppedAt) < drain { return nil }
        log("Side A was updated; restarting")
        return 75
    }

    private enum PlanState {
        case unavailable, invalid, ready(PoolPlan)
    }

    private struct PlanStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private func readPlan() -> PlanState {
        let path = files.plan
        var info = stat()
        guard path.withUnsafeFileSystemRepresentation({ stat($0, &info) }) == 0 else {
            cachedPlan = nil
            return .unavailable
        }
        let stamp = PlanStamp(info)
        if let cachedPlan, cachedPlan.stamp == stamp { return cachedPlan.state }
        guard let data = try? Data(contentsOf: path) else {
            cachedPlan = nil
            return .unavailable
        }
        let state = (try? JSONDecoder().decode(PoolPlan.self, from: data)).map(PlanState.ready) ?? .invalid
        cachedPlan = (stamp, state)
        return state
    }

    /// Side A ended without quitting: its claim is still here and its process is not. A phone can't reach this Mac
    /// until the app runs again, so it is reopened, unless the claim is from before this Mac last started.
    private func revive(now: Date = Date()) {
        guard let reopen, let claim = files.orphaned else { return }
        if let bundle, let theirs = claim.bundle, theirs != bundle { return }
        // Only the claim that was read: a Side A opened by hand this instant has written its own.
        guard (try? String(contentsOf: files.app, encoding: .utf8)) == claim.text else { return }
        try? FileManager.default.removeItem(at: files.app)
        guard claim.started == 0 || claim.started > PoolFiles.booted else { return }
        reopened = reopened.filter { now.timeIntervalSince($0) < 3600 }
        guard reopened.count < Self.revivals else {
            return log("Side A stopped unexpectedly again; it was reopened \(Self.revivals) times this hour, so it is left closed")
        }
        reopened.append(now)
        log("Side A stopped unexpectedly; reopening it")
        reopen()
    }

    private func start(_ plan: PoolPlan) async {
        guard let key = (try? String(contentsOf: files.key, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), key.count == 64 else {
            failed("no pool key yet")
            return
        }
        let decisions = PoolFallback(plan: plan, root: files.root, log: { [weak self] in self?.log($0) }, bridge: bridge)
        let proxy = PoolProxy(key: key, decisions: decisions)
        do {
            let port = try await proxy.start(port: self.port, exactly: true)
            guard !files.appRunning else { proxy.stop(); return }
            try PrivateFile.write(text: "http://127.0.0.1:\(port) \(key) \(ProcessInfo.processInfo.processIdentifier)\n", to: files.pool)
            self.proxy = proxy
            self.decisions = decisions
            lastFailure = nil
            log("serving the pool at 127.0.0.1:\(port) with \(plan.members.count) accounts")
        } catch {
            proxy.stop()
            failed("couldn't open port \(self.port): \(error.localizedDescription)")
        }
    }

    private func stop(_ reason: String) {
        guard let proxy else { return }
        proxy.stop()
        self.proxy = nil
        let now = Date()
        handedBack = handedBack.filter { now.timeIntervalSince($0.at) < 7200 } + (decisions.map { [($0, now)] } ?? [])
        decisions = nil
        stoppedAt = now
        log("stopped: \(reason)")
    }

    private func failed(_ message: String) {
        guard message != lastFailure else { return }
        lastFailure = message
        log(message)
    }

    private func log(_ message: String) {
        let line = "\(Date().formatted(.iso8601)) \(message)\n"
        try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logFile.path) {
            FileManager.default.createFile(atPath: logFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: logFile) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}
#endif
