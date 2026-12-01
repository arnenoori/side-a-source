import Foundation
import SideAProtocol

extension CodexTerminals {
    static let lostConnection = "Side A lost its connection to Codex before it read it."

    /// The connection to Codex's app server is gone, and with it the threads' state: nothing on it will say what became of
    /// the replies they still followed, so each goes back to the phone now instead of staying open. What an Interrupt and
    /// Send held for the reply after it was stopped by that interrupt, as its own timer would have said.
    func letGo(_ threads: [String: Thread]) {
        guard let receipts = store?.remote.receipts else { return }
        for state in threads.values {
            state.carryTimer?.cancel()
            for id in state.sent.keys.sorted() + state.queued.keys.sorted() { receipts.codex(client: id, .unsent, reason: Self.lostConnection) }
            for entry in state.carry?.entries ?? [] { receipts.codex(client: entry.id, .unsent, reason: ReplyReceipt.stopped(agent: .codex)) }
        }
    }
}
