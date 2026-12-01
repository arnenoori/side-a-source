import XCTest
@testable import SideARemote

@MainActor
final class DemoEntryTests: XCTestCase {
    /// iOS shows its notification prompt once: answered in the demo, the one after a real pairing could never ask.
    func testLookAroundNeverAsksForNotificationsNorStartsTheActivity() {
        let root = AppRoot()
        var lockScreen = 0
        root.startLockScreen = { lockScreen += 1 }
        root.openDemo()
        XCTAssertTrue(root.model.isDemo)
        XCTAssertTrue(root.reviewing, "Leave Demo shows")
        XCTAssertEqual(lockScreen, 0)
        root.leaveDemo()
        XCTAssertFalse(root.model.isDemo)
        XCTAssertFalse(root.reviewing)
        XCTAssertEqual(lockScreen, 0)
    }

    func testAppReviewsLinkStillShowsTheLockScreen() {
        let root = AppRoot()
        var lockScreen = 0
        root.startLockScreen = { lockScreen += 1 }
        root.openDemo(review: true)
        XCTAssertTrue(root.model.isDemo)
        XCTAssertEqual(lockScreen, 1)
        root.leaveDemo()
    }
}
