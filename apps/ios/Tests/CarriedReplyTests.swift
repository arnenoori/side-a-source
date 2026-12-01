import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

/// Interrupt and Send types the replies its stop took back ahead of the new one as one prompt, and Interrupt and Resend types
/// what its stop took back again as one. The Mac names that row after the reply whose words end it, or, older, names none.
/// Every reply in it shows once, as that row: none keeps a bubble beside it ("double text").
@MainActor
final class CarriedReplyTests: XCTestCase {
    private let waiting = "check the logs first"
    private let new = "actually, stop and rebuild the whole project from scratch"
    /// The store's clock, fixed: nothing here depends on when the test runs, which in a long suite is minutes after this
    /// class was made. A held reply read now takes its place at `now`, and the rows, sent `base` on, are within
    /// `aboutThen` of it.
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var base: Double { now.timeIntervalSince1970 - 20 }

    private func clocked(_ store: TranscriptStore = TranscriptStore([:])) -> TranscriptStore {
        store.now = { [now] in now }
        return store
    }

    private func row(_ seq: Int, _ text: String, reply: String? = nil, at: Double) -> TranscriptMessage {
        TranscriptMessage(seq: seq, uuid: "u\(seq)", role: .user, at: at, text: text, replyID: reply)
    }

    private func sent(_ store: TranscriptStore, _ text: String, key: String, at: Double, _ stage: ReplyProgress.Stage = .sent) -> TranscriptStore.Outgoing {
        let turn = store.send(text, to: "s", at: Date(timeIntervalSince1970: at))
        store.bind(turn.id, item: key, in: "s")
        store.mark(turn.id, in: "s", stage)
        return turn
    }

    private func rows(_ store: TranscriptStore) -> [String] {
        let items = TranscriptLayout.items(messages: store.messages["s"] ?? [], earlier: 0, outgoing: store.outgoing["s"] ?? [])
        return TranscriptLayout.rows(items, echoes: store.echoes(in: "s")).map(\.id)
    }

    /// Waiting replies, then Restart Turn with a new message long enough for the Mac to name the joined row after it.
    private func interruptAndSend(_ store: TranscriptStore, new text: String) -> (earlier: TranscriptStore.Outgoing, turn: TranscriptStore.Outgoing) {
        let earlier = sent(store, waiting, key: "k1", at: base, .held)
        let turn = store.send(text, to: "s", at: Date(timeIntervalSince1970: base + 10))
        store.carry(in: "s", with: turn.id)
        store.bind(turn.id, item: "k2", in: "s")
        store.mark(turn.id, in: "s", .sent)
        return (earlier, turn)
    }

    func testAReplyTheStopCarriedLeavesWithTheRowTheMacNamesForTheNewOne() {
        let store = clocked()
        let (earlier, turn) = interruptAndSend(store, new: new)
        store.set([row(0, waiting + "\n" + new, reply: "k2", at: base + 11)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [], "the held one is in that row too, read or not")
        store.mark(earlier.id, in: "s", .read)
        store.mark(turn.id, in: "s", .read)
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [])
        XCTAssertEqual(rows(store), ["o-\(turn.id)"], "one message: the prompt the agent got")
    }

    func testTheCarriedReplyGoesWhenItsReadReceiptComesAfterTheNamedRow() {
        let store = clocked()
        let (earlier, turn) = interruptAndSend(store, new: new)
        store.mark(earlier.id, in: "s", .read)
        store.set([row(0, waiting + "\n" + new, reply: "k2", at: base + 11)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [])
        XCTAssertEqual(rows(store), ["o-\(turn.id)"])
    }

    /// An older Mac names no row: the new reply's words end the prompt, which settles it alone, and its carried one with it.
    func testAnOlderMacsJoinedRowSettlesTheCarriedReplyToo() {
        let store = clocked()
        let (earlier, turn) = interruptAndSend(store, new: new)
        store.set([row(0, waiting + "\n" + new, at: base + 11)], hasEarlier: false, for: "s")
        store.mark(earlier.id, in: "s", .read)
        store.mark(turn.id, in: "s", .read)
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [])
        XCTAssertEqual(rows(store), ["o-\(turn.id)"])
    }

    /// A short new message names no row on any Mac: the prompt ending with it settles both before either is read, and the
    /// read receipts that come one at a time after it bring neither back.
    func testAShortNewMessageAndReceiptsOneAtATimeLeaveNeitherBubble() {
        for earlierFirst in [true, false] {
            let store = clocked()
            let (earlier, turn) = interruptAndSend(store, new: "rebuild it")
            store.set([row(0, waiting + "\nrebuild it", at: base + 11)], hasEarlier: false, for: "s")
            XCTAssertEqual(store.outgoing["s"]?.count ?? 0, 0, "the stop's prompt, read or not")
            for id in earlierFirst ? [earlier.id, turn.id] : [turn.id, earlier.id] { store.mark(id, in: "s", .read) }
            XCTAssertEqual(store.outgoing["s"]?.map(\.id), [], "earlier read first: \(earlierFirst)")
            XCTAssertEqual(rows(store).count, 1)
        }
    }

    /// Interrupt and Resend: two held replies typed again as one prompt, under the last one's key.
    func testInterruptAndResendSettlesEveryReplyItTypedAgain() {
        for named in [true, false] {
            let store = clocked()
            let first = sent(store, waiting, key: "k1", at: base, .held)
            let last = sent(store, new, key: "k2", at: base + 5, .held)
            store.carryWaiting(in: "s")
            store.set([row(0, waiting + "\n" + new, reply: named ? "k2" : nil, at: base + 15)], hasEarlier: false, for: "s")
            store.mark(first.id, in: "s", .read)
            store.mark(last.id, in: "s", .read)
            XCTAssertEqual(store.outgoing["s"]?.map(\.id), [], "named: \(named)")
            XCTAssertEqual(rows(store).count, 1)
        }
    }

    /// Outside a carry nothing changes: a row the Mac names for another reply settles no look-alike.
    func testAReplyNoStopCarriedIsNotTakenByAnotherReplysRow() {
        let store = clocked()
        let earlier = sent(store, waiting, key: "k1", at: base, .read)
        _ = sent(store, new, key: "k2", at: base + 10)
        store.set([row(0, waiting + "\n" + new, reply: "k2", at: base + 11)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [earlier.id])
    }

    func testOneWaitingReplyHasNothingToCarry() {
        let store = clocked()
        let only = sent(store, waiting, key: "k1", at: base, .held)
        store.carryWaiting(in: "s")
        XCTAssertEqual(store.outgoing["s"]?.first?.bubble.watch, .receipts)
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [only.id])
    }
}
