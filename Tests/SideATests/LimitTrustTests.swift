@testable import SideA
import SideACore
import Testing

@Test func aWeekThatFellBelowTheLineIsAlertedAgain() {
    let week = { UsageWindow(id: "seven_day", label: "Weekly", percent: $0, resetsAt: 1000) }
    var sent: Double?
    let trace: [(Double, Bool)] = [(79, false), (100, true), (100, false), (55, false), (80, true), (81, false)]
    for (percent, alerts) in trace {
        #expect(AccountStore.passesWeekly(week(percent), threshold: 80, sent: &sent, now: 0) == alerts, "\(percent)%")
    }
    #expect(!AccountStore.passesWeekly(week(100), threshold: 80, sent: &sent, now: 1000))
}

@Test func sessionsTheLastLoginsLimitStoppedGoOnOnceTheNewOneHasRoom() {
    let stops = ["s1": CarriedStop(at: 10, since: 100), "s2": CarriedStop(at: 150, since: 150)]
    let usage = { AccountUsage(windows: [UsageWindow(id: "seven_day", label: "Weekly", percent: $0, resetsAt: 10_000)]) }
    let lifted = { (usage: AccountUsage?, now: Double) in CarriedStop.lifted(stops, usage: usage, full: 95, now: now) }
    #expect(lifted(usage(55), 100 + StoppedSessions.settle) == ["s1": 10])
    #expect(lifted(usage(55), 150 + StoppedSessions.settle) == ["s1": 10, "s2": 150])
    #expect(lifted(usage(100), 5000).isEmpty)
    #expect(lifted(nil, 5000).isEmpty)
    var stale = usage(55)
    stale.stale = true
    #expect(lifted(stale, 5000).isEmpty)
}
