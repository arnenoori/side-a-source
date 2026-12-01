import SideAProtocol
import UIKit
import XCTest
@testable import SideARemote

/// Retry on the Not-sent line sends without waiting on the tray: a photo still uploading, or one that failed, stays in the
/// tray for the next message instead of vanishing with it.
@MainActor
final class TrayKeepsUnreadyTests: XCTestCase {
    func testOnlyReadyPhotosGoAndTheRestStay() throws {
        let tray = ComposerAttachments()
        tray.giveBack(["p1"], of: "picked", to: "s")
        let uploading = try XCTUnwrap(tray.reserve(preview: UIImage(), in: "s"))
        let failed = try XCTUnwrap(tray.reserve(preview: UIImage(), in: "s"))
        tray.fail(failed, "The photo couldn't be read.", in: "s")
        XCTAssertEqual(tray.take("s", for: "t"), ["p1"])
        XCTAssertEqual(tray.items("s").map(\.id), [uploading, failed])
        XCTAssertEqual(tray.take("s"), [], "nothing ready is left")
        XCTAssertEqual(tray.items("s").count, 2)
    }

    func testAllReadyEmptiesTheTray() {
        let tray = ComposerAttachments()
        tray.giveBack(["p1", "p2"], of: "picked", to: "s")
        XCTAssertEqual(tray.take("s"), ["p1", "p2"])
        XCTAssertTrue(tray.items("s").isEmpty)
    }
}
