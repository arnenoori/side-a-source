import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class SessionListChromeTests: XCTestCase {
    private func session(_ id: String = "s") -> RemoteSession {
        RemoteSession(id: id, agent: .claude, title: "Fix the sync test", project: "side-a", accountName: "Work", status: .idle, statusAt: 1_000)
    }

    private func model(_ sessions: [RemoteSession], state: MacConnection.State) -> AppModel {
        AppModel(mac: MacConnection(name: "Mac", state: state, lastSeen: .now), sessions: SessionsStore(sessions),
                 requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                 history: HistoryStore([]), isDemo: true, paired: true)
    }

    func testAnAsleepMacCoversOnlyAnEmptyList() {
        XCTAssertTrue(model([], state: .offline(.macAsleep)).coversAsleep)
        XCTAssertFalse(model([session()], state: .offline(.macAsleep)).coversAsleep, "loaded sessions stay readable")
        XCTAssertFalse(model([], state: .offline(.macUnreachable)).coversAsleep)
        XCTAssertFalse(model([], state: .live).coversAsleep)
    }

    func testTryAgainIsOfferedWhereTheMacMayAnswerNow() {
        XCTAssertTrue(MacConnection.Offline.macUnreachable.offersTryAgain)
        XCTAssertTrue(MacConnection.Offline.macAsleep.offersTryAgain)
        XCTAssertFalse(MacConnection.Offline.revoked.offersTryAgain)
        XCTAssertFalse(MacConnection.Offline.appOutdated.offersTryAgain)
        XCTAssertFalse(MacConnection.Offline.incompatible(installed: nil).offersTryAgain)
    }

    func testARowLeavesOutWhatTheSubheaderOverItNames() {
        let other = RemoteSession(id: "o", agent: .claude, title: "Ship it", project: "site", accountName: "Personal", status: .idle)
        let context = RowContext([session(), other])
        XCTAssertEqual(context.metadata(session(), title: "Fix the sync test", under: .none), "side-a · Work")
        XCTAssertEqual(context.metadata(session(), title: "Fix the sync test", under: .project), "Work")
        XCTAssertEqual(context.metadata(session(), title: "Fix the sync test", under: .account), "side-a")
        XCTAssertEqual(RowMarks.handoff(.codex), "from Codex", "where it came from, beside whatever it says now")
    }

    func testStatusOpensTheOneMacShownAndNoneWhileEveryMacIs() {
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        XCTAssertNil(MacsMenu.statusMac(shown: nil, in: root))
        XCTAssertEqual(MacsMenu.statusMac(shown: "demo-2", in: root)?.mac.name, "Mac mini")
        XCTAssertNil(MacsMenu.statusMac(shown: "gone", in: root))
    }
}
