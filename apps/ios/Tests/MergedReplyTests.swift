import SideAProtocol
import XCTest
@testable import SideARemote

/// A reply typed after a draft left in the session's prompt: the agent got both as one prompt. Whether the Mac names that
/// row (`replyID`) or, older, doesn't, the phone shows the prompt once, as the agent got it.
@MainActor
final class MergedReplyTests: XCTestCase {
    private let reply = "wait, just make it a script of its own and send me the link"

    private func user(_ seq: Int, _ text: String, at: Timestamp) -> TranscriptMessage {
        TranscriptMessage(seq: seq, uuid: "u\(seq)", role: .user, at: at, text: text)
    }

    func testAReplyLoggedAfterADraftShowsOnceAsTheAgentGotIt() {
        let store = TranscriptStore([:])
        let turn = store.send(reply, to: "s", at: Date(timeIntervalSince1970: 1_000))
        store.mark(turn.id, in: "s", .sent)
        let logged = user(0, "half a thought" + reply, at: 1_001)
        store.set([logged], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"], [], "the bubble left")
        XCTAssertEqual(store.text(logged, in: "s"), "half a thought" + reply, "what the agent got")
        let items = TranscriptLayout.items(messages: store.messages["s"] ?? [], earlier: 0, outgoing: store.outgoing["s"] ?? [])
        XCTAssertEqual(TranscriptLayout.rows(items, echoes: store.echoes(in: "s")).map(\.id), ["o-\(turn.id)"], "one row, in the bubble's place")
    }

    /// Typed into a Ghostty tab, whose prompt the Mac can't see: the Mac names the merged prompt's row for the reply.
    func testARowTheMacNamesForTheReplyTakesItsBubbleWithWhatTheAgentGot() {
        let store = TranscriptStore([:])
        let turn = store.send(reply, to: "s", at: Date(timeIntervalSince1970: 1_000))
        store.bind(turn.id, item: "ghostty-1", in: "s")
        store.mark(turn.id, in: "s", .sent)
        let logged = TranscriptMessage(seq: 0, uuid: "u0", role: .user, at: 1_001, text: "half a thought" + reply, replyID: "ghostty-1")
        store.set([logged], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"], [], "the bubble left")
        XCTAssertEqual(store.text(logged, in: "s"), "half a thought" + reply, "what the agent got")
        let items = TranscriptLayout.items(messages: store.messages["s"] ?? [], earlier: 0, outgoing: store.outgoing["s"] ?? [])
        XCTAssertEqual(TranscriptLayout.rows(items, echoes: store.echoes(in: "s")).map(\.id), ["o-\(turn.id)"], "one row, in the bubble's place")
    }

    func testOnlyHowTheRowEndsCountsAndAShortReplyNeedsItsOwnRow() {
        let store = TranscriptStore([:])
        let short = store.send("yes", to: "s", at: Date(timeIntervalSince1970: 1_000))
        store.mark(short.id, in: "s", .sent)
        let start = store.send("and run the whole suite once more", to: "s", at: Date(timeIntervalSince1970: 1_000))
        store.mark(start.id, in: "s", .sent)
        store.set([user(0, "oh yes", at: 1_001), user(1, "and run the whole suite once more, slowly", at: 1_002)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [short.id, start.id])
    }

    func testARowBeforeTheSendIsNotIt() {
        let store = TranscriptStore([:])
        let turn = store.send(reply, to: "s", at: Date(timeIntervalSince1970: 1_000))
        store.mark(turn.id, in: "s", .sent)
        store.set([user(0, "no, " + reply, at: 900)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [turn.id])
    }
}
