import Observation
import SideAProtocol
import SideARemoteKit
import UIKit
import XCTest
@testable import SideARemote

/// A reproducible event source shared by the five suites. A failure identifies its seed and step.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var word = state
        word = (word ^ (word >> 30)) &* 0xBF58476D1CE4E5B9
        word = (word ^ (word >> 27)) &* 0x94D049BB133111EB
        return word ^ (word >> 31)
    }

    mutating func index(_ count: Int) -> Int { Int(next() % UInt64(count)) }
}

@MainActor
final class MacConnectionNoticeProofTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private let booleans = [false, true]
    private let elapsed: [TimeInterval] = [0, 0.799, 0.8, 7.999, 8, 59.999, 60, 61]
    private let reasons: [MacConnection.Offline] = [
        .tailscaleOff, .localNetworkOff, .macUnreachable, .macAsleep, .macQuit, .remoteOff, .relayRefused, .noNetwork, .revoked, .keyChanged,
        .incompatible(installed: nil), .incompatible(installed: "1"), .appOutdated, .notResponding,
    ]
    private let connections: [Connection] = [
        .idle, .connecting, .live(since: 1), .unpaired, .keyChanged, .needsUpdate(mac: true), .needsUpdate(mac: false),
        .offline(retryAt: 2, reason: ""), .offline(retryAt: 2, reason: "", cause: .noNetwork),
        .offline(retryAt: 2, reason: "", cause: .macAsleep), .offline(retryAt: 2, reason: "", cause: .relayRefused),
        .offline(retryAt: 2, reason: "", cause: .notResponding), .offline(retryAt: 2, reason: "", cause: .macQuit),
        .offline(retryAt: 2, reason: "", cause: .remoteOff), .offline(retryAt: 2, reason: "", cause: .localNetworkOff),
    ]
    /// Known for certain, so said at once.
    private let known: [Connection.Cause: MacConnection.Offline] = [.macAsleep: .macAsleep, .macQuit: .macQuit, .remoteOff: .remoteOff,
                                                                    .localNetworkOff: .localNetworkOff]
    private var states: [MacConnection.State] { [.connecting, .live, .reconnecting(since: start)] + reasons.map { .offline($0) } }

    private struct Route {
        let vpn: Bool
        let tailnet: Bool
        let relay: Bool
        var tailnetOnlyAndDown: Bool { !vpn && tailnet && !relay }
    }

    private var routes: [Route] {
        booleans.flatMap { vpn in booleans.flatMap { tailnet in booleans.map { Route(vpn: vpn, tailnet: tailnet, relay: $0) } } }
    }

    private func expected(_ previous: MacConnection.State, _ remote: RemoteState, route: Route, now: Date,
                          foreground: Connection? = nil) -> MacConnection.State {
        switch remote.connection {
        case .unpaired: return .offline(.revoked)
        case .keyChanged: return .offline(.keyChanged)
        case .needsUpdate(let old): return .offline(old ? .incompatible(installed: remote.hello?.app) : .appOutdated)
        case .live: return remote.stall == nil ? .live : .offline(.notResponding)
        default: break
        }
        let cause = remote.connection.cause
        if let known = known[cause] {
            if case .reconnecting(let since) = previous, foreground == remote.connection, now.timeIntervalSince(since) < 60 {
                return previous
            }
            return .offline(route.tailnetOnlyAndDown ? .tailscaleOff : known)
        }
        if cause == .relayRefused { return .offline(.relayRefused) }
        if previous == .live, cause != .notResponding { return .reconnecting(since: now) }
        let starting = remote.connection == .idle || remote.connection == .connecting
        if case .reconnecting(let since) = previous {
            let withinGrace = now.timeIntervalSince(since) < (cause == .noNetwork ? 8 : 60)
            let pending = foreground.map { starting || remote.connection == $0 } ?? (cause != .notResponding)
            if withinGrace && pending { return previous }
        }
        if previous == .connecting, starting { return previous }
        if cause == .notResponding { return .offline(.notResponding) }
        if cause == .noNetwork { return .offline(.noNetwork) }
        return .offline(route.tailnetOnlyAndDown ? .tailscaleOff : .macUnreachable)
    }

    private func checkNotice(_ state: MacConnection.State, needsKeys: Bool, now: Date, tried: Date?, context: String) {
        let notice = ConnectionNotice(state, mac: "alex", needsKeys: needsKeys, now: now, tried: tried)
        let card = MacCardStatus(state, route: nil, lastSeen: start, needsKeys: needsKeys, now: now, tried: tried)
        XCTAssertEqual(card.fix, notice?.action, context)
        XCTAssertEqual(card.trying, notice?.trying == true, context)
        switch state {
        case .live: XCTAssertEqual(notice?.action, needsKeys ? .pairAgain : nil, context)
        case .connecting: XCTAssertNil(notice, context)
        case .reconnecting(let since):
            let trying = now.timeIntervalSince(max(since, tried ?? since)) < 8
            XCTAssertEqual(notice?.trying, trying, context)
            XCTAssertEqual(notice?.action, trying ? nil : .tryAgain, context)
        case .offline(let reason):
            let action: ConnectionNotice.Action? = switch reason {
            case .macAsleep, .macQuit, .remoteOff, .macUnreachable, .notResponding: tried.map { now.timeIntervalSince($0) < 8 } == true ? nil : .tryAgain
            case .tailscaleOff: .openTailscale
            case .localNetworkOff: .openSettings
            case .relayRefused, .revoked, .keyChanged: .pairAgain
            case .incompatible: .checkAgain
            case .appOutdated: .updateApp
            case .noNetwork: nil
            }
            XCTAssertEqual(notice?.action, action, context)
        }
        if state.isOffline { XCTAssertFalse(ConnectionNotice.takesAnswers(state, now: now, tried: tried), context) }
        if let deadline = ConnectionNotice.changes(state, tried: tried, now: now) {
            XCTAssertGreaterThan(deadline, now, context)
            XCTAssertTrue(ConnectionNotice.isTrying(state, now: now, tried: tried), context)
            XCTAssertFalse(ConnectionNotice.isTrying(state, now: deadline, tried: tried), context)
        }
    }

    private func check(_ mac: MacConnection, remote: RemoteState, route: Route, now: Date, context: String) {
        let previous = mac.state
        let shown = mac.shown
        let next = expected(previous, remote, route: route, now: now, foreground: mac.retryingFrom)
        mac.vpnUp = route.vpn
        mac.apply(remote, name: "alex", onTailnet: route.tailnet, hasRelay: route.relay, now: now)
        XCTAssertEqual(mac.state, next, context)
        if case .reconnecting = next {
            XCTAssertEqual(mac.shown, shown == .live ? .live : next, context)
        } else {
            XCTAssertEqual(mac.shown, next, context)
            XCTAssertNil(mac.retryingFrom, context)
        }
    }

    func testConnectionCrossProduct() {
        let inputs = connections.flatMap { connection in [false, true].map { stalled in
            var remote = RemoteState()
            remote.connection = connection
            remote.stall = stalled ? Stall(what: .main, seconds: 2) : nil
            return remote
        } }
        for previous in states {
            for remote in inputs {
                for route in routes {
                    for dt in elapsed {
                        let now = start.addingTimeInterval(dt)
                        let context = "\(previous) × \(remote.connection) × \(remote.stall != nil) × \(route) × \(dt)"
                        let mac = MacConnection(name: "alex", state: previous, lastSeen: start)
                        check(mac, remote: remote, route: route, now: now, context: context)
                        for needsKeys in booleans {
                            checkNotice(previous, needsKeys: needsKeys, now: now, tried: start, context: context)
                            checkNotice(mac.shown, needsKeys: needsKeys, now: now, tried: nil, context: context)
                        }
                        mac.state = .live
                    }
                }
            }
        }
    }

    private func waitIsOver(_ state: MacConnection.State, _ engine: Connection, now: Date) -> Bool {
        guard case .reconnecting(let since) = state else { return false }
        return now.timeIntervalSince(since) >= MacConnection.reconnectingFor(engine)
    }

    private func isReconnecting(_ state: MacConnection.State) -> Bool { if case .reconnecting = state { true } else { false } }

    func testSeededForegroundTransitions() {
        XCTAssertEqual(MacConnection.blip, .milliseconds(800))
        for seed in 0..<500 {
            var random = SplitMix64(state: UInt64(seed))
            let mac = MacConnection(name: "alex", state: states[random.index(states.count)], lastSeen: start)
            var remote = RemoteState()
            var now = start
            for step in 0..<16 {
                let context = "seed \(seed), step \(step)"
                let route = routes[random.index(routes.count)]
                now.addTimeInterval(elapsed[random.index(elapsed.count)])
                if random.index(3) == 0 {
                    mac.vpnUp = route.vpn
                    let canRetry = [MacConnection.Offline.macUnreachable, .localNetworkOff, .macAsleep, .macQuit, .remoteOff, .noNetwork, .notResponding].map(MacConnection.State.offline).contains(mac.state)
                        || (mac.state == .offline(.tailscaleOff) && route.vpn) || waitIsOver(mac.state, remote.connection, now: now)
                    let previous = mac.state
                    mac.foregrounded(now: now, engine: remote.connection)
                    XCTAssertEqual(mac.state, canRetry || isReconnecting(previous) ? .reconnecting(since: now) : previous, context)
                    if canRetry { XCTAssertEqual(mac.retryingFrom, remote.connection, context) }
                }
                if random.index(3) != 0 { remote.connection = connections[random.index(connections.count)] }
                remote.stall = random.index(4) == 0 ? Stall(what: .tasks, seconds: 4) : nil
                check(mac, remote: remote, route: route, now: now, context: context)
                checkNotice(mac.shown, needsKeys: random.index(2) == 0, now: now, tried: start, context: context)
            }
            mac.state = .live
        }
    }

    func testReconnectDebouncesUntilThePresentationChanges() async {
        let mac = MacConnection(name: "alex", state: .live, lastSeen: start)
        mac.state = .reconnecting(since: start)
        XCTAssertEqual(mac.shown, .live)
        mac.state = .live
        XCTAssertEqual(mac.shown, .live)

        let changed = expectation(description: "the sustained reconnect becomes visible")
        let clock = ContinuousClock.now
        withObservationTracking { _ = mac.shown } onChange: { changed.fulfill() }
        mac.state = .reconnecting(since: start)
        XCTAssertEqual(mac.shown, .live)
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - clock, .milliseconds(800))
        XCTAssertEqual(mac.shown, .reconnecting(since: start))
    }

    func testARefusedLocalNetworkOpensThisAppsSettings() throws {
        XCTAssertEqual(MacFixEffect(.openSettings), .open(try XCTUnwrap(URL(string: UIApplication.openSettingsURLString))))
        let card = MacCardStatus(.offline(.localNetworkOff), route: nil, lastSeen: start, now: start)
        XCTAssertEqual(card.title, "Local Network is off")
        XCTAssertEqual(card.button, .openSettings)
        XCTAssertEqual(card.tone, .away)
    }

    func testReplyFlightsHoldsIdleConnectingAndOffline() {
        XCTAssertTrue(ReplyFlights.holds(.idle))
        XCTAssertTrue(ReplyFlights.holds(.connecting))
        XCTAssertTrue(ReplyFlights.holds(.offline(retryAt: 1, reason: "offline")))
        XCTAssertFalse(ReplyFlights.holds(.live(since: 1)))
        XCTAssertFalse(ReplyFlights.holds(.unpaired))
        XCTAssertFalse(ReplyFlights.holds(.keyChanged))
        XCTAssertFalse(ReplyFlights.holds(.needsUpdate(mac: true)))
    }

    func testAppRootRecoversPairingsAfterColdLaunchKeychainLock() throws {
        var unlocked = false
        let mac = PairedMac(endpoint: Endpoint(macID: "alex-mac", baseURL: try XCTUnwrap(URL(string: "https://127.0.0.1:443")),
                                               serverKeyHash: "pin", name: "alex"),
                            deviceID: "dev-1", deviceName: "iPhone")
        let root = AppRoot(loadPairings: { unlocked ? .loaded([mac]) : .unavailable(errSecInteractionNotAllowed) })
        XCTAssertTrue(root.pairingsUnavailable)
        XCTAssertTrue(root.macs.isEmpty)
        let beforeEpoch = root.epoch

        unlocked = true
        root.setForeground(true)
        XCTAssertFalse(root.pairingsUnavailable)
        XCTAssertEqual(root.macs.map(\.macID), ["alex-mac"])
        XCTAssertEqual(root.epoch, beforeEpoch + 1)
        for model in root.macs { model.link?.stop() }
    }

    func testDeepLinkTargetMacIdentifiesScopedLinks() throws {
        XCTAssertEqual(DeepLink(try XCTUnwrap(URL(string: "sidea-remote://session/alex/s1")))?.targetMac, "alex")
        XCTAssertEqual(DeepLink(try XCTUnwrap(URL(string: "sidea-remote://compose/alex/s1")))?.targetMac, "alex")
        XCTAssertEqual(DeepLink(try XCTUnwrap(URL(string: "sidea-remote://request/alex/r1")))?.targetMac, "alex")
        XCTAssertEqual(DeepLink(try XCTUnwrap(URL(string: "sidea-remote://mac/alex")))?.targetMac, "alex")
        XCTAssertNil(DeepLink(try XCTUnwrap(URL(string: "sidea-remote://accounts")))?.targetMac)
        XCTAssertNil(DeepLink(try XCTUnwrap(URL(string: "sidea-remote://settings")))?.targetMac)
    }

    func testPerMacLastTriedAtIsIsolatedPerConnection() {
        let first = MacConnection(name: "alex", state: .offline(.macUnreachable), lastSeen: start)
        let second = MacConnection(name: "you", state: .offline(.macUnreachable), lastSeen: start)
        first.noteTried(now: start)
        XCTAssertEqual(first.lastTriedAt, start)
        XCTAssertNil(second.lastTriedAt)
    }
}
