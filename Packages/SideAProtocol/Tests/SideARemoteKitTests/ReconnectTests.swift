import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

/// The app coming forward, or the network coming back, while an attempt is already on its way: when that attempt
/// fails, the next one goes at once instead of after the backoff.
@Test func aReconnectAskedForWhileAnAttemptRunsIsntLost() async throws {
    var timing = fastTiming
    timing.backoffBase = 30
    timing.backoffCap = 30
    let mac = FakeMac()
    mac.hello(.init(status: 0))
    let gate = mac.hold("/v1/hello")
    let sync = try engine(mac, timing: timing)
    await sync.start()
    try await until("the first hello") { gate.arrived == 1 }
    await sync.reconnectNow()
    gate.open()
    // One round is a hello to each of the two addresses; a lost ask would wait out the 30 s backoff before the third.
    try await until("the next round") { mac.requests.count >= 3 }
    await sync.stop()
}

/// A request the Mac took and never answered (Side A open, its main thread stuck) is told from a Mac that isn't there,
/// until a hello is answered or fails another way.
@Test func aMacThatTakesTheConnectionButNeverAnswersIsNotResponding() async throws {
    let mac = FakeMac()
    mac.helloFails(URLError.unanswered([NSLocalizedDescriptionKey: "Side A on MacBook Pro isn't responding. Quit it and open it again."]))
    let sync = try engine(mac)
    await sync.start()
    try await until("not responding") { await sync.state.connection.cause == .notResponding }
    guard case .offline(_, let reason, _) = await sync.state.connection else { Issue.record("not offline"); return }
    #expect(reason == "Side A on MacBook Pro isn't responding. Quit it and open it again.")

    mac.helloFails(URLError(.cannotConnectToHost))
    try await until("a plain miss") {
        let connection = await sync.state.connection
        return !connection.isLive && connection.cause == .unknown
    }

    mac.helloFails(URLError.unanswered())
    try await until("not responding again") { await sync.state.connection.cause == .notResponding }
    mac.helloFails(nil)
    let socket = try await mac.socket(0)
    socket.push(nil, welcome("e", seq: 0, replay: false))
    try await until("live") { await sync.state.connection.isLive }
    #expect(await sync.state.connection.cause == .unknown)
    await sync.stop()
}

@Test func onlyARequestOnAFreshConnectionCountsAsUnanswered() {
    #expect(URLError.unanswered().isUnanswered && URLError.unanswered().code == .timedOut)
    #expect(!URLError(.timedOut).isUnanswered)
    // Side A not answering on the relay says nothing against the relay.
    #expect(!Paths.relayRests(after: URLError.unanswered(), settling: false))
    #expect(Paths.relayRests(after: URLError(.timedOut), settling: false))
    let lan = Paths.Path.direct(URL(string: "https://192.168.1.20:47800")!)
    #expect(Paths.explain([lan: URLError.unanswered()], relay: nil, relayResting: false) == "Local network: Side A took the connection and didn't answer.")
}
