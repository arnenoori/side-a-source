import SideAProtocol
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class FewerStepsTests: XCTestCase {
    private func request(_ action: IslandAction = .command("swift test"), id: RequestID = "r", gate: AllowGate? = nil,
                         truncated: Bool = false) -> RemoteRequest {
        RemoteRequest(id: id, sessionID: "s", agent: .claude, tool: "Bash", action: action, risk: .normal,
                      answers: [.allow, .deny], title: "t", arrivedAt: 0, truncated: truncated, gate: gate)
    }

    private func session(_ status: SessionStatus, background: Int? = nil, ports: [ListeningPort]? = nil) -> RemoteSession {
        var session = RemoteSession(id: "s", agent: .claude, title: "s", project: "side-a", status: status, statusAt: 1_000)
        session.backgroundTasks = background
        session.ports = ports
        return session
    }

    func testARowSwipeAllowsOnlyWhatItShowsWholeAndNeedsNoFaceID() {
        XCTAssertTrue(request().allowsFromRow)
        XCTAssertFalse(request(gate: .biometric).allowsFromRow)
        XCTAssertFalse(request(.command(String(repeating: "x", count: 40))).allowsFromRow)
        XCTAssertFalse(request(truncated: true).allowsFromRow)
        XCTAssertFalse(request(.edit(path: "/a.swift", removed: "x", added: "y")).allowsFromRow)
    }

    func testTheCardAllowsInPlaceOnlyWhenItShowsAllOfIt() {
        XCTAssertTrue(request(gate: .biometric).allowsOnCard(whole: true))
        XCTAssertFalse(request(gate: .biometric).allowsOnCard(whole: false))
        XCTAssertFalse(request(gate: .biometric, truncated: true).allowsOnCard(whole: true))
        XCTAssertFalse(request(.plan("# Plan")).allowsOnCard(whole: true))
    }

    /// A row's swipe and menu quit through the same ask as the session's title menu, idle sessions too: nothing is sent
    /// until the dialog's Quit Session.
    func testEveryQuitAsksFirst() {
        for quitting in [session(.idle), session(.finished), session(.working), session(.waiting), session(.idle, background: 2),
                         session(.idle, ports: [ListeningPort(port: 3000, process: "node")])] {
            let actions = SessionActions()
            actions.requestQuit(quitting)
            XCTAssertEqual(actions.quitting?.id, quitting.id, "\(quitting.status) asks")
            XCTAssertFalse(actions.isBusy(quitting.id), "\(quitting.status) sends nothing before the answer")
        }
    }

    /// A row's Quit opens from that row and nowhere else; the title menu's opens from the page. Its title quotes the name,
    /// as Apple's do, so an imperative title doesn't read as one sentence.
    func testAQuitOpensWhereItWasAsked() {
        let row = SessionActions(), page = SessionActions()
        row.requestQuit(session(.idle), fromRow: true)
        XCTAssertTrue(QuitConfirmation.shows(row.quitting, row: "s"))
        XCTAssertFalse(QuitConfirmation.shows(row.quitting, row: "t"), "not from another row")
        XCTAssertFalse(QuitConfirmation.shows(row.quitting, row: nil), "not from the page as well")
        page.requestQuit(session(.idle))
        XCTAssertTrue(QuitConfirmation.shows(page.quitting, row: nil))
        XCTAssertFalse(QuitConfirmation.shows(page.quitting, row: "s"))
        XCTAssertEqual(QuitConfirmation.title("Write the iOS spec"), "Quit \u{201C}Write the iOS spec\u{201D}?")
    }

    /// Quit Idle opens from the row that asked it (the idle row's swipe and menu, the Mac page's row), never from another
    /// Mac's idle row, with every Mac listed; any other ask opens from the page.
    func testAQuitIdleOpensFromTheRowThatAskedIt() {
        let first = AppModel.demo(), second = AppModel.demoSecond()
        let actions = SessionActions()
        actions.on(first).requestQuitIdle(.listed(["a", "b", "c"], of: 3), fromRow: true)
        XCTAssertTrue(QuitIdleConfirmation.shows(actions.quittingIdle, row: first.macID))
        XCTAssertFalse(QuitIdleConfirmation.shows(actions.quittingIdle, row: second.macID), "not from another Mac's row")
        XCTAssertFalse(QuitIdleConfirmation.shows(actions.quittingIdle, row: nil), "not from the page as well")
        XCTAssertFalse(actions.isBusy(SessionActions.quitIdleKey), "nothing is sent before the answer")
        actions.on(second).requestQuitIdle(.mac(count: 2, pinned: 0, snoozed: 0))
        XCTAssertTrue(QuitIdleConfirmation.shows(actions.quittingIdle, row: nil))
        XCTAssertFalse(QuitIdleConfirmation.shows(actions.quittingIdle, row: second.macID))
    }

    func testStoppingAServerAsksOnlyOfASessionAtWork() {
        let ports = [ListeningPort(port: 3000, process: "node")]
        XCTAssertFalse(SessionActions.stopAsks(session(.idle, ports: ports)))
        XCTAssertTrue(SessionActions.stopAsks(session(.working, ports: ports)))
        XCTAssertTrue(SessionActions.stopAsks(session(.finished, background: 1, ports: ports)))
    }

    func testGroupingIsKeptAcrossLaunches() throws {
        let suite = "FewerStepsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SessionsStore([], defaults: defaults).groupBy, .project)
        SessionsStore([], defaults: defaults).groupBy = .account
        XCTAssertEqual(SessionsStore([], defaults: defaults).groupBy, .account)
        SessionsStore([], defaults: defaults).groupBy = .none
        XCTAssertEqual(SessionsStore([], defaults: defaults).groupBy, .none)
    }

    func testPagingStopsAtEitherEnd() {
        let open = [request(id: "a"), request(id: "b"), request(id: "c")]
        XCTAssertEqual(ApprovalSheet.neighbor(of: "a", by: 1, in: open), "b")
        XCTAssertEqual(ApprovalSheet.neighbor(of: "b", by: -1, in: open), "a")
        XCTAssertNil(ApprovalSheet.neighbor(of: "a", by: -1, in: open))
        XCTAssertNil(ApprovalSheet.neighbor(of: "c", by: 1, in: open))
        XCTAssertNil(ApprovalSheet.neighbor(of: "gone", by: 1, in: open))
    }

    func testOnlyALongSidewaysDragTurnsAPage() {
        XCTAssertEqual(ApprovalSheet.pageOffset(for: CGSize(width: -120, height: 10)), 1)
        XCTAssertEqual(ApprovalSheet.pageOffset(for: CGSize(width: 120, height: -10)), -1)
        XCTAssertNil(ApprovalSheet.pageOffset(for: CGSize(width: 40, height: 0)))
        XCTAssertNil(ApprovalSheet.pageOffset(for: CGSize(width: 90, height: 80)))
    }

    func testAWorkingPillStaysUntilItsWorkEnds() {
        let pill = Pill()
        let id = pill.working("Compacting")
        XCTAssertEqual(pill.current?.text, "Compacting")
        XCTAssertTrue(pill.current?.working == true)
        pill.show("Compacted")
        pill.end(id)
        XCTAssertEqual(pill.current?.text, "Compacted")
        let next = pill.working("Forking")
        pill.end(next)
        XCTAssertNil(pill.current)
    }
}
