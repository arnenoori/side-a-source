import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

/// A Mac whose main thread is stuck keeps its events socket, since its server answers the socket's pings itself. Its own
/// `busy` or ping is what makes it Not Responding, and a ping without a stall makes it live again.
@MainActor
final class StuckMacTests: XCTestCase {
    func testALiveSocketToAStuckMacIsNotRespondingUntilItRunsAgain() {
        let now = Date(timeIntervalSince1970: 1_000)
        let mac = MacConnection(name: "MacBook Pro", state: .live, lastSeen: now)
        var remote = RemoteState()
        remote.connection = .live(since: 900)
        remote.stall = Stall(what: .main, seconds: 4)
        mac.apply(remote, name: "MacBook Pro", now: now)
        XCTAssertEqual(mac.state, .offline(.notResponding))
        XCTAssertFalse(MacConnection.Offline.notResponding.offersPairAgain)
        remote.stall = nil
        mac.apply(remote, name: "MacBook Pro", now: now.addingTimeInterval(5))
        XCTAssertEqual(mac.state, .live)
    }

    func testAMacThatAnswersBusyWhileReconnectingIsNotRespondingNotUnreachable() {
        let now = Date(timeIntervalSince1970: 1_000)
        let mac = MacConnection(name: "MacBook Pro", state: .live, lastSeen: now)
        var remote = RemoteState()
        remote.connection = .offline(retryAt: 1_005, reason: "Side A on the Mac isn't responding right now.", cause: .notResponding)
        remote.stall = Stall(what: .main, seconds: 4)
        mac.apply(remote, name: "MacBook Pro", now: now)
        XCTAssertEqual(mac.state, .offline(.notResponding))
    }
}
