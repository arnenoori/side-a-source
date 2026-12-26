import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UserNotifications
import XCTest
@testable import SideARemote

/// With several computers paired a notification leads with the one asking, and that name is as hard to forge as the rest
/// of its words, while renaming a computer costs nothing already on the Lock Screen its buttons.
@MainActor
final class NotificationComputerTests: XCTestCase {
    // Its own keychain service and defaults: the app's real pairings and names are never read or written here.
    private let keychain = SharedKeychain(service: "test.notificationcomputer.\(UUID().uuidString)")
    private let suite = "test.notificationcomputer.\(UUID().uuidString)"
    private var nicknames: UserDefaults { UserDefaults(suiteName: suite) ?? .standard }
    private let id = "computer-\(UUID().uuidString)"

    override func tearDown() async throws {
        keychain.set(nil, for: "macs")
        PushCache.remove(id)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func pair(_ macs: [String: String]) throws {
        let paired = try macs.sorted { $0.key < $1.key }.map { id, name in
            PairedMac(endpoint: Endpoint(macID: id, baseURL: try XCTUnwrap(URL(string: "https://100.64.0.1:47800")), serverKeyHash: "k", name: name),
                      deviceID: "d-\(id)", deviceName: "iPhone")
        }
        XCTAssertTrue(keychain.set(try JSONEncoder().encode(paired), for: "macs"))
    }

    private func asks(_ mac: String, subtitle: String? = "side-a · Personal") -> PushPayload {
        PushPayload(t: "request", mac: mac, sent: 0, rid: id, sid: "s1", title: "Allow Bash", subtitle: subtitle, body: "rm -rf build", gate: .unlock, agent: .claude)
    }

    private func shown(_ payload: PushPayload, as category: PushCategory = .request) throws -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        // A push can carry any key in the clear; only `fill`'s own may stand.
        content.userInfo = ["computer": "Forged"]
        PushOpener.fill(content, with: payload, data: try JSONEncoder().encode(payload), category: category, identifier: id, keychain: keychain, nicknames: nicknames)
        return content
    }

    private func answers(_ content: UNNotificationContent) -> String? {
        PushOpener.verified(UNNotificationRequest(identifier: id, content: content, trigger: nil), keychain: keychain)?.mac
    }

    private func changed(_ content: UNMutableNotificationContent, _ change: (UNMutableNotificationContent) -> Void) throws -> UNMutableNotificationContent {
        let copy = try XCTUnwrap(content.mutableCopy() as? UNMutableNotificationContent)
        change(copy)
        return copy
    }

    func testOnlySeveralComputersAreNamed() throws {
        try pair(["m1": "Alex’s MacBook Pro"])
        let alone = try shown(asks("m1"))
        XCTAssertEqual(alone.subtitle, "side-a · Personal")
        XCTAssertEqual(answers(alone), "m1")

        try pair(["m1": "Alex’s MacBook Pro", "m2": "mini"])
        MacNicknames.set("Work", for: "m1", in: nicknames)
        XCTAssertEqual(try shown(asks("m1")).subtitle, "Work · side-a · Personal")
        XCTAssertEqual(try shown(asks("m2")).subtitle, "mini · side-a · Personal")
        XCTAssertEqual(try shown(asks("m1", subtitle: nil)).subtitle, "Work")
        XCTAssertEqual(try shown(asks("m1")).threadIdentifier, "side-a", "a project's notifications still stack together")
    }

    func testANotificationKeepsItsButtonsWhenItsComputerIsRenamedOrAnotherComesOrGoes() throws {
        try pair(["m1": "Alex’s MacBook Pro"])
        let before = try shown(asks("m1"))
        try pair(["m1": "Alex’s MacBook Pro", "m2": "mini"])
        XCTAssertEqual(answers(before), "m1", "it went up while one computer was paired")

        let named = try shown(asks("m1"))
        MacNicknames.set("Work", for: "m1", in: nicknames)
        XCTAssertEqual(answers(named), "m1")
        // The other computer takes the very name this one is shown under: the answer still goes by id.
        MacNicknames.set("Alex’s MacBook Pro", for: "m2", in: nicknames)
        XCTAssertEqual(answers(named), "m1")
        try pair(["m1": "Studio"])
        XCTAssertEqual(answers(named), "m1")
        try pair(["m2": "Alex’s MacBook Pro"])
        XCTAssertNil(answers(named), "the computer that asked is no longer paired")
    }

    func testANameChangedOrTakenOffIsNeverActedOn() throws {
        try pair(["m1": "Work", "m2": "mini"])
        let real = try shown(asks("m1"))
        XCTAssertEqual(answers(real), "m1")
        for subtitle in ["mini · side-a · Personal", "side-a · Personal", "Work · mini · side-a · Personal", "Work", ""] {
            XCTAssertNil(answers(try changed(real) { $0.subtitle = subtitle }), subtitle)
        }
        // With what the phone keeps beside the words changed to match them.
        let forged: [(subtitle: String, computer: String?)] = [("mini · side-a · Personal", "mini"), ("side-a · Personal", nil), ("side-a · Personal", "")]
        for (subtitle, computer) in forged {
            XCTAssertNil(answers(try changed(real) {
                $0.subtitle = subtitle
                $0.userInfo["computer"] = computer
            }), subtitle)
            XCTAssertNil(answers(try changed(real) {
                $0.subtitle = subtitle
                $0.userInfo["computer"] = computer
                $0.userInfo["h"] = nil
            }), subtitle)
        }
        // Even knowing the payload, a digest made for other words names no notification this phone put up.
        let data = try JSONEncoder().encode(asks("m1"))
        XCTAssertNil(answers(try changed(real) {
            $0.subtitle = "mini · side-a · Personal"
            $0.userInfo["computer"] = "mini"
            $0.userInfo["h"] = PushOpener.digest(data, computer: "mini")
        }))
    }

    func testTheSameRequestOnTwoComputersIsAnsweredOnTheOneNamed() throws {
        try pair(["m1": "Work", "m2": "mini"])
        let work = try shown(asks("m1")), mini = try shown(asks("m2"))
        XCTAssertEqual(answers(work), "m1")
        XCTAssertEqual(answers(mini), "m2")
        XCTAssertNil(answers(try changed(work) { $0.userInfo["h"] = mini.userInfo["h"] }))
        XCTAssertNil(answers(try changed(work) { $0.userInfo = mini.userInfo }))
    }

    func testTheCardAndTheNoticeAfterItNameTheComputerToo() throws {
        try pair(["m1": "Work", "m2": "mini"])
        let content = try shown(asks("m1"))
        let card = NotificationCardModel(category: content.categoryIdentifier, payload: asks("m1"), computer: PushOpener.computer(on: content))
        XCTAssertEqual(card.subtitle, content.subtitle)
        let original = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        XCTAssertEqual(AppDelegate.failureNotice("Couldn't reach Work.", for: asks("m1"), original: original).content.subtitle, content.subtitle)
    }

    func testAHiddenCharacterInANameShows() throws {
        try pair(["m1": "Work\u{202E}", "m2": "mini"])
        let content = try shown(asks("m1"))
        XCTAssertEqual(content.subtitle, "Work\\u{202E} · side-a · Personal")
        XCTAssertEqual(answers(content), "m1")
    }
}
