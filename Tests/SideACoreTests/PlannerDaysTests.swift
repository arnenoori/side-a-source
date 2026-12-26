import Foundation
@testable import SideACore
import SideAProtocol
import Testing

/// Two weeks of work over the Planner, planned as `AccountStore.steer` does each minute, to count how often it moves
/// logins. Every move makes Claude Code ask each session which account to continue on, so fewer is the point. Nothing here
/// is random: the same days run each time.
struct PlannerDays {
    struct Plan {
        var id: String
        var fiveHour = false
        var capacity = 20.0
        var priority: AccountPriority?
        var weekly = 0.0
        /// Days until the week resets.
        var resets = 7.0
    }
    struct Slot {
        var account: String
        /// What its sessions run; nil while that isn't known.
        var model: String? = "opus"
        /// Pro-plan percent of a week per hour of work.
        var burn = 40.0
        var movedAt: Double?
    }
    /// Sessions of one project, open during `hours`: always on `account`, or with nil on the account new commands use, where
    /// Autopilot treats them as any other. Either way they join the slot that login is in.
    struct Project {
        var account: String?
        var folder: String
        var hours = 9..<19
        var burn = 20.0
    }
    struct Outcome: CustomStringConvertible {
        var moves = 0
        /// Those of them that moved the project's sessions.
        var projectMoves = 0
        /// New commands sent elsewhere while no session had to move.
        var commands = 0
        /// Minutes of work lost on a full account.
        var stopped = 0
        /// The same for the project's own sessions.
        var waited = 0
        var trail: [String] = []
        var description: String { "\(moves) moves, \(commands) for new commands, \(stopped) min stopped" }
    }
    /// One account as the days go by.
    private struct State {
        var plan = Plan(id: ""), account = Account(id: "", name: "", ready: true, allowAuto: true)
        var weekly = 0.0, weekReset = 0.0, five = 0.0, fiveReset: Double?, fable = 0.0
        var reading: AccountUsage?, readAt = -1e9

        mutating func reset(now: Double) {
            if weekReset <= now { weekReset += 7 * 86_400; weekly = 0; fable = 0 }
            if let reset = fiveReset, reset <= now { fiveReset = nil; five = 0 }
        }

        /// A minute of work, or false when a limit stops it.
        mutating func work(_ slot: Slot, now: Double) -> Bool {
            let used = slot.burn / 60 / plan.capacity, runsFable = slot.model == "fable"
            guard weekly < 100, five < 100, !runsFable || fable < 100 else { return false }
            weekly += used
            if runsFable { fable += 2 * used }
            if plan.fiveHour {
                five += used * 8
                fiveReset = fiveReset ?? now + 5 * 3600
            }
            return true
        }

        mutating func read(now: Double) {
            var windows = [UsageWindow(id: "seven_day", label: "Weekly", percent: weekly, resetsAt: weekReset),
                           UsageWindow(id: "model:fable", label: "Weekly Fable", percent: fable, resetsAt: weekReset)]
            if plan.fiveHour { windows.append(UsageWindow(id: "five_hour", label: "5-hour", percent: five, resetsAt: fiveReset ?? now - 1)) }
            reading = AccountUsage(windows: windows, capacity: plan.capacity)
            readAt = now
        }
    }

    var plans: [Plan]
    var slots: [Slot]
    /// The account new commands use; a slot's when nil, which the selector then follows.
    var selector: String?
    var full = Configuration.defaultMoveAt
    var days = 14
    var hours = 9..<19
    /// Newest session on the Mac runs Fable.
    var fableMode = false
    /// At noon every day no reading of the accounts in use is known for ten minutes, as after a restart while the usage
    /// endpoint refuses to answer.
    var gaps = false
    var project: Project?

    func run() -> Outcome {
        let start = 1_000_000_000.0
        let accounts = plans.map { Account(id: $0.id, name: $0.id, ready: true, allowAuto: true, priority: $0.priority) }
        var state: [String: State] = [:]
        for (plan, account) in zip(plans, accounts) {
            state[plan.id] = State(plan: plan, account: account, weekly: plan.weekly, weekReset: start + plan.resets * 86_400)
        }
        let account = { (id: String) in accounts.first { $0.id == id } ?? State().account }
        var slots = slots, current = selector ?? slots[0].account
        var outcome = Outcome(), commandsMovedAt: Double?
        let choices = project.flatMap { project in
            ProjectAccounts.repository(of: project.folder).flatMap { ProjectAccounts.choosing(project.account, for: $0, in: nil) }
        }
        // Read from the disk once for each account the project's slot is on.
        var stays: [String: Bool] = [:]
        // The slot of the project's own sessions, by its place in `slots`, while they are open.
        var joined: Int?

        for minute in 0..<(days * 1440) {
            let now = start + Double(minute) * 60, hour = minute / 60 % 24, day = minute / 1440
            for id in state.keys { state[id, default: State()].reset(now: now) }
            let working = hours.contains(hour)
            var hits: Set<String> = []
            if working {
                for slot in slots where slot.burn > 0 && !state[slot.account, default: State()].work(slot, now: now) {
                    outcome.stopped += 1
                    hits.insert(slot.account)
                }
            }
            if let project, working, project.hours.contains(hour) {
                let index = joined ?? slots.firstIndex { $0.account == project.account ?? current } ?? slots.count
                // A slot only they use does no work of its own.
                if index == slots.count { slots.append(Slot(account: project.account ?? current, burn: 0)) }
                joined = index
                let id = slots[index].account
                if !state[id, default: State()].work(Slot(account: id, burn: project.burn), now: now) {
                    hits.insert(id)
                    outcome.waited += 1
                }
            } else if joined != nil {
                joined = nil
                slots.removeAll { $0.burn == 0 }
            }
            let busy = Set(slots.map(\.account))
            for (id, value) in state where now - value.readAt >= (hits.contains(id) ? 0 : busy.contains(id) ? 180 : 600) {
                state[id, default: State()].read(now: now)
            }
            guard working else { continue }
            var plain = state.compactMapValues(\.reading)
            if gaps, minute % 1440 >= 720, minute % 1440 < 730 { for id in busy { plain[id] = nil } }
            let following = fableMode ? plain.compactMapValues { $0.forFable(now: now) } : plain

            for index in slots.indices {
                let id = slots[index].account, taken = Set(slots.map(\.account))
                if index == joined, let project {
                    let kept = stays[id] ?? !ProjectAccounts.kept(slots: ["slot": id], folders: ["slot": [project.folder]], choices: choices, accounts: accounts).isEmpty
                    stays[id] = kept
                    if kept { continue }
                }
                guard !Planner.awaitsReading(account(id), usage: plain[id], health: nil) else { continue }
                let usage = Planner.planned(for: id, needsFable: Planner.needsFable([slots[index].model]), fableHit: false, plain: plain, following: following,
                                            full: full, now: now)
                let free = accounts.filter { $0.id == id || !taken.contains($0.id) }
                guard let to = Planner.best(free, usage: usage, active: id, full: full, now: now), to != id,
                      !Planner.priorityMoveWaits(from: account(id), to: account(to), usage: usage[id], movedAt: slots[index].movedAt, full: full, now: now)
                else { continue }
                if index == joined { outcome.projectMoves += 1 }
                slots[index].account = to
                slots[index].movedAt = now
                outcome.moves += 1
                outcome.trail.append("d\(day) \(hour)h \(id)→\(to)")
                if current == id { current = to }
            }
            guard !Planner.awaitsReading(account(current), usage: plain[current], health: nil) else { continue }
            if let to = Planner.newCommands(from: current, among: accounts, usage: following, busy: Set(slots.map(\.account)), full: full, now: now),
               !Planner.priorityMoveWaits(from: account(current), to: account(to), usage: following[current], movedAt: commandsMovedAt, full: full, now: now) {
                outcome.commands += 1
                outcome.trail.append("d\(day) \(hour)h commands \(current)→\(to)")
                current = to
                commandsMovedAt = now
            }
        }
        return outcome
    }
}

private typealias Plan = PlannerDays.Plan
private typealias Slot = PlannerDays.Slot

/// `before` is how often 0.5.76's Planner moved over the same days, `most` how often this one may, moves for new commands included.
let plannerDays: [(name: String, before: Int, most: Int, days: PlannerDays)] = [
    ("one login, three plans without a 5-hour limit", 2, 2,
     PlannerDays(plans: [Plan(id: "a", weekly: 30, resets: 5), Plan(id: "b", weekly: 60, resets: 2), Plan(id: "c", resets: 6)], slots: [Slot(account: "a")])),
    ("one login, three plans with a 5-hour limit", 42, 42,
     PlannerDays(plans: [Plan(id: "a", fiveHour: true, capacity: 5, resets: 5), Plan(id: "b", fiveHour: true, capacity: 5, resets: 2),
                         Plan(id: "c", fiveHour: true, capacity: 5, resets: 6)], slots: [Slot(account: "a", burn: 20)])),
    ("one login, mixed plans, starting on one with a 5-hour limit", 2, 1,
     PlannerDays(plans: [Plan(id: "a", fiveHour: true, capacity: 5, resets: 3), Plan(id: "b", fiveHour: true, capacity: 5, resets: 2), Plan(id: "c", resets: 6)],
                 slots: [Slot(account: "a", burn: 25)])),
    ("one login, a First plan with a 5-hour limit beside one without", 43, 23,
     PlannerDays(plans: [Plan(id: "a", fiveHour: true, capacity: 5, priority: .first, resets: 3), Plan(id: "b", resets: 6)], slots: [Slot(account: "a", burn: 25)])),
    ("one login, a Last plan that waits for one with a 5-hour limit", 43, 43,
     PlannerDays(plans: [Plan(id: "a", fiveHour: true, capacity: 5, resets: 3), Plan(id: "b", priority: .last, resets: 6)], slots: [Slot(account: "a", burn: 25)])),
    ("two logins, five mixed plans", 6, 4,
     PlannerDays(plans: [Plan(id: "a", weekly: 20, resets: 4), Plan(id: "b", fiveHour: true, capacity: 5, resets: 2), Plan(id: "c", weekly: 70, resets: 3),
                         Plan(id: "d", fiveHour: true, capacity: 5, resets: 5), Plan(id: "e", resets: 6)],
                 slots: [Slot(account: "b"), Slot(account: "d", burn: 20)])),
    ("three logins, new commands on a fourth plan", 10, 11,
     PlannerDays(plans: [Plan(id: "a", weekly: 20, resets: 4), Plan(id: "b", weekly: 50, resets: 2), Plan(id: "c", weekly: 70, resets: 3),
                         Plan(id: "d", fiveHour: true, capacity: 5, weekly: 90, resets: 5), Plan(id: "e", fiveHour: true, capacity: 5, resets: 6)],
                 slots: [Slot(account: "a"), Slot(account: "b", burn: 20), Slot(account: "c", burn: 10)], selector: "d")),
    ("two logins, one on Fable, one not yet known", 8, 9,
     PlannerDays(plans: [Plan(id: "a", resets: 4), Plan(id: "b", weekly: 55, resets: 5), Plan(id: "c", weekly: 10, resets: 6), Plan(id: "d", resets: 3)],
                 slots: [Slot(account: "a", model: "fable"), Slot(account: "b", model: nil)], fableMode: true)),
    ("readings missing every noon", 140, 0,
     PlannerDays(plans: [Plan(id: "a", resets: 5), Plan(id: "b", weekly: 40, resets: 2), Plan(id: "c", resets: 6)], slots: [Slot(account: "a", burn: 20)], gaps: true)),
    ("every plan nearly out for the week", 6, 6,
     PlannerDays(plans: [Plan(id: "a", weekly: 90, resets: 3), Plan(id: "b", weekly: 91, resets: 1), Plan(id: "c", weekly: 95, resets: 2), Plan(id: "d", weekly: 92, resets: 4)],
                 slots: [Slot(account: "a")])),
    ("Move at 60 with mixed plans", 3, 3,
     PlannerDays(plans: [Plan(id: "a", resets: 4), Plan(id: "b", fiveHour: true, capacity: 5, resets: 2), Plan(id: "c", resets: 6)], slots: [Slot(account: "b")], full: 60)),
]

@Test func autopilotMovesNoMoreThanItsWorkNeeds() {
    for (name, before, most, days) in plannerDays {
        let outcome = days.run()
        #expect(outcome.moves <= before, "\(name): \(outcome.trail)")
        #expect(outcome.moves + outcome.commands <= most, "\(name): \(outcome.trail)")
    }
}

@Test func anAccountWithoutAFiveHourLimitIsLeftOnlyWhenItsWeekIsSpent() {
    let start = 1_000_000_000.0
    let accounts = ["a", "b", "c"].map { Account(id: $0, name: $0, ready: true, allowAuto: true) }
    for percent in stride(from: 0.0, through: 100, by: 1) {
        // The others look better in every way: empty, and one's week lapses in an hour.
        let usage = ["a": week(percent, resets: start + 5 * 86_400), "b": week(0, resets: start + 3600), "c": week(0, resets: start + 6 * 86_400)]
        #expect(Planner.best(accounts, usage: usage, active: "a", full: 97, now: start) == (percent < 97 ? "a" : "b"), "\(percent)%")
    }
}

private func week(_ percent: Double, resets: Double?, five: (Double, Double)? = nil, capacity: Double = 20) -> AccountUsage {
    AccountUsage(windows: [UsageWindow(id: "seven_day", label: "Weekly", percent: percent, resetsAt: resets)]
        + (five.map { [UsageWindow(id: "five_hour", label: "5-hour", percent: $0.0, resetsAt: $0.1)] } ?? []), capacity: capacity)
}

private func library(_ ids: String..., priority: [String: AccountPriority] = [:]) -> [Account] {
    ids.map { Account(id: $0, name: $0, ready: true, allowAuto: true, priority: priority[$0]) }
}

@Test func aNeededMoveGoesToAnAccountThatLasts() {
    let now = 1_000_000.0
    let accounts = library("full", "short", "long")
    // The 5-hour plan's week resets sooner, but it would fill within hours.
    var usage = ["full": week(98, resets: now + 9000), "short": week(20, resets: now + 5000, five: (0, now + 4000)), "long": week(40, resets: now + 80_000)]
    #expect(Planner.best(accounts, usage: usage, active: "full", full: 97, now: now) == "long")
    // With its week nearly gone it no longer lasts longer.
    usage["long"] = week(89, resets: now + 80_000, capacity: 1)
    #expect(Planner.best(accounts, usage: usage, active: "full", full: 97, now: now) == "short")
    // Nothing below the switch target: the most room is the fewest moves.
    usage = ["full": week(98, resets: now + 9000), "short": week(95, resets: now + 100), "long": week(91, resets: now + 80_000)]
    #expect(Planner.best(accounts, usage: usage, active: "full", full: 97, now: now) == "long")
}

@Test func aFirstAccountIsWorthAMoveOnlyWithRealRoom() {
    let now = 1_000_000.0
    let accounts = library("first", "normal", "last", priority: ["first": .first, "last": .last])
    let active = week(10, resets: now + 9000)
    for (five, weekly, moves) in [(0.0, 0.0, true), (50, 75, true), (51, 0, false), (0, 76, false)] {
        let usage = ["first": week(weekly, resets: now + 9000, five: (five, now + 900)), "normal": active, "last": active]
        #expect(Planner.best(accounts, usage: usage, active: "normal", full: 97, now: now) == (moves ? "first" : "normal"), "\(five) \(weekly)")
        // The pool places new work and moves none.
        #expect(Planner.best(accounts, usage: usage, active: "normal", full: 97, now: now, moves: false) == "first")
        // A Last account is left for any other with room, and First is still first once a move is needed.
        #expect(Planner.best(accounts, usage: usage, active: "last", full: 97, now: now) == "first")
        #expect(Planner.best(accounts, usage: usage, active: nil, full: 97, now: now) == "first")
    }
}

@Test func newCommandsJoinTheAccountInUse() {
    let now = 1_000_000.0
    let accounts = library("full", "used", "free")
    let full = week(98, resets: now + 9000)
    var usage = ["full": full, "used": week(50, resets: now + 9000), "free": week(0, resets: now + 5000)]
    #expect(Planner.newCommands(from: "full", among: accounts, usage: usage, busy: ["used"], full: 97, now: now) == "used")
    // One with a 5-hour limit fills sooner with two on it.
    usage["used"] = week(50, resets: now + 9000, five: (10, now + 900))
    #expect(Planner.newCommands(from: "full", among: accounts, usage: usage, busy: ["used"], full: 97, now: now) == "free")
    // Room left, or its own sessions still running there: nothing moves.
    usage["full"] = week(96, resets: now + 9000)
    #expect(Planner.newCommands(from: "full", among: accounts, usage: usage, busy: ["used"], full: 97, now: now) == nil)
    let spare = library("full", "free", priority: ["full": .last])
    #expect(Planner.newCommands(from: "full", among: spare, usage: usage, busy: ["full"], full: 97, now: now) == "free", "a Last account is left at once")
    let first = library("full", "free", priority: ["free": .first])
    #expect(Planner.newCommands(from: "full", among: first, usage: usage, busy: [], full: 97, now: now) == "free")
    #expect(Planner.newCommands(from: "full", among: first, usage: usage, busy: ["full"], full: 97, now: now) == nil)
}

@Test func newCommandsLeaveALoginAProjectKeepsBeforeItIsFull() {
    let now = 1_000_000.0, accounts = library("work", "other", "spare")
    var usage = ["work": week(60, resets: now + 9000), "other": week(99, resets: now + 9000), "spare": week(0, resets: now + 9000)]
    let pick = { (from: String) in Planner.newCommands(from: from, among: accounts, usage: usage, busy: ["work"], kept: ["work"], full: 97, now: now) }
    // Never onto it, though it is the one in use, and off it once little is left; with room they stay where they are.
    #expect(pick("other") == "spare" && pick("work") == nil)
    usage["work"] = week(94, resets: now + 9000)
    #expect(pick("work") == "spare")
    usage["spare"] = week(99, resets: now + 9000)
    #expect(pick("work") == nil, "nowhere to go")
    // A Last account may bill, so it waits until the kept one is out.
    let paid = library("work", "paid", priority: ["paid": .last])
    for (percent, to) in [(80.0, nil), (98, "paid")] as [(Double, String?)] {
        let usage = ["work": week(percent, resets: now + 9000), "paid": week(0, resets: now + 9000)]
        #expect(Planner.newCommands(from: "work", among: paid, usage: usage, busy: ["work"], kept: ["work"], full: 97, now: now) == to)
    }
}

@Test func noReadingIsNoLimit() {
    let account = library("a")[0]
    var stale = week(10, resets: nil)
    stale.stale = true
    #expect(Planner.awaitsReading(account, usage: nil, health: nil))
    #expect(Planner.awaitsReading(account, usage: nil, health: .offline))
    #expect(Planner.awaitsReading(account, usage: stale, health: nil))
    #expect(!Planner.awaitsReading(account, usage: week(100, resets: 9), health: nil))
    #expect(!Planner.awaitsReading(account, usage: stale, health: .signIn()))
}

@Test func sessionsOfAnUnknownModelStayOnPlainRoom() {
    let now = 1_000_000.0
    var spent = week(20, resets: now + 9000)
    spent.windows.append(UsageWindow(id: "model:fable", label: "Weekly Fable", percent: 100, resetsAt: now + 9000))
    let plain = ["a": spent], fable = plain.compactMapValues { $0.forFable(now: now) }
    let room = { (needs: Bool?, hit: Bool, usage: [String: AccountUsage]) in
        Planner.planned(for: "a", needsFable: needs, fableHit: hit, plain: usage, following: fable, full: 97, now: now)["a"]
            .map { Planner.hasHeadroom($0, full: 97, now: now) } == true
    }
    #expect(room(false, false, plain) && !room(true, false, plain))
    #expect(room(nil, false, plain) && !room(nil, true, plain))
}

@Test func aReadingLeftFromBeforeATradeIsNotTheNewAccounts() {
    let now = 1_000_000.0, reset = now + 90_000
    let left = [UsageWindow(id: "seven_day", label: "Weekly", percent: 97, resetsAt: reset)]
    let others = [week(98, resets: reset)]
    #expect(Planner.belongsElsewhere(left, known: week(0, resets: nil), others: others, now: now))
    #expect(Planner.belongsElsewhere(left, known: nil, others: others, now: now))
    #expect(!Planner.belongsElsewhere(left, known: nil, now: now))
    #expect(!Planner.belongsElsewhere([UsageWindow(id: "seven_day", label: "Weekly", percent: 3, resetsAt: reset)], known: nil, others: others, now: now))
    // Weeks that reset together, and another 5-hour window: its own.
    let five = [UsageWindow(id: "five_hour", label: "5-hour", percent: 98, resetsAt: now + 900)] + left
    #expect(!Planner.belongsElsewhere(five, known: nil, others: [week(98, resets: reset, five: (10, now + 9000))], now: now))
    #expect(Planner.belongsElsewhere(five, known: nil, others: [week(98, resets: reset, five: (98, now + 900))], now: now))
    // Its own running week decides.
    #expect(!Planner.belongsElsewhere(left, known: week(90, resets: reset), others: others, now: now))
    #expect(Planner.belongsElsewhere(left, known: week(1, resets: reset + 7200), others: [], now: now))
}

@Test func aProjectOnOneAccountNeverMovesAndCostsNoMoves() throws {
    let disk = try RepositoryLayout()
    let folder = try disk.repository("app")
    var automatic = 0, chosen = 0
    for (name, _, _, var days) in plannerDays {
        days.days = 7
        for hours in [days.hours, 13..<16] {
            var with = days
            with.project = .init(folder: folder, hours: hours)
            let left = with.run()
            for plan in days.plans {
                with.project = .init(account: plan.id, folder: folder, hours: hours)
                let outcome = with.run()
                #expect(outcome.projectMoves == 0, "\(name), \(plan.id): \(outcome.trail)")
                automatic += left.moves
                chosen += outcome.moves
                // Open all day on an account nothing else began on, it only takes that account out of the others' reach.
                guard hours == days.hours, days.selector != plan.id, !days.slots.contains(where: { $0.account == plan.id }) else { continue }
                var others = days
                others.plans.removeAll { $0.id == plan.id }
                let alone = others.run()
                #expect(outcome.moves == alone.moves, "\(name), \(plan.id): \(outcome.trail) instead of \(alone.trail)")
            }
        }
    }
    // The same sessions left on Automatic are moved with the rest.
    #expect(chosen < automatic, "\(chosen) moves instead of \(automatic)")
}

@Test func fableInAKeptProjectSaysNothingAboutOtherSessions() {
    let models: [String: [String?]] = ["mac": ["claude-opus-5"], "b": ["claude-fable-5", "claude-opus-5"], "c": [nil]]
    #expect(Planner.onlyKeptRunFable(models, kept: ["b"]))
    #expect(!Planner.onlyKeptRunFable(models, kept: ["mac"]))
    #expect(!Planner.onlyKeptRunFable(models, kept: []))
    #expect(!Planner.onlyKeptRunFable(models.merging(["c": ["claude-fable-5"]]) { $1 }, kept: ["b"]))
    #expect(!Planner.onlyKeptRunFable(["mac": ["claude-opus-5"]], kept: ["mac"]))
}
