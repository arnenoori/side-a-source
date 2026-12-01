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

    /// The list decides whether the capsule has a row by the same rule the capsule draws by.
    func testTheCapsuleWaitsForTheFadeExceptToAskForAPairingOnALiveMac() {
        let reconnecting = model([session()], state: .reconnecting(since: .now))
        XCTAssertNil(ConnectionNotice.shown(for: reconnecting, faded: false), "a blip on coming back says nothing")
        XCTAssertEqual(ConnectionNotice.shown(for: reconnecting, faded: true)?.title, "Reconnecting…")
        let asleep = model([session()], state: .offline(.macAsleep))
        XCTAssertNil(ConnectionNotice.shown(for: asleep, faded: false))
        XCTAssertEqual(ConnectionNotice.shown(for: asleep, faded: true)?.action, .tryAgain)
        XCTAssertNil(ConnectionNotice.shown(for: model([session()], state: .live), faded: false), "a live Mac with its keys has nothing to say")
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
}
