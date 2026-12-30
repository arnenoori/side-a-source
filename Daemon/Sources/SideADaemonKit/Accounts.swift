import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SideACore
import SideAProtocol

/// How a session is pointed at one account's login. `CLAUDE_CONFIG_DIR` is the documented way: the folder holds the login
/// (`.credentials.json` on Linux) and also that account's settings, history and plugins. `CLAUDE_SECURESTORAGE_CONFIG_DIR`
/// is what the Mac app uses to move only the login, but Anthropic doesn't document it, and whether it moves the file on
/// Linux is the open question in docs/ports/phase-0.md; it is behind `--account-selector securestorage` until that is known.
public enum AccountSelector: String, Sendable {
    case configDir
    case secureStorage

    public var variable: String { self == .configDir ? "CLAUDE_CONFIG_DIR" : "CLAUDE_SECURESTORAGE_CONFIG_DIR" }

    public init?(option: String) {
        switch option.lowercased() {
        case "configdir", "config-dir", "claude_config_dir": self = .configDir
        case "securestorage", "secure-storage", "claude_securestorage_config_dir": self = .secureStorage
        default: return nil
        }
    }
}

/// One Claude account on this computer: a name and the folder Claude Code keeps its login in.
public struct StoredAccount: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var configDir: String
    public var provider: AgentProvider = .claude
    /// Who the login belongs to, for an account whose login arrived with a moved session: Claude Code writes its own
    /// record of that (`.claude.json`) only once it has run there.
    public var email: String?
}

/// `accounts.json` in the state folder, written 0600. The folders it names hold the logins; this holds only where they are.
public struct AccountBook: Sendable {
    public let file: URL
    public let home: URL

    public init(state: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        file = state.appendingPathComponent("accounts.json"); self.home = home
    }

    /// Where new accounts' folders go.
    public var folders: URL {
        let base = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".local/share")
        return base.appendingPathComponent("side-a/accounts")
    }

    public func load() -> [StoredAccount] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([StoredAccount].self, from: data)) ?? []
    }

    func save(_ accounts: [StoredAccount]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(accounts).write(to: file, options: .atomic)
        chmod(file.path, 0o600)
        // The bridge reads sessions and transcripts from each of these folders, not only from ~/.claude.
        try JSONEncoder().encode(accounts.map(\.configDir)).write(to: foldersFile, options: .atomic)
        chmod(foldersFile.path, 0o600)
    }

    /// The JSON list of every account's folder, for the bridge (`SIDEAD_CLAUDE_DIRS_FILE`).
    public var foldersFile: URL { file.deletingLastPathComponent().appendingPathComponent("claude-dirs.json") }

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case exists(String), unknown(String), notAFolder(String)
        public var description: String {
            switch self {
            case .exists(let name): "There is already an account called \(name)."
            case .unknown(let name): "There is no account called \(name)."
            case .notAFolder(let path): "\(path) isn't a folder."
            }
        }
    }

    static func slug(_ name: String) -> String {
        let letters = name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
        let squeezed = letters.split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return squeezed.isEmpty ? "account" : String(squeezed.prefix(32))
    }

    /// A new account with an empty folder of its own, to sign in to with `CLAUDE_CONFIG_DIR=<folder> claude auth login`.
    @discardableResult
    public func add(_ name: String) throws -> StoredAccount {
        var accounts = load()
        let id = Self.slug(name)
        guard !accounts.contains(where: { $0.id == id || $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { throw Failure.exists(name) }
        let folder = folders.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let account = StoredAccount(id: id, name: name, configDir: folder.path)
        accounts.append(account)
        try save(accounts)
        return account
    }

    /// An account for a login that is already on this computer: `~/.claude` unless `directory` says another.
    @discardableResult
    public func adopt(_ name: String, directory: String? = nil) throws -> StoredAccount {
        var accounts = load()
        let id = Self.slug(name)
        guard !accounts.contains(where: { $0.id == id || $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { throw Failure.exists(name) }
        let path = directory ?? ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? home.appendingPathComponent(".claude").path
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { throw Failure.notAFolder(path) }
        let account = StoredAccount(id: id, name: name, configDir: path)
        accounts.append(account)
        try save(accounts)
        return account
    }

    /// Takes the account out of the list. Its folder, and the login in it, stay where they are.
    public func remove(_ idOrName: String) throws {
        var accounts = load()
        guard let at = accounts.firstIndex(where: { $0.id == idOrName || $0.name.caseInsensitiveCompare(idOrName) == .orderedSame }) else { throw Failure.unknown(idOrName) }
        accounts.remove(at: at)
        try save(accounts)
    }
}

/// What one login file says.
struct LoginFile: Sendable, Equatable {
    var token: String?
    var expiresAt: Double?
    /// Whether Claude Code can renew the access token by itself, and until when when the file says so.
    var renews = false
    var renewsUntil: Double?
    var subscription: String?
    var tier: String?
    var email: String?

    /// `<folder>/.credentials.json`, and who it belongs to from Claude Code's own `.claude.json` (which sits beside a custom
    /// folder, and in the home folder for the default one).
    static func read(_ account: StoredAccount, home: URL) -> LoginFile {
        var login = LoginFile()
        let folder = URL(fileURLWithPath: account.configDir)
        if let data = try? Data(contentsOf: folder.appendingPathComponent(".credentials.json")),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let oauth = object["claudeAiOauth"] as? [String: Any] {
            login.token = oauth["accessToken"] as? String
            login.expiresAt = (oauth["expiresAt"] as? NSNumber)?.doubleValue
            login.renews = (oauth["refreshToken"] as? String)?.isEmpty == false
            login.renewsUntil = (oauth["refreshTokenExpiresAt"] as? NSNumber)?.doubleValue
            login.subscription = oauth["subscriptionType"] as? String
            login.tier = oauth["rateLimitTier"] as? String
        }
        let isDefault = folder.standardizedFileURL.path == home.appendingPathComponent(".claude").standardizedFileURL.path
        for candidate in [folder.appendingPathComponent(".claude.json")] + (isDefault ? [home.appendingPathComponent(".claude.json")] : []) {
            if let data = try? Data(contentsOf: candidate), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let email = (object["oauthAccount"] as? [String: Any])?["emailAddress"] as? String {
                login.email = email.lowercased()
                break
            }
        }
        if login.email == nil, let email = account.email, !email.isEmpty { login.email = email.lowercased() }
        return login
    }

    func expired(at now: Double, margin: Double = 60) -> Bool { (expiresAt ?? 0) / 1000 < now + margin }

    /// The sign-in itself is over, not only the access token, which lasts some hours: Claude Code can't renew this one.
    func ended(at now: Double) -> Bool { expired(at: now) && (!renews || renewsUntil.map { $0 / 1000 < now } == true) }
}

/// Reads an account's limits the way the Mac's bridge does (`claude_usage`): one GET with the account's own token. It never
/// refreshes a login: a refresh token spends itself, and on the Mac that is done under Claude Code's own lock. An expired
/// token is left for the next session that uses the account to renew; until then the reading is marked stale, and the
/// account stays one a session can start on.
public struct UsageReader: Sendable {
    public var url: URL
    public var timeout: TimeInterval = 20
    /// How a request goes out; tests answer it themselves.
    public var fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }

    public init(url: URL = URL(string: "https://api.anthropic.com/api/oauth/usage")!) { self.url = url }

    public enum Failure: Error, Equatable, Sendable { case rejected, limited(retryAfter: Double?), unavailable(Int), offline }

    /// What came back, and the endpoint's clock when it said: this computer's can be far off (WSL after the PC slept).
    struct Reading: Sendable { let result: Result<AccountUsage, Failure>; var clock: Double? }

    func read(token: String, tier: String?, subscription: String?) async -> Reading {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-cli (side-a)", forHTTPHeaderField: "User-Agent")
        let data: Data, response: URLResponse
        do { (data, response) = try await fetch(request) } catch { return Reading(result: .failure(.offline)) }
        let http = response as? HTTPURLResponse, status = http?.statusCode ?? 0
        let clock = http?.value(forHTTPHeaderField: "Date").flatMap(RelayHTTP.httpDate)?.timeIntervalSince1970
        guard status == 200, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let failure: Failure = switch status {
            case 401: .rejected
            case 429: .limited(retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
            default: .unavailable(status)
            }
            return Reading(result: .failure(failure), clock: clock)
        }
        return Reading(result: .success(Self.parse(object, tier: tier, subscription: subscription)), clock: clock)
    }

    static let labels: [(String, String)] = [("five_hour", "5-hour"), ("seven_day", "Weekly"), ("seven_day_opus", "Weekly Opus"), ("seven_day_sonnet", "Weekly Sonnet")]

    static func parse(_ data: [String: Any], tier: String?, subscription: String?) -> AccountUsage {
        func percent(_ value: Any?) -> Double {
            let number = (value as? NSNumber)?.doubleValue ?? 0
            return number.isFinite ? min(max(number, 0), 100) : 0
        }
        func epoch(_ value: Any?) -> Double? {
            if let number = value as? NSNumber { let seconds = number.doubleValue; return seconds > 1e11 ? seconds / 1000 : seconds }
            guard let text = value as? String, !text.isEmpty else { return nil }
            let plain = ISO8601DateFormatter(), fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return (fractional.date(from: text) ?? plain.date(from: text))?.timeIntervalSince1970
        }
        var windows: [UsageWindow] = []
        for (key, label) in labels {
            guard let entry = data[key] as? [String: Any] else { continue }
            windows.append(UsageWindow(id: key, label: label, percent: percent(entry["utilization"]), resetsAt: epoch(entry["resets_at"])))
        }
        // Per-model weekly caps arrive as scoped entries in `limits`.
        for limit in (data["limits"] as? [[String: Any]]) ?? [] {
            let model = (((limit["scope"] as? [String: Any])?["model"]) as? [String: Any])?["display_name"] as? String
            if limit["kind"] as? String == "weekly_scoped", let model {
                windows.append(UsageWindow(id: "model:" + model.lowercased(), label: "Weekly " + model, percent: percent(limit["percent"]), resetsAt: epoch(limit["resets_at"])))
            }
        }
        let plan = "\(tier ?? "") \(subscription ?? "")".lowercased()
        let capacity = plan.contains("20x") || plan.contains("ultra") ? 20.0 : plan.contains("5x") || plan.contains("max") ? 5.0 : 1.0
        return AccountUsage(windows: windows, stale: false, extra: extra(data), capacity: capacity)
    }

    static func extra(_ data: [String: Any]) -> ExtraUsage? {
        let spend = data["spend"] as? [String: Any] ?? [:]
        let legacy = data["extra_usage"] as? [String: Any] ?? [:]
        func money(_ value: Any?) -> Double? {
            guard let value = value as? [String: Any] else { return nil }
            return ((value["amount_minor"] as? NSNumber)?.doubleValue ?? 0) / pow(10, (value["exponent"] as? NSNumber)?.doubleValue ?? 0)
        }
        let enabled = (spend["enabled"] as? Bool) ?? (legacy["is_enabled"] as? Bool) ?? false
        let used = money(spend["used"]) ?? ((legacy["used_credits"] as? NSNumber)?.doubleValue ?? 0) / 100
        let limit = money(spend["limit"]) ?? (legacy["monthly_limit"] as? NSNumber).map { $0.doubleValue / 100 }
        let currency = ((spend["used"] as? [String: Any])?["currency"] as? String) ?? (legacy["currency"] as? String) ?? "USD"
        return ExtraUsage(enabled: enabled, used: used, limit: limit, currency: currency)
    }
}

/// The accounts a phone sees: each folder's login and limits.
///
/// How often the endpoint is asked is the Mac's (`AccountStore.dueForRead`, `refreshUsage`): it answers 429 to a login read
/// every minute or two, and asking again at once keeps it that way, so a refusal waits longer than a reading does.
public actor AccountsService {
    public let book: AccountBook
    public let selector: AccountSelector
    private let reader: UsageReader
    private let home: URL
    private let every: TimeInterval
    private var readings: [String: (usage: AccountUsage, at: Double)] = [:]
    private var attempts: [String: Attempt] = [:]
    private var published: [String: RemoteAccount] = [:]
    private var recording = false
    /// How far the endpoint's clock is ahead of this computer's, when that is more than a request could take.
    private var skew = 0.0

    /// The last time an account's limits were asked for, with which token, and what that means until the next time.
    private struct Attempt {
        let token: String
        let at: Double
        var wait: TimeInterval
        var failed = false
        var issue: AccountIssue?
    }

    /// The least time between two readings somebody asked for, and how long each refusal is left alone.
    static let asked: TimeInterval = 60
    static let offlineWait: TimeInterval = 60, unavailableWait: TimeInterval = 300, limitedWait: TimeInterval = 600, rejectedWait: TimeInterval = 1800

    public init(book: AccountBook, selector: AccountSelector = .configDir, reader: UsageReader = UsageReader(), every: TimeInterval = 180) {
        self.book = book; self.selector = selector; self.reader = reader; self.home = book.home; self.every = every
    }

    /// The variables a session for `id` starts with.
    public func environment(for id: String) -> [String: String]? {
        book.load().first { $0.id == id }.map { [selector.variable: $0.configDir] }
    }

    /// Every account as it is known now, without asking the endpoint.
    public func current(now: Double = Date().timeIntervalSince1970) -> [RemoteAccount] {
        let now = now + skew, full = 100.0
        return book.load().map { account in
            let login = LoginFile.read(account, home: home)
            let asked = attempts[account.id].flatMap { $0.token == login.token ? $0 : nil }
            let issue: AccountIssue? = if login.token == nil { AccountIssue(kind: .signedOut) }
                // A refused login stays refused until somebody signs in again, also once its token has run out.
                else if let refused = asked?.issue, refused.kind == .signIn { refused }
                else if login.expired(at: now) { login.ended(at: now) ? AccountIssue(kind: .signIn) : nil }
                else { asked?.issue }
            var usage = readings[account.id]?.usage
            // A reading that worked is as good as this computer's clock says the token is, which wrote when it expires.
            let working = asked.map { !$0.failed } == true && !login.expired(at: now - skew)
            if issue != nil || (login.expired(at: now) && !working) { usage?.stale = true }
            return RemoteAccount(id: account.id, name: account.name, email: login.email ?? "", provider: account.provider,
                                 ready: issue?.kind != .signedOut && issue?.kind != .signIn, active: false, usage: usage, readAt: readings[account.id]?.at,
                                 sessions: 0, priority: nil, allowAuto: nil, limited: usage.map { Planner.isLimited($0, now: now, full: full) } ?? false,
                                 fableOut: nil, backAt: usage.flatMap { Planner.backAt($0, now: now, full: full) }, issue: issue)
        }
    }

    /// The accounts, once the limits that are due have been read; `refresh` is somebody asking.
    public func list(refresh: Bool = false, now: Double = Date().timeIntervalSince1970) async -> [RemoteAccount] {
        await read(refresh: refresh, now: now)
        return current(now: now)
    }

    /// Asks for every account that is due, side by side, so one that gets no answer holds up no other.
    private func read(refresh: Bool, now: Double) async {
        await withTaskGroup(of: Void.self) { group in
            for account in book.load() {
                let login = LoginFile.read(account, home: home)
                // By this computer's own clock: once it is right again, the next answer says so and `skew` goes.
                guard let token = login.token, !login.expired(at: now), due(account.id, token: token, refresh: refresh, now: now) else { continue }
                // Noted before the answer: a second caller meanwhile doesn't ask again.
                attempts[account.id] = Attempt(token: token, at: now, wait: every, issue: attempts[account.id].flatMap { $0.token == token ? $0.issue : nil })
                group.addTask { [reader] in
                    let reading = await reader.read(token: token, tier: login.tier, subscription: login.subscription)
                    await self.took(reading, for: account.id, token: token, at: now)
                }
            }
        }
    }

    private func due(_ id: String, token: String, refresh: Bool, now: Double) -> Bool {
        // A new token is a new sign-in or a renewal. A clock set back would otherwise hold readings off until it caught up.
        guard let last = attempts[id], last.token == token, now >= last.at else { return true }
        return now - last.at >= (refresh && !last.failed ? min(Self.asked, last.wait) : last.wait)
    }

    private func took(_ reading: UsageReader.Reading, for id: String, token: String, at now: Double) {
        if let clock = reading.clock { skew = abs(clock - now) > 90 ? clock - now : 0 }
        var attempt = Attempt(token: token, at: now, wait: every)
        switch reading.result {
        case .success(let usage): readings[id] = (usage, now + skew)
        case .failure(let failure):
            attempt.failed = true
            switch failure {
            case .rejected: (attempt.wait, attempt.issue) = (Self.rejectedWait, AccountIssue(kind: .signIn))
            // Not a fault: the last reading stays, with its time.
            case .limited(let retryAfter): attempt.wait = min(max(Self.limitedWait, retryAfter ?? 0), 3600)
            case .unavailable: (attempt.wait, attempt.issue) = (Self.unavailableWait, AccountIssue(kind: .offline))
            case .offline: (attempt.wait, attempt.issue) = (Self.offlineWait, AccountIssue(kind: .offline))
            }
        }
        // The token was over by the endpoint's clock: that says nothing of the login, which the next session renews.
        if attempt.issue?.kind == .signIn, book.load().first(where: { $0.id == id }).map({ LoginFile.read($0, home: home) }).map({ $0.token == token && $0.expired(at: now + skew) }) == true {
            attempt.issue = nil
        }
        // A retry that got no answer doesn't take back a refusal.
        if attempt.failed, let last = attempts[id], last.token == token, last.issue?.kind == .signIn { attempt.issue = last.issue }
        attempts[id] = attempt
    }

    /// Reads what is due and records an event for the accounts that changed and each that is gone. One caller records at a
    /// time, so a phone never gets an older reading after a newer one; what changed meanwhile goes out with it.
    func publish(refresh: Bool = false, now: Double = Date().timeIntervalSince1970, record: @Sendable (ServerEvent) async -> Void) async {
        await read(refresh: refresh, now: now)
        guard !recording else { return }
        recording = true
        defer { recording = false }
        while case let events = changes(now: now), !events.isEmpty { for event in events { await record(event) } }
    }

    private func changes(now: Double) -> [ServerEvent] {
        let accounts = current(now: now)
        let changed = accounts.filter { published[$0.id] != $0 }
        let gone = published.keys.filter { id in !accounts.contains { $0.id == id } }
        published = Dictionary(accounts.map { ($0.id, $0) }) { $1 }
        return (changed.isEmpty ? [] : [.usageUpdate(changed)]) + gone.map { .accountRemove(id: $0) }
    }
}

/// The accounts' part of the daemon: `GET /v1/accounts`, the snapshot's accounts and `usage.update` events.
public final class AccountServices: DaemonServices {
    let accounts: AccountsService
    private let task = TaskBox()

    public init(accounts: AccountsService) { self.accounts = accounts }

    public var capabilities: Set<Capability> { [] }

    /// What is known now: a phone that connects waits for no network, and the readings that are due follow as events.
    public func snapshot(into parts: StateParts) async -> StateParts {
        var parts = parts
        parts.accounts = await accounts.current()
        return parts
    }

    public var routes: [DaemonRoute] {
        let accounts = accounts
        return [DaemonRoute("GET", "v1/accounts") { context in
            // As events first: a phone takes this list only when its `seq` is past what it holds.
            let hub = context.daemon.hub
            await accounts.publish(refresh: true) { await hub.record($0) }
            return Wire.json(200, AccountList(accounts: await accounts.current(), seq: await hub.seq))
        }]
    }

    public func start(_ daemon: SideADaemon) async {
        let accounts = accounts, hub = daemon.hub
        task.set(Task {
            while !Task.isCancelled {
                await accounts.publish { await hub.record($0) }
                try? await Task.sleep(for: .seconds(15))
            }
        })
    }

    public func stop() async { task.cancel() }

    final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        func set(_ new: Task<Void, Never>) { lock.lock(); task = new; lock.unlock() }
        func cancel() { lock.lock(); task?.cancel(); task = nil; lock.unlock() }
    }
}

/// Several services answering as one.
public struct CombinedServices: DaemonServices {
    let parts: [any DaemonServices]
    public init(_ parts: [any DaemonServices]) { self.parts = parts }
    public var capabilities: Set<Capability> { parts.reduce(into: []) { $0.formUnion($1.capabilities) } }
    public var routes: [DaemonRoute] { parts.flatMap(\.routes) }
    public func snapshot(into parts: StateParts) async -> StateParts {
        var parts = parts
        for service in self.parts { parts = await service.snapshot(into: parts) }
        return parts
    }
    public func start(_ daemon: SideADaemon) async { for service in parts { await service.start(daemon) } }
    public func stop() async { for service in parts { await service.stop() } }
    public func control(_ command: String, _ arguments: [String: String]) async -> Data? {
        for service in parts { if let answer = await service.control(command, arguments) { return answer } }
        return nil
    }
}
