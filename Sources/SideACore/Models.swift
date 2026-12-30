import Foundation

public struct Account: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    public var email: String
    public var ready: Bool
    public var allowAuto: Bool
    public var provider: AgentProvider
    public var providerID: String?
    /// Which accounts Autopilot and the pool spend before the others. Nil means normal.
    public var priority: AccountPriority?
    public init(id: String = UUID().uuidString.lowercased(), name: String, email: String = "",
                ready: Bool = false, allowAuto: Bool = false, provider: AgentProvider = .claude, priority: AccountPriority? = nil, providerID: String? = nil) {
        self.id = id; self.name = name; self.email = email
        self.ready = ready; self.allowAuto = allowAuto; self.provider = provider; self.priority = priority; self.providerID = providerID
    }
    private enum CodingKeys: String, CodingKey { case id, name, email, ready, allowAuto, provider, priority, providerID }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        email = try values.decode(String.self, forKey: .email)
        ready = try values.decode(Bool.self, forKey: .ready)
        allowAuto = try values.decode(Bool.self, forKey: .allowAuto)
        // Existing v1 libraries contain Claude profiles. Never reassign their identity.
        provider = try values.decodeIfPresent(AgentProvider.self, forKey: .provider) ?? .claude
        providerID = try values.decodeIfPresent(String.self, forKey: .providerID)
        priority = try? values.decodeIfPresent(AccountPriority.self, forKey: .priority)
    }
}
/// First accounts are spent while any has room; Last ones only once every other is out, like
/// an account that bills extra usage or one kept free for another Mac.
public enum AccountPriority: String, Codable, CaseIterable, Sendable {
    case first, normal, last
    public var rank: Int { switch self { case .first: 0; case .normal: 1; case .last: 2 } }
    public var title: String { switch self { case .first: "First"; case .normal: "Normal"; case .last: "Last" } }
}

public struct Configuration: Codable, Equatable, Sendable {
    public var version = 2
    public var accounts: [Account] = []
    public var selectedID: String?
    /// Autopilot: switch the Mac-wide account and start idle 5-hour windows.
    public var smartMode = true
    public var menuBarOnly = true
    /// Shares token totals with the user's other Macs through iCloud Drive. Nil means off.
    public var sync: Bool?
    /// While Claude Code runs Fable, Autopilot ranks accounts by Fable headroom. Nil means on.
    public var followFable: Bool?
    /// Live limits from Claude Code's statusline; nil means not yet decided (on by default).
    public var liveLimits: Bool?
    /// The 5-hour or weekly percentage at which Autopilot moves off an account. Nil means `defaultMoveAt`.
    public var swapAt: Double?
    public static let defaultMoveAt = 97.0
    public var moveAt: Double { swapAt ?? Self.defaultMoveAt }
    /// A question with a recommended choice, or a plan, is answered after a minute unanswered. Nil means off.
    public var answerRecommended: Bool?
    /// A session a limit stopped is sent "Please continue" once an account can answer it again. Nil means on.
    public var continueStopped: Bool?
    /// Claude Code in Terminal goes through Side A's local proxy, which picks an account per conversation. Nil means off.
    public var pool: Bool?
    /// A second account of one agent arrived and the person hasn't said yet whether sessions go on with it. False once
    /// they have, or had two before Side A asked; nil means it never came up.
    public var asksToCarryOn: Bool?
    /// Pool mode also serves the user's other Macs over Tailscale. Nil means off.
    public var poolShare: Bool?
    /// Logins the user removed, as "provider:email", so a Mac login Side A finds again isn't added back on its own.
    public var removedLogins: [String]?
    /// Projects whose sessions run on one Claude account and never move off it (`ProjectAccounts`). Nil means none.
    public var projectAccounts: ProjectAccounts.Choices?
    public init() {}

    public var selected: Account? { accounts.first { $0.id == selectedID } }
    private static func loginKey(_ email: String, _ provider: AgentProvider) -> String { "\(provider.rawValue):\(email.lowercased())" }
    public func wasRemoved(_ email: String, _ provider: AgentProvider) -> Bool {
        removedLogins?.contains(Self.loginKey(email, provider)) == true
    }
    public mutating func noteRemoved(_ account: Account) {
        guard !account.email.isEmpty, !wasRemoved(account.email, account.provider) else { return }
        removedLogins = (removedLogins ?? []) + [Self.loginKey(account.email, account.provider)]
    }
    public mutating func forgetRemoval(_ email: String, _ provider: AgentProvider) {
        guard wasRemoved(email, provider) else { return }
        removedLogins?.removeAll { $0 == Self.loginKey(email, provider) }
        if removedLogins?.isEmpty == true { removedLogins = nil }
    }
    public mutating func step(_ offset: Int) {
        guard !accounts.isEmpty else { selectedID = nil; return }
        let current = accounts.firstIndex { $0.id == selectedID } ?? 0
        selectedID = accounts[((current + offset) % accounts.count + accounts.count) % accounts.count].id
    }
    public func validated() throws -> Configuration {
        guard version == 1 || version == 2 else { throw StorageError.unsupportedVersion }
        guard Set(accounts.map(\.id)).count == accounts.count,
              accounts.allSatisfy({ UUID(uuidString: $0.id) != nil && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              selectedID == nil || accounts.contains(where: { $0.id == selectedID }) else {
            throw StorageError.invalidConfiguration
        }
        var migrated = self
        // Prevent older releases from decoding Codex profiles as Claude and
        // overwriting their provider discriminator when saving the library.
        migrated.version = 2
        return migrated
    }
}

public extension UsageWindow {
    /// A window's label by its id, as the bridge names Claude's.
    static func label(of id: String) -> String {
        switch id {
        case "five_hour": "5-hour"
        case "seven_day": "Weekly"
        case "seven_day_opus": "Weekly Opus"
        case "seven_day_sonnet": "Weekly Sonnet"
        default: id.hasPrefix("model:") ? "Weekly " + id.dropFirst(6).capitalized : "Weekly"
        }
    }

    /// How long a window runs: five hours for the 5-hour one, a week for every other.
    static func seconds(of id: String) -> Double { id == "five_hour" ? 5 * 3600 : 7 * 86_400 }

    /// One of Codex's two windows (`key` "primary" or "secondary"), which only its length in minutes names:
    /// 300 is the 5-hour window and 10,080 the weekly one. Nil without a length.
    static func codex(key: String, minutes: Int, percent: Double, resetsAt: Double?) -> UsageWindow? {
        guard minutes > 0 else { return nil }
        let id = minutes == 300 ? "five_hour" : minutes == 10_080 ? "seven_day" : key
        return UsageWindow(id: id, label: id == key ? "\(minutes / 60)-hour" : label(of: id), percent: percent, resetsAt: resetsAt)
    }
}

public extension AccountUsage {
    /// The reading after a session reported hitting the limit `id` at `at`. The reply says when it
    /// resets only in words, so a known future reset is kept, else the longest it could take.
    func hitting(_ id: String, at: Double) -> AccountUsage {
        var copy = self
        let index = copy.windows.firstIndex { $0.id == id }
        let known = index.flatMap { copy.windows[$0].resetsAt }.flatMap { $0 > at ? $0 : nil }
        let window = UsageWindow(id: id, label: index.map { copy.windows[$0].label } ?? UsageWindow.label(of: id), percent: 100,
                                 resetsAt: known ?? at + UsageWindow.seconds(of: id))
        if let index { copy.windows[index] = window } else { copy.windows.append(window) }
        copy.stale = false
        return copy
    }

    /// The account as Fable sees it. Fable may use half of the weekly limit, so its room is the
    /// smaller of what is left of the Fable cap and twice what is left of the weekly limit, and it comes back when
    /// the one of the two that leaves less resets. A window past its reset has nothing used.
    /// Nil for a plan without a Fable cap, where Fable is billed as extra usage.
    func forFable(now: Double) -> AccountUsage? {
        let cap = windows.first { $0.id == "model:fable" }
        // A Max plan whose usage lists no Fable cap yet has its whole Fable share left.
        guard cap != nil || (capacity ?? 1) >= 5 else { return nil }
        let fable = Planner.live(cap, now), week = Planner.live(weekly, now)
        let fableRoom = 100 - (fable?.percent ?? 0), weekRoom = 2 * (100 - (week?.percent ?? 0))
        let binding = weekRoom < fableRoom ? week : fable
        var copy = self
        copy.windows = windows.filter { $0.id != "seven_day" }
            + [UsageWindow(id: "seven_day", label: "Weekly Fable", percent: max(100 - min(fableRoom, weekRoom), 0),
                           resetsAt: binding?.resetsAt ?? fable?.resetsAt ?? week?.resetsAt)]
        copy.capacity = (capacity ?? 1) / 2
        return copy
    }
}

public struct TokenRow: Codable, Hashable, Sendable {
    public var date: String?
    public var project: String?
    public var model: String?
    public var input: Int
    public var output: Int
    public var cacheWrite: Int
    public var cacheRead: Int
    public var total: Int { input + output + cacheWrite + cacheRead }
    public init(date: String? = nil, project: String? = nil, model: String? = nil, input: Int, output: Int, cacheWrite: Int, cacheRead: Int) {
        self.date = date; self.project = project; self.model = model
        self.input = input; self.output = output; self.cacheWrite = cacheWrite; self.cacheRead = cacheRead
    }
}

public struct ActivitySpan: Codable, Equatable, Sendable {
    public var date: String
    /// Responses per local hour, 0 to 23.
    public var hours: [Int]
    public init(date: String, hours: [Int]) { self.date = date; self.hours = hours }
}

/// Local Claude Code token use, read from transcripts the way ccusage does.
public struct UsageReport: Codable, Equatable, Sendable {
    public var days: [TokenRow]
    public var projects: [TokenRow]
    public var models: [TokenRow]
    public var activity: [ActivitySpan]
    /// Each day split by model; absent in reports cached by older versions.
    public var dayModels: [TokenRow]?
    /// Macs sharing totals through sync, this one included; empty or absent without sync.
    public var machines: [Machine]?
    /// Accounts set up on another Mac but not on this one.
    public var elsewhere: [SyncedAccount]?
    public init(days: [TokenRow], projects: [TokenRow], models: [TokenRow], activity: [ActivitySpan], dayModels: [TokenRow]? = nil,
                machines: [Machine]? = nil, elsewhere: [SyncedAccount]? = nil) {
        self.days = days; self.projects = projects; self.models = models; self.activity = activity; self.dayModels = dayModels
        self.machines = machines; self.elsewhere = elsewhere
    }
}

public struct Machine: Codable, Hashable, Sendable {
    public var name: String
    /// Tokens in the last seven days.
    public var tokens: Int
    public var updated: Double
    public var current: Bool
}

/// An account set up on another Mac, from iCloud sync.
public struct SyncedAccount: Codable, Hashable, Sendable {
    public var name: String
    public var email: String
    public var provider: AgentProvider
    public var machine: String
}

/// The user's usual working hours, learned from when transcripts show activity.
public struct WorkSchedule: Equatable, Sendable {
    /// Typical start and end of the working day, in minutes after local midnight.
    public var start: Int
    public var end: Int
    public static let lead = 120

    /// The day starts right after the longest quiet run of hours over the last 14 active days,
    /// so work that crosses midnight still counts as one day. Nil until a week of history
    /// exists, or when there is no quiet stretch of at least four hours (agents running all day).
    public init?(_ activity: [ActivitySpan]) {
        let recent = activity.suffix(14)
        guard recent.count >= 7 else { return nil }
        let totals = (0..<24).map { hour in recent.reduce(0) { $0 + ($1.hours.indices.contains(hour) ? $1.hours[hour] : 0) } }
        let quiet = totals.map { Double($0) <= Double(totals.max() ?? 0) * 0.2 }
        var best = (start: 0, length: 0)
        for first in 0..<24 where quiet[first] && !quiet[(first + 23) % 24] {
            var length = 0
            while length < 24, quiet[(first + length) % 24] { length += 1 }
            if length > best.length { best = (first, length) }
        }
        guard best.length >= 4, best.length < 24 else { return nil }
        start = (best.start + best.length) % 24 * 60
        end = best.start * 60
    }

    /// Priming starts two hours before the usual start, so the first window resets mid-session,
    /// and continues through the working day. Overnight windows would only lapse unused.
    public func allowsPriming(atMinute minute: Int) -> Bool {
        let from = (start - Self.lead + 1440) % 1440
        let span = (end - from + 1440) % 1440
        return (minute - from + 1440) % 1440 <= span
    }
}

/// When in the week the user works, from hourly activity over the last four weeks, so a
/// weekly forecast follows their rhythm (quiet weekends, busy afternoons) rather than a straight line.
public struct WeekRhythm: Sendable {
    /// Average responses per [weekday 0...6, Sunday first][hour].
    var weights: [[Double]]
    let calendar: Calendar
    var total: Double { weights.joined().reduce(0, +) }

    public init?(_ activity: [ActivitySpan], calendar: Calendar = .current) {
        let recent = activity.suffix(28)
        guard recent.count >= 7 else { return nil }
        var weights = Array(repeating: Array(repeating: 0.0, count: 24), count: 7)
        let parse = Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()
        var days = Array(repeating: 0.0, count: 7)
        for span in recent {
            guard let date = try? parse.parse(span.date) else { continue }
            let weekday = calendar.component(.weekday, from: date) - 1
            days[weekday] += 1
            for (hour, count) in span.hours.prefix(24).enumerated() { weights[weekday][hour] += Double(count) }
        }
        // Days without a span count as idle; every hour keeps a small floor so a rare hour is unlikely, not impossible.
        let weeks = max(days.max() ?? 1, 1)
        let sum = weights.joined().reduce(0, +) / weeks
        guard sum > 0 else { return nil }
        self.weights = weights.map { $0.map { $0 / weeks + sum / 168 * 0.05 } }
        self.calendar = calendar
    }

    /// Expected share of a week's activity between two moments, at most one week apart.
    public func share(from start: Double, to end: Double) -> Double {
        var moment = start, sum = 0.0
        while moment < end {
            let date = Date(timeIntervalSince1970: moment)
            let parts = calendar.dateComponents([.weekday, .hour, .minute, .second], from: date)
            let next = min(end, moment + 3600 - Double((parts.minute ?? 0) * 60 + (parts.second ?? 0)))
            sum += weights[(parts.weekday ?? 1) - 1][parts.hour ?? 0] * (next - moment) / 3600
            moment = next
        }
        return sum / total
    }

    /// When cumulative activity from `start` reaches `fraction` of a week, searching up to `limit`.
    public func moment(reaching fraction: Double, from start: Double, limit: Double) -> Double? {
        var moment = start, sum = 0.0
        while moment < limit {
            let piece = share(from: moment, to: moment + 3600)
            if sum + piece >= fraction { return moment + 3600 * (fraction - sum) / piece }
            sum += piece; moment += 3600
        }
        return nil
    }
}

/// A weekly window projected to its reset at the user's rhythm.
public struct WeekForecast: Equatable, Sendable {
    /// Expected percent used by the reset, uncapped.
    public var projected: Double
    /// Where usage would be now if the week followed the rhythm exactly, 0 to 1.
    public var expectedNow: Double
    /// When the limit is reached at this pace, if before the reset.
    public var runsOut: Double?

    public init?(_ window: UsageWindow, rhythm: WeekRhythm?, now: Double) {
        guard let reset = window.resetsAt, reset > now else { return nil }
        let start = reset - 7 * 86_400, used = min(max(window.percent, 0), 100)
        let elapsed = rhythm?.share(from: start, to: now) ?? min(max((now - start) / (7 * 86_400), 0), 1)
        expectedNow = elapsed
        // Too early in the week to say anything about pace.
        guard elapsed > 0.05, used > 0 else { projected = used; runsOut = nil; return }
        projected = used / elapsed
        guard projected >= 100 else { runsOut = nil; return }
        let needed = (100 - used) / projected
        runsOut = rhythm?.moment(reaching: needed, from: now, limit: reset) ?? (start + (now - start) * 100 / used)
    }
}

/// Decides which account should hold the Mac-wide login, and which idle windows to start.
/// Switching now interrupts Claude Code sessions, so an active account stays in use until it
/// reaches `Move at` (or a higher-priority tier has room worth a move). When a move is needed, accounts
/// that last (`stretch`: at least a quarter of the longest on offer, which puts a plan without a 5-hour limit
/// ahead) are ranked by soonest weekly reset so expiring quota is spent before quota that keeps.
public enum Planner {
    /// Accounts Autopilot could use if they were signed in.
    public static func signedOut(_ accounts: [Account], except id: String, health: [String: LoginHealth]) -> [Account] {
        accounts.filter { $0.id != id && $0.allowAuto && (!$0.ready || health[$0.id]?.takesWork == false) }
    }

    /// Where an account shows as limited.
    public static let limited = 97.0
    /// Autopilot moves only to an account below this; it follows a lower Move at setting (`full`, where it leaves one).
    public static func switchTarget(full: Double) -> Double { min(90, full - 5) }
    static let week = 7 * 24 * 3600.0

    static func live(_ window: UsageWindow?, _ now: Double) -> UsageWindow? {
        guard let window, let reset = window.resetsAt, reset > now else { return nil }
        return window
    }

    public static func hasHeadroom(_ usage: AccountUsage, full: Double, now: Double) -> Bool {
        (live(usage.fiveHour, now)?.percent ?? 0) < full && (live(usage.weekly, now)?.percent ?? 0) < full
    }

    /// Weekly quota (in Pro-plan percent) that must be used per hour to avoid losing it at reset.
    public static func urgency(_ usage: AccountUsage, now: Double) -> Double {
        let weekly = live(usage.weekly, now)
        let remaining = 100 - (weekly?.percent ?? 0)
        let hours = max(((weekly?.resetsAt ?? now + week) - now) / 3600, 1)
        return remaining / hours * (usage.capacity ?? 1)
    }

    /// Earliest moment any account regains headroom, for when every account is limited.
    public static func nextAvailable(_ candidates: [Account], usage: [String: AccountUsage], full: Double, now: Double) -> (Account, Double)? {
        candidates.filter { $0.ready }.compactMap { account -> (Account, Double)? in
            guard let value = usage[account.id] else { return nil }
            // Same bars as switching: a 5-hour window counts as blocked from the switch target.
            let blocking = [live(value.fiveHour, now).flatMap { $0.percent >= switchTarget(full: full) ? $0 : nil },
                            live(value.weekly, now).flatMap { $0.percent >= full ? $0 : nil }].compactMap { $0 }
            guard let reset = blocking.compactMap(\.resetsAt).max() else { return nil }
            return (account, reset)
        }.min { $0.1 < $1.1 }
    }

    /// Minutes until a window reaches the limit at the observed pace, from (time, percent) samples.
    /// Counts down from the last sample; samples older than ten minutes say nothing about the pace now.
    public static func minutesToLimit(_ samples: [(Double, Double)], full: Double, now: Double? = nil) -> Double? {
        guard let first = samples.first, let last = samples.last, last.0 - first.0 >= 300,
              last.1 > first.1, last.1 < full else { return nil }
        let since = ((now ?? last.0) - last.0) / 60
        guard since < 10 else { return nil }
        let perMinute = (last.1 - first.1) / ((last.0 - first.0) / 60)
        return max((full - last.1) / perMinute - since, 0)
    }

    /// How much work an account has left before a limit, in Pro-plan percent.
    /// Plans without a 5-hour limit are bounded only by their weekly window.
    public static func room(_ usage: AccountUsage, now: Double) -> Double {
        let five = 100 - (live(usage.fiveHour, now)?.percent ?? 0)
        let week = 100 - (live(usage.weekly, now)?.percent ?? 0)
        return min(five, week) * (usage.capacity ?? 1)
    }

    /// About how many full 5-hour windows a week holds. Only the order of magnitude matters: an account with a
    /// 5-hour limit is left again within hours, one without it lasts until its week runs out.
    static let windowsPerWeek = 8.0

    /// Whether the plan has a 5-hour limit, as far as its reading shows. An idle window can be missing or have no reset,
    /// as it is on a plan without the limit; a window that has run and reset still names a plan that has it.
    static func hasFiveHourLimit(_ usage: AccountUsage) -> Bool { usage.fiveHour?.resetsAt != nil }

    /// How much work an account can take before Autopilot has to leave it again, in Pro-plan percent of a week.
    public static func stretch(_ usage: AccountUsage, now: Double) -> Double {
        let week = 100 - (live(usage.weekly, now)?.percent ?? 0)
        let five = hasFiveHourLimit(usage) ? (100 - (live(usage.fiveHour, now)?.percent ?? 0)) / windowsPerWeek : week
        return min(five, week) * (usage.capacity ?? 1)
    }

    /// The account to use: the active one for as long as it has room, else the one that lasts. `moves` is false where the
    /// answer places new work and moves none (the pool), so a First account needs only room, not room worth a move.
    public static func best(_ candidates: [Account], usage: [String: AccountUsage], health: [String: LoginHealth] = [:], active: String?, full: Double, now: Double,
                            moves: Bool = true) -> String? {
        let usable = candidates.filter { account in
            guard account.ready, account.allowAuto, health[account.id]?.takesWork != false,
                  let value = usage[account.id], !value.stale else { return false }
            return hasHeadroom(value, full: full, now: now)
        }
        // Only move to an account with real room on every limit, so it is not left again minutes
        // later; the active one may run up to the limit. With none, any 5-hour room will do.
        let target = switchTarget(full: full)
        let roomy = { (account: Account, weekly: Bool) in
            let value = usage[account.id]!
            return account.id == active || ((live(value.fiveHour, now)?.percent ?? 0) < target
                && (!weekly || (live(value.weekly, now)?.percent ?? 0) < target))
        }
        var eligible = usable.filter { roomy($0, true) }
        let scarce = eligible.isEmpty
        if scarce { eligible = usable.filter { roomy($0, false) } }
        // Priority before room: a Last account waits even when its week is the one about to lapse.
        let rank = { (account: Account) in (account.priority ?? .normal).rank }
        // Keep the active account until it reaches Move at, unless a higher tier has room worth a move.
        if let mine = eligible.first(where: { $0.id == active }) {
            eligible = eligible.filter { rank($0) < rank(mine) && (!moves || mine.priority == .last || usage[$0.id].map { worthMovingFor($0, now: now) } == true) }
            if eligible.isEmpty { return mine.id }
        }
        if let tier = eligible.map(rank).min() { eligible = eligible.filter { rank($0) == tier } }
        let roomOf = { (account: Account) in usage[account.id].map { stretch($0, now: now) } ?? 0 }
        guard let most = eligible.map(roomOf).max() else { return nil }
        let order = { (account: Account) -> (Double, Double, Double) in
            let value = usage[account.id]
            return (live(value?.weekly, now)?.resetsAt ?? .infinity,
                    live(value?.fiveHour, now)?.resetsAt ?? .infinity,
                    -roomOf(account))
        }
        // With little left anywhere, the most room means the fewest moves; expiring quota no longer matters.
        return eligible.filter { roomOf($0) >= (scarce ? most : most / 4) }
            .min { order($0) < order($1) }?.id
    }

    /// Whether a First account has enough room to leave a Normal one for, which still has some: one with less would be
    /// left again within the hour, two moves for little work. It is still used first once a move is needed anyway.
    static func worthMovingFor(_ usage: AccountUsage, now: Double) -> Bool {
        (live(usage.fiveHour, now)?.percent ?? 0) <= 50 && (live(usage.weekly, now)?.percent ?? 0) <= 75
    }

    /// Where new commands should start instead of on `active`, or nil to leave them there. They may join an account
    /// sessions already use when it has no 5-hour limit to fill sooner, so one account at a time is spent.
    public static func newCommands(from active: String, among accounts: [Account], usage: [String: AccountUsage], health: [String: LoginHealth] = [:],
                                   busy: Set<String>, kept: Set<String> = [], full: Double, now: Double) -> String? {
        // A login a project keeps never moves, so what starts on it would wait there for its limit: with little room left,
        // new commands go elsewhere while there is somewhere to go. A Last account isn't until the kept one is out.
        if kept.contains(active) {
            let mine = health[active]?.takesWork == false ? nil : usage[active].flatMap { $0.stale ? nil : $0 }
            if let mine, worthMovingFor(mine, now: now) { return nil }
            let room = mine.map { hasHeadroom($0, full: full, now: now) } == true
            let others = accounts.filter { !kept.contains($0.id) && !(room && $0.priority == .last) }
            return best(others.filter { !busy.contains($0.id) }, usage: usage, health: health, active: nil, full: full, now: now)
                ?? best(others.filter { usage[$0.id].map { !hasFiveHourLimit($0) } == true }, usage: usage, health: health, active: nil, full: full, now: now)
        }
        // Sessions run there: new commands stay with them and move when they do. Not on a Last account, which is left as
        // soon as another has room, while its sessions wait for a pause to move.
        if busy.contains(active), accounts.first(where: { $0.id == active })?.priority != .last, let value = usage[active], hasHeadroom(value, full: full, now: now),
           health[active]?.takesWork != false { return nil }
        let free = accounts.filter { $0.id == active || !busy.contains($0.id) }
        let pick = best(free, usage: usage, health: health, active: active, full: full, now: now)
        guard pick != active else { return nil }
        let joinable = accounts.filter { account in
            account.id != active && busy.contains(account.id) && !kept.contains(account.id) && usage[account.id].map { !hasFiveHourLimit($0) } == true
        }
        guard let shared = best(joinable, usage: usage, health: health, active: nil, full: full, now: now) else { return pick }
        guard let pick else { return shared }
        let rank = { (id: String) in accounts.first { $0.id == id }.map { ($0.priority ?? .normal).rank } ?? 1 }
        return rank(shared) <= rank(pick) ? shared : pick
    }

    /// Nothing has been read about the account yet, or not since it was signed in again. That says nothing about its limits,
    /// so it isn't left for it; one whose login is gone is.
    public static func awaitsReading(_ account: Account, usage: AccountUsage?, health: LoginHealth?) -> Bool {
        account.ready && health?.takesWork != false && usage?.stale != false
    }

    /// The readings a login is planned by: Fable's when its sessions run it, every model's when none does. Sessions
    /// whose model isn't known yet stay on plain room, unless a session hit the Fable cap there (`fableHit`): the newest
    /// session on the Mac running Fable says nothing about these.
    public static func planned(for id: String, needsFable: Bool?, fableHit: Bool, plain: [String: AccountUsage], following: [String: AccountUsage],
                               full: Double, now: Double) -> [String: AccountUsage] {
        switch needsFable {
        case true?: plain.compactMapValues { $0.forFable(now: now) }
        case false?: plain
        case nil: !fableHit && plain[id].map { hasHeadroom($0, full: full, now: now) } == true ? plain : following
        }
    }

    /// A move only for priority, off an account with room, waits this long after the login's last move, so
    /// limits coming and going (a 5-hour window, Fable) can't bounce its sessions between tiers: every move costs them
    /// their cache, and Claude Code asks about each. Leaving a Last account, which may bill or be kept free, waits less.
    public static let priorityDwell = 86_400.0
    public static let lastDwell = 3600.0

    public static func priorityMoveWaits(from: Account, to: Account, usage: AccountUsage?, movedAt: Double?, full: Double, now: Double) -> Bool {
        guard let usage, let movedAt, hasHeadroom(usage, full: full, now: now),
              (to.priority ?? .normal).rank < (from.priority ?? .normal).rank else { return false }
        return now - movedAt < (from.priority == .last ? lastDwell : priorityDwell)
    }

    /// Sessions keep their prompt cache only while they stay on one account, so a trade the account doesn't need yet
    /// waits until its sessions have been quiet this long; one that is out of room moves at once.
    public static let pause = 300.0

    public static func waitsForPause(_ usage: AccountUsage?, quiet: Double?, full: Double, now: Double) -> Bool {
        guard let usage, let quiet else { return false }
        return quiet < pause && hasHeadroom(usage, full: full, now: now)
    }

    /// Whether a running login's sessions need Fable: true if any runs it, false only when every model is known.
    public static func needsFable(_ models: [String?]?) -> Bool? {
        guard let models, !models.isEmpty else { return nil }
        if models.contains(where: { $0?.localizedCaseInsensitiveContains("fable") == true }) { return true }
        return models.contains(nil) ? nil : false
    }

    /// Whether only logins kept for a project (`kept`, by slot) run Fable now. Their sessions stay whatever they run, so
    /// that the newest session on the Mac uses Fable is then no reason to choose other sessions' account by it.
    public static func onlyKeptRunFable(_ models: [String: [String?]], kept: Set<String>) -> Bool {
        let fable = models.filter { needsFable($0.value) == true }.keys
        return !fable.isEmpty && fable.allSatisfy(kept.contains)
    }

    /// When `slot`'s Fable sessions have spent their account's Fable share and no free account has any: another
    /// running login with Fable room whose sessions all use other models, provided `slot`'s account still has room
    /// for them. Trading the two keeps the Fable sessions going and hands the others a login they can still use.
    public static func fableShare(for slot: String, slots: [String: String], models: [String: [String?]], accounts: [Account],
                                  usage: [String: AccountUsage], health: [String: LoginHealth] = [:], excluded: Set<String>, full: Double, now: Double) -> (slot: String, account: String)? {
        guard needsFable(models[slot]) == true, let id = slots[slot], let mine = accounts.first(where: { $0.id == id }),
              best([mine], usage: usage, health: health, active: nil, full: full, now: now) == id else { return nil }
        let fable = usage.compactMapValues { $0.forFable(now: now) }
        let partners = slots.filter { other, account in
            other != slot && account != id && !excluded.contains(account) && needsFable(models[other]) == false
                && slots.values.filter { $0 == account }.count == 1
        }
        let candidates = accounts.filter { account in partners.values.contains(account.id) }
        guard let pick = best(candidates, usage: fable, health: health, active: nil, full: full, now: now),
              let partner = partners.first(where: { $0.value == pick })?.key else { return nil }
        return (partner, pick)
    }

    /// A live reading whose weekly window resets at a different time than the account's own
    /// (still running) week came from another account's login. (From brandeddaniel's fork.)
    /// An account whose week hasn't started has nothing to compare, so there a reading that is another account's
    /// (`others`), down to its reset and about its percentage, is that account's: taken as this one's, a full reading left
    /// over from before a trade would make Autopilot leave the account it just moved to.
    public static func belongsElsewhere(_ windows: [UsageWindow], known: AccountUsage?, others: [AccountUsage] = [], now: Double) -> Bool {
        guard let week = windows.first(where: { $0.id == "seven_day" }), let theirs = week.resetsAt else { return false }
        if let mine = known?.weekly?.resetsAt, mine > now { return abs(mine - theirs) > 3600 }
        return others.contains { other in
            guard live(other.weekly, now).map({ abs(($0.resetsAt ?? 0) - theirs) < 120 && abs($0.percent - week.percent) <= 5 }) == true else { return false }
            // Two accounts can have weeks that reset together. Their 5-hour windows then tell them apart.
            guard let mine = windows.first(where: { $0.id == "five_hour" })?.resetsAt, mine > now, let its = live(other.fiveHour, now)?.resetsAt else { return true }
            return abs(mine - its) < 120
        }
    }

    /// A 5-hour window only starts on the first message; starting it early makes it reset early.
    public static func shouldPrime(_ account: Account, usage: AccountUsage?, full: Double, now: Double) -> Bool {
        guard account.ready, account.allowAuto, let usage, !usage.stale else { return false }
        // A Last account isn't meant to be spent yet, so its window waits until it is.
        guard account.priority != .last else { return false }
        // A plan with no 5-hour window has nothing to start. Claude's plans may omit an idle one, so those are tried;
        // the caller waits a day after a verified Ultra account, which has none, shows no window from it.
        guard account.provider == .claude || usage.fiveHour != nil else { return false }
        return live(usage.fiveHour, now) == nil && (live(usage.weekly, now)?.percent ?? 0) < full
    }
}

public enum StorageError: LocalizedError {
    case unsupportedVersion, invalidConfiguration
    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion: "This library was saved by a newer version of Side A. Update the app to open it."
        case .invalidConfiguration: "The account library could not be read safely. Your saved file has been left untouched."
        }
    }
}

/// What's wrong with an account's login; one with nothing wrong has no entry. Limits and rests (`usage`, `poolBlocked`,
/// `backoffUntil`) are separate facts: a login in good health can still be full.
public enum LoginHealth: Sendable, Equatable {
    /// Unused since it expired; the last reading holds and renewing it is free.
    case idle
    /// The bridge can't confirm whose login sits in the slot.
    case verify
    /// The read failed for a passing reason.
    case offline
    /// Refused until the user signs in again. `replacedBy` names whose login took its place. A session's own reading
    /// says nothing about this: a running session can outlive the login nobody else can use.
    case signIn(replacedBy: String? = nil)

    /// Whether new work may be handed to this login.
    public var takesWork: Bool { if case .signIn = self { false } else { true } }

    /// The word kept in the usage cache.
    public var saved: String {
        switch self {
        case .idle: "idle"
        case .verify: "verify"
        case .offline: "offline"
        case .signIn: "signIn"
        }
    }

    public init?(saved: String) {
        switch saved {
        case "idle": self = .idle
        case "verify": self = .verify
        case "offline": self = .offline
        case "signIn": self = .signIn()
        default: return nil
        }
    }
}

public enum PrivateFile {
    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try write(data: try JSONEncoder().encode(value), to: url)
    }
    /// A secret as text (a key). It lives in a folder Side A owns, so one an older build made too open is tightened too.
    public static func write(text: String, to url: URL) throws {
        try write(data: Data(text.utf8), to: url, tightenFolder: true)
    }
    public static func write(data: Data, to url: URL, tightenFolder: Bool = false) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Only group and other bits go: a folder the owner made read-only stays read-only.
        if tightenFolder, let mode = (try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 != 0 {
            try FileManager.default.setAttributes([.posixPermissions: mode & ~0o077], ofItemAtPath: folder.path)
        }
        // Never readable by others, not even for a moment, and replaced whole.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
    }
    /// Text that is never readable by others, not even for a moment (a prompt, a session's last screen).
    public static func writeText(_ text: String, to url: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? files.removeItem(at: url)
        guard files.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
    }
    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
}

public enum Shell {
    public static func quote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// For text typed into a terminal: there Ctrl-C ends a quote, Enter submits it, and Tab completes it, so a folder's
    /// name could run something. One with control characters is written `$'\003'`, which zsh and bash read back as they were
    /// and any other shell refuses.
    public static func typed(_ string: String) -> String {
        guard string.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return quote(string) }
        let bytes = string.unicodeScalars.map { scalar in
            switch scalar {
            case "'", "\\": "\\" + String(scalar)
            case _ where scalar.properties.generalCategory == .control: String(scalar).utf8.map { String(format: "\\%03o", $0) }.joined()
            default: String(scalar)
            }
        }
        return "$'" + bytes.joined() + "'"
    }
}
