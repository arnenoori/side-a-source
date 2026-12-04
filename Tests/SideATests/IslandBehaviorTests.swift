import Foundation
@testable import SideA
import SideACore
import Testing
import Carbon.HIToolbox

@MainActor private final class Heard { var answers: [String: IslandAnswer] = [:] }

@MainActor private func request(_ name: String, rule: String, in island: Island, heard: Heard) throws -> Island.Pending.ID {
    let data = try JSONSerialization.data(withJSONObject: ["v": 1, "agent": "claude", "pid": 990, "slot": "mac", "request": [
        "session_id": "s-always-\(name)", "tool_name": "Bash", "cwd": "/tmp/app", "tool_input": ["command": "\(rule) --watch"],
        "permission_suggestions": [["type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "\(rule):*"]], "behavior": "allow",
                                    "destination": "localSettings"]],
    ]])
    return island.add(try #require(IslandRequest(message: data)), account: nil) { heard.answers[name] = $0 }
}

/// An "Always…" menu left open while its request is answered on the phone: choosing from it later approves nothing,
/// least of all the next request with the old request's rule.
@MainActor @Test func anAlwaysLeftOpenOnARequestAnsweredElsewhereDoesNotApproveTheNext() async throws {
    let island = AccountStore.forTest().island
    let heard = Heard()
    let first = try request("first", rule: "npm test", in: island, heard: heard)
    let next = try request("next", rule: "npm run", in: island, heard: heard)
    let rule = try #require(island.pending.first { $0.id == first }?.request.suggestions.first)
    island.withdraw(first, by: .remote(device: "d1", name: "Pocket"))
    #expect(island.current?.id == next)
    #expect(await eventually { island.arrived.map { -$0.at.timeIntervalSinceNow > Island.arrivalGuard } ?? true })

    island.always(rule, first)
    island.always(rule, next)
    #expect(island.pending.map(\.id) == [next] && heard.answers["next"] == nil)
    let own = try #require(island.current?.request.suggestions.first)
    island.always(own, next)
    #expect(island.pending.isEmpty && heard.answers["next"] == .always(own))
}

/// Keys as the island would take them, without taking system-wide ones from whoever runs the tests.
@MainActor private final class TakenKeys: HotKeyRegistrar {
    var taken: [HotKeys.Key] = []
    var on = true
    func register(_ bindings: [(HotKeys.Key, () -> Void)]) { taken = bindings.map(\.0) }
    func unregister() { taken = [] }
}

/// The Dynamic Island switch, turned in Settings or arriving from another Mac, takes the panel and the ⌃⌥ keys with
/// it: off frees the keys a waiting request holds and hides the panel, on takes them back. Without `settingChanged`
/// the keys stayed taken and the panel stayed up, ignoring clicks.
@MainActor @Test func theIslandSwitchTakesThePanelAndItsKeysWithIt() {
    let store = AccountStore.forTest()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let island = store.island
    let keys = TakenKeys()
    island.isOn = { keys.on }
    island.hotKeys = keys
    island.preview()
    let allow = HotKeys.Key.controlOption(kVK_ANSI_Y)
    #expect(island.visible && keys.taken.contains(allow))

    keys.on = false
    island.settingChanged()
    #expect(!island.visible && keys.taken.isEmpty)

    keys.on = true
    island.settingChanged()
    #expect(island.visible && keys.taken.contains(allow))
}

@MainActor private func requests(_ count: Int, in island: Island) throws -> [Island.Pending.ID] {
    try (0..<count).map { n in
        let data = try JSONSerialization.data(withJSONObject: ["v": 1, "agent": "claude", "pid": 960 + n, "slot": "mac", "request": [
            "session_id": "s-settle-\(n)", "tool_name": "Bash", "cwd": "/tmp/app", "tool_input": ["command": "echo \(n)"],
        ]])
        return island.add(try #require(IslandRequest(message: data)), account: nil) { _ in }
    }
}

@MainActor @Test func aRequestSettledElsewhereDoesNotMoveTheCardOnScreen() throws {
    let island = AccountStore.forTest().island
    let ids = try requests(3, in: island)
    island.step(1)
    #expect(island.current?.id == ids[1])
    island.withdraw(ids[0], by: .remote(device: "d1", name: "Pocket"))
    #expect(island.current?.id == ids[1])
    island.withdraw(ids[2], by: .terminal)
    #expect(island.current?.id == ids[1])
}

@MainActor @Test func aCardThatSlidInIgnoresTheMacsAnswersForAMoment() throws {
    let island = AccountStore.forTest().island
    let ids = try requests(2, in: island)
    #expect(island.current?.id == ids[0])
    island.withdraw(ids[0], by: .remote(device: "d1", name: "Pocket"))
    #expect(island.current?.id == ids[1])
    #expect(!island.respond(.allow, nil, quietly: true))
    #expect(!island.respond(.allow, ids[1], quietly: true))
    #expect(island.pending.map(\.id) == [ids[1]])
    #expect(island.respond(.deny(nil), ids[1], quietly: true, by: .remote(device: "d1", name: "Pocket")))
}

@MainActor @Test func afterTheMacsOwnAnswerTheNextCardTakesClicks() throws {
    let island = AccountStore.forTest().island
    let ids = try requests(2, in: island)
    #expect(island.respond(.deny(nil), ids[0], quietly: true))
    #expect(island.respond(.deny(nil), nil, quietly: true))
    #expect(island.pending.isEmpty)
}

@MainActor @Test func controlOptionNOnAPlanKeepsPlanning() throws {
    let island = AccountStore.forTest().island
    let data = try JSONSerialization.data(withJSONObject: ["v": 1, "agent": "claude", "pid": 970, "slot": "mac", "request": [
        "session_id": "s-plan", "tool_name": "ExitPlanMode", "cwd": "/tmp/app", "tool_input": ["plan": "# Plan\n1. Do it"],
    ]])
    let plan = island.add(try #require(IslandRequest(message: data)), account: nil) { _ in }
    island.deny()
    #expect(island.pending.map(\.id) == [plan] && island.revising == plan)
    island.withdraw(plan, by: .terminal)
    #expect(island.revising == nil)
    let ids = try requests(1, in: island)
    island.deny()
    #expect(!island.pending.contains { $0.id == ids[0] })
}
