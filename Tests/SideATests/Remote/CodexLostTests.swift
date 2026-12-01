import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// Codex's app server went away: the replies its threads still followed (sent and unread, in Codex's queue, or held by
/// Interrupt and Send) go back to the phone at once, instead of staying open with nothing left to settle them.
@MainActor @Test func aLostConnectionToCodexGivesBackWhatItHadNotRead() throws {
    let store = AccountStore(demo: true)
    let live = try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: [
        "pid": 7171, "id": "t1", "status": "busy", "cwd": "/tmp/app", "started": 1_700_000_000, "agent": "codex"]))
    let receipts = store.remote.receipts
    receipts.expect("k-sent", text: "steer it", live: live, client: "c-sent", delivery: .typed)
    receipts.expect("k-queued", text: "then this", live: live, client: "c-queued", delivery: .queued)
    receipts.expect("k-held", text: "held back", live: live, client: "c-held", delivery: .typed)
    let link = CodexTerminals.Link(home: "/tmp/codex-home")
    var state = CodexTerminals.Thread(status: .idle, turn: nil)
    state.sent["c-sent"] = ("steer it", Date())
    state.queued["c-queued"] = ("then this", Date())
    state.carry = ([(id: "c-held", text: "held back")], Date())
    link.threads["t1"] = state

    store.remote.codex.reset(link)
    #expect(link.threads.isEmpty)
    let rows = receipts.receipts(live) ?? []
    #expect(rows.count == 3 && rows.allSatisfy { $0.stage == .unsent }, "\(rows)")
    #expect(rows.filter { $0.reason == CodexTerminals.lostConnection }.count == 2)
    #expect(rows.contains { $0.reason == ReplyReceipt.stopped(agent: .codex) })
}
