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
        MacCardStatus(state, route: route, lastSeen: fourMinutesAgo, needsKeys: needsKeys, now: now)
    }

    private static let offline: [MacConnection.Offline] = [
        .tailscaleOff, .macUnreachable, .macAsleep, .relayRefused, .noNetwork, .revoked, .keyChanged,
        .incompatible(installed: "0.5.12"), .incompatible(installed: nil), .appOutdated, .notResponding,
    ]

    func testEachStateReadsInWordsUnderTheName() {
        let phone = ThisDevice.kind
        let expected: [(MacConnection.State, String, String?, MacCardStatus.Tone)] = [
            (.connecting, "Connecting…", nil, .waiting),
            (.reconnecting(since: now), "Reconnecting…", nil, .waiting),
            (.reconnecting(since: fourMinutesAgo), "Can't reach this Mac", nil, .away),
            (.offline(.macAsleep), "This Mac is asleep", nil, .away),
            (.offline(.macUnreachable), "Can't reach this Mac", "It may be asleep or Side A is closed", .away),
            (.offline(.notResponding), "Side A isn't responding", "Quit and reopen it on this Mac", .broken),
            (.offline(.tailscaleOff), "Tailscale is off", "On this \(phone)", .away),
            (.offline(.noNetwork), "Last seen 4m ago", nil, .away),
            (.offline(.relayRefused), "This Mac doesn't know this \(phone)", nil, .broken),
            (.offline(.revoked), "Removed from this Mac", nil, .broken),
            (.offline(.keyChanged), "This Mac has a new security key", nil, .broken),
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
                XCTAssertEqual(card(state, needsKeys: needsKeys).fix, ConnectionNotice(state, mac: "Mac mini", needsKeys: needsKeys, now: now)?.action,
                               "\(state), needs keys \(needsKeys)")
            }
        }
        // And the fix each state gets, spelled out.
        XCTAssertEqual(card(.offline(.macAsleep)).fix, .tryAgain)
        XCTAssertEqual(card(.offline(.macUnreachable)).fix, .tryAgain)
        XCTAssertNil(card(.reconnecting(since: now)).fix, "on its way back: nothing to press yet")
        XCTAssertEqual(card(.reconnecting(since: fourMinutesAgo)).fix, .tryAgain)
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
        XCTAssertNil(card(.reconnecting(since: now)).button, "turning arrows say it's trying; Try Now beside them contradicts them")
        XCTAssertTrue(card(.reconnecting(since: now)).trying)
        XCTAssertEqual(card(.reconnecting(since: now.addingTimeInterval(-9))).button, .tryAgain, "past eight seconds it offers Try Now")
        XCTAssertFalse(card(.reconnecting(since: now.addingTimeInterval(-9))).trying)
        XCTAssertNil(card(.connecting).button)
        XCTAssertEqual(card(.offline(.macAsleep)).button, .tryAgain)
        XCTAssertEqual(card(.offline(.revoked)).button, .pairAgain)
    }

    func testTroubleOnThePhoneReadsTheSameOnTheCapsuleAndTheCard() {
        let phone = ThisDevice.kind
        let capsule = try? XCTUnwrap(ConnectionNotice(.offline(.tailscaleOff), mac: "Mac mini"))
        XCTAssertEqual(capsule?.title, "Tailscale is off")
        XCTAssertEqual(capsule?.detail, .hint("On this \(phone)"), "the capsule's second line, as it has no room for one")
        XCTAssertEqual(card(.offline(.tailscaleOff)).title, capsule?.title, "the same words")
        XCTAssertEqual(card(.offline(.tailscaleOff)).hint, "On this \(phone)")
        XCTAssertEqual(ConnectionNotice(.offline(.noNetwork), mac: "Mac mini")?.title, "This \(phone) is offline")
        XCTAssertEqual(ConnectionNotice.phoneOffline, "This \(phone) is offline", "the panel's line over the cards")
        XCTAssertNil(card(.offline(.noNetwork)).symbol, "the card only says how old it is")
    }

    func testACardSaysThisMacOrThisComputerRatherThanRepeatingItsName() {
        let linux = MacCardStatus(.offline(.notResponding), route: nil, host: .linux, lastSeen: fourMinutesAgo, now: now)
        XCTAssertEqual(linux.hint, "Quit and reopen it on this computer")
        XCTAssertEqual(MacCardStatus(.offline(.macUnreachable), route: nil, host: .linux, lastSeen: fourMinutesAgo, now: now).title,
                       "Can't reach this computer")
        XCTAssertFalse(card(.offline(.incompatible(installed: nil))).title.contains("Mac mini"))
    }

    func testAPairingUnseenForTwoWeeksOffersUnpair() {
        let old = now.addingTimeInterval(-15 * 86_400)
        XCTAssertTrue(MacCardStatus(.offline(.macUnreachable), route: nil, lastSeen: old, now: now).offersUnpair)
        XCTAssertFalse(MacCardStatus(.offline(.macUnreachable), route: nil, lastSeen: fourMinutesAgo, now: now).offersUnpair)
        XCTAssertFalse(MacCardStatus(.live, route: .wifi, lastSeen: old, now: now).offersUnpair, "a live one is in use")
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
        XCTAssertNil(MacCardStatus(.offline(.macAsleep), route: nil, lastSeen: now.addingTimeInterval(-20), now: now).seen,
                     "a moment ago isn't worth saying")
        XCTAssertEqual(card(.offline(.macUnreachable)).spoken, "Can't reach this Mac, It may be asleep or Side A is closed, Last seen 4m ago")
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

    // MARK: One way of saying it

    func testAReconnectTriesForEightSecondsThenSaysItCantReachTheMac() throws {
        let since = now
        let trying = try XCTUnwrap(ConnectionNotice(.reconnecting(since: since), mac: "Mac mini", now: since.addingTimeInterval(7.9)))
        XCTAssertEqual(trying.title, "Reconnecting…")
        XCTAssertTrue(trying.trying)
        XCTAssertNil(trying.action)
        XCTAssertEqual(trying.detail, .age)
        let gone = try XCTUnwrap(ConnectionNotice(.reconnecting(since: since), mac: "Mac mini", now: since.addingTimeInterval(8)))
        XCTAssertEqual(gone.title, "Can't reach Mac mini", "the words a Mac out of reach has")
        XCTAssertEqual(gone.action?.title, "Try Now")
        XCTAssertFalse(gone.trying)
        XCTAssertEqual(gone.detail, .age, "when it was last seen, not yet why")
        XCTAssertEqual(gone.title, ConnectionNotice(.offline(.macUnreachable), mac: "Mac mini")?.title)
        XCTAssertEqual(ConnectionNotice.changes(.reconnecting(since: since), tried: nil, now: since), since.addingTimeInterval(8))
        XCTAssertNil(ConnectionNotice.changes(.reconnecting(since: since), tried: nil, now: since.addingTimeInterval(9)))
    }

    func testTryNowTriesAgainForEightSeconds() throws {
        let tried = now
        let state = MacConnection.State.offline(.macAsleep)
        XCTAssertTrue(try XCTUnwrap(ConnectionNotice(state, mac: "Mac mini", now: tried.addingTimeInterval(2), tried: tried)).trying)
        XCTAssertEqual(ConnectionNotice(state, mac: "Mac mini", now: tried.addingTimeInterval(8), tried: tried)?.title, "Mac mini is asleep")
        XCTAssertEqual(ConnectionNotice.changes(state, tried: tried, now: tried), tried.addingTimeInterval(8))
        let reconnecting = MacConnection.State.reconnecting(since: tried.addingTimeInterval(-60))
        XCTAssertTrue(try XCTUnwrap(ConnectionNotice(reconnecting, mac: "Mac mini", now: tried.addingTimeInterval(1), tried: tried)).trying)
        XCTAssertNil(ConnectionNotice.changes(.offline(.revoked), tried: tried, now: tried), "nothing to try")
        XCTAssertFalse(try XCTUnwrap(ConnectionNotice(.offline(.revoked), mac: "Mac mini", now: tried, tried: tried)).trying)
        XCTAssertTrue(MacCardStatus(state, route: nil, lastSeen: fourMinutesAgo, now: tried.addingTimeInterval(1), tried: tried).trying,
                      "the card tries with it")
    }

    func testEachReasonHasOneTitleOnTheCapsuleAndTheCard() {
        for reason in Self.offline where reason != .noNetwork {
            let capsule = ConnectionNotice(.offline(reason), mac: "this Mac", now: now)
            XCTAssertEqual(card(.offline(reason)).title.lowercased(), capsule?.title.lowercased(), "\(reason)")
        }
        XCTAssertEqual(ConnectionNotice(.offline(.macUnreachable), mac: "alex's mini")?.title, "Can't reach alex's mini", "a name keeps its case")
        XCTAssertEqual(ConnectionNotice.lastSeen(fourMinutesAgo, now: now), "Last seen 4m ago")
        XCTAssertEqual(ConnectionNotice.Action.tryAgain.title, "Try Now")
    }

    func testTheDotHasAShapeForEachStateNotJustAColour() {
        XCTAssertEqual(ConnectionDot.shape(.live, now: now), .live)
        XCTAssertEqual(ConnectionDot.shape(.connecting, now: now), .trying)
        XCTAssertEqual(ConnectionDot.shape(.reconnecting(since: now.addingTimeInterval(-2)), now: now), .trying)
        XCTAssertEqual(ConnectionDot.shape(.reconnecting(since: fourMinutesAgo), now: now), .away, "as the capsule says Can't reach")
        XCTAssertEqual(ConnectionDot.shape(.offline(.macAsleep), now: now), .away)
    }

    func testASymbolIsTheSameColourOnTheCapsuleAndTheCard() {
        for reason in Self.offline where reason != .noNetwork {
            let notice = ConnectionNotice(.offline(reason), mac: "Mac mini", now: now)
            let tone = card(.offline(reason)).tone
            XCTAssertEqual(notice?.tint == .broken, tone == .broken, "\(reason)")
        }
        XCTAssertEqual(ConnectionNotice(.offline(.revoked), mac: "Mac mini")?.tint, .broken)
        XCTAssertEqual(ConnectionNotice(.reconnecting(since: now), mac: "Mac mini", now: now)?.tint, .quiet)
    }

    func testAnswersGoWhileTheMacIsOnItsWayBackAndNotOnceItReadsOutOfReach() {
        XCTAssertTrue(ConnectionNotice.takesAnswers(.live, now: now))
        XCTAssertTrue(ConnectionNotice.takesAnswers(.reconnecting(since: now.addingTimeInterval(-2)), now: now), "the outbox sends them on")
        XCTAssertFalse(ConnectionNotice.takesAnswers(.reconnecting(since: fourMinutesAgo), now: now), "as the capsule says Can't reach")
        XCTAssertTrue(ConnectionNotice.takesAnswers(.reconnecting(since: fourMinutesAgo), now: now, tried: now.addingTimeInterval(-1)),
                      "Try Now: on its way back again")
        for reason in Self.offline {
            XCTAssertFalse(ConnectionNotice.takesAnswers(.offline(reason), now: now, tried: now), "\(reason)")
        }
    }

    func testTheDotTurnsToTheArrowsDuringATryNow() {
        let away = MacConnection.State.reconnecting(since: fourMinutesAgo)
        XCTAssertEqual(ConnectionDot.shape(away, now: now), .away)
        XCTAssertEqual(ConnectionDot.shape(away, now: now, tried: now.addingTimeInterval(-1)), .trying)
        XCTAssertEqual(ConnectionDot.shape(.offline(.macUnreachable), now: now, tried: now.addingTimeInterval(-1)), .trying)
        XCTAssertEqual(ConnectionDot.shape(.offline(.revoked), now: now, tried: now.addingTimeInterval(-1)), .away, "nothing to try")
        XCTAssertEqual(ConnectionDot.shape(away, now: now, tried: now.addingTimeInterval(-9)), .away, "the try is over")
    }

    func testALongNameHasAWholeShorterTitle() {
        let name = "Alex's MacBook Pro 16-inch Max"
        let removed = ConnectionNotice(.offline(.revoked), mac: name)
        XCTAssertEqual(removed?.title, "Removed from \(name)")
        XCTAssertEqual(removed?.short, "Removed from this Mac")
        XCTAssertEqual(removed?.brief, "Removed")
        XCTAssertEqual(ConnectionNotice(.reconnecting(since: fourMinutesAgo), mac: name, now: now)?.short, "Can't reach this Mac")
        XCTAssertEqual(ConnectionNotice(.offline(.macAsleep), mac: name, host: .linux)?.short, "This computer is asleep")
        XCTAssertNil(ConnectionNotice(.offline(.tailscaleOff), mac: name)?.short, "no name in it")
    }
}
