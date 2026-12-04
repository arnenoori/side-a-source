import SideAProtocol
import XCTest
@testable import SideARemote
import SwiftUI

/// Quit Idle from the idle sessions row quits exactly what that row lists and its question counts those; from the Mac's
/// page it is the Mac's own rule, and its question says what that takes, pinned and snoozed sessions included.
@MainActor
final class QuitIdleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(_ id: String, _ status: SessionStatus = .idle, minutes: Double = 45, headless: Bool = false,
                         background: Int? = nil) -> RemoteSession {
        RemoteSession(id: id, agent: .claude, title: id, project: "side-a", status: status, statusAt: now.timeIntervalSince1970 - minutes * 60,
                      headless: headless, backgroundTasks: background)
    }

    func testTheRowQuitsExactlyTheIdleSessionsItListsWhateverTheirAge() throws {
        // Idle two minutes is idle to a row that lists it, and so is one a Mac whose clock runs ahead says went idle just now.
        let listed = [session("a"), session("b", minutes: 2), session("c", minutes: 600), session("ahead", minutes: -1)]
        let scope = try XCTUnwrap(SessionActions.quitIdleScope(listed: listed, now: now))
        XCTAssertEqual(scope, .listed(["a", "b", "c", "ahead"], of: 4))
        let ask = SessionActions.QuitIdleAsk(scope: scope, mac: "m1", fromRow: true)
        XCTAssertEqual(ask.title, "Quit 4 idle sessions?")
        XCTAssertNil(ask.message)
    }

    func testOneTheRowListsButTheMacWouldntQuitAsIdleStaysAndTheQuestionSaysSo() throws {
        let listed = [session("a"), session("stopped", .unknown), session("job", background: 1), session("run", headless: true)]
        let scope = try XCTUnwrap(SessionActions.quitIdleScope(listed: listed, now: now))
        XCTAssertEqual(scope, .listed(["a"], of: 4))
        let ask = SessionActions.QuitIdleAsk(scope: scope, mac: "m1", fromRow: true)
        XCTAssertEqual(ask.title, "Quit 1 of 4 idle sessions?", "the row's own number, never another")
        XCTAssertEqual(ask.message, "Stopped sessions, sessions with a background job and automated runs keep running.")
        XCTAssertNil(SessionActions.quitIdleScope(listed: [session("job", background: 2)], now: now), "nothing to quit, no Quit Idle")
    }

    /// The capture that found it: the demo lists five idle sessions and snoozes a sixth. The row asks about its five; the
    /// Mac's page asks about all six and says one of them is snoozed.
    func testTheDemosRowAndMacPageEachSayWhatTheyQuit() throws {
        let model = AppModel.demo(now: now)
        let pinned = model.tools.isPinned, snoozed = { (session: RemoteSession) in model.tools.snooze(of: session, now: self.now) != nil }
        let listed = model.sessions.rows(.idle).filter { !pinned($0) && !snoozed($0) }
        let row = SessionActions.QuitIdleAsk(scope: try XCTUnwrap(SessionActions.quitIdleScope(listed: listed, now: now)), mac: model.macID, fromRow: true)
        XCTAssertEqual(row.title, "Quit \(listed.count) idle sessions?")
        guard case .listed(let quit, _) = row.scope else { return XCTFail("a row quits what it lists") }
        XCTAssertEqual(Set(quit), Set(listed.map(\.id)))
        XCTAssertFalse(quit.contains { id in model.sessions.session(id).map(snoozed) ?? false }, "never a snoozed one it doesn't list")

        let page = try XCTUnwrap(SessionActions.quitIdleScope(mac: model.sessions.sessions, pinned: pinned, snoozed: snoozed, now: now))
        XCTAssertEqual(page, .mac(count: listed.count + 1, pinned: 0, snoozed: 1))
        let ask = SessionActions.QuitIdleAsk(scope: page, mac: model.macID, fromRow: true)
        XCTAssertEqual(ask.title, "Quit \(listed.count + 1) idle sessions?")
        XCTAssertEqual(ask.message, "Sessions idle for 30 minutes or more, including 1 snoozed.")
    }

    func testTheMacPagesRuleIsTheMacsAndCountsPinnedAndSnoozedOnes() throws {
        let sessions = [session("old"), session("pinned"), session("snoozed"), session("ready", .finished), session("fresh", minutes: 10),
                        session("job", background: 1), session("stopped", .unknown), session("run", headless: true), session("busy", .working)]
        let scope = SessionActions.quitIdleScope(mac: sessions, pinned: { $0.id == "pinned" }, snoozed: { $0.id == "snoozed" }, now: now)
        XCTAssertEqual(scope, .mac(count: 4, pinned: 1, snoozed: 1), "idle or finished for half an hour, as the Mac's quitsAsIdle")
        XCTAssertEqual(SessionActions.QuitIdleAsk(scope: try XCTUnwrap(scope), mac: "m1", fromRow: true).message,
                       "Sessions idle for 30 minutes or more, including 1 pinned and 1 snoozed.")
        XCTAssertEqual(SessionActions.QuitIdleAsk(scope: .mac(count: 2, pinned: 0, snoozed: 0), mac: "m1", fromRow: true).message,
                       "Sessions idle for 30 minutes or more.")
        XCTAssertNil(SessionActions.quitIdleScope(mac: [session("fresh", minutes: 10)], pinned: { _ in false }, snoozed: { _ in false }, now: now))
    }

    /// One at a time, each checked as it goes: one that went to work since the question stays, one that failed doesn't
    /// stop the rest, and a cancel does.
    func testTheRowQuitsEachInTurnAndLeavesOneThatWentToWork() async {
        var current = ["a": session("a"), "b": session("b"), "c": session("c"), "d": session("d")]
        current["b"]?.status = .working
        current["c"] = nil
        var sent: [SessionKey] = []
        struct Refused: Error {}
        let done = await SessionActions.quitEach(["a", "b", "c", "d", "e"], current: { current[$0] }, quit: { id in
            sent.append(id)
            if id == "d" { throw Refused() }
        })
        XCTAssertEqual(sent, ["a", "d"], "b went to work and c went: neither is sent")
        XCTAssertEqual(done.quit, ["a"])
        XCTAssertTrue(done.failure is Refused)

        sent = []
        current = ["a": session("a"), "b": session("b")]
        let cancelled = await SessionActions.quitEach(["a", "b"], current: { current[$0] }, quit: { id in
            sent.append(id)
            throw ToolError.cancelled
        })
        XCTAssertEqual(sent, ["a"])
        XCTAssertTrue(cancelled.quit.isEmpty)
    }
}

@MainActor
extension QuitIdleTests {
    private func quitSessionRow(_ id: String) -> RemoteSession {
        RemoteSession(id: id, agent: .claude, title: id, project: "side-a", status: .idle, statusAt: 1_000)
    }

    /// A destructive swipe action makes UIKit drop the row itself; a quit that asks first, or fails, leaves the row in
    /// the data, and the list's next update aborts on "invalid number of items in section".
    func testASwipeQuitIsNeverDestructiveButTheMenuOneIs() {
        XCTAssertNil(QuitButton.role(swipe: true))
        XCTAssertEqual(QuitButton.role(swipe: false), .destructive)
    }

    func testAQuitSessionIsRecordedSoItsPageCanPop() {
        let store = SessionsStore([quitSessionRow("a"), quitSessionRow("b")])
        XCTAssertTrue(store.ended.isEmpty)
        store.markEnded(["a"])
        XCTAssertEqual(store.ended, ["a"])
        store.markEnded(["b", "a"])
        XCTAssertEqual(store.ended, ["a", "b"])
    }

    func testThePathIsCutAtTheQuitSessionAndEverythingPushedOverIt() {
        let step = Route.turnDiff("a", turn: "t1")
        let path: [Route] = [.session("a", mac: "m"), step]
        XCTAssertEqual(GoneSessions.firstEnded(in: path) { id, _ in id == "a" }, 0)
        XCTAssertNil(GoneSessions.firstEnded(in: path) { _, _ in false })
        let two: [Route] = [.session("b", mac: "m"), .session("a", mac: "m"), step]
        XCTAssertEqual(GoneSessions.firstEnded(in: two) { id, _ in id == "a" }, 1)
        XCTAssertNil(GoneSessions.firstEnded(in: [.waiting(mac: "m")]) { _, _ in true })
    }

    func testAPushedPageOfAQuitSessionIsCutEvenWhenItsOwnPageIsNotInThePath() {
        let path: [Route] = [.account("x", mac: "m"), .turnDiff("a", turn: "t")]
        XCTAssertEqual(GoneSessions.firstEnded(in: path) { id, _ in id == "a" }, 1)
    }
}
