#if DEBUG
import Foundation
import SideAProtocol

/// `--demo-accounts one|many|out|work-out|unknown|off`: the demo's Accounts tab in the states a sample Mac rarely sits in,
/// for screenshots of each. `work-out`: the login in use is out while another has room. `--mac-state` covers a computer
/// out of reach.
enum DemoAccounts {
    static func apply(to model: AppModel, data: DemoData, now: Date) {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--demo-accounts"), index + 1 < arguments.count else { return }
        let t = now.timeIntervalSince1970
        switch arguments[index + 1] {
        case "one":
            model.accounts.replace(data.accounts.filter { $0.id == "work" })
            stopWaiting(model, now: now)
            model.tools.showDemoRotation(AutopilotState(enabled: true, answersRecommended: false, held: [], next: [], swapAt: 95, followFable: true,
                                                        fableMode: false).continuing(true), outlook: nil)
        case "many":
            let accounts = data.accounts + more(t: t, now: now)
            model.accounts.replace(accounts)
            let rotation = data.rotation
            model.tools.showDemoRotation(AutopilotState(enabled: true, pending: rotation.pending, decisions: rotation.decisions, answersRecommended: false,
                                                        held: rotation.held, next: [NextMove(id: "work", from: "Work", to: "Personal", atPercent: 95, minutes: 40),
                                                                                    NextMove(id: "team", from: "Team", to: "Lab", atPercent: 95, minutes: 150)],
                                                        waiting: rotation.waiting, swapAt: 95, followFable: true, fableMode: false).continuing(true),
                                         outlook: UsageOutlook(rooms: [room(.claude, accounts, now: now, runsOut: t + 3 * 86_400), room(.codex, accounts, now: now)]))
        case "out":
            let accounts = data.accounts.map { account in
                switch account.id {
                case "work":
                    account.reading([("five_hour", 100, t + 38 * 60), ("seven_day", 71, t + 4 * 86_400), ("model:fable", 63, t + 4 * 86_400)],
                                    limited: true, backAt: t + 38 * 60)
                case "personal":
                    account.reading([("five_hour", 34, t + 3 * 3600), ("seven_day", 100, t + 86_400 + 5 * 3600)], limited: true, backAt: t + 86_400 + 5 * 3600)
                default: account
                }
            }
            model.accounts.replace(accounts)
            var sessions = model.sessions.sessions
            for index in sessions.indices where sessions[index].accountName == "Work" && sessions[index].limit == nil {
                sessions[index].limit = SessionLimit(window: "five_hour", accountID: "work", until: t + 38 * 60)
            }
            model.sessions.replace(sessions, finished: [:], now: now)
            model.tools.showDemoRotation(AutopilotState(enabled: true, decisions: [
                AutopilotDecision(id: "o1", at: t - 6 * 60, kind: .stuck, title: "All Claude accounts are out", reason: "Work back at the 5-hour reset", from: "Work"),
            ] + data.rotation.decisions, answersRecommended: false, held: [], next: [NextMove(id: "work", from: "Work", to: nil, atPercent: 95)],
                waiting: WaitingSummary(account: "Work", at: t + 38 * 60), swapAt: 95, followFable: true, fableMode: false).continuing(true),
                                         outlook: UsageOutlook(rooms: [room(.claude, accounts, now: now)]))
        case "work-out":
            model.accounts.replace(data.accounts.map { account in
                account.id == "work" ? account.reading([("five_hour", 100, t + 38 * 60), ("seven_day", 71, t + 4 * 86_400)], limited: true,
                                                       backAt: t + 38 * 60) : account
            })
        case "unknown":
            model.accounts.replace(data.accounts.map { account in
                switch account.id {
                case "team":
                    RemoteAccount(id: account.id, name: account.name, email: account.email, provider: account.provider, ready: true, active: true,
                                  sessions: account.sessions, priority: account.priority, allowAuto: true, limited: false, fableOut: false,
                                  issue: AccountIssue(kind: .offline))
                case "work":
                    RemoteAccount(id: account.id, name: account.name, email: account.email, provider: account.provider, ready: true, active: true,
                                  usage: account.usage.map { AccountUsage(windows: $0.windows, stale: true, capacity: $0.capacity) }, readAt: t - 50 * 60,
                                  sessions: account.sessions, priority: account.priority, allowAuto: true, limited: false, fableOut: false)
                default: account
                }
            })
        case "off":
            let rotation = data.rotation
            model.tools.showDemoRotation(AutopilotState(enabled: false, decisions: rotation.decisions, answersRecommended: false, swapAt: 95,
                                                        followFable: true, fableMode: false).continuing(true), outlook: data.outlook)
        default:
            break
        }
    }

    /// The Mac's `PoolRoom` sum, each account weighted by its plan size, so a demo's pooled figures follow its own accounts.
    static func room(_ provider: AgentProvider, _ accounts: [RemoteAccount], now: Date, runsOut: Double? = nil) -> UsageOutlook.Room {
        let at = now.timeIntervalSince1970
        let read = accounts.filter { $0.provider == provider }.compactMap { account in account.usage.map { (account, $0) } }
        let size = { (usage: AccountUsage) in max(usage.capacity ?? 1, 0.01) }
        let total = max(read.reduce(0) { $0 + size($1.1) }, 0.01)
        func left(_ id: String) -> Int {
            let sum = read.reduce(0) { sum, item in
                sum + size(item.1) * (100 - min(max(item.1.windows.first { $0.id == id }?.used(at: at) ?? 0, 0), 100))
            }
            return Int((sum / total).rounded())
        }
        return UsageOutlook.Room(provider: provider, accounts: read.count, weeklyLeft: left("seven_day"), fiveHourLeft: left("five_hour"),
                                 limited: read.filter { $0.0.limited(at: now) }.count, runsOut: runsOut)
    }

    private static func stopWaiting(_ model: AppModel, now: Date) {
        model.sessions.replace(model.sessions.sessions.map { session in
            var session = session
            session.limit = nil
            return session
        }, finished: [:], now: now)
    }

    private static func more(t: Double, now: Date) -> [RemoteAccount] {
        func usage(_ five: Double, _ week: Double, capacity: Double? = nil) -> AccountUsage {
            AccountUsage(windows: [UsageWindow(id: "five_hour", label: "5-hour", percent: five, resetsAt: t + 3 * 3600),
                                   UsageWindow(id: "seven_day", label: "Weekly", percent: week, resetsAt: t + 5 * 86_400)], capacity: capacity)
        }
        return [
            RemoteAccount(id: "side", name: "Side Project", email: "alex@side.example", provider: .claude, ready: true, usage: usage(5, 33, capacity: 5),
                          readAt: t - 120, priority: .normal, allowAuto: true, limited: false, fableOut: false),
            RemoteAccount(id: "client", name: "Client", email: "alex@client.example", provider: .claude, ready: true, usage: usage(20, 88),
                          readAt: t - 180, priority: .normal, allowAuto: true, limited: false, fableOut: false),
            RemoteAccount(id: "research", name: "Research", email: "alex@research.example", provider: .claude, ready: false,
                          priority: .normal, allowAuto: true, issue: AccountIssue(kind: .signIn)),
            RemoteAccount(id: "lab", name: "Lab", email: "alex@lab.example", provider: .codex, ready: true, usage: usage(0, 12),
                          readAt: t - 60, priority: .normal, allowAuto: true, limited: false, fableOut: false),
        ]
    }
}

private extension RemoteAccount {
    func reading(_ windows: [(id: String, used: Double, resets: Double)], limited: Bool, backAt: Double) -> RemoteAccount {
        let labels = ["five_hour": "5-hour", "seven_day": "Weekly", "model:fable": "Weekly Fable"]
        let usage = AccountUsage(windows: windows.map { UsageWindow(id: $0.id, label: labels[$0.id] ?? $0.id, percent: $0.used, resetsAt: $0.resets) },
                                 capacity: self.usage?.capacity)
        return RemoteAccount(id: id, name: name, email: email, provider: provider, ready: ready, active: active, usage: usage, readAt: readAt,
                             sessions: sessions, priority: priority, allowAuto: allowAuto, limited: limited, fableOut: fableOut, backAt: backAt, issue: issue)
    }
}
#endif
