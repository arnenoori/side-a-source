import SideAProtocol
import XCTest
@testable import SideARemote

/// Where a link from a notification lands with more than one Mac paired.
@MainActor
final class LinkTargetTests: XCTestCase {
    /// A reply typed on a notification for a session that started after the app last heard from its Mac opens the
    /// composer on that Mac, with the reply in it, though no Mac lists the session yet.
    func testTheComposerALinkOpensIsOnTheMacItNamed() {
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        XCTAssertNil(root.model(owning: "started-since"))
        XCTAssertEqual(root.model(for: NoteTarget(session: "started-since", delivery: nil, mac: "demo-2"))?.macID, "demo-2")
        XCTAssertEqual(root.model(for: NoteTarget(session: "mini-backup"))?.macID, "demo-2", "without a Mac named, the one listing it")
    }

    /// A request link waits for its request when the Mac hasn't sent it yet. Any link opened after it ends that wait, so
    /// the request arriving late never takes the screen from where the person went since.
    func testALinkOpenedAfterARequestLinkEndsItsWait() {
        let request = DeepLink.request("r1", mac: "m1")
        XCTAssertEqual(request.awaiting { _, _ in false }, request)
        XCTAssertNil(request.awaiting { _, _ in true }, "already here: shown, not waited for")
        let later: [DeepLink] = [.session("s", mac: "m1"), .compose("s", mac: "m1"), .mac("m1"), .accounts, .account("a"), .search, .history, .settings]
        for link in later { XCTAssertNil(link.awaiting { _, _ in false }, "\(link)") }
    }
}
