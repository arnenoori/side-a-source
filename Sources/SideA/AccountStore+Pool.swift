import AppKit
import Foundation
import ServiceManagement
import SideACore

enum PoolShareState: Equatable {
    case off, connecting
    case shared(command: String)
    case problem(String)
}

extension AccountStore: PoolDecisions {
    var poolFiles: PoolFiles { PoolFiles(root: root) }
    var poolFile: URL { poolFiles.pool }
    private var poolKeyFile: URL { poolFiles.key }
    private var poolHelper: SMAppService { Self.poolHelper() }
    /// A local build registers its own, so it never stops or replaces the installed app's.
    nonisolated static func poolHelper() -> SMAppService {
        SMAppService.agent(plistName: Bundle.main.bundleIdentifier == "com.arnenoori.sidea.dev" ? "com.sidea.pool.dev.plist" : "com.sidea.pool.plist")
    }
    private var poolShareKeyFile: URL { root.appendingPathComponent("runtime/pool-share-key") }

    func setPoolShare(_ enabled: Bool) async {
        config.poolShare = enabled
        persist()
        await syncPoolShare()
    }

    /// The old key stops working at once: Macs that joined need the new command.
    func newPoolShareKey() async {
        try? FileManager.default.removeItem(at: poolShareKeyFile)
        await syncPoolShare()
    }

    /// One pass at a time, so two listeners can't race to be `shared`; a change during a pass runs another after it.
    /// Turning off takes effect before anything else.
    func syncPoolShare() async {
        poolShareGeneration += 1
        if config.poolShare != true { pool?.unshare(); poolShareState = .off }
        guard !poolShareRunning else { return }
        poolShareRunning = true
        defer { poolShareRunning = false }
        var generation: Int
        repeat {
            generation = poolShareGeneration
            await applyPoolShare(generation)
        } while generation != poolShareGeneration
    }

    private func applyPoolShare(_ generation: Int) async {
        guard let pool, config.poolShare == true else {
            pool?.unshare()
            poolShareState = .off
            return
        }
        poolShareState = .connecting
        let status = await tailscaleStatus()
        guard generation == poolShareGeneration, self.pool === pool else { return }
        guard let address = status.addresses.first(where: { !$0.contains(":") }), let login = status.login, !login.isEmpty else {
            pool.unshare()
            poolShareState = .problem("Turn on Tailscale on this Mac to share its pool.")
            return
        }
        guard !Pool.sharedIdentity(login) else {
            pool.unshare()
            poolShareState = .problem("This Mac is a tagged Tailscale device, so Side A can't tell your devices from others. Sign it in as yourself to share its pool.")
            return
        }
        do {
            let key = try privateKey(poolShareKeyFile)
            let peers = PoolPeers(login: login)
            let port = try await pool.share(on: address, port: poolPreferredPort, gate: PoolGate(key: key, admit: { await peers.admits($0) }))
            // The listener opened while the setting moved on: nothing listens unless a later pass opens it again.
            guard generation == poolShareGeneration, self.pool === pool else { pool.unshare(); return }
            poolShareState = .shared(command: Pool.joinCommand(address: address, port: port, key: key))
            autopilotLog.write("Pool shared with \(login)'s devices at \(address):\(port).")
        } catch {
            guard generation == poolShareGeneration else { return }
            poolShareState = .problem("Couldn't share the pool: \(error.localizedDescription)")
        }
    }

    func setPool(_ enabled: Bool) async {
        config.asksToCarryOn = false
        config.pool = enabled
        persist()
        if enabled && !shellSwitching { await setShellSwitching(true) }
        await syncPool()
    }

    func syncPool() async {
        guard !isDemo || checksLogins else { return }
        guard config.pool == true else {
            pool?.stop()
            resolve(.pool)
            // A start under way sees pool mode off when it finishes, and stops.
            if case .starting = poolRun {} else { poolRun = .off }
            poolShareGeneration += 1
            poolShareState = .off
            // The plan first: a helper that finds none serves nothing.
            for file in [poolFiles.plan, poolFile] { try? FileManager.default.removeItem(at: file) }
            lastPoolPlan = nil
            if RemoteController.enabled, !isDemo {
                // A phone reaches this Mac only while Side A runs, so the helper stays to reopen it after a crash.
                claimApp()
                registerPoolHelper()
            } else {
                try? FileManager.default.removeItem(at: poolFiles.app)
                if poolHelper.status != .notRegistered {
                    do { try await poolHelper.unregister() } catch {
                        autopilotLog.note("pool helper", "Pool: the helper couldn't be removed: \(error.localizedDescription)")
                    }
                    // Turned back on while it went: that start found it still registered and left it.
                    if config.pool == true || RemoteController.enabled { registerPoolHelper() }
                }
            }
            await syncCodexPoolHomes()
            return
        }
        switch poolRun {
        case .starting, .running: return
        case .off, .failed: poolRun = .starting
        }
        do {
            let proxy = PoolProxy(key: try poolKey(), decisions: self)
            // A Quit while the port is being taken must still take the claim away, or the helper reopens Side A.
            watchQuit()
            // Claimed before the port: the helper lets it go within a second of seeing this process named here.
            try PrivateFile.write(text: PoolFiles.claim(), to: poolFiles.app)
            let port: UInt16
            do { port = try await takePoolPort(proxy) } catch {
                // Nobody serves under this claim, so the helper mustn't stand down for it.
                try? FileManager.default.removeItem(at: poolFiles.app)
                throw error
            }
            // Turned off while it started; turning it off already dealt with the claim.
            guard config.pool == true else { proxy.stop(); poolRun = .off; return }
            // Turning pool mode off and on while the port opened removed the claim.
            // The file first: a pool with no file to find would serve nobody and block every retry.
            do {
                try PrivateFile.write(text: PoolFiles.claim(), to: poolFiles.app)
                try PrivateFile.write(text: "http://127.0.0.1:\(port) \(proxy.key) \(ProcessInfo.processInfo.processIdentifier)\n", to: poolFile)
            } catch {
                proxy.stop()
                try? FileManager.default.removeItem(at: poolFiles.app)
                throw error
            }
            poolRun = .running(proxy, port: port)
            poolFailures = 0
            poolRetryAt = nil
            resolve(.pool)
            autopilotLog.write("Pool mode on, at 127.0.0.1:\(port).")
            writePoolPlan()
            registerPoolHelper()
            await syncPoolShare()
            await syncCodexPoolHomes()
        } catch {
            poolRun = config.pool == true ? .failed(error.localizedDescription) : .off
            poolFailures += 1
            poolRetryAt = Date().addingTimeInterval(min(60 * Double(1 << min(poolFailures - 1, 4)), 900))
            report("Pool mode couldn't start: \(error.localizedDescription)", for: .pool)
        }
    }

    /// A start that failed is tried again from the tick, a minute later and then each time twice as long, up to 15 minutes,
    /// for as long as pool mode is on.
    func retryPoolIfDue(now: Date = Date()) {
        guard config.pool == true, case .failed = poolRun, let at = poolRetryAt, now >= at else { return }
        poolRetryAt = nil
        Task { await syncPool() }
    }

    /// The fixed port, waiting up to 10 s for the helper to let it go; any free port if something else holds it.
    private func takePoolPort(_ proxy: PoolProxy) async throws -> UInt16 {
        for _ in 0..<50 {
            if let port = try? await proxy.start(port: poolPreferredPort, exactly: true) { return port }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return try await proxy.start(port: poolPreferredPort)
    }

    func writePoolPlan() {
        guard pool != nil, !isDemo, let python, let bridgeURL else { return }
        let members = AgentProvider.allCases.flatMap(poolMembers).filter { health[$0.id]?.takesWork != false }.map { account in
            PoolPlan.Member(id: account.id, provider: account.provider, name: account.name, priority: account.priority, usage: usage[account.id])
        }
        let plan = PoolPlan(python: python, bridge: bridgeURL.path, members: members, full: config.moveAt)
        guard plan != lastPoolPlan || !FileManager.default.fileExists(atPath: poolFiles.plan.path),
              let data = try? JSONEncoder().encode(plan) else { return }
        do {
            try PrivateFile.write(text: String(decoding: data, as: UTF8.self), to: poolFiles.plan)
            lastPoolPlan = plan
        } catch {
            autopilotLog.note("pool plan", "Pool: the plan for while Side A is closed couldn't be saved: \(error.localizedDescription)")
        }
    }

    /// Names this process as the running Side A, for the helper: it serves the pool while the claim's process is
    /// gone, and reopens Side A when the claim outlives it.
    func claimEarly() { claimApp() }

    private func claimApp() {
        watchQuit()
        do { try PrivateFile.write(text: PoolFiles.claim(), to: poolFiles.app) } catch {
            autopilotLog.note("pool helper", "Side A couldn't note that it is running, so it won't be reopened after a crash: \(error.localizedDescription)")
        }
    }

    /// A quit removes the claim: the helper takes the pool over and leaves Side A closed. Without a helper, no pool
    /// file is left for shells to find, so commands use logins again at once.
    private func watchQuit() {
        guard poolQuitObserver.isEmpty else { return }
        let files = poolFiles
        poolQuitObserver.observe(NSApplication.willTerminateNotification, queue: .main) { _ in
            try? FileManager.default.removeItem(at: files.app)
            if Self.poolHelper().status != .enabled { try? FileManager.default.removeItem(at: files.pool) }
        }
    }

    func checkPoolHelper() {
        let blocked = poolHelper.status == .requiresApproval
        if poolHelperBlocked != blocked { poolHelperBlocked = blocked }
    }

    private func registerPoolHelper() {
        guard !isDemo else { return }
        defer { checkPoolHelper() }
        guard poolHelper.status != .enabled else { return }
        do {
            try poolHelper.register()
        } catch {
            // A build run outside its app bundle has no agent to register; the pool still works while the app runs.
            autopilotLog.note("pool helper", "Pool: the helper that serves while Side A is closed couldn't start: \(error.localizedDescription)")
        }
    }

    /// Kept across launches: sessions already running hold this key, and an update relaunches the app under them.
    private func poolKey() throws -> String { try privateKey(poolKeyFile) }

    private func privateKey(_ file: URL) throws -> String {
        if let saved = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), saved.count == 64 {
            return saved
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw CocoaError(.featureUnsupported) }
        let key = bytes.map { String(format: "%02x", $0) }.joined()
        try PrivateFile.write(text: key + "\n", to: file)
        return key
    }

    func poolMembers(_ provider: AgentProvider) -> [Account] {
        config.accounts.filter { $0.provider == provider && $0.ready && $0.allowAuto }
    }

    func poolAccount(_ provider: AgentProvider, session: String?, excluding: Set<String>) -> String? {
        let now = Date().timeIntervalSince1970
        let full = config.moveAt
        let planned = provider == .claude ? planning(usage) : usage
        let members = poolMembers(provider).filter { account in
            !excluding.contains(account.id) && (poolBlocked[account.id] ?? 0) <= now && health[account.id]?.takesWork != false
        }.sorted { ($0.priority ?? .normal).rank < ($1.priority ?? .normal).rank }
        let usable = { (id: String) in
            members.contains { $0.id == id } && planned[id].map { Planner.hasHeadroom($0, full: full, now: now) } ?? true
        }
        let chosen = poolRouter.route(session: session, now: now, usable: usable) {
            Planner.best(members, usage: planned, health: health, active: activeIDs[provider], full: full, now: now, moves: false)
                // Unread or stale accounts are still worth a try before refusing the request.
                ?? members.first { usable($0.id) }?.id
                // Codex serves a full account from its credits and says 429 if it has none, so that call is OpenAI's.
                ?? (provider == .codex ? members.first?.id : nil)
        }
        poolConversations = poolRouter.conversations
        if chosen != nil, let session { stopped { $0.served(session) } }
        return chosen ?? poolProbe(provider, excluding: excluding, now: now)
    }

    private func poolProbe(_ provider: AgentProvider, excluding: Set<String>, now: Double) -> String? {
        guard provider == .claude else { return nil }
        let planned = planning(usage)
        var freeAt: [String: Double] = [:]
        for account in poolMembers(provider) where !excluding.contains(account.id) && health[account.id]?.takesWork != false {
            let read = Planner.nextAvailable([account], usage: planned, full: config.moveAt, now: now)?.1 ?? 0
            freeAt[account.id] = max(poolBlocked[account.id] ?? 0, read)
        }
        guard let id = poolBlocked.probe(freeAt, now: now) else { return nil }
        let name = config.accounts.first { $0.id == id }?.name ?? id
        autopilotLog.note("pool probe \(id)", "Pool: every account is resting; trying \(name) in case its limit was reset.")
        return id
    }

    /// Room alone never ends a rest: the usage endpoint lags a 429 and leaves out model caps.
    func poolTookReading(_ id: String, _ value: AccountUsage, at: Double) {
        let now = Date().timeIntervalSince1970
        let early = Planner.resetEarly(before: usage[id], after: value, now: now)
        guard !early.isEmpty else { return }
        let name = config.accounts.first { $0.id == id }?.name ?? id
        let limits = early.map { $0 == "seven_day" ? "weekly" : "5-hour" }.joined(separator: " and ")
        autopilotLog.note("reset \(id)", "\(name)'s \(limits) limit was reset early; it takes work again.")
        if poolBlocked.end(id, readAt: at, now: now) {
            autopilotLog.note("pool \(id)", "Pool: \(name) has room again; it takes requests.")
        }
    }

    func poolHasRoom(_ provider: AgentProvider, now: Double) -> Bool {
        let planned = provider == .claude ? planning(usage) : usage
        return poolMembers(provider).contains { account in
            (poolBlocked[account.id] ?? 0) <= now && health[account.id]?.takesWork != false
                && (provider == .codex || planned[account.id].map { Planner.hasHeadroom($0, full: config.moveAt, now: now) } ?? true)
        }
    }

    func poolToken(_ account: String, refused: PoolCredential?) async throws -> PoolCredential {
        let codex = config.accounts.first { $0.id == account }?.provider == .codex
        // swiftlint:disable:next unowned_variable_capture -- the store lives as long as the app, and the pool token runs only while it does.
        return try await poolTokens.token(account, refused: refused, codex: codex, now: Date().timeIntervalSince1970) { [unowned self] in
            try await self.bridgeOutput($0)
        }
    }

    func poolTokenFailed(_ account: String, _ error: any Error) {
        let message = error.localizedDescription
        let name = config.accounts.first { $0.id == account }?.name ?? account
        poolTokens.forget(account)
        if BridgeErrorKind(error) == .signIn {
            poolBlocked[account] = Date().timeIntervalSince1970 + 600
            if health[account]?.takesWork != false { health[account] = .signIn() }
            warnSignIn(account, message, replaced: BridgeErrorKind.replacement(in: error) != nil)
        } else if Online.shared.value, !PoolProxy.networkAway(error) {
            // Busy or unreachable for a moment (Claude Code renewing it, the Keychain slow): not a dead login. Offline,
            // every account fails alike, and a block would outlast the network's return.
            poolBlocked[account] = Date().timeIntervalSince1970 + 120
        }
        autopilotLog.note("pool \(account)", "Pool: \(name)'s login couldn't be read: \(message)")
    }

    func poolAnswered(_ account: String, status: Int, headers: HTTPHeaders) {
        let now = Date().timeIntervalSince1970
        let found = config.accounts.first { $0.id == account }
        let name = found?.name ?? account
        let codex = found?.provider == .codex
        // The pool knows which account answered, so a moved weekly reset here is a reset, not another login's reply.
        takeLive(codex ? Pool.codexLimits(headers) : Pool.limits(headers), for: account, at: now, exact: true)
        switch status {
        case 429:
            poolBlocked.rest(account, until: codex ? Pool.codexRetryAt(headers, now: now) : Pool.retryAt(headers, now: now), at: now, limit: true)
            autopilotLog.note("pool \(account)", "Pool: \(name) is at its limit; new requests go to another account.")
        case 403:
            poolBlocked[account] = now + 600
            autopilotLog.note("pool \(account)", "Pool: \(name) refused a request (403); trying it again in 10 minutes.")
        case 401:
            poolTokens.forget(account)
            poolBlocked[account] = now + 600
            if health[account]?.takesWork != false { health[account] = .signIn() }
            warnSignIn(account, "Sign in")
            autopilotLog.note("pool \(account)", "Pool: \(name)'s login was refused (\(status)).")
        default:
            poolBlocked[account] = nil
            if status < 400 {
                var activity = poolHealth[found?.provider ?? .claude] ?? PoolActivity()
                activity.served += 1
                activity.servedAt = now
                activity.servedBy = name
                poolHealth[found?.provider ?? .claude] = activity
            }
        }
    }

    func poolRefused(_ provider: AgentProvider?, session: String?, status: Int, message: String) {
        if let provider, let session { stopped { $0.refuse(session, provider, at: Date().timeIntervalSince1970) } }
        var activity = poolHealth[provider ?? .claude] ?? PoolActivity()
        activity.failedAt = Date().timeIntervalSince1970
        activity.failure = message
        poolHealth[provider ?? .claude] = activity
        autopilotLog.note("pool refused \(provider?.rawValue ?? "other")", "Pool: answered \(status): \(message)")
    }

    func poolHealthReport() -> [String: Int] {
        let now = Date().timeIntervalSince1970
        let full = config.moveAt
        var health: [String: Int] = [:]
        for provider in AgentProvider.allCases {
            // A full Codex account can still answer from its credits.
            let ready = poolMembers(provider).filter { account in
                self.health[account.id]?.takesWork != false && (provider == .codex || usage[account.id].map { Planner.hasHeadroom($0, full: full, now: now) } ?? true)
            }
            health[provider.rawValue] = ready.count
        }
        return health
    }

    /// Checks every member's login with the service's usage endpoint, renewing one that is due; no model runs, no quota is spent.
    /// A Mac that joined another's pool asks that one instead.
    func testPool() async {
        guard !poolTesting else { return }
        poolTesting = true
        defer { poolTesting = false }
        await checkRemotePool()
        guard pool != nil else { poolTest = nil; return }
        var results: [String: PoolTestResult] = [:]
        for account in AgentProvider.allCases.flatMap(poolMembers) {
            do {
                _ = try await poolToken(account.id, refused: nil)
                _ = try await bridgeOutput(["usage", account.id])
                if health[account.id]?.takesWork == false { health[account.id] = nil; poolBlocked[account.id] = nil }
                results[account.id] = (poolBlocked[account.id] ?? 0) > Date().timeIntervalSince1970 ? .failed("Login works; resting after a refusal") : .ready
            } catch where [.rateLimited, .idle].contains(BridgeErrorKind(error)) {
                results[account.id] = .ready
            } catch {
                poolTokenFailed(account.id, error)
                results[account.id] = .failed(error.localizedDescription.replacingOccurrences(of: "Side A: ", with: ""))
            }
        }
        poolTest = results
    }

    /// `codex` goes through a pool only while that pool has a Codex account to serve it; the shell checks for this home's config.
    func syncCodexPoolHomes() async {
        guard !isDemo else { return }
        await checkRemotePool()
        let local = poolPort.flatMap { poolMembers(.codex).isEmpty ? nil : "http://127.0.0.1:\($0)" }
        let remote = remotePool.flatMap { $0.codexAccounts > 0 ? $0.url : nil }
        for (isRemote, url) in [(false, local), (true, remote)] where codexPoolHomes[isRemote] != (url ?? "") {
            guard (try? await bridgeOutput(["codex-pool-home"] + (url.map { ["--url", $0] } ?? []) + (isRemote ? ["--remote"] : []))) != nil else { continue }
            codexPoolHomes[isRemote] = url ?? ""
        }
    }

    private var remotePoolFile: URL { root.appendingPathComponent("runtime/pool-remote") }

    func checkRemotePool() async {
        guard let line = try? String(contentsOf: remotePoolFile, encoding: .utf8).split(separator: " ").map(String.init), line.count >= 2,
              let url = URL(string: line[0].trimmingCharacters(in: .whitespacesAndNewlines) + "/side-a/health") else {
            remotePool = nil
            return
        }
        let address = line[0]
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Bearer \(line[1].trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            guard status == 200 else {
                remotePool = (address, false, status == 401 ? 0 : remotePool?.codexAccounts ?? 0, status == 401 ? "It refused this Mac's key; run the join command it shows again." : "It answered \(status).")
                return
            }
            let claude = json["claude"] as? Int ?? 0, codex = json["codex"] as? Int ?? 0
            remotePool = (address, true, codex, "Reachable: \(claude) Claude and \(codex) Codex account\(claude + codex == 1 ? "" : "s") ready.")
        } catch {
            remotePool = (address, false, remotePool?.url == address ? remotePool?.codexAccounts ?? 0 : 0, "Unreachable, so commands here use this Mac's own logins: \(error.localizedDescription)")
        }
    }
}

/// Admits a peer only when tailscaled says it is signed in as this Mac's own Tailscale user: a shared
/// node or another person on the tailnet would otherwise use this Mac's subscriptions.
actor PoolPeers {
    private let login: String
    private var seen: [String: (admitted: Bool, at: Date)] = [:]
    private var asking: [String: Task<Bool, Never>] = [:]
    private let whois: @Sendable (String) async -> String?

    /// A device removed from the account is out within this long. Each connection asks, and each answer is a process.
    static let remembered: TimeInterval = 60

    init(login: String, whois: @escaping @Sendable (String) async -> String? = { await TailscaleCLI.shared.whois($0) }) {
        self.login = login
        self.whois = whois
    }

    func admits(_ address: String) async -> Bool {
        if let known = seen[address], Date().timeIntervalSince(known.at) < Self.remembered { return known.admitted }
        if let task = asking[address] { return await task.value }
        let whois = whois, login = login
        let task = Task { Pool.admits(peer: await whois(address), login: login) }
        asking[address] = task
        let admitted = await task.value
        asking[address] = nil
        if seen.count > 256 { seen = [:] }
        seen[address] = (admitted, Date())
        return admitted
    }
}

extension SocketFront: PoolFront {}

extension PoolProxy {
    /// Also listens on `address` (this Mac's Tailscale address) for the user's other Macs, behind its own key and `admit`.
    /// Network.framework never finishes a connection on a Tailscale address (see SocketFront), so a BSD socket there
    /// hands each one to a loopback listener, which learns the real peer from SplicedPeers.
    func share(on address: String, port: UInt16 = PoolProxy.preferredPort, gate: PoolGate) async throws -> UInt16 {
        var gate = gate
        gate.peer = { SplicedPeers.shared.take($0)?.source }
        return try await share(gate: gate) { queue, inner in try SocketFront(address: address, port: port, queue: queue) { inner } }
    }
}
