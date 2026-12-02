import SideARemoteShared
import XCTest
@testable import SideARemote

/// A count's words agree with it wherever the text is drawn plain, as a dialog's title and a pill are: there, only
/// `Formatting.inflected` inflects; the markup alone would show as written, "Quit ^[6 idle session](inflect: true)?".
@MainActor
final class InflectedTextTests: XCTestCase {
    func testPlainTextCountsAreInflectedWithoutTheirMarkup() {
        let one = 1, three = 3
        XCTAssertEqual(Formatting.inflected("^[\(one) photo](inflect: true)"), "1 photo")
        XCTAssertEqual(Formatting.inflected("^[\(three) photo](inflect: true)"), "3 photos")
        XCTAssertEqual(String(localized: "^[\(three) photo](inflect: true)"), "^[3 photo](inflect: true)", "why it is needed")
    }

    func testCleanUpsQuestionsReadAsWords() {
        XCTAssertEqual(CleanupView.archiveTitle(96, days: 30), "Archive 96 conversations older than 30 days?")
        XCTAssertEqual(CleanupView.archiveTitle(1, days: 60), "Archive 1 conversation older than 60 days?")
        XCTAssertEqual(CleanupView.restoreTitle(4), "Restore 4 archived conversations?")
        XCTAssertEqual(CleanupView.restoreTitle(1), "Restore 1 archived conversation?")
    }

    func testQuitIdlesQuestionAndPillReadAsWords() {
        XCTAssertEqual(SessionActions.QuitIdleAsk(scope: .listed(["a"], of: 1), mac: "m", fromRow: true).title, "Quit 1 idle session?")
        XCTAssertEqual(SessionActions.QuitIdleAsk(scope: .mac(count: 6, pinned: 0, snoozed: 1), mac: "m", fromRow: false).title, "Quit 6 idle sessions?")
        XCTAssertEqual(SessionActions.quitIdleDone(6), "Quit 6 idle sessions")
        XCTAssertEqual(SessionActions.quitIdleDone(1), "Quit 1 idle session")
    }
}
