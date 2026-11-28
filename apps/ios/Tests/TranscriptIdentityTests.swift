import SideAProtocol
import SideARemoteShared
import XCTest
@testable import SideARemote

/// Rows already on screen keep their ids when a window grows or is refreshed: the scroll view keeps its place by id, so a row
/// that gets a new one (or leaves and returns) blanks the screenful the reader was on.
@MainActor
final class TranscriptIdentityTests: XCTestCase {
    private func rows(_ seqs: ClosedRange<Int>) -> [TranscriptMessage] {
        seqs.map { TranscriptMessage(seq: $0, uuid: "u\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant, at: Double($0), text: "message \($0)") }
    }

    private func ids(_ store: TranscriptStore) -> [String] {
        TranscriptLayout.items(messages: store.messages["s"] ?? [], earlier: store.earlier["s"] ?? 0).map(\.id)
    }

    func testRefreshingAWindowChangesNothingOnScreen() {
        let store = TranscriptStore([:])
        store.set(rows(40...59), hasEarlier: true, for: "s")
        let shown = ids(store)
        // The same window again, as a reconnect that finds nothing new delivers it.
        store.set(rows(40...59), hasEarlier: true, for: "s")
        XCTAssertEqual(ids(store), shown)
    }

    func testRowsAddedAtEitherEndLeaveTheHeldOnesAsTheyWere() {
        let store = TranscriptStore([:])
        store.set(rows(40...59), hasEarlier: true, for: "s")
        let shown = ids(store).filter { $0.hasPrefix("m-") }
        store.set(rows(30...63), hasEarlier: true, for: "s")
        let grown = ids(store).filter { $0.hasPrefix("m-") }
        XCTAssertEqual(grown.dropFirst(10).prefix(shown.count).map { $0 }, shown, "the rows held are one unbroken run, in order, under the same ids")
        XCTAssertEqual(Set(grown).count, grown.count, "no id twice")
    }

    /// The items and lazy rows as the transcript shows them while the session works.
    private func onScreen(_ store: TranscriptStore) -> (items: [String], rows: [String]) {
        let echoes = store.echoes(in: "s")
        let laid = TranscriptLayout.items(messages: store.messages["s"] ?? [], earlier: 0, working: true, outgoing: store.outgoing["s"] ?? [])
        let items = TranscriptLayout.folded(laid, working: true, since: nil, echoes: echoes)
        return (items.map { echoes.id(of: $0) }, TranscriptLayout.rows(items, echoes: echoes).map(\.id))
    }

    private func step(_ id: String, at: Timestamp, running: Bool = false) -> TranscriptTool {
        TranscriptTool(id: id, name: "Read", summary: id, action: .read(path: "/x/\(id).swift"), status: running ? .running : .ok,
                       startedAt: at, endedAt: running ? nil : at + 1)
    }

    func testASentMessageKeepsItsRowAndItsTurnWhenTheMacsCopyArrives() {
        let store = TranscriptStore([:])
        let now = Date.now.timeIntervalSince1970
        let before = [TranscriptMessage(seq: 0, uuid: "u0", role: .user, at: now - 60, text: "Go"),
                      TranscriptMessage(seq: 1, uuid: "a1", role: .assistant, at: now - 50, text: "Done")]
        store.set(before, hasEarlier: false, for: "s")
        let turn = store.send("Now the tests", to: "s", at: Date(timeIntervalSince1970: now - 10))
        store.mark(turn.id, in: "s", .sent)
        let sending = onScreen(store)
        XCTAssertEqual(sending.items, ["m-0", "m-1", "end-1", "o-\(turn.id)", "fold-o-\(turn.id)"])

        store.set(before + [TranscriptMessage(seq: 2, uuid: "u2", role: .user, at: now - 9, text: "Now the tests"),
                            TranscriptMessage(seq: 3, uuid: "t3", role: .tools, at: now - 8, tools: [step("a", at: now - 8, running: true)])],
                  hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"], [])
        XCTAssertEqual(onScreen(store).items, sending.items, "the copy is the bubble's row, and the turn keeps its fold")
        XCTAssertEqual(onScreen(store).rows, sending.rows)
    }

    func testAQueuedMessageWaitsBelowTheTurnAndOpensTheNextOneWhereItWaited() {
        let store = TranscriptStore([:])
        let now = Date.now.timeIntervalSince1970
        var messages = [TranscriptMessage(seq: 0, uuid: "u0", role: .user, at: now - 60, text: "Go"),
                        TranscriptMessage(seq: 1, uuid: "t1", role: .tools, at: now - 50, tools: [step("a", at: now - 50)])]
        store.set(messages, hasEarlier: false, for: "s")
        let queued = store.send("Then the docs", to: "s", at: Date(timeIntervalSince1970: now - 40), waits: true)
        XCTAssertEqual(onScreen(store).items, ["m-0", "fold-m-0", "o-\(queued.id)"], "before the Mac has said it is queued")
        store.mark(queued.id, in: "s", .queued)
        messages += [TranscriptMessage(seq: 2, uuid: "t2", role: .tools, at: now - 30, tools: [step("b", at: now - 30)]),
                     TranscriptMessage(seq: 3, uuid: "a3", role: .assistant, at: now - 20, text: "Done")]
        store.set(messages, hasEarlier: false, for: "s")
        XCTAssertEqual(onScreen(store).items, ["m-0", "fold-m-0", "m-3", "o-\(queued.id)"], "below what came meanwhile, and the turn keeps one fold")

        // The turn is over and the Mac types it.
        store.mark(queued.id, in: "s", .read)
        let sent = onScreen(store)
        XCTAssertEqual(sent.items, ["m-0", "fold-m-0", "m-3", "end-3", "o-\(queued.id)", "fold-o-\(queued.id)"])

        messages.append(TranscriptMessage(seq: 4, uuid: "u4", role: .user, at: now, text: "Then the docs"))
        store.set(messages, hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"], [])
        XCTAssertEqual(onScreen(store).items, sent.items)
        XCTAssertEqual(onScreen(store).rows, sent.rows)
    }
}
