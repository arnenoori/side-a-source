import Foundation
@testable import SideACore
import SideAProtocol
import Testing

private typealias Working = ActivityFocusPicker.Working
private typealias Finished = ActivityFocusPicker.Finished

@Test func theFocusIsTheSessionWorkingLongestAndItsStartHoldsWhileItWorks() {
    var picker = ActivityFocusPicker()
    #expect(picker.pick(working: [], finished: [], now: 100) == nil)
    let first = picker.pick(working: [Working(id: "b", since: 60), Working(id: "a", since: 40)], finished: [], now: 100)
    #expect(first?.session == "a" && first?.phase == .working && first?.since == 40)
    // The row's status time moves mid-turn: the focus, and so the content, doesn't.
    let again = picker.pick(working: [Working(id: "b", since: 60), Working(id: "a", since: 95)], finished: [], now: 120)
    #expect(again == first)
    // It stops; working again later is a new stretch with its own start.
    #expect(picker.pick(working: [Working(id: "b", since: 60)], finished: [], now: 130)?.session == "b")
    #expect(picker.pick(working: [Working(id: "a", since: 140), Working(id: "b", since: 60)], finished: [], now: 150)?.session == "b")
    #expect(picker.pick(working: [Working(id: "a", since: 140)], finished: [], now: 160)?.since == 140)
    #expect(picker.pick(working: [Working(id: "c", since: nil)], finished: [], now: 170)?.since == 170)
}

@Test func aFinishedTurnTakesTheFocusWhileItIsFreshOrNothingElseWorks() {
    var picker = ActivityFocusPicker()
    let working = [Working(id: "a", since: 0)]
    let done = picker.pick(working: working, finished: [Finished(id: "b", at: 100), Finished(id: "c", at: 90)], now: 110)
    #expect(done?.session == "b" && done?.phase == .done && done?.since == 100)
    #expect(picker.pick(working: working, finished: [Finished(id: "b", at: 100)], now: 100 + ActivityFocusPicker.doneHold)?.session == "a")
    #expect(picker.pick(working: [], finished: [Finished(id: "b", at: 100)], now: 100 + 3 * ActivityFocusPicker.doneHold)?.phase == .done)
    // Replied to and working again: the turn in Ready no longer counts.
    #expect(picker.pick(working: [Working(id: "b", since: 200)], finished: [Finished(id: "b", at: 100)], now: 210)?.phase == .working)
}

private let state = ActivityContentState(working: 1, waiting: 0)
private typealias Focus = ActivityFocusPicker.Focus

extension LiveActivities {
    fileprivate mutating func change(_ session: String?, _ phase: ActivityPhase = .working, working: Int = 1, devices: [Device], now: TimeInterval) -> [Action] {
        changed(ActivityContentState(working: working, waiting: 0), focus: session.map { Focus(session: $0, phase: phase, since: 1_800_000_000.75) },
                devices: devices, now: now)
    }
}

private let drawing = LiveActivities.Device(id: "new", wanted: true, canStart: true, focus: true)
private let older = LiveActivities.Device(id: "old", wanted: true, canStart: true)

@Test func aFocusChangeUpdatesOnlyAPhoneThatDrawsIt() {
    var live = LiveActivities()
    _ = live.changed(state, devices: [drawing, older], now: 0)
    _ = live.reported("new", activities: ["a1"], now: 1)
    _ = live.reported("old", activities: ["a2"], now: 1)
    _ = live.changed(state, devices: [drawing, older], now: 2)
    #expect(live.change("s1", devices: [drawing, older], now: 3) == [.update(device: "new", activity: "a1", priority: 5)])
    #expect(live.change("s1", devices: [drawing, older], now: 4).isEmpty)
    // A relay that turns out not to take it: the card falls back to the counts, once.
    let refused = LiveActivities.Device(id: "new", wanted: true, canStart: true, focus: false)
    #expect(live.change("s1", devices: [refused, older], now: 5) == [.update(device: "new", activity: "a1", priority: 5)])
    #expect(live.change("s2", devices: [refused, older], now: 6).isEmpty)
}

@Test func theWireStateCarriesOnlyEachPhonesTagAndWholeSeconds() {
    var live = LiveActivities()
    _ = live.change("tmux-fix-the-login-bug", devices: [drawing, older], now: 0)
    #expect(live.state.focus == nil && live.state == ActivityContentState(working: 1, waiting: 0))
    let wire = live.view(for: drawing).wire { "tag:" + String($0.count) }
    #expect(wire.focus == "tag:22" && wire.focusPhase == .working)
    #expect(wire.focusSince == (1_800_000_000 - Date.timeIntervalBetween1970AndReferenceDate).rounded(.down))
    #expect(live.view(for: older).wire { $0 } == ActivityContentState(working: 1, waiting: 0))
}

@Test func aPhoneSentNoNotificationIsAlertedByTheUpdateThatShowsTheTurnDone() {
    var live = LiveActivities()
    _ = live.change("s1", devices: [drawing, older], now: 0)
    _ = live.reported("new", activities: ["a1"], now: 1)
    _ = live.reported("old", activities: ["a2"], now: 1)
    _ = live.change("s1", working: 2, devices: [drawing, older], now: 2)
    // The turn finishes before the rows catch up.
    #expect(live.finished("s1", alerting: [drawing, older], now: 10).isEmpty)
    #expect(live.change("s1", .done, working: 1, devices: [drawing, older], now: 10) == [
        .update(device: "new", activity: "a1", priority: 10, alert: true), .update(device: "old", activity: "a2", priority: 5),
    ])
    #expect(live.change("s1", .done, working: 1, devices: [drawing, older], now: 11).isEmpty)
}

@Test func aTurnHeldUntilTheUserLeftAlertsTheCardAlreadyShowingItDone() {
    var live = LiveActivities()
    _ = live.change("s1", devices: [drawing], now: 0)
    _ = live.reported("new", activities: ["a1"], now: 1)
    #expect(live.change("s1", .done, working: 0, devices: [drawing], now: 2) == [.update(device: "new", activity: "a1", priority: 5)])
    #expect(live.finished("s2", alerting: [drawing], now: 3).isEmpty, "another session's turn")
    #expect(live.finished("s1", alerting: [drawing], now: 70) == [.update(device: "new", activity: "a1", priority: 10, alert: true)])
    #expect(live.finished("s1", alerting: [older], now: 71).isEmpty)
}

@Test func anAlertNoUpdateClaimsSoonIsDropped() {
    var live = LiveActivities()
    _ = live.change("s1", devices: [drawing], now: 0)
    _ = live.reported("new", activities: ["a1"], now: 1)
    _ = live.change("s1", working: 2, devices: [drawing], now: 2)
    #expect(live.finished("s1", alerting: [drawing], now: 10).isEmpty)
    #expect(live.change("s1", .done, devices: [drawing], now: 10 + LiveActivities.alertWait + 1) == [
        .update(device: "new", activity: "a1", priority: 5),
    ])
}
