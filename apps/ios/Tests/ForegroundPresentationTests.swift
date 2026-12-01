import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UserNotifications
import XCTest
@testable import SideARemote

@MainActor
final class ForegroundPresentationTests: XCTestCase {
    private let payload = PushPayload(t: "request", mac: "m1", sent: 0, rid: "r1", sid: "s1", title: "Allow Bash")
    private let banner: UNNotificationPresentationOptions = [.banner, .list]

    private func shown(_ payload: PushPayload?, active: Bool = true, live: Set<String> = ["m1"], front: InFront = InFront())
        -> ForegroundPresentation {
        ForegroundPresentation.of(payload, active: active, live: live, front: front)
    }

    private func on(_ screen: InFront.Screen, sheet: RequestID? = nil, calling: Bool = false) -> InFront {
        InFront(screen: screen, sheet: sheet, calling: calling)
    }

    func testAnotherSessionsRequestBannersWithoutSoundAndATap() {
        XCTAssertEqual(shown(payload, front: on(.session("s2", mac: "m1"))), ForegroundPresentation(options: banner, haptic: .ask))
        XCTAssertEqual(shown(payload, front: on(.session("s1", mac: "m2"))).options, banner, "the same id on another Mac is another session")
        XCTAssertEqual(shown(payload, front: on(.other)), ForegroundPresentation(options: banner, haptic: .ask), "Accounts, a sheet")
        for kind in ["question", "plan"] {
            let asks = PushPayload(t: kind, mac: "m1", sent: 0, rid: "r1", sid: "s1")
            XCTAssertEqual(shown(asks, front: on(.session("s2", mac: "m1"))).options, banner, kind)
        }
    }

    func testARiskyRequestIsFeltAsAWarning() {
        let destructive = PushPayload(t: "request", mac: "m1", sent: 0, rid: "r1", sid: "s1", risk: .destructive)
        let faceID = PushPayload(t: "request", mac: "m1", sent: 0, rid: "r1", sid: "s1", gate: .biometric)
        XCTAssertEqual(shown(destructive, front: on(.other)).haptic, .risky)
        XCTAssertEqual(shown(faceID, front: on(.other)).haptic, .risky)
    }

    func testWhatTheScreenShowsAlreadyStaysQuiet() {
        XCTAssertEqual(shown(payload, front: on(.session("s1", mac: "m1"))), .quiet, "its own session's page")
        XCTAssertEqual(shown(payload, front: on(.list(macs: ["m1", "m2"]))), .quiet, "the list, where it is a row")
        XCTAssertEqual(shown(payload, front: on(.other, sheet: "r1")), .quiet, "the sheet open on it")
        XCTAssertEqual(shown(payload, front: on(.session("s2", mac: "m1"), calling: true)), .quiet, "a call")
    }

    func testAListOfAnotherMacStillBanners() {
        XCTAssertEqual(shown(payload, front: on(.list(macs: ["m2"]))).options, banner)
    }

    func testOnlyWhatAsksBannersInFront() {
        let finished = PushPayload(t: "finished", mac: "m1", sent: 0, sid: "s1", title: "Fix the test")
        XCTAssertEqual(shown(finished, front: on(.session("s2", mac: "m1"))), .quiet)
        XCTAssertEqual(shown(PushPayload(t: "limit", mac: "m1", sent: 0), front: on(.other)), .quiet)
    }

    func testAnUpdateToOneShownIsListedNotAnnounced() {
        let update = PushPayload(t: "request", mac: "m1", sent: 0, rid: "r1", sid: "s1", quiet: true)
        XCTAssertEqual(shown(update, front: on(.other)), ForegroundPresentation(options: [.list]))
    }

    func testTheDemosMacsCountAsLive() {
        var front = on(.other)
        front.demoMacs = ["demo"]
        let demo = PushPayload(t: "request", mac: "demo", sent: 0, rid: "r1", sid: "s1")
        XCTAssertEqual(shown(demo, live: [], front: front).options, banner)
    }

    func testAnotherMacOrNoLiveLinkStillBanners() {
        XCTAssertEqual(shown(payload, live: ["m2"]), .system)
        XCTAssertEqual(shown(payload, live: []), .system)
    }

    func testTheScreenIsReadFromTheTabAndItsPages() {
        let step = Route.code(CodePayload(id: "c", language: nil, code: "ls"))
        XCTAssertEqual(InFront.screen(tab: .sessions, path: [], covered: false, listMacs: ["m1"]), .list(macs: ["m1"]))
        XCTAssertEqual(InFront.screen(tab: .sessions, path: [.session("s1", mac: "m1")], covered: false, listMacs: ["m1"]),
                       .session("s1", mac: "m1"))
        XCTAssertEqual(InFront.screen(tab: .sessions, path: [.session("s1", mac: "m1"), .turnDiff("s1", turn: "t")], covered: false,
                                      listMacs: ["m1"]), .session("s1", mac: "m1"), "a page over the session's")
        XCTAssertEqual(InFront.screen(tab: .sessions, path: [.session("s1", mac: "m1"), step], covered: false, listMacs: ["m1"]), .other)
        XCTAssertEqual(InFront.screen(tab: .sessions, path: [.session("s1", mac: "m1")], covered: true, listMacs: ["m1"]), .other)
        XCTAssertEqual(InFront.screen(tab: .accounts, path: [], covered: false, listMacs: ["m1"]), .other)
    }

    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private func link(_ macID: String) throws -> LiveLink {
        let endpoint = Endpoint(macID: macID, baseURL: URL(string: "https://100.64.0.9:47800")!, serverKeyHash: "k", name: "Studio")
        let outbox = try Outbox(file: FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString).sqlite"))
        return LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: outbox, transport: Silent())
    }

    private func live(_ link: LiveLink, _ on: Bool) {
        var state = link.state
        state.connection = on ? .live(since: 0) : .offline(retryAt: 0, reason: "gone")
        link.apply(state)
    }

    func testALinkIsLiveUntilItDropsStopsOrIsReplaced() throws {
        let mac = "live-\(UUID().uuidString)"
        let first = try link(mac)
        live(first, true)
        XCTAssertTrue(LiveLink.liveMacs.contains(mac))
        live(first, false)
        XCTAssertFalse(LiveLink.liveMacs.contains(mac))
        live(first, true)
        first.stop()
        XCTAssertFalse(LiveLink.liveMacs.contains(mac), "stopped")
        live(first, true)
        XCTAssertFalse(LiveLink.liveMacs.contains(mac), "a state after stop")

        let old = try link(mac), replacement = try link(mac)
        live(old, true)
        live(replacement, true)
        old.stop()
        XCTAssertTrue(LiveLink.liveMacs.contains(mac), "the replacement's")
        live(old, false)
        XCTAssertTrue(LiveLink.liveMacs.contains(mac))
        replacement.stop()
        XCTAssertFalse(LiveLink.liveMacs.contains(mac))
    }

    func testInactiveOrUnreadableStillBanners() {
        XCTAssertEqual(shown(payload, active: false, front: on(.session("s1", mac: "m1"))), .system)
        XCTAssertEqual(shown(nil, front: on(.other)), .system)
    }
}
