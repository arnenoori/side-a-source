import SideARemoteKit
import XCTest
@testable import SideARemote

/// What the chip and the lists say about a drop (`MacConnection.said`), beside what an action goes by (`shown`).
@MainActor
final class CalmStatusTests: XCTestCase {
    private let long = Duration.seconds(3_600)
    private var drop = MacConnection.State.connecting

    /// Not as a default: XCTest makes every case before the first one runs, and a reconnect grows old.
    override func setUp() async throws { drop = .reconnecting(since: .now) }

    private func mac(_ state: MacConnection.State = .live, after: Duration, atLeast: Duration = .zero) -> MacConnection {
        let mac = MacConnection(name: "alex", state: state, lastSeen: .now)
        mac.calm = (after, atLeast)
        return mac
    }

    private func becomes(_ what: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<1_000 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    func testAShortDropSaysNothingButAReplySentMeanwhileWaits() async {
        XCTAssertEqual(MacConnection(name: "alex", state: .live, lastSeen: .now).calm.after, .seconds(5))
        let mac = mac(after: long)
        mac.state = drop
        await becomes("the composer knows") { mac.isAway }
        XCTAssertEqual(mac.said, .live)
        XCTAssertFalse(mac.showsCached)
        XCTAssertTrue(ConnectionNotice.takesAnswers(mac.shown, now: .now), "it goes to the outbox")
        XCTAssertEqual(ComposerAction.resolve(round: .send, delivery: nil, disconnected: false, isAway: mac.isAway, photosHold: false),
                       .send(symbol: SendsWhenConnected.symbol, label: SendsWhenConnected.action, disabled: false, briefReconnect: true))
        mac.state = .live
        XCTAssertEqual(mac.said, .live)
        XCTAssertFalse(mac.isAway)
    }

    func testALongDropIsSaidAndStaysLongEnoughToRead() async {
        let mac = mac(after: .milliseconds(20), atLeast: long)
        mac.state = drop
        await becomes("said") { mac.said == self.drop }
        mac.state = .live
        XCTAssertEqual(mac.shown, .live, "what can be done is back at once")
        XCTAssertEqual(mac.said, drop)

        let brief = self.mac(after: .milliseconds(20), atLeast: .milliseconds(200))
        brief.state = drop
        await becomes("said") { brief.said == self.drop }
        brief.state = .live
        await becomes("and gone") { brief.said == .live }
    }

    func testAKnownReasonIsSaidAtOnce() {
        for reason in [MacConnection.Offline.macAsleep, .macQuit, .localNetworkOff, .revoked, .keyChanged, .notResponding, .relayRefused, .appOutdated] {
            let mac = mac(after: long, atLeast: long)
            mac.state = .offline(reason)
            XCTAssertEqual(mac.said, .offline(reason))
            mac.state = .live
            XCTAssertEqual(mac.said, .live, "good news doesn't wait")
        }
    }

    func testAPhoneWithoutNetworkSaysSoWhileAReplyStillWaits() async {
        let mac = mac(after: .milliseconds(20))
        var remote = RemoteState()
        remote.connection = .offline(retryAt: 1, reason: "", cause: .noNetwork)
        mac.apply(remote, name: "alex")
        await becomes("said") { mac.said == .offline(.noNetwork) }
        XCTAssertTrue(ConnectionNotice.takesAnswers(mac.shown, now: .now))
        remote.connection = .live(since: 1)
        mac.apply(remote, name: "alex")
        XCTAssertEqual(mac.said, .live)
    }

    func testAMomentWithoutNetworkSaysNothing() async {
        let mac = mac(after: long)
        var remote = RemoteState()
        remote.connection = .offline(retryAt: 1, reason: "", cause: .noNetwork)
        mac.apply(remote, name: "alex")
        await becomes("the composer knows") { mac.isAway }
        XCTAssertEqual(mac.said, .live)
    }

    func testAConnectionThatKeepsDroppingIsSaid() async {
        let mac = mac(after: .milliseconds(200), atLeast: long)
        for _ in 0..<20 {
            mac.state = drop
            try? await Task.sleep(for: .milliseconds(20))
            mac.state = .live
        }
        mac.state = drop
        XCTAssertEqual(mac.said, drop)
    }

    /// Control Center or Face ID in the middle of a drop: a refused try after it isn't the end of the wait.
    func testLookingAwayDuringADropDoesntEndItsWait() async {
        let mac = mac(after: long)
        var remote = RemoteState()
        remote.connection = .offline(retryAt: 1, reason: "")
        mac.apply(remote, name: "alex")
        await becomes("down") { mac.isAway }
        mac.backgrounded()
        mac.foregrounded(engine: remote.connection)
        remote.connection = .connecting
        mac.apply(remote, name: "alex")
        remote.connection = .offline(retryAt: 2, reason: "")
        mac.apply(remote, name: "alex")
        XCTAssertFalse(mac.state.isOffline)
        XCTAssertTrue(ConnectionNotice.takesAnswers(mac.shown, now: .now))
        XCTAssertEqual(mac.said, .live)
    }

    func testTimeAwayFromTheAppIsntTimeWithoutAnAnswer() async {
        let mac = mac(after: .zero)
        mac.backgrounded()
        mac.state = drop
        XCTAssertEqual(mac.said, .live)
        mac.calm.after = long
        mac.foregrounded()
        XCTAssertEqual(mac.said, .live)
        XCTAssertNotEqual(mac.state, drop, "its eight seconds start over too")

        let asleep = self.mac(after: long)
        asleep.backgrounded()
        asleep.state = .offline(.macAsleep)
        XCTAssertEqual(asleep.said, .live)
        asleep.foregrounded()
        XCTAssertTrue(asleep.showsCached)
    }
}
