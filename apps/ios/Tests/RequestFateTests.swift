import Foundation
import SideAProtocol
import XCTest
@testable import SideARemote

/// A notification's request, opened after it was answered or before its computer could be reached.
@MainActor
final class RequestFateTests: XCTestCase {
    private func ask(_ id: RequestID = "r1") -> RemoteRequest {
        RemoteRequest(id: id, sessionID: "s1", agent: .claude, tool: "Bash", action: .command("swift test"), risk: .normal, answers: [.allow, .deny],
                      title: "Fix the relay notices", arrivedAt: 0)
    }

    private func model(_ state: MacConnection.State) -> AppModel {
        AppModel(mac: MacConnection(name: "MacBook Pro", state: state, lastSeen: .now), sessions: SessionsStore([]), requests: RequestsStore([]),
                 transcripts: TranscriptStore([:]), accounts: AccountsStore([]), history: HistoryStore([]), isDemo: false, paired: true)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(what)
    }

    func testARequestOffTheMacsListIsSettled() async {
        let model = model(.live)
        model.requests.onCheck = { _ in .closed(why: nil) }
        let answered = await model.fate(of: "r1")
        XCTAssertEqual(answered, .settled(why: nil))
        XCTAssertEqual(RequestFate.pill(nil), "Already answered")
        model.requests.onCheck = { _ in .closed(why: "Session ended") }
        let ended = await model.fate(of: "r1")
        XCTAssertEqual(ended, .settled(why: "Session ended"))
        XCTAssertEqual(RequestFate.pill("Session ended"), "Session ended", "nobody answered it")
    }

    func testARequestTheMacStillHasIsWaitedFor() async throws {
        let model = model(.live)
        var checks = 0
        model.requests.onCheck = { _ in checks += 1; return .open }
        let fate = Task { await model.fate(of: "r1") }
        try await eventually("never asked the Mac") { checks > 0 }
        model.requests.replace(["r1": ask()])
        let found = await fate.value
        XCTAssertEqual(found, .open(ask()), "the push came before its event")
    }

    /// However long it's away: the wait used to end after 10 seconds without a word.
    func testAMacOutOfReachIsWaitedForAndAskedOnceItsBack() async throws {
        let model = model(.offline(.macUnreachable))
        var checks = 0, fate: RequestFate?
        model.requests.onCheck = { _ in checks += 1; return .closed(why: nil) }
        let waiting = Task { fate = await model.fate(of: "r1") }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(checks, 0)
        XCTAssertNil(fate, "nothing is claimed about a Mac nobody asked")
        model.mac.state = .live
        await waiting.value
        XCTAssertEqual(fate, .settled(why: nil))
        XCTAssertEqual(checks, 1)
    }

    func testAMacThatDropsMidQuestionIsAskedAgain() async throws {
        struct Dropped: Error {}
        let model = model(.live)
        var checks = 0
        model.requests.onCheck = { _ in
            checks += 1
            guard checks > 1 else { model.mac.state = .reconnecting(since: .now); throw Dropped() }
            return .closed(why: nil)
        }
        let fate = Task { await model.fate(of: "r1") }
        try await eventually("never asked the Mac") { checks == 1 }
        model.mac.state = .live
        let settled = await fate.value
        XCTAssertEqual(settled, .settled(why: nil))
        XCTAssertEqual(checks, 2)
    }

    func testGoingElsewhereEndsTheWait() async {
        let model = model(.offline(.macUnreachable))
        let fate = Task { await model.fate(of: "r1") }
        await Task.yield()
        fate.cancel()
        let ended = await fate.value
        XCTAssertNil(ended)
    }

    func testANotificationsLinkCarriesItsSession() throws {
        let push = PushPayload(t: PushKind.question.rawValue, mac: "m1", sent: 1_800_000_000.25, rid: "r1", sid: "claude:s 1&x")
        let link = try XCTUnwrap(AppDelegate.link(for: push))
        XCTAssertEqual(DeepLink(link), .request("r1", mac: "m1", session: "claude:s 1&x", sent: 1_800_000_000.25))
        XCTAssertEqual(DeepLink(try XCTUnwrap(URL(string: "sidea-remote://request/m1/r1"))), .request("r1", mac: "m1"), "one from an older version")
    }

    // MARK: Where in the chat it was

    private func step(_ id: String, from start: Timestamp, to end: Timestamp? = nil) -> TranscriptTool {
        TranscriptTool(id: id, name: "Bash", summary: id, status: end == nil ? .running : .ok, startedAt: start, endedAt: end)
    }

    private func place(_ messages: [TranscriptMessage], sent: Timestamp?, earlier: Int = 0) -> AskedStep.Place? {
        let items = TranscriptLayout.folded(TranscriptLayout.items(messages: messages, earlier: earlier), working: false, since: nil)
        return AskedStep(request: "r1", sent: sent).place(in: items, of: messages, earlier: earlier)
    }

    private var chat: [TranscriptMessage] {
        [TranscriptMessage(seq: 4, uuid: "u4", role: .user, at: 10, text: "Fix it"),
         TranscriptMessage(seq: 5, uuid: "u5", role: .tools, at: 11, tools: [step("look", from: 11, to: 12)]),
         TranscriptMessage(seq: 6, uuid: "u6", role: .assistant, at: 13, text: "I'll run the tests."),
         TranscriptMessage(seq: 7, uuid: "u7", role: .tools, at: 14, tools: [step("test", from: 14, to: 40)]),
         TranscriptMessage(seq: 8, uuid: "u8", role: .tools, at: 41, tools: [step("commit", from: 41, to: 42)]),
         TranscriptMessage(seq: 9, uuid: "u9", role: .assistant, at: 43, text: "Done.")]
    }

    func testTheChatOpensAtTheStepThatWaited() throws {
        guard case .row(let row, let fold)? = place(chat, sent: 15) else { return XCTFail("not found") }
        XCTAssertEqual(row, "t-test")
        XCTAssertNotNil(fold, "its turn is folded once it's over")
        XCTAssertNil(place(chat, sent: nil), "a link from an older version doesn't say when")
    }

    /// The Mac holds its push back a while, so a quick step beside the one that waits is over by then.
    func testAStepThatWasOverIsNotTheOneThatWaited() throws {
        let messages = [TranscriptMessage(seq: 1, uuid: "u1", role: .user, at: 10, text: "Clean up"),
                        TranscriptMessage(seq: 2, uuid: "u2", role: .tools, at: 11, tools: [step("remove", from: 11, to: 100), step("read", from: 11, to: 12)]),
                        TranscriptMessage(seq: 3, uuid: "u3", role: .assistant, at: 101, text: "Done.")]
        guard case .row(let row, _)? = place(messages, sent: 21) else { return XCTFail("not found") }
        XCTAssertEqual(row, "t-remove")
    }

    func testAnOldPageNamesNoStep() {
        XCTAssertNil(place(Array(chat.prefix(3)), sent: 15), "the last step held is an older one")
        XCTAssertEqual(place(Array(chat.suffix(2)), sent: 15, earlier: 8), .earlier)
        XCTAssertEqual(place(Array(chat.prefix(2) + chat.suffix(1)), sent: 15, earlier: 4), .leftOut(6))
    }

    func testARequestThisPhoneHeldOpensAtItsOwnLine() {
        let model = model(.live)
        model.transcripts.record(.elsewhere("Answered on Mac"), for: ask(), in: "s1")
        let items = TranscriptLayout.items(messages: chat, earlier: 0, answered: model.transcripts.answered["s1"] ?? [])
        XCTAssertEqual(AskedStep(request: "r1", sent: 15).place(in: items, of: chat, earlier: 0), .row("a-r1", fold: nil))
    }
}
