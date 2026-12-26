import Foundation
@testable import SideACore
import SideAProtocol
import Testing

private func reading(_ percent: Double, reset: Double? = 200, stale: Bool = false) -> AccountUsage {
    AccountUsage(windows: [
        UsageWindow(id: "five_hour", label: "5-hour", percent: percent, resetsAt: reset),
        UsageWindow(id: "seven_day", label: "Weekly", percent: percent, resetsAt: reset),
    ], stale: stale, capacity: 5)
}

@Test func plannerEligibilityAndPriorityAgreeWithBoundaryMatrix() {
    let thresholds: [Double] = [0, 50, 51, 89, 90, 94, 95, 100]
    for percent in thresholds {
        for mask in 0..<16 {
            var alex = Account(id: "alex", name: "alex", ready: mask & 1 == 0, allowAuto: mask & 2 == 0)
            alex.priority = .first
            let you = Account(id: "you", name: "you", ready: true, allowAuto: true)
            let health: [String: LoginHealth] = mask & 4 == 0 ? [:] : ["alex": .signIn(replacedBy: "test")]
            let usage = ["alex": reading(percent, stale: mask & 8 != 0), "you": reading(94)]
            let picked = Planner.best([you, alex], usage: usage, health: health, active: you.id, full: 95, now: 100)
            #expect(picked == (mask == 0 && percent <= 50 ? alex.id : you.id), "percent \(percent), flags \(mask)")
        }
    }
}

@Test func plannerHoldsItsTierAndBoundsDwellAndQuota() {
    let alex = Account(id: "alex", name: "alex", ready: true, allowAuto: true)
    var you = Account(id: "you", name: "you", ready: true, allowAuto: true)
    StateExplorer.fuzz({ () }, seeds: [1, 13, 97], steps: 96, event: { $0.index(401) - 200 }) { _, raw, trace in
        let value = reading(Double(raw))
        let window = value.weekly
        #expect(window?.percent == Double(min(100, max(raw, 0))), trace)
        #expect(window?.used(at: 200) == 0 && window?.used(at: 201) == 0, trace)
        #expect(value.hitting("seven_day", at: 100).weekly?.resetsAt == 200, trace)
        #expect(value.hitting("seven_day", at: 200).weekly?.resetsAt == 605_000, trace)
        #expect(Planner.best([you, alex], usage: ["alex": reading(94), "you": value], active: alex.id, full: 95, now: 100) == alex.id, trace)
    }
    you.priority = .first
    var last = alex
    last.priority = .last
    for elapsed in [0.0, 3599, 3600, 3601, 86_399, 86_400, 86_401] {
        let waits = { (from: Account) in
            Planner.priorityMoveWaits(from: from, to: you, usage: reading(94, reset: 900_000), movedAt: 100, full: 95, now: 100 + elapsed)
        }
        #expect(waits(alex) == (elapsed < 86_400) && waits(last) == (elapsed < 3600))
    }
    for input in [Double.nan, .infinity, -.infinity] {
        #expect(reading(input).weekly?.percent == 0)
    }
    let missing = reading(100, reset: nil)
    #expect(missing.hitting("five_hour", at: 100).fiveHour?.resetsAt == 18_100)
}

@Test func onlyKnownNonFableSessionsCanTradeWithFable() {
    let accounts = ["alex", "you"].map { Account(id: $0, name: $0, ready: true, allowAuto: true) }
    for model: String? in [nil, "sonnet", "fable"] {
        for excluded: Set<String> in [[], ["alex"]] {
            let result = Planner.fableShare(for: "caller", slots: ["caller": "you", "peer": "alex"],
                                            models: ["caller": ["fable"], "peer": [model]], accounts: accounts,
                                            usage: ["alex": reading(10), "you": reading(20)], excluded: excluded, full: 95, now: 100)
            #expect(result?.account == (model == "sonnet" && excluded.isEmpty ? "alex" : nil))
        }
    }
}
