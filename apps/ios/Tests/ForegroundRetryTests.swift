import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

/// Opening the app with a computer offline tries it again at once. "Reconnecting…" lasts as long as that try and no
/// longer: a computer that still can't be reached says why again instead of spinning for a minute.
@MainActor
final class ForegroundRetryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func state(_ connection: Connection) -> RemoteState {
        var state = RemoteState()
        state.connection = connection
        return state
    }

    func testAForegroundTryThatFailsSaysWhyAtOnce() {
        let mac = MacConnection(name: "MacBook Pro", state: .offline(.macUnreachable), lastSeen: start)
        let before = Connection.offline(retryAt: 900, reason: "No answer")
        mac.foregrounded(now: start, engine: before)
        XCTAssertEqual(mac.state, .reconnecting(since: start))
        mac.apply(state(before), name: "MacBook Pro", now: start.addingTimeInterval(1))
        XCTAssertEqual(mac.state, .reconnecting(since: start), "what the engine said before the foreground isn't the try's answer")
        mac.apply(state(.connecting), name: "MacBook Pro", now: start.addingTimeInterval(2))
        XCTAssertEqual(mac.state, .reconnecting(since: start))
        mac.apply(state(.offline(retryAt: 1_010, reason: "No answer")), name: "MacBook Pro", now: start.addingTimeInterval(9))
        XCTAssertEqual(mac.state, .offline(.macUnreachable))
        // The next drop from live is a drop again, and rides out a restart.
        mac.apply(state(.live(since: 1_020)), name: "MacBook Pro", now: start.addingTimeInterval(20))
        mac.apply(state(.offline(retryAt: 1_030, reason: "Closed")), name: "MacBook Pro", now: start.addingTimeInterval(21))
        mac.apply(state(.offline(retryAt: 1_040, reason: "Closed")), name: "MacBook Pro", now: start.addingTimeInterval(30))
        XCTAssertEqual(mac.state, .reconnecting(since: start.addingTimeInterval(21)))
    }

    func testAForegroundTryThatConnectsGoesLive() {
        let mac = MacConnection(name: "MacBook Pro", state: .offline(.macUnreachable), lastSeen: start)
        mac.foregrounded(now: start, engine: .offline(retryAt: 900, reason: "No answer"))
        mac.apply(state(.live(since: 1_001)), name: "MacBook Pro", now: start.addingTimeInterval(1))
        XCTAssertEqual(mac.state, .live)
    }

    func testAForegroundTryThatNeverReportsStillEnds() {
        let mac = MacConnection(name: "MacBook Pro", state: .offline(.macUnreachable), lastSeen: start)
        let before = Connection.offline(retryAt: 900, reason: "No answer")
        mac.foregrounded(now: start, engine: before)
        mac.apply(state(before), name: "MacBook Pro", now: start.addingTimeInterval(61))
        XCTAssertEqual(mac.state, .offline(.macUnreachable))
    }

    func testAMacThatTookTheConnectionButNeverAnsweredSaysSideAIsStuck() {
        let mac = MacConnection(name: "MacBook Pro", state: .connecting, lastSeen: start)
        let stuck = Connection.offline(retryAt: 1_010, reason: "Side A on MacBook Pro isn't responding.", cause: .notResponding)
        mac.apply(state(stuck), name: "MacBook Pro", now: start)
        XCTAssertEqual(mac.state, .offline(.notResponding))
        XCTAssertEqual(MacConnection.Offline.notResponding.message(mac: "MacBook Pro"), "Side A on MacBook Pro isn't responding. Quit it and open it again.")
        XCTAssertEqual(mac.state.title, "Not responding")
        XCTAssertTrue(MacConnection.Offline.notResponding.comesBack)
        XCTAssertFalse(MacConnection.Offline.notResponding.offersPairAgain)

        // Coming forward tries it again, and a try that finds it still stuck says so at once.
        mac.foregrounded(now: start.addingTimeInterval(5), engine: stuck)
        XCTAssertEqual(mac.state, .reconnecting(since: start.addingTimeInterval(5)))
        mac.apply(state(stuck), name: "MacBook Pro", now: start.addingTimeInterval(6))
        XCTAssertEqual(mac.state, .reconnecting(since: start.addingTimeInterval(5)))
        mac.apply(state(.offline(retryAt: 1_030, reason: "Side A on MacBook Pro isn't responding.", cause: .notResponding)), name: "MacBook Pro",
                  now: start.addingTimeInterval(20))
        XCTAssertEqual(mac.state, .offline(.notResponding))

        // Stuck after a drop from live: there's no restart to ride out.
        mac.apply(state(.live(since: 1_040)), name: "MacBook Pro", now: start.addingTimeInterval(40))
        mac.apply(state(.offline(retryAt: 1_060, reason: "", cause: .notResponding)), name: "MacBook Pro", now: start.addingTimeInterval(55))
        XCTAssertEqual(mac.state, .offline(.notResponding))
    }

    func testTheRelayCheckSaysSideAIsStuckNotTheRelay() {
        guard case .failed(let line, let detail) = ConnectionTest.relayOutcome(.notResponding, mac: "MacBook Pro") else { return XCTFail() }
        XCTAssertEqual(line, "MacBook Pro is on the relay, but Side A there isn't responding.")
        XCTAssertEqual(detail, "Quit it on the Mac and open it again.")
        let unanswered = ConnectionTest.unreachable(URLError.unanswered(), mac: "MacBook Pro", tailscaleOff: false, hasRelay: true)
        XCTAssertEqual(unanswered, .failed("Side A on MacBook Pro isn't responding.", detail: "Quit it on the Mac and open it again."))
    }
}
