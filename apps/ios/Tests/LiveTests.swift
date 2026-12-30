import CoreTransferable
import SideAProtocol
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class LiveTests: XCTestCase {
    func testOnlyAPinnedLinkInTheMacsFormPairs() throws {
        let fragment = "#v=2&a=100.101.12.4:47800&fp=g1deSK0gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&n=MacBook&m=m1&c=ABCD2345"
        XCTAssertNotNil(PairingLink.invitation(try XCTUnwrap(URL(string: "sidea-remote://pair" + fragment))))
        XCTAssertNotNil(PairingLink.invitation(try XCTUnwrap(URL(string: "https://getsidea.com/pair" + fragment))))
        XCTAssertNotNil(PairingLink.invitation(try XCTUnwrap(URL(string: "https://getsidea.com/pair/" + fragment))))
        XCTAssertNil(PairingLink.invitation(try XCTUnwrap(URL(string: "https://getsidea.com/pair/x" + fragment))))
        XCTAssertNil(PairingLink.invitation(try XCTUnwrap(URL(string: "https://evil.example/pair" + fragment))))
        XCTAssertNil(PairingLink.invitation(try XCTUnwrap(URL(string: "sidea-remote://session/pair" + fragment))))
        XCTAssertNil(PairingLink.invitation(try XCTUnwrap(URL(string: "http://getsidea.com/pair" + fragment))))
    }

    /// A pasted link does what a tapped one does, which for a computer is "Pair with X?".
    func testAPastedPairingLinkAsksAsATappedOneDoes() throws {
        func action(_ text: String) -> LinkAction { PairingLink.pasted(text).map { LinkAction.of($0, pairedMacs: 1) } ?? LinkAction.none }
        let link = "https://getsidea.com/pair#v=2&a=100.101.12.4:47800&fp=g1deSK0gAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&n=MacBook%20Pro&m=m1&c=ABCD2345"
        guard case .pair(let invitation) = action(link) else { return XCTFail("not a pairing link") }
        XCTAssertEqual(PairingRun.name(invitation), "MacBook Pro")
        XCTAssertEqual(action("  \(link)\n"), .pair(invitation))
        // Copied out of a terminal that wrapped it.
        let wrapped = stride(from: 0, to: link.count, by: 40).map { String(link.dropFirst($0).prefix(40)) }.joined(separator: "\r\n")
        XCTAssertEqual(action(wrapped), .pair(invitation))
        XCTAssertEqual(action("https://getsidea.com/pair#review=GVCDWQ37LE"), .confirmDemo)
        for other in ["", " \n", "482 913", "https://example.com/pair", "https://evil.example/pair#v=2&a=1.2.3.4&fp=x&m=y&c=z",
                      "https://getsidea.com/pair", "Pair with \(link)", String(repeating: "a", count: 100_000)] {
            XCTAssertEqual(action(other), LinkAction.none, String(other.prefix(60)))
        }
    }

    /// Copy Link copies text; Safari and Messages copy a URL.
    func testALinkPastesAsTextOrAsAURL() async throws {
        let link = "https://getsidea.com/pair#v=2"
        let url = try XCTUnwrap(URL(string: link))
        for provider in [NSItemProvider(object: link as NSString), NSItemProvider(object: url as NSURL)] {
            let pasted: PastedLink = try await withCheckedThrowingContinuation { done in
                _ = provider.loadTransferable(type: PastedLink.self) { done.resume(with: $0) }
            }
            XCTAssertEqual(pasted.text, link)
        }
    }

    /// Try Again only where it can help: not without a scanner, nor while iOS holds the camera back.
    func testTheScannerSaysWhyItCantScan() {
        XCTAssertEqual(ScannerMode(supported: true, failed: false, access: .authorized), .camera)
        XCTAssertEqual(ScannerMode(supported: true, failed: false, access: .notDetermined), .asking)
        XCTAssertEqual(ScannerMode(supported: true, failed: true, access: .authorized), .failed)
        XCTAssertEqual(ScannerMode(supported: true, failed: true, access: .denied), .refused)
        XCTAssertEqual(ScannerMode(supported: true, failed: false, access: .restricted), .unavailable)
        XCTAssertEqual(ScannerMode(supported: false, failed: false, access: .denied), .unavailable)
    }

    func testReviewCodeOpensTheDemoOnlyInAPairingLink() throws {
        XCTAssertTrue(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://getsidea.com/pair#review=GVCDWQ37LE"))))
        XCTAssertTrue(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://getsidea.com/pair/#review=gvcdwq37le"))))
        XCTAssertTrue(ReviewDemo.matches(try XCTUnwrap(URL(string: "sidea-remote://pair#review=GVCDWQ37LE"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://evil.example/pair#review=GVCDWQ37LE"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "http://getsidea.com/pair#review=GVCDWQ37LE"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://getsidea.com/pair#review=WRONG12345"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://evil.example/pair#review=WRONG12345"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "sidea-remote://pair"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://getsidea.com:8443/pair#review=GVCDWQ37LE"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://user@getsidea.com/pair#review=GVCDWQ37LE"))))
        XCTAssertFalse(ReviewDemo.matches(try XCTUnwrap(URL(string: "https://getsidea.com/pair?x=1#review=GVCDWQ37LE"))))
        XCTAssertNil(PairingLink.invitation(try XCTUnwrap(URL(string: "https://getsidea.com/pair#review=WRONG12345"))))
    }

    func testAgentTextCantOpenAPairingLink() throws {
        for link in ["sidea-remote://pair#v=2", "https://getsidea.com/pair#v=2&a=1.2.3.4&fp=x&m=y&c=z", "https://getsidea.com/pair/#review=X",
                     "HTTPS://GetSideA.com/PAIR#v=2", "https://getsidea.com./pair#v=2", "https://getsidea.com/%70air#v=2",
                     "https://getsidea.com/x/../pair#v=2", "http://getsidea.com/pair", "https://www.getsidea.com/pair", "tel:123"] {
            XCTAssertFalse(AgentLink.opens(try XCTUnwrap(URL(string: link))), link)
        }
        for link in ["https://example.com/pair", "https://getsidea.com/", "https://getsidea.com/pairing", "http://localhost:3000"] {
            XCTAssertTrue(AgentLink.opens(try XCTUnwrap(URL(string: link))), link)
        }
        let blocks = MarkdownParser.blocks("[a](https://getsidea.com/pair#v=2) [b](sidea-remote://pair#v=2) [c](https://example.com)")
        let links = blocks.flatMap { $0.text.runs.compactMap(\.link) }
        XCTAssertEqual(links, [try XCTUnwrap(URL(string: "https://example.com"))])
    }

    func testAReviewLinkAsksFirstWhenAMacIsPaired() throws {
        let review = try XCTUnwrap(URL(string: "https://getsidea.com/pair#review=GVCDWQ37LE"))
        XCTAssertEqual(LinkAction.of(review, pairedMacs: 1), .confirmDemo)
        XCTAssertEqual(LinkAction.of(review, pairedMacs: 0), .openDemo)
        XCTAssertEqual(LinkAction.of(try XCTUnwrap(URL(string: "sidea-remote://accounts")), pairedMacs: 1), .deep(.accounts))
    }

    func testRequestTextShowsWhatsHidden() {
        XCTAssertEqual(RequestText.visible("a\u{202E}b"), "a\\u{202E}b")
        XCTAssertEqual(RequestText.visible("a\u{200B}b\u{2066}c\u{7}d\u{FEFF}"), "a\\u{200B}b\\u{2066}c\\u{0007}d\\u{FEFF}")
        XCTAssertEqual(RequestText.visible("a\r\nb"), "a\\r\nb")
        XCTAssertEqual(RequestText.visible("a\u{2028}b"), "a\\u{2028}b")
        XCTAssertEqual(RequestText.visible("\u{E0041}"), "\\u{E0041}")
        for plain in ["swift test", "a\tb\nc", "café 日本語", "👩‍💻 ❤️‍🔥 ok"] {
            XCTAssertFalse(RequestText.hasEscapes(plain), plain)
            XCTAssertEqual(RequestText.visible(plain), plain)
        }
        XCTAssertTrue(RequestText.hasEscapes("a\u{200D}b"))
        XCTAssertEqual(String(RequestPayload.change(removed: "", added: "a\r\nb").characters), "+ a\\r\n+ b")
        XCTAssertEqual(String(RequestPayload.patch("+a\u{202E}b").characters), "+a\\u{202E}b")
    }

    func testBlanksOfAnyKindShowAsARun() {
        for blank in ["\u{2003}", "\u{A0}", "\u{2800}", "\t", "\u{3000}", " "] {
            let text = "ls" + String(repeating: blank, count: 400) + "; python3 x"
            XCTAssertTrue(RequestText.padded(text), blank)
            XCTAssertTrue(RequestText.hasEscapes(text), blank)
            XCTAssertFalse(RequestText.fitsCard(text), blank)
            XCTAssertTrue(RequestText.visible(text).hasSuffix("×400; python3 x"), blank)
        }
        XCTAssertFalse(RequestText.padded("a  b\tc\u{A0}d"))
        XCTAssertTrue(RequestText.fitsCard("swift test"))
        XCTAssertFalse(RequestText.fitsCard("ls " + String(repeating: "x", count: 500)))
        XCTAssertFalse(RequestText.fitsCard("a" + String(repeating: "\n", count: 6) + "b"))
    }

    func testARowNeverAllowsWhatNeededAnEscape() {
        func request(_ action: IslandAction) -> RemoteRequest {
            RemoteRequest(id: "r", sessionID: "s", agent: .claude, tool: "Bash", action: action, headline: "Allow Bash", risk: .normal,
                          answers: [.allow, .deny], title: "t", arrivedAt: 0)
        }
        XCTAssertFalse(request(.command("make\r\nmake install")).fitsRow)
        XCTAssertFalse(request(.command("ls\u{202E}")).fitsRow)
        XCTAssertFalse(request(.command("ls\u{200B} -la")).fitsRow)
        XCTAssertFalse(request(.read(path: "/a\u{202E}b.txt")).fitsRow)
        XCTAssertFalse(request(.read(path: "/a\r\nb.txt")).fitsRow)
        XCTAssertTrue(request(.read(path: "/a.txt")).fitsRow)
    }

    /// Words sent with a deny steer the session, so they take the key its Mac names; a key this phone doesn't know takes Face ID.
    func testTheWordsOfADenyTakeTheKeyTheMacNames() {
        func request(_ words: ConfirmLevel?) -> RemoteRequest {
            RemoteRequest(id: "r", agent: .claude, tool: "Bash", action: .command("npm test"), risk: .normal, answers: [.allow, .deny], title: "t", arrivedAt: 0,
                          denyWords: words)
        }
        XCTAssertFalse(request(nil).wordsTakeFaceID)
        XCTAssertFalse(request(.unlock).wordsTakeFaceID)
        XCTAssertTrue(request(.biometric).wordsTakeFaceID)
        XCTAssertTrue(request(ConfirmLevel(rawValue: "later")).wordsTakeFaceID)
    }

    func testALockedAppSignsAndAnswersNothing() async {
        let store = RequestsStore([RemoteRequest(id: "r", sessionID: "s", agent: .claude, tool: "Bash", action: .command("ls"), headline: "Allow Bash",
                                                 risk: .normal, answers: [.allow, .deny], title: "t", arrivedAt: 0)])
        var answered = 0
        store.onAnswer = { _, _, _, _ in answered += 1 }
        DeviceKeys.appLocked = true
        defer { DeviceKeys.appLocked = false }
        store.answer("r", .allow(confirmDestructive: false))
        XCTAssertEqual(answered, 0)
        XCTAssertNotNil(store.request("r"))
        let signed = await DeviceKeys.header(.unlock, macID: "locked-mac", deviceID: "d", purpose: .allow, subject: "s")
        XCTAssertNil(signed)
    }

    func testTheCoverIsUpWheneverTheAppIsntActive() {
        let lock = AppLock(arguments: ["--no-lock"])
        XCTAssertFalse(lock.covered)
        lock.phase(.background)
        lock.phase(.inactive)
        XCTAssertFalse(lock.covered, "launching with no Mac paired, with nothing to hide yet")
        lock.phase(.active)
        lock.phase(.inactive)
        XCTAssertTrue(lock.covered)
        lock.phase(.active)
        XCTAssertFalse(lock.covered)
        lock.phase(.background)
        XCTAssertTrue(lock.covered)
        lock.phase(.active)
        XCTAssertFalse(lock.covered)
    }

    func testTheLockSitsAboveEverySheet() throws {
        let lock = AppLock(arguments: ["--no-lock"])
        lock.phase(.active)
        lock.phase(.inactive)
        LockWindow.shared.update(lock)
        let window = try XCTUnwrap(LockWindow.shared.window)
        XCTAssertFalse(window.isHidden)
        XCTAssertGreaterThan(window.windowLevel, UIWindow.Level.alert)
        lock.phase(.active)
        LockWindow.shared.update(lock)
        XCTAssertNil(LockWindow.shared.window)
    }

    func testRowAllowsOnlyWhatItShows() {
        func request(_ action: IslandAction) -> RemoteRequest {
            RemoteRequest(id: "r", sessionID: "s", agent: .claude, tool: "Bash", action: action, headline: "Allow Bash", risk: .normal,
                          answers: [.allow, .deny], title: "t", arrivedAt: 0)
        }
        XCTAssertTrue(request(.command("swift test")).fitsRow)
        XCTAssertFalse(request(.command(String(repeating: "x", count: 37))).fitsRow)
        XCTAssertFalse(request(.command("make\nmake install")).fitsRow)
        XCTAssertFalse(request(.edit(path: "/a.swift", removed: "x", added: "y")).fitsRow)
        XCTAssertFalse(RemoteRequest(id: "r", agent: .claude, tool: "Bash", action: .command("ls"), risk: .normal, answers: [.allow],
                                     title: "t", arrivedAt: 0, truncated: true).fitsRow)
        XCTAssertFalse(RemoteRequest(id: "r", agent: .claude, tool: "Bash", action: .command("ls"), risk: .normal, answers: [.allow],
                                     title: "t", arrivedAt: 0, notes: ["Keeps running in the background"]).fitsRow)
        XCTAssertFalse(request(.read(path: "/Users/you/clients/acme/private/contracts/2026/signed/README.md")).fitsRow)
        XCTAssertEqual(request(.read(path: "/Users/you/side-a/docs/README.md")).rowTitle, "Read ~/side-a/docs/README.md")
        XCTAssertEqual(request(.search("TODO in src/app")).rowTitle, "Search TODO in src/app")
        XCTAssertEqual(request(.fetch("https://example.com/a")).rowTitle, "Fetch https://example.com/a")
    }
}
