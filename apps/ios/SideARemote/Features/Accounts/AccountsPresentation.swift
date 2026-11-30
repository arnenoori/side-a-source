import Foundation
import SideAProtocol
import SideARemoteShared

/// One limit of an account the way the phone shows it: what is left, never what is used.
struct LimitReading: Hashable, Identifiable {
    /// Whether a limit decides how much room an account has: a model's own week only while Autopilot follows that model.
    static func counts(_ id: String, fableMode: Bool) -> Bool {
        !id.hasPrefix("model:") || (fableMode && id == "model:fable")
    }

    let id: String
    let name: String
    /// Percent left; nil when the limit wasn't read.
    let left: Int?
    let level: LimitLevel
    let resetsAt: Date?

    var value: String {
        switch level {
        case .out: "Out"
        case .unknown: "–"
        default: Remaining.text(left ?? 0)
        }
    }

    /// "Resets in 2h 14m", "Resets Thu 8:54 PM"; nil once it has.
    func resets(now: Date) -> String? {
        guard let resetsAt, resetsAt > now else { return nil }
        return "Resets \(Formatting.until(resetsAt, now: now))"
    }

    /// "Week, 59 percent left, resets Thursday".
    func spoken(now: Date) -> String {
        let state = switch level {
        case .out: "out"
        case .unknown: "not read"
        default: "\(left ?? 0) percent left"
        }
        guard let resetsAt, resetsAt > now else { return "\(name), \(state)" }
        return "\(name), \(state), resets \(Self.spokenWhen(resetsAt, now: now))"
    }

    static func spokenWhen(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds < 86_400 else { return date.formatted(.dateTime.weekday(.wide)) }
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        return "in " + Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    /// Drawn while nothing was read, so an account's rings keep their place.
    static let unread = [LimitReading(id: "seven_day", name: "Week", left: nil, level: .unknown, resetsAt: nil),
                         LimitReading(id: "five_hour", name: "5 hours", left: nil, level: .unknown, resetsAt: nil)]
}

extension RemoteAccount {
    /// Outermost ring first: the week, the 5 hours, then a model's own week.
    func readings(at now: Date, fableMode: Bool = false) -> [LimitReading] {
        let windows = usage?.windows ?? []
        guard !windows.isEmpty else { return LimitReading.unread }
        return windows.enumerated()
            .sorted { (Self.ringOrder($0.element), $0.offset) < (Self.ringOrder($1.element), $1.offset) }
            .map { reading($0.element, at: now, fableMode: fableMode) }
    }

    private static func ringOrder(_ window: UsageWindow) -> Int {
        switch window.id {
        case "seven_day": 0
        case "five_hour": 1
        default: window.id.hasPrefix("model:") ? 2 : 3
        }
    }

    private func reading(_ window: UsageWindow, at now: Date, fableMode: Bool) -> LimitReading {
        let left = Remaining.left(used: window.used(at: now.timeIntervalSince1970))
        return LimitReading(id: window.id, name: window.meterLabel, left: left, level: level(of: window, left: left, at: now, fableMode: fableMode),
                            resetsAt: window.resetDate)
    }

    /// Out is the Mac's planner's word where it gives one; the phone's own reading at the cut-off stands in for a Mac without
    /// a planner, and for a model's week, which the planner doesn't flag.
    private func level(of window: UsageWindow, left: Int, at now: Date, fableMode: Bool) -> LimitLevel {
        let model = window.id.hasPrefix("model:")
        if window.id == "model:fable", fableMode, fableOut(at: now) { return .out }
        if !model, limited(at: now), window.id == binding(at: now)?.id { return .out }
        let level = LimitLevel(left: left)
        if level == .out, !model, limited != nil, !limited(at: now) { return .near }
        return level
    }
}

/// What a row under an account's name says, and how loudly.
struct AccountStatus: Hashable {
    enum Tone: Hashable { case plain, warning, alarm }
    let text: String
    let tone: Tone
    /// Fixed only by signing in again on the Mac, which is what a row says instead.
    var needsSignIn = false

    /// A row's line: what to do where there is something to do.
    func row(mac: String) -> String { needsSignIn ? "Sign in on \(mac)" : text }
}

/// An account's limits, ready to draw.
struct AccountGauge: Identifiable, Hashable {
    let account: RemoteAccount
    let readings: [LimitReading]
    /// Out of room, or out of Fable while Autopilot follows it.
    let out: Bool
    /// When an out account has room again.
    let back: Date?
    /// When a reading that is no longer current was taken.
    let asOf: Date?
    let status: AccountStatus?
    /// The limit that runs out first: what the account really has. A model's own week counts only while Autopilot follows
    /// that model; otherwise the account still has room for the others.
    let tightest: LimitReading?

    var id: String { account.id }

    var read: Bool { readings.contains { $0.left != nil } }

    /// The trailing figure of a row: the tightest limit, or "Out".
    var headline: (text: String, level: LimitLevel) {
        if out { return ("Out", .out) }
        guard let tightest else { return ("–", .unknown) }
        return (tightest.value, tightest.level)
    }

    /// The tightest limit first, then the rest by how little is left, unread ones last: the order a hero's legend and
    /// VoiceOver go in, so the figure that binds is the one read first.
    var ordered: [LimitReading] {
        let rest = readings.filter { $0.id != tightest?.id }.enumerated()
            .sorted { ($0.element.left ?? 101, $0.offset) < ($1.element.left ?? 101, $1.offset) }.map(\.element)
        return (tightest.map { [$0] } ?? []) + rest
    }

    /// Where a reading's ring sits among the ones drawn, outermost 0; nil for one not drawn.
    func ring(of reading: LimitReading) -> Int? { rings.firstIndex { $0.id == reading.id } }

    /// Under the leading figure: when the account is back, or when the limit that binds resets.
    func leadDetail(now: Date) -> String? {
        if out, let back, back > now { return "Back \(Formatting.until(back, now: now))" }
        return tightest?.resets(now: now)
    }

    /// Under a row's name when nothing is wrong: when its tightest limit resets.
    func resetLine(now: Date) -> String? {
        guard let tightest, let at = tightest.resetsAt, at > now else { return nil }
        return "\(tightest.name) resets \(Formatting.until(at, now: now))"
    }

    init(_ account: RemoteAccount, now: Date, fableMode: Bool = false) {
        self.account = account
        readings = account.readings(at: now, fableMode: fableMode)
        let fableOut = account.fableOut(at: now)
        out = account.limited(at: now) || (fableMode && fableOut)
        let soonest = readings.filter { $0.level == .out }.compactMap(\.resetsAt).filter { $0 > now }.min()
        back = account.backAt.map(Date.init(timeIntervalSince1970:)).flatMap { $0 > now ? $0 : nil } ?? soonest
        asOf = account.staleSince(now: now)
        let counted = readings.filter { LimitReading.counts($0.id, fableMode: fableMode) }
        tightest = (counted.contains { $0.left != nil } ? counted : readings).compactMap { reading in reading.left.map { (reading, $0) } }
            .min { ($0.1, $0.0.resetsAt ?? .distantFuture) < ($1.1, $1.0.resetsAt ?? .distantFuture) }?.0
        status = Self.status(account, back: back, asOf: asOf, fableOut: fableOut, fableMode: fableMode, now: now)
    }

    private static func status(_ account: RemoteAccount, back: Date?, asOf: Date?, fableOut: Bool, fableMode: Bool, now: Date) -> AccountStatus? {
        if let issue = account.issue, let said = RotationText.issue(issue, now: now) {
            let signIn = said.alarm && [.signedOut, .signIn, .replaced, .signInEnds].contains(issue.kind)
            return AccountStatus(text: said.text, tone: said.alarm ? .alarm : .warning, needsSignIn: signIn)
        }
        if account.limited(at: now) {
            return AccountStatus(text: back.map { "Back \(Formatting.until($0, now: now))" } ?? "Out until it resets", tone: .plain)
        }
        if fableOut {
            let text = "Fable out" + (account.backAt.map { ", back \(Formatting.until(Date(timeIntervalSince1970: $0), now: now))" } ?? "")
            return AccountStatus(text: text, tone: fableMode ? .warning : .plain)
        }
        if let asOf { return AccountStatus(text: "As of \(Formatting.at(asOf, now: now))", tone: .plain) }
        return nil
    }
}

extension AccountGauge {
    /// At most three, as the widget draws them; the legend still names every limit.
    var rings: [LimitRings.Ring] {
        readings.prefix(3).map { LimitRings.Ring(id: $0.id, left: $0.left.map(Double.init), level: $0.level) }
    }

    func spoken(now: Date, hero: Bool) -> String {
        var parts = [account.name]
        if let plan = RotationText.plan(account) { parts.append("\(plan) plan") }
        if account.active { parts.append("in use") }
        if out { parts.append("out") }
        if let status, !hero || status.tone != .plain { parts.append(status.text) }
        if read { parts += ordered.map { $0.spoken(now: now) } } else { parts.append("limits not read") }
        if hero, let back, out, back > now { parts.append("back \(LimitReading.spokenWhen(back, now: now))") }
        return parts.joined(separator: ", ")
    }
}

/// One provider's accounts: the one in use as the hero, the rest as rows.
struct ProviderBoard: Identifiable, Hashable {
    let provider: AgentProvider
    let hero: AccountGauge?
    /// The ones that need signing in first, so a problem is never below the fold, then most room, then the ones that
    /// are out by who is back soonest.
    let others: [AccountGauge]
    let room: UsageOutlook.Room?

    var id: AgentProvider { provider }

    static func boards(_ accounts: [RemoteAccount], rooms: [UsageOutlook.Room] = [], fableMode: Bool = false, now: Date) -> [ProviderBoard] {
        AgentProvider.allCases.compactMap { provider in
            let gauges = accounts.filter { $0.provider == provider }.map { AccountGauge($0, now: now, fableMode: fableMode) }
            guard !gauges.isEmpty else { return nil }
            let hero = gauges.first { $0.account.active }
            let others = gauges.filter { $0.id != hero?.id }.sorted(by: order)
            return ProviderBoard(provider: provider, hero: hero, others: others,
                                 room: rooms.first { $0.provider == provider && $0.accounts > 1 })
        }
    }

    private static func order(_ lhs: AccountGauge, _ rhs: AccountGauge) -> Bool {
        func group(_ gauge: AccountGauge) -> Int {
            if gauge.status?.tone == .alarm || !gauge.account.ready { return 0 }
            return gauge.out ? 2 : 1
        }
        let (left, right) = (group(lhs), group(rhs))
        if left != right { return left < right }
        switch left {
        case 1:
            let (a, b) = (lhs.tightest?.left ?? -1, rhs.tightest?.left ?? -1)
            return a != b ? a > b : lhs.account.name < rhs.account.name
        case 2: return (lhs.back ?? .distantFuture, lhs.account.name) < (rhs.back ?? .distantFuture, rhs.account.name)
        default: return lhs.account.name < rhs.account.name
        }
    }

    /// The week left across a provider's accounts, as the Mac weighs it: by plan size, so a 20x account counts as four 5x ones.
    struct Pool: Hashable {
        let left: Int
        let level: LimitLevel
        let title: String
        let detail: String?
    }

    static func pool(_ room: UsageOutlook.Room, now: Date) -> Pool {
        var detail: String?
        if let runsOut = room.runsOut, runsOut > now.timeIntervalSince1970 {
            let date = Date(timeIntervalSince1970: runsOut)
            let day = Calendar.current.isDate(date, inSameDayAs: now) ? "today" : date.formatted(.dateTime.weekday(.wide))
            detail = "Runs out \(day)"
        }
        return Pool(left: room.weeklyLeft, level: LimitLevel(left: room.weeklyLeft), title: "Week across \(room.accounts) accounts", detail: detail)
    }
}

extension UsageWindow {
    /// "Week", "5 hours", "Fable": what a ring is called beside it.
    var meterLabel: String {
        switch id {
        case "five_hour": "5 hours"
        case "seven_day": "Week"
        default: label.replacingOccurrences(of: "Weekly ", with: "")
        }
    }
}

extension String {
    /// "In 2h 14m" from "in 2h 14m".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
