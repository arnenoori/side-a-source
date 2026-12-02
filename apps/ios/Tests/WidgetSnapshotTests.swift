import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class WidgetSnapshotTests: XCTestCase {
    /// Only a Mac with nothing running or waiting gets the centred resting state; a count with no rows keeps the header.
    func testOnlyAMacWithNothingGoingRests() {
        var snapshot = WidgetSnapshot.placeholder
        XCTAssertFalse(SessionsWidgetView.isResting(snapshot))
        (snapshot.sessions, snapshot.working, snapshot.waiting) = ([], 0, 0)
        XCTAssertTrue(SessionsWidgetView.isResting(snapshot))
        snapshot.waiting = 1
        XCTAssertFalse(SessionsWidgetView.isResting(snapshot))
    }

    func testDemoSnapshotPutsNeedsYouFirstAndKeepsTheLimits() throws {
        let model = AppModel.demo()
        let snapshot = WidgetSnapshot(model, macID: "demo")
        XCTAssertEqual(snapshot.waiting, model.sessions.rows(.needsYou).count)
        XCTAssertEqual(snapshot.working, model.sessions.rows(.working).count)
        XCTAssertLessThanOrEqual(snapshot.sessions.count, 7)
        let phases = snapshot.sessions.map(\.phase)
        XCTAssertEqual(phases, phases.sorted { $0 == .needsYou && $1 == .working })
        XCTAssertLessThanOrEqual(snapshot.accounts.count, 4)
        XCTAssertNotNil(snapshot.tightest)
        XCTAssertEqual(snapshot.sessionURL("s1"), URL(string: "sidea-remote://session/demo/s1"))
    }

}
