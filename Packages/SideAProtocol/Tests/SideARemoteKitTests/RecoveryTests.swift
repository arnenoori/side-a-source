import Foundation
@testable import SideARemoteKit
import SideAProtocol
import SideAProtocolFixtures
import Testing

private func helloData(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
    var hello = try #require(JSONSerialization.jsonObject(with: Fixtures.data("Hello.paired")) as? [String: Any])
    change(&hello)
    return try JSONSerialization.data(withJSONObject: hello)
}

private func stranger() throws -> FakeMac.Reply {
    .init(body: try helloData {
        $0["paired"] = false
        $0["mac"] = ["id": "", "name": ""]
        $0["endpoints"] = ["tailnet": ""]
        $0["keyID"] = ""
        $0["capabilities"] = [String]()
    })
}

private func live(_ sync: SyncEngine, _ socket: FakeSocket) async throws {
    socket.push(nil, welcome("e", seq: 0, replay: false))
    try await until("live") { await sync.state.connection.isLive }
}

@Test func aFailedPongClosesTheSocketAndReconnects() async throws {
    var timing = fastTiming
    timing.ping = 0.01
    let mac = FakeMac()
    let sync = try engine(mac, timing: timing)
    await sync.start()
    let first = try await mac.socket(0)
    try await live(sync, first)
    try await until("pongs") { first.pings > 2 }
    #expect(mac.sockets.count == 1 && first.closedByClient == nil)

    first.failPings(URLError(.timedOut))
    let second = try await mac.socket(1)
    #expect(first.closedByClient == 4008)
    #expect(await !sync.state.connection.isLive)
    try await live(sync, second)
    await sync.stop()
}

@Test func theForegroundAsksALiveSocketToProveIt() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try await live(sync, first)

    await sync.setForeground(true)
    try await until("a ping") { first.pings == 1 }
    try await Task.sleep(for: .milliseconds(30))
    #expect(mac.sockets.count == 1 && first.closedByClient == nil)

    first.failPings(URLError(.networkConnectionLost))
    await sync.setForeground(true)
    _ = try await mac.socket(1)
    #expect(first.closedByClient == 4008)
    await sync.stop()
}

@Test func aPongFailureFromAnEarlierSocketLeavesTheNewOneAlone() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try await live(sync, first)
    first.failPings(URLError(.timedOut))
    first.serverClose(1001)
    let second = try await mac.socket(1)
    try await live(sync, second)
    await sync.setForeground(true)
    try await until("a ping") { second.pings == 1 }
    try await Task.sleep(for: .milliseconds(30))
    #expect(await sync.state.connection.isLive && second.closedByClient == nil)
    await sync.stop()
}

@Test func removedComesBackWithTheForeground() async throws {
    let mac = FakeMac()
    mac.hello(try stranger())
    let sync = try engine(mac)
    await sync.start()
    try await until("unpaired") { await sync.state.connection == .unpaired }
    #expect(mac.sockets.isEmpty)

    let asked = mac.requests.count
    await sync.setForeground(true)
    try await until("asked again") { mac.requests.count > asked }
    try await until("unpaired again") { await sync.state.connection == .unpaired }
    #expect(mac.sockets.isEmpty)

    mac.hello(.init(body: try Fixtures.data("Hello.paired")))
    try await until("loop done") { await sync.state.connection == .unpaired }
    try await Task.sleep(for: .milliseconds(20))
    await sync.setForeground(true)
    try await live(sync, try await mac.socket(0))
    await sync.stop()
}

@Test func aNewKeyComesBackWithTheForeground() async throws {
    let mac = FakeMac()
    mac.rekeyed(["100.101.12.4", "192.168.1.20"])
    let sync = try engine(mac)
    await sync.start()
    try await until("key changed") { await sync.state.connection == .keyChanged }
    mac.rekeyed([])
    await sync.setForeground(true)
    try await live(sync, try await mac.socket(0))
    await sync.stop()
}

@Test func needsUpdateComesBackWithTheForeground() async throws {
    let mac = FakeMac()
    mac.hello(.init(body: try helloData { $0["minClientBuild"] = 99 }))
    let sync = try engine(mac)
    await sync.start()
    try await until("needs update") { await sync.state.connection == .needsUpdate(mac: false) }
    mac.hello(.init(body: try Fixtures.data("Hello.paired")))
    await sync.setForeground(true)
    try await live(sync, try await mac.socket(0))
    await sync.stop()
}

@Test func needsUpdateComesBackWhenAskedAgain() async throws {
    let mac = FakeMac()
    mac.hello(.init(body: try helloData { $0["minClientBuild"] = 99 }))
    let sync = try engine(mac)
    await sync.start()
    try await until("needs update") { await sync.state.connection == .needsUpdate(mac: false) }
    mac.hello(.init(body: try Fixtures.data("Hello.paired")))
    await sync.reconnectNow()
    try await live(sync, try await mac.socket(0))
    await sync.stop()
}

@Test func aMacThatWasTooOldIsFoundAgainOnceItUpdates() async throws {
    let mac = FakeMac()
    mac.hello(.init(body: try helloData { $0["maxProtocol"] = 0 }))
    let sync = try engine(mac)
    await sync.start()
    try await until("mac needs update") { await sync.state.connection == .needsUpdate(mac: true) }
    mac.hello(.init(body: try Fixtures.data("Hello.paired")))
    try await live(sync, try await mac.socket(0))
    await sync.stop()
}

@Test func aRetryThatCantReachTheMacDoesntChangeWhatsShown() async throws {
    let mac = FakeMac()
    mac.hello(try stranger())
    let sync = try engine(mac)
    await sync.start()
    try await until("unpaired") { await sync.state.connection == .unpaired }
    try await Task.sleep(for: .milliseconds(20))

    mac.hello(.init(status: 0))
    let seen = Task {
        var shown: [Connection] = []
        for await state in sync.updates {
            shown.append(state.connection)
            if state.connection.isLive { break }
        }
        return shown
    }
    let asked = mac.requests.count
    await sync.setForeground(true)
    try await until("several tries") { mac.requests.count > asked + 3 }
    #expect(await sync.state.connection == .unpaired)

    mac.hello(.init(body: try Fixtures.data("Hello.paired")))
    try await live(sync, try await mac.socket(0))
    let shown = await seen.value
    #expect(shown.allSatisfy { $0 == .unpaired || $0.isLive }, "\(shown)")
    await sync.stop()
}

@Test func aStoppedEngineStaysStopped() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    try await live(sync, try await mac.socket(0))
    await sync.stop()
    let asked = mac.requests.count
    await sync.setForeground(true)
    try await Task.sleep(for: .milliseconds(50))
    #expect(mac.requests.count == asked && mac.sockets.count == 1)
    #expect(await sync.state.connection == .idle)
}

@Test func aMacThatCantReadItsDevicesIsntARemoval() async throws {
    let mac = FakeMac()
    let body = Data(#"{"error":{"code":"not_ready","message":"Side A can't read its paired devices right now.","retryable":true}}"#.utf8)
    mac.hello(.init(status: 503, body: body, headers: ["Retry-After": "5"]))
    let sync = try engine(mac)
    await sync.start()
    try await until("several tries") { mac.requests.count > 3 }
    #expect(await sync.state.connection != .unpaired)
    #expect(mac.sockets.isEmpty)

    mac.hello(.init(body: try Fixtures.data("Hello.paired")))
    try await live(sync, try await mac.socket(0))
    await sync.stop()
}

@Test func aHelloThatDoesntKnowThePhoneKeepsItsAddresses() async throws {
    let mac = FakeMac()
    mac.hello(try stranger())
    let sync = try engine(mac)
    await sync.start()
    try await until("unpaired") { await sync.state.connection == .unpaired }
    #expect(await sync.endpoint == endpoint && mac.learned.isEmpty)
    #expect(endpoint.updated(with: Endpoints(tailnet: "")) == endpoint)
}

/// 0.5.43 never says `paired: false`: it leaves `paired` out, and the socket is what refuses.
@Test func anOlderMacStillRefusesThroughItsSocket() async throws {
    let mac = FakeMac()
    mac.hello(.init(body: try helloData {
        $0.removeValue(forKey: "paired")
        $0["endpoints"] = ["tailnet": ""]
    }))
    let sync = try engine(mac)
    await sync.start()
    let socket = try await mac.socket(0)
    socket.serverClose(4401)
    try await until("unpaired") { await sync.state.connection == .unpaired }
    #expect(await sync.endpoint == endpoint)
}

@Test func addressesFromATrustedHelloReachTheTransport() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    _ = try await mac.socket(0)
    #expect(mac.learned == [hello.endpoints])
    await sync.stop()
}

@Test func repeatedRefusalsOfferPairAgainAndAnAnswerTakesItBack() async throws {
    let mac = FakeMac()
    mac.relayRefuses(true)
    let sync = try engine(mac)
    await sync.start()
    try await until("offered") { await sync.state.connection.cause == .relayRefused }
    #expect(await sync.state.connection != .unpaired)

    mac.relayRefuses(false)
    try await live(sync, try await mac.socket(0))
    #expect(await sync.state.connection.cause != .relayRefused)
    await sync.stop()
}

@Test func anUnreachableMacOffersNothing() async throws {
    #expect(SyncEngine.refusalsToOfferPairing > 1)
    let mac = FakeMac()
    mac.hello(.init(status: 0))
    let sync = try engine(mac)
    await sync.start()
    try await until("several rounds") { mac.requests.count > 8 }
    #expect(await sync.state.connection.cause != .relayRefused)
    await sync.stop()
}

@Test func aGoodbyeForSleepSaysSoUntilTheMacAnswers() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try await live(sync, first)

    mac.hello(.init(status: 0))
    first.push(nil, .bye(reason: ServerEvent.byeSleep))
    first.serverClose(1001, ServerEvent.byeSleep)
    try await until("asleep") { await sync.state.connection.cause == .macAsleep }
    try await until("down") { await !sync.state.connection.isLive }

    mac.hello(.init(body: try Fixtures.data("Hello.paired")))
    try await live(sync, try await mac.socket(1))
    #expect(await sync.state.connection.cause != .macAsleep)
    await sync.stop()
}

@Test func anyOtherGoodbyeIsntSleep() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try await live(sync, first)
    mac.hello(.init(status: 0))
    first.push(nil, .bye(reason: "update"))
    first.serverClose(1001, "update")
    try await until("down") { await !sync.state.connection.isLive }
    #expect(await sync.state.connection.cause != .macAsleep)
    await sync.stop()
}

/// The goodbye is a `bye` already on the wire: installed phones read `sleep` as any other reason.
@Test func theSleepGoodbyeIsTheShapeInstalledPhonesRead() throws {
    let event = try JSONDecoder().decode(ServerEvent.self, from: Data(#"{"type":"bye","data":{"reason":"sleep"}}"#.utf8))
    #expect(event == .bye(reason: ServerEvent.byeSleep))
}

@Test func testPushPostsToTheExistingRouteAndReportsTheRelay() async throws {
    let mac = FakeMac()
    mac.respond { request in
        guard request.httpMethod == "POST", request.url?.path == "/v1/diagnostics/push",
              request.value(forHTTPHeaderField: "Idempotency-Key") != nil else { return .init(status: 404) }
        return .init(body: Data(#"{"id":"diag-1","relay":"unverified"}"#.utf8))
    }
    let client = RemoteClient(endpoint: endpoint, credentials: Keys(token: "sa1_token"), transport: mac)
    #expect(try await client.testPush() == DiagnosticPush(id: "diag-1", relay: .unverified))

    mac.respond { _ in .init(status: 503, body: Data(#"{"error":{"code":"relay_unavailable","message":"No relay.","retryable":true}}"#.utf8)) }
    await #expect(throws: RemoteFailure.self) { _ = try await client.testPush() }
}

/// When the network comes back, the attempt it starts reads Connecting at once rather than No Network until it ends.
@Test func theNetworkComingBackReadsConnectingWhileTheFirstAttemptRuns() async throws {
    let mac = FakeMac()
    mac.helloFails(URLError(.notConnectedToInternet))
    let sync = try engine(mac)
    await sync.setNetwork(false)
    await sync.start()
    try await until("no network") { await sync.state.connection.cause == .noNetwork }

    let hello = mac.hold("/v1/hello")
    mac.helloFails(nil)
    await sync.setNetwork(true)
    try await until("the hello is asked") { hello.arrived > 0 }
    #expect(await sync.state.connection == .connecting, "not No Network while the Mac is being reached")
    hello.open()
    await sync.stop()
}

/// Calls turned on from the phone change what the Mac offers, and nothing on the events socket says so.
@Test func aHelloReadAgainBringsWhatTheMacNowOffers() async throws {
    let mac = FakeMac()
    let sync = try engine(mac)
    await sync.start()
    try await until("the first hello") { await sync.state.hello != nil }
    #expect(await sync.state.hello?.capabilities.contains(.call) == false)

    var offers = try #require(try JSONSerialization.jsonObject(with: Fixtures.data("Hello.paired")) as? [String: Any])
    offers["capabilities"] = ((offers["capabilities"] as? [String]) ?? []) + ["call", "call.setup"]
    mac.hello(.init(body: try JSONSerialization.data(withJSONObject: offers)))
    let read = try await sync.refreshHello()
    #expect(read.capabilities.isSuperset(of: [.call, .callSetup]), "the caller has it at once")
    try await until("published") { await sync.state.hello?.capabilities.contains(.call) == true }

    // A Mac that no longer knows this phone says so, and that is not taken as what it offers.
    offers["paired"] = false
    offers["capabilities"] = ["events"]
    mac.hello(.init(body: try JSONSerialization.data(withJSONObject: offers)))
    let refused = try await sync.refreshHello()
    #expect(refused.paired == false)
    #expect(await sync.state.hello?.capabilities.contains(.call) == true)
    await sync.stop()
}

/// An event that doesn't decode is repaired by reading the state afresh. When that read fails too, the event must not
/// count as had: the next hello asks for it again.
@Test func aFailedRepairAsksForTheEventAgain() async throws {
    let mac = FakeMac()
    mac.respond { _ in .init(status: 503) }
    let sync = try engine(mac)
    await sync.start()
    let first = try await mac.socket(0)
    try first.push(fixture: "ServerEvent.welcome")
    try first.push(fixture: "ServerEvent.snapshot")
    try await until("snapshot") { await sync.state.seq == 41 }

    first.push(raw: #"{"seq":42,"at":1,"type":"request.add","data":{"unreadable":true}}"#)
    let second = try await mac.socket(1)
    guard case .hello(_, let lastSeq, _)? = second.sent.first else {
        Issue.record("no hello on the new socket")
        return await sync.stop()
    }
    #expect(lastSeq == 41)
    #expect(await sync.state.seq == 41)
    await sync.stop()
}

/// URLSession can call a ping's handler a second time when the socket closes under it (the Mac's call socket trapped on
/// it, #345). The first answer is the ping's; a second, at once or later from another thread, changes nothing.
@Test func aPingWhoseHandlerIsCalledTwiceAnswersOnce() async throws {
    try await URLSessionSocket.answered { handler in
        handler(nil)
        handler(URLError(.networkConnectionLost))
    }
    await #expect(throws: URLError.self) {
        try await URLSessionSocket.answered { handler in
            handler(URLError(.networkConnectionLost))
            handler(nil)
        }
    }
    try await URLSessionSocket.answered { handler in
        handler(nil)
        DispatchQueue.global().async { handler(URLError(.networkConnectionLost)) }
    }
}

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

@Test func onlyARequestOnAFreshConnectionCountsAsUnanswered() throws {
    #expect(URLError.unanswered().isUnanswered && URLError.unanswered().code == .timedOut)
    #expect(!URLError(.timedOut).isUnanswered)
    // Side A not answering on the relay says nothing against the relay.
    #expect(!Paths.relayRests(after: URLError.unanswered(), settling: false))
    #expect(Paths.relayRests(after: URLError(.timedOut), settling: false))
    let lan = Paths.Path.direct(try #require(URL(string: "https://192.168.1.20:47800")))
    #expect(Paths.explain([lan: URLError.unanswered()], relay: nil, relayResting: false) == "Local network: Side A took the connection and didn't answer.")
}
