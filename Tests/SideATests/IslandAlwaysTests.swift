import Foundation
@testable import SideA
import SideACore
import Testing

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
    let island = AccountStore(demo: true).island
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
