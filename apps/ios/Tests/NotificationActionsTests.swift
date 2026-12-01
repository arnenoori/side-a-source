import SideAProtocol
import UserNotifications
import XCTest
@testable import SideARemote

@MainActor
final class NotificationActionsTests: XCTestCase {
    private func titles(_ category: PushCategory) -> [String] { NotificationCategories.actions(category).map(\.title) }

    func testARequestsButtonsGoAsTheAppsDoDenyBeforeAllow() {
        XCTAssertEqual(titles(.request), ["Deny", "Allow", "Open"])
        XCTAssertEqual(titles(.requestSafe), ["Deny", "Allow", "Open"])
        XCTAssertEqual(NotificationCategories.actions(.request).map(\.identifier), ["DENY", "ALLOW", "OPEN"])
    }

    func testOneOnlyTheAppCanAllowSaysWhereItGoes() {
        XCTAssertEqual(titles(.requestDestructive), ["Deny", "Review in Side A"])
        let review = NotificationCategories.actions(.requestDestructive)[1]
        XCTAssertEqual(review.identifier, "OPEN", "it opens the request as Open does")
        XCTAssertTrue(review.options.contains(.foreground))
        XCTAssertEqual(titles(.limit), ["Open"])
        XCTAssertEqual(titles(.answered), [])
    }

    func testACommandsPathStaysWholeWhereALineHoldsIt() {
        let command = "rm -rf ~/Library/Caches/side-a-build"
        let set = CommandBreaks.unbroken(command, longest: 32)
        XCTAssertFalse(set.contains("\u{200B}"))
        XCTAssertTrue(set.contains("side\u{2060}-\u{2060}a"), "no break after its dashes")
        XCTAssertEqual(set.replacingOccurrences(of: "\u{2060}", with: ""), command)
        // Too long for the line: it breaks where the line ends, as a terminal does.
        let narrow = CommandBreaks.unbroken(command, longest: 12)
        XCTAssertTrue(narrow.contains("C\u{200B}a\u{200B}c"))
        XCTAssertEqual(narrow.replacingOccurrences(of: "\u{200B}", with: "").replacingOccurrences(of: "\u{2060}", with: ""), command)
    }
}
