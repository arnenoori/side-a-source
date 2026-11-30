import Foundation
@testable import SideA
import SideAProtocol
import Testing

/// What the phone is told of each status the bridge reports for a Claude session: only a turn that runs is working.
@MainActor @Test func onlyARunningTurnReadsWorkingOnThePhone() throws {
    let store = AccountStore(demo: true)
    store.island.installed[.claude] = true
    for (pid, status) in [(1, "busy"), (2, "shell"), (3, "stopped"), (4, "idle"), (5, "waiting")] {
        let object: [String: Any] = ["pid": pid, "id": "s\(pid)", "status": status, "agent": "claude", "cwd": "/tmp/app", "started": 1_700_000_000]
        store.sessions.live.append(try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object)))
    }
    let rows = store.sessions.live.map { WireBuilders.session($0, store: store, finished: []) }
    #expect(rows.map(\.status) == [.working, .idle, .unknown, .idle, .waiting])
    // A turn that ended with background shells running can't be interrupted, and one stopped from its terminal takes
    // nothing typed: what reaches it would go to the shell it was stopped from.
    #expect(rows[0].abilities.contains(.interrupt))
    #expect(!rows[1].abilities.contains(.interrupt))
    #expect(rows[2].abilities.isDisjoint(with: [.interrupt, .note, .followUp, .replyInbox, .replyTyped, .continueOnPhone]))
    #expect(HostedSessions.continueRefusal(store.sessions.live[1]) == "Its background jobs are still running. Continue it here once they finish.")
}
