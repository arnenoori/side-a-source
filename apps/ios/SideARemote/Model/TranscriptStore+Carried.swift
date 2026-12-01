import Foundation
import SideAProtocol
import SideARemoteKit
import SideASessionKit

extension TranscriptStore {
    /// The reply a stop's give-back is typed again ahead of (`ReplyBubble.Watch.carried`), or the turn itself.
    static func carryGroup(_ turn: Outgoing) -> String {
        if case .carried(let with, _) = turn.bubble.watch { with } else { turn.id }
    }

    /// Interrupt and Resend: the Mac types what its stop takes back again as one prompt, under the last one's key.
    func carryWaiting(in session: SessionKey) {
        let waiting = outgoing[session]?.filter { $0.item != nil && ReplyBubble.awaitingReceipt.contains($0.state) } ?? []
        guard waiting.count > 1, let last = waiting.max(by: { $0.at < $1.at }) else { return }
        carry(in: session, with: last.id)
    }

    /// `head` goes as the last part of one prompt with what a stop answered at `since` took back. Kept on its flight too, so
    /// a relaunch before the Mac typed it knows the prompt to look for.
    func noteCarry(_ head: String, since: Date, in session: SessionKey) {
        carryHeads[session, default: [:]][head] = since
    }

    /// Interrupt and Send types what its stop took back, then the new reply, as one prompt; Interrupt and Resend types what
    /// it took back as one. The user turn whose last lines are the head's words, typed since the stop, is that prompt: the
    /// head and every reply carried with it that the turn holds settle on it at once, in whatever stage each is (a head
    /// still Sending included) and whichever of the row, the receipts and the head's answer came first. Its words settle it
    /// short or long, named or not: the stop says this prompt is coming, so no look-alike needs telling apart, and none of
    /// the bubbles stays beside the row that shows their words.
    func settleCarry(_ session: SessionKey) {
        guard let heads = carryHeads[session] else { return }
        let turns = outgoing[session] ?? []
        let live = heads.filter { head, _ in turns.contains { $0.id == head } }
        carryHeads[session] = live.isEmpty ? nil : live
        var rows = (messages[session] ?? []).filter { $0.role == .user && settledBy[session]?.contains($0.uuid) != true }
        var echoes: [String: String] = [:]
        for (id, since) in live.sorted(by: { $0.value < $1.value }) {
            guard let head = turns.first(where: { $0.id == id }) else { continue }
            let group = [head] + turns.filter { $0.id != id && Self.carryGroup($0) == id }
            let keys = Set(group.compactMap(\.item).map(ReplyReceipt.family))
            guard let index = rows.lastIndex(where: { row in
                (row.replyID.map(keys.contains) ?? true) && (row.at ?? .infinity) >= since.timeIntervalSince1970 - Self.aboutThen
                    && Self.ends(lines: row.shownText ?? "", with: head.text)
            }) else { continue }
            let row = rows.remove(at: index)
            settledBy[session, default: []].insert(row.uuid)
            echoes[row.uuid] = id
            carryHeads[session]?[id] = nil
            for turn in group where turn.id == id || Self.holds(row.shownText ?? "", turn.text) {
                move(turn.id, in: session, ReplyBubble.showable.contains(turn.state) ? .shown(bound: turn.item != nil) : .withdrawn)
            }
        }
        echo(echoes, in: session)
    }

    /// The prompt's last lines are the text's, line for line.
    static func ends(lines prompt: String, with text: String) -> Bool {
        func lines(_ text: String) -> [String] {
            text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let all = lines(prompt), run = lines(text)
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && run.count <= all.count && Array(all.suffix(run.count)) == run
    }

    /// Interrupt and Send types the replies its stop took back ahead of the new one as one prompt, and that row stands in
    /// for one of them only: the Mac names it after the reply whose words end it (`replyID`), and an older Mac's words
    /// settle it the same way. The others carried with that reply are in it too, so the row settles them as well; without
    /// this their bubbles would stay beside the row that already shows their words. No time bound: the row is the carry's by
    /// id, and a held reply's place moves to when it was read.
    func carriedTurns(_ turns: [Outgoing], shown: [Outgoing], echoes: [String: String], in session: SessionKey) -> [Outgoing] {
        let named = (echoed[session] ?? [:]).merging(echoes) { kept, _ in kept }
        guard !named.isEmpty else { return [] }
        let groups = Dictionary(turns.map { ($0.id, Self.carryGroup($0)) }) { first, _ in first }
        let carrying = Set(groups.filter { $0.key != $0.value }.values)
        let done = Set(shown.map(\.id))
        let rows = (messages[session] ?? []).filter { $0.role == .user }
        return turns.filter { turn in
            let group = Self.carryGroup(turn)
            guard ReplyBubble.showable.contains(turn.state), !done.contains(turn.id), group != turn.id || carrying.contains(turn.id) else { return false }
            return rows.contains { row in
                guard let other = named[row.uuid], other != turn.id, other == group || groups[other] == group else { return false }
                return Self.holds(row.shownText ?? "", turn.text)
            }
        }
    }
}
