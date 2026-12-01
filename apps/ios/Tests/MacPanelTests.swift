import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class MacPanelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var fourMinutesAgo: Date { now.addingTimeInterval(-4 * 60) }

    private func card(_ state: MacConnection.State, route: MacConnection.Route? = nil, needsKeys: Bool = false) -> MacCardStatus {
        MacCardStatus(state, route: route, mac: "Mac mini", lastSeen: fourMinutesAgo, needsKeys: needsKeys, now: now)
    }

    private static let offline: [MacConnection.Offline] = [
        .tailscaleOff, .macUnreachable, .macAsleep, .relayRefused, .noNetwork, .revoked, .keyChanged,
        .incompatible(installed: "0.5.12"), .incompatible(installed: nil), .appOutdated, .notResponding,
    ]

    func testEachStateReadsInWordsUnderTheName() {
        let phone = ThisDevice.kind
        let expected: [(MacConnection.State, String, String?, MacCardStatus.Tone)] = [
            (.connecting, "Connecting…", nil, .waiting),
            (.reconnecting(since: fourMinutesAgo), "Reconnecting…", nil, .waiting),
            (.offline(.macAsleep), "Asleep", nil, .away),
            (.offline(.macUnreachable), "Out of reach", "It may be asleep or Side A is closed", .away),
            (.offline(.notResponding), "Side A isn't responding", "Quit and reopen it on this Mac", .broken),
            (.offline(.tailscaleOff), "Tailscale is off on this \(phone)", nil, .away),
            (.offline(.noNetwork), "Last seen 4m ago", nil, .away),
            (.offline(.relayRefused), "Doesn't know this \(phone)", nil, .broken),
            (.offline(.revoked), "Removed this \(phone)", nil, .broken),
            (.offline(.keyChanged), "Has a new security key", nil, .broken),
            (.offline(.incompatible(installed: "0.5.12")), "Update Side A on this Mac", "Side A 0.5.12 is too old", .update),
            (.offline(.incompatible(installed: nil)), "Update Side A on this Mac", nil, .update),
            (.offline(.appOutdated), "Update Side A Remote", nil, .update),
        ]
        for (state, title, hint, tone) in expected {
            let status = card(state)
            XCTAssertEqual(status.title, title, "\(state)")
            XCTAssertEqual(status.hint, hint, "\(state)")
            XCTAssertEqual(status.tone, tone, "\(state)")
        }
    }

    func testEveryStateOffersTheSameFixAsTheConnectionCapsule() {
        let states: [MacConnection.State] = [.live, .connecting, .reconnecting(since: now)] + Self.offline.map { .offline($0) }
        for state in states {
            for needsKeys in [false, true] {
                XCTAssertEqual(card(state, needsKeys: needsKeys).fix, ConnectionNotice(state, mac: "Mac mini", needsKeys: needsKeys)?.action,
                               "\(state), needs keys \(needsKeys)")
            }
        }
        // And the fix each state gets, spelled out.
        XCTAssertEqual(card(.offline(.macAsleep)).fix, .tryAgain)
        XCTAssertEqual(card(.offline(.macUnreachable)).fix, .tryAgain)
        XCTAssertEqual(card(.reconnecting(since: now)).fix, .tryAgain)
        XCTAssertEqual(card(.offline(.tailscaleOff)).fix, .openTailscale)
        XCTAssertEqual(card(.offline(.revoked)).fix, .pairAgain)
        XCTAssertEqual(card(.offline(.keyChanged)).fix, .pairAgain)
        XCTAssertEqual(card(.offline(.relayRefused)).fix, .pairAgain)
        XCTAssertEqual(card(.offline(.incompatible(installed: nil))).fix, .checkAgain)
        XCTAssertEqual(card(.offline(.appOutdated)).fix, .updateApp)
        XCTAssertNil(card(.offline(.notResponding)).fix, "only reopening Side A on the Mac helps; the hint says so")
        XCTAssertNil(card(.offline(.noNetwork)).fix)
        XCTAssertNil(card(.connecting).fix)
        XCTAssertNil(card(.live, route: .relay).fix)
    }

    func testTheCardShowsReconnectingAsTryingRatherThanOfferingToTry() {
        XCTAssertNil(card(.reconnecting(since: now)).button, "a spinner says it's trying; Try Again beside it contradicts it")
        XCTAssertNil(card(.connecting).button)
        XCTAssertEqual(card(.offline(.macAsleep)).button, .tryAgain)
        XCTAssertEqual(card(.offline(.revoked)).button, .pairAgain)
    }

    func testTroubleOnThePhoneReadsTheSameOnTheCapsuleAndTheCard() {
        let phone = ThisDevice.kind
        let capsule = try? XCTUnwrap(ConnectionNotice(.offline(.tailscaleOff), mac: "Mac mini"))
        XCTAssertEqual(capsule?.title, "Tailscale is off")
        XCTAssertEqual(capsule?.detail, .hint("On this \(phone)"), "the capsule's second line, as it has no room for one")
        XCTAssertEqual(card(.offline(.tailscaleOff)).title, "Tailscale is off on this \(phone)", "the same words on one line")
        XCTAssertEqual(ConnectionNotice(.offline(.noNetwork), mac: "Mac mini")?.title, "This \(phone) is offline")
        XCTAssertEqual(ConnectionNotice.phoneOffline, "This \(phone) is offline", "the panel's line over the cards")
        XCTAssertNil(card(.offline(.noNetwork)).symbol, "the card only says how old it is")
    }

    func testACardSaysThisMacOrThisComputerRatherThanRepeatingItsName() {
        let linux = MacCardStatus(.offline(.notResponding), route: nil, mac: "build-box", host: .linux, lastSeen: fourMinutesAgo, now: now)
        XCTAssertEqual(linux.hint, "Quit and reopen it on this computer")
        XCTAssertFalse(card(.offline(.incompatible(installed: nil))).title.contains("Mac mini"))
    }

    func testAPairingUnseenForTwoWeeksOffersUnpair() {
        let old = now.addingTimeInterval(-15 * 86_400)
        XCTAssertTrue(MacCardStatus(.offline(.macUnreachable), route: nil, mac: "Mac mini", lastSeen: old, now: now).offersUnpair)
        XCTAssertFalse(MacCardStatus(.offline(.macUnreachable), route: nil, mac: "Mac mini", lastSeen: fourMinutesAgo, now: now).offersUnpair)
        XCTAssertFalse(MacCardStatus(.live, route: .wifi, mac: "Mac mini", lastSeen: old, now: now).offersUnpair, "a live one is in use")
    }

    func testALiveCardSaysHowItsConnected() {
        XCTAssertEqual(card(.live, route: .wifi).title, "Connected via Wi\u{2011}Fi")
        XCTAssertEqual(card(.live, route: .tailscale).title, "Connected via Tailscale")
        XCTAssertEqual(card(.live, route: .relay).title, "Connected via Relay")
        XCTAssertEqual(card(.live).title, "Connected")
        XCTAssertEqual(card(.live, route: .relay).tone, .live)
        XCTAssertNil(card(.live, route: .relay).seen)
    }

    func testAPhoneWithoutItsKeysIsToldToPairAgainOnALiveCard() {
        let status = card(.live, route: .wifi, needsKeys: true)
        XCTAssertEqual(status.title, "Connected via Wi\u{2011}Fi")
        XCTAssertEqual(status.hint, "Pair again to approve from this \(ThisDevice.kind)")
        XCTAssertEqual(status.fix, .pairAgain)
        XCTAssertEqual(status.tone, .attention)
    }

    func testWhenItWasLastSeenShowsWheneverItIsOutOfReach() {
        for state in [MacConnection.State.reconnecting(since: now)] + Self.offline.filter({ $0 != .noNetwork }).map({ .offline($0) }) {
            XCTAssertEqual(card(state).seen, "Last seen 4m ago", "\(state)")
        }
        XCTAssertEqual(card(.offline(.noNetwork)).title, "Last seen 4m ago", "with the phone offline it's the whole line")
        XCTAssertNil(card(.live, route: .wifi).seen)
        XCTAssertNil(card(.connecting).seen, "a first try has nothing to compare with")
        XCTAssertNil(MacCardStatus(.offline(.macAsleep), route: nil, mac: "Mac mini", lastSeen: now.addingTimeInterval(-20), now: now).seen,
                     "a moment ago isn't worth saying")
        XCTAssertEqual(card(.offline(.macUnreachable)).spoken, "Out of reach, It may be asleep or Side A is closed, Last seen 4m ago")
    }

    func testEachFixDoesWhatTheCapsulesButtonDoes() {
        XCTAssertEqual(MacFixEffect(.tryAgain), .reconnect)
        XCTAssertEqual(MacFixEffect(.checkAgain), .reconnect)
        XCTAssertEqual(MacFixEffect(.pairAgain), .pairAgain)
        XCTAssertEqual(MacFixEffect(.openTailscale, tailscaleInstalled: true), .open(Tailscale.app))
        XCTAssertEqual(MacFixEffect(.openTailscale, tailscaleInstalled: false), .open(Tailscale.appStore))
        XCTAssertEqual(MacFixEffect(.updateApp), .open(SideARemoteApp.appStore))
    }

    func testEachViewRunsAFixOneWay() {
        let model = AppModel.demo(now: now)
        var opened: [URL] = [], pairings = 0
        for effect in [MacFixEffect.open(SideARemoteApp.appStore), .pairAgain, .reconnect] {
            effect.run(on: model, open: { opened.append($0) }) { pairings += 1 }
        }
        XCTAssertEqual(opened, [SideARemoteApp.appStore])
        XCTAssertEqual(pairings, 1, "a reconnect with no link does nothing")
    }

    func testPairAgainSitsInTheDetailOnlyBesideAnotherFix() {
        XCTAssertTrue(MacDetailView.offersPairAgain(.offline(.macUnreachable)))
        XCTAssertTrue(MacDetailView.offersPairAgain(.offline(.tailscaleOff)))
        XCTAssertFalse(MacDetailView.offersPairAgain(.offline(.relayRefused)), "the card's own fix is Pair Again")
        XCTAssertFalse(MacDetailView.offersPairAgain(.offline(.revoked)))
        XCTAssertFalse(MacDetailView.offersPairAgain(.offline(.macAsleep)))
        XCTAssertFalse(MacDetailView.offersPairAgain(.live))
    }

    func testActivitySaysWhatsWorkingAndWhatNeedsYou() {
        XCTAssertEqual(MacActivity(working: 3, needsYou: 1).text, "3 working · 1 needs you")
        XCTAssertEqual(MacActivity(working: 0, needsYou: 2).text, "2 need you")
        XCTAssertEqual(MacActivity(working: 4, needsYou: 0).text, "4 working")
        XCTAssertTrue(MacActivity(working: 0, needsYou: 0).isEmpty)
        XCTAssertEqual(MacActivity(working: 1, needsYou: 1) + MacActivity(working: 2, needsYou: 0), MacActivity(working: 3, needsYou: 1))
    }

    func testActivityCountsTheSameRowsAsTheListsSections() {
        let model = AppModel.demo(now: now)
        let activity = MacActivity(model)
        XCTAssertEqual(activity.working, model.sessions.rows(.working).count + model.bootingRows.count)
        XCTAssertEqual(activity.needsYou, model.sessions.rows(.needsYou).count)
        XCTAssertFalse(activity.isEmpty, "the demo has sessions in both")
    }

    func testAllMacsAddsUpWhatEveryComputerIsBusyWith() {
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        let each = root.macs.map(MacActivity.init)
        XCTAssertEqual(MacActivity.all(root.macs), MacActivity(working: each.map(\.working).reduce(0, +), needsYou: each.map(\.needsYou).reduce(0, +)))
    }

    func testMemoryReadsInTheMacsGigabytesAndPowerOnlyOnBattery() throws {
        let plugged = try XCTUnwrap(MacVitals(used: 21.4, total: 36, onBattery: false, battery: 80))
        XCTAssertEqual(plugged.memory, "21.4 of 36 GB")
        XCTAssertEqual(plugged.fraction, 21.4 / 36, accuracy: 0.001)
        XCTAssertNil(plugged.power, "on power there's nothing to do about it")
        XCTAssertNil(plugged.pressureText, "a full gauge is normal for macOS")
        let unplugged = try XCTUnwrap(MacVitals(used: 8, total: 16, onBattery: true, battery: 62))
        XCTAssertEqual(unplugged.power, "On battery · 62%")
        XCTAssertEqual(unplugged.powerSymbol, "battery.50percent")
        XCTAssertEqual(MacVitals(used: 33, total: 36, pressure: .warning, onBattery: false, battery: nil)?.pressureText, "Memory pressure is high")
        XCTAssertEqual(MacVitals(used: 35, total: 36, pressure: .critical, onBattery: false, battery: nil)?.pressureText,
                       "Memory pressure is critical")
        XCTAssertNil(MacVitals(used: nil, total: nil, onBattery: false, battery: nil), "a Linux host reports none")
    }

    func testTheMacsMemoryArrivesInBinaryGigabytesWithItsPressure() {
        let mac = MacConnection(name: "MacBook Pro", state: .connecting, lastSeen: now)
        var state = RemoteState()
        state.mac = MacState(onPower: true, memoryUsed: 20 * MemorySize.gibibyte, memoryTotal: 36 * MemorySize.gibibyte,
                             memoryPressure: .warning, keepAwake: true)
        mac.apply(state, name: "MacBook Pro", now: now)
        XCTAssertEqual(mac.memoryTotal, 36)
        XCTAssertEqual(mac.memoryUsed, 20)
        XCTAssertEqual(mac.memoryPressure, .warning)
        XCTAssertEqual(MacVitals(mac)?.memory, "20.0 of 36 GB")
    }

    func testPickingAnotherComputerShowsItAloneAndClosesThePanel() {
        let root = AppRoot(arguments: ["--demo", "--demo-macs", "2"])
        XCTAssertTrue(MacPanel.choose("demo-2", in: root), "a switch is the chip and a card")
        XCTAssertEqual(root.visible.map(\.mac.name), ["Mac mini"])
        XCTAssertFalse(MacPanel.choose("demo-2", in: root), "the one already shown leaves the panel open")
        XCTAssertEqual(root.shown, "demo-2")
        XCTAssertTrue(MacPanel.choose(nil, in: root))
        XCTAssertEqual(root.visible.count, 2)
        XCTAssertFalse(MacPanel.choose(nil, in: root))
    }

    func testOnlyTheComputerShownOrTheOnlyOneHasItsFullCard() {
        XCTAssertTrue(MacPanel.expands("a", among: 1, shown: nil), "one computer: its card is the whole panel")
        XCTAssertFalse(MacPanel.expands("a", among: 2, shown: nil), "All Macs: every card collapsed")
        XCTAssertTrue(MacPanel.expands("a", among: 3, shown: "a"))
        XCTAssertFalse(MacPanel.expands("b", among: 3, shown: "a"))
    }

    func testKeepAwakeMovesAtOnceOnTheComputersModel() {
        let model = AppModel.demo(now: now)
        XCTAssertEqual(model.mac.keepAwake, true)
        var failure: String?
        KeepAwake.set(false, on: model) { failure = $0 }
        XCTAssertEqual(model.mac.keepAwake, false)
        KeepAwake.set(true, on: model) { failure = $0 }
        XCTAssertEqual(model.mac.keepAwake, true)
        XCTAssertNil(failure)
    }
}
