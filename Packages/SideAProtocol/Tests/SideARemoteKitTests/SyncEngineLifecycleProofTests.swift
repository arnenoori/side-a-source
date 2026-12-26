import Foundation
import SideAProtocol
import SideAProtocolFixtures
@testable import SideARemoteKit
import Testing

@Test(arguments: [1000, 1001, 4008, 4401, 4426, 4429, 1006], [nil, "quit", "sleep"] as [String?])
func socketCloseTransitionTable(code: Int, goodbye: String?) {
    let next = SyncEngine.next(after: SocketClosed(code: code, reason: "mac"), bye: goodbye)
    switch code {
    case 1000:
        let expected = goodbye.map { "Side A on the Mac closed (\($0))" } ?? "Connection closed (1000)"
        #expect(next == .backoff(expected))
    case 1001:
        let expected = goodbye.map { "Side A on the Mac closed (\($0))" } ?? "Side A on the Mac closed"
        #expect(next == .backoff(expected))
    case 4008: #expect(next == .now)
    case 4401: #expect(next == .stop(.unpaired))
    case 4426: #expect(next == .stop(.needsUpdate(mac: true)))
    case 4429: #expect(next == .after(10, "Too many connections to the Mac"))
    default: #expect(next == .backoff("mac"))
    }
}

@Test func terminalStatesAndStaleGenerationsIgnoreLivenessFailures() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let engine = try proofEngine(ProofTransport(), outbox: Outbox(file: dir.appendingPathComponent("queue")))
    for connection in [Connection.unpaired, .needsUpdate(mac: true), .needsUpdate(mac: false), .keyChanged] {
        await engine.set(connection)
        let before = await engine.socketGeneration
        let heard = await engine.heard
        for stale in [before - 2, before - 1, before + 1] {
            await engine.proven(socket: stale)
            await engine.lost(ProofSocket(), stale)
            await engine.offline(retryAt: 200, reason: "stale")
            #expect(await engine.stored.connection == connection)
            #expect(await engine.heard == heard)
        }
    }
    await engine.stop()
}

private func handshake(_ socket: ProofSocket, hello: Hello, replay: Bool) throws {
    try socket.push(EventEnvelope(at: 1, event: .welcome(Welcome(epoch: "you", seq: 0, replay: replay, hello: hello))))
    if !replay { try socket.push(EventEnvelope(at: 1, event: .snapshot(StateSnapshot(seq: 0, epoch: "you")))) }
}

@Test func syncBoundsGapRetriesBeforeSleepGoodbyeWinsOverCleanClose() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let transport = ProofTransport()
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    let hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    await engine.start()
    for index in 0...SyncEngine.immediateReconnects {
        let socket = try #require(await sockets.next())
        try handshake(socket, hello: hello, replay: index > 0)
        try socket.push(EventEnvelope(seq: 2, at: 1, event: .sessionRemove(id: "alex", replacedBy: "other")))
    }
    try await awaitProof { if case .offline(_, "Connection kept dropping", _) = await engine.stored.connection { return true }; return false }
    #expect(await engine.stored.seq == 0)
    await engine.reconnectNow()
    let socket = try #require(await sockets.next())
    try handshake(socket, hello: hello, replay: true)
    try socket.push(EventEnvelope(at: 1, event: .bye(reason: ServerEvent.byeSleep)))
    socket.close(code: 1000, reason: nil)
    try await awaitProof { await engine.stored.connection.cause == .macAsleep }
    #expect(await engine.stored.heardAt == 100)
    await engine.stop()
}

/// Asleep, quit and off are repeated until the Mac answers; any other word, from this Mac or a later one, is a Mac on its
/// way back and says no more than a dropped socket.
@Test(arguments: zip(["sleep", "quit", "off", "update", "shutdown", "", "later"],
                     [.macAsleep, .macQuit, .remoteOff, .unknown, .unknown, .unknown, .unknown] as [Connection.Cause]))
func whatTheMacSaidAsItLeftHoldsUntilItAnswers(reason: String, cause: Connection.Cause) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let transport = ProofTransport()
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    let hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    await engine.start()
    let first = try #require(await sockets.next())
    try handshake(first, hello: hello, replay: false)
    try await awaitProof { await engine.stored.connection.isLive }
    try first.push(EventEnvelope(at: 1, event: .bye(reason: reason)))
    first.close(code: 1001, reason: reason)
    try await awaitProof { if case .offline(_, _, cause) = await engine.stored.connection { return true }; return false }
    await engine.reconnectNow()
    let second = try #require(await sockets.next())
    try handshake(second, hello: hello, replay: true)
    try await awaitProof { await engine.stored.connection.isLive }
    #expect(await engine.cause == .unknown)
    await engine.stop()
}

private final class LockedError: @unchecked Sendable {
    private let lock = NSLock()
    private var error: any Error

    init(_ error: any Error) { self.error = error }

    var value: any Error {
        get { lock.withLock { error } }
        set { lock.withLock { error = newValue } }
    }
}

/// iOS keeping the app off the local network is the reason only where that network is the one way to the Mac, and only
/// until a try fails another way.
@Test(arguments: ["https://192.168.1.4:47800", "https://100.101.102.103:47800", "https://[fd7a:115c:a1e0::1]:47800"])
func localNetworkOffIsTheReasonOnlyWithoutAnotherRoute(other: String) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let failure = LockedError(LocalNetworkDenied())
    let transport = ProofTransport { _ in throw failure.value }
    let endpoint = Endpoint(macID: "you", baseURL: try #require(URL(string: "https://192.168.1.3:47800")),
                            alternates: [try #require(URL(string: other))], serverKeyHash: "pin", name: "you")
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")), endpoint: endpoint)
    let onlyLocal = other.contains("192.168")
    await engine.start()
    try await awaitProof { if case .offline(_, _, onlyLocal ? .localNetworkOff : .unknown) = await engine.stored.connection { return true }; return false }
    failure.value = URLError(.cannotConnectToHost)
    await engine.reconnectNow()
    try await awaitProof { if case .offline(_, let reason, .unknown) = await engine.stored.connection { return !reason.contains("Local Network") }; return false }
    await engine.stop()
}

/// Try Now while the Mac is stuck and its socket is still up: it's asked again at once, not at the next `Retry-After`.
@Test func tryingAgainAsksAStuckMac() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let transport = ProofTransport { request in
        switch request.url?.path {
        case "/v1/hello": return (200, try Fixtures.data("Hello.paired"))
        case "/v1/ping": return (200, try JSONEncoder().encode(Ping(t: 100)))
        default: return (503, Data(#"{"error":{"code":"busy","message":"Busy","retryable":true,"details":{"what":"main","seconds":"12"}}}"#.utf8))
        }
    }
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    await engine.start()
    try handshake(try #require(await sockets.next()), hello: try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired")), replay: false)
    try await awaitProof { await engine.stored.connection.isLive }
    await #expect(throws: RemoteFailure.self) { try await engine.refresh() }
    await engine.stallChanged()
    #expect(await engine.stored.stall != nil)
    await engine.reconnectNow()
    #expect(await engine.stored.stall == nil)
    #expect(await engine.stored.connection.isLive)
    await engine.stop()
}

@Test(arguments: [false, true])
func undecodableNextFrameRepairsOrRewinds(refreshWorks: Bool) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let transport = ProofTransport { _ in
        if refreshWorks { return (200, try JSONEncoder().encode(StateSnapshot(seq: 1, epoch: "you"))) }
        return (404, Data())
    }
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    let bad = Data(#"{"type":"session.upsert","seq":1}"#.utf8)
    #expect(await engine.skipped(bad) == (refreshWorks ? nil : .now))
    #expect(await engine.stored.seq == (refreshWorks ? 1 : 0))
    for type in ["snapshot", "welcome"] {
        guard case .backoff? = await engine.skipped(Data("{\"type\":\"\(type)\"}".utf8)) else {
            Issue.record("An unreadable \(type) must reopen the socket")
            return
        }
    }
    await engine.stop()
}

@Test func aBusyResponseIsClearedOnlyByAHealthyPing() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let transport = ProofTransport { request in
        if request.url?.path == "/v1/ping" { return (200, try JSONEncoder().encode(Ping(t: 100))) }
        return (503, Data(#"{"error":{"code":"busy","message":"Busy","retryable":true,"details":{"what":"main","seconds":"12"}}}"#.utf8))
    }
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    await engine.set(.live(since: 100))
    await #expect(throws: RemoteFailure.self) { try await engine.refresh() }
    await engine.stallChanged()
    #expect(await engine.stored.stall == Stall(what: .main, seconds: 12))
    #expect(await engine.stored.connection.isLive)
    #expect(await engine.pingMac() != nil)
    #expect(await engine.stored.stall == nil)
    await engine.stop()
}

@Test func failedPingWhileStalledAndLiveDoesNotFlipHealthyOrDrain() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let outbox = try Outbox(file: dir.appendingPathComponent("queue"))
    try await outbox.enqueue(.reply("you", RemoteReply(text: "Hold"), id: "stall-1", macID: "you", now: 99))
    actor Counter {
        var posts = 0
        func hit() { posts += 1 }
    }
    let counter = Counter()
    let transport = ProofTransport { request in
        if request.url?.path == "/v1/ping" { throw URLError(.timedOut) }
        if request.httpMethod == "POST" { await counter.hit(); return (200, Data()) }
        return (503, Data(#"{"error":{"code":"busy","message":"Busy","retryable":true,"details":{"what":"main","seconds":"12"}}}"#.utf8))
    }
    let engine = try proofEngine(transport, outbox: outbox)
    let socket = ProofSocket()
    await engine.set(.live(since: 100))
    await engine.markCaughtUpForTest()
    await engine.installSocketForTest(socket)
    await #expect(throws: RemoteFailure.self) { try await engine.refresh() }
    await engine.stallChanged()
    #expect(await engine.stored.stall != nil)
    #expect(await engine.pingMac() == nil)
    #expect(!(await engine.stored.connection.isLive))
    #expect(await engine.stored.connection.cause == .notResponding)
    #expect(await engine.stored.stall == nil)
    // A subsequent timed-out hello + failed ping on a `.ping`-capable Mac must preserve `.notResponding`, not erase it.
    let decoded = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    let withPing = Hello(protocolVersion: decoded.protocolVersion, minProtocol: decoded.minProtocol, maxProtocol: decoded.maxProtocol,
                         app: decoded.app, build: decoded.build, mac: decoded.mac,
                         capabilities: decoded.capabilities.union([.ping]), minClientBuild: decoded.minClientBuild,
                         epoch: decoded.epoch, serverTime: decoded.serverTime, paired: decoded.paired, remoteOn: decoded.remoteOn,
                         endpoints: decoded.endpoints, keyID: decoded.keyID)
    await engine.applyHelloForTest(withPing)
    _ = await engine.unanswered(URLError(.timedOut))
    #expect(await engine.cause == .notResponding)
    // Whereas an unreachable host clears `.notResponding`, and silence alone on a `.ping` Mac never re-establishes it.
    _ = await engine.unanswered(URLError(.cannotConnectToHost))
    #expect(await engine.cause == .unknown)
    _ = await engine.unanswered(URLError.unanswered())
    #expect(await engine.cause == .unknown)
    #expect(await counter.posts == 0)
    await engine.stop()
}

@Test func macStallStatusTracksRunningAndUnknownWithoutPriorStall() {
    let stalls = MacStall()
    #expect(stalls.status == .unknown)
    stalls.heard(.running)
    #expect(stalls.status == .running && stalls.stall == nil)
    stalls.heard(.unknown)
    #expect(stalls.status == .unknown && stalls.stall == nil)
}

@Test func throwingCredentialsRetryWithoutMarkingUnpaired() async throws {
    struct LockedKeychain: CredentialStore {
        struct Locked: Error {}
        func token(for macID: String) async throws -> String? { throw Locked() }
        func setToken(_ token: String?, for macID: String) async throws {}
    }
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    var timing = SyncTiming()
    timing.coalesce = 0
    timing.backoffBase = 60
    let engine = SyncEngine(endpoint: try proofEndpoint(), credentials: LockedKeychain(),
                            outbox: try Outbox(file: dir.appendingPathComponent("queue")),
                            transport: ProofTransport(), timing: timing, now: { 100 })
    await engine.start()
    try await awaitProof {
        if case .offline(_, "Waiting for Keychain access", _) = await engine.stored.connection { return true }
        return false
    }
    #expect(await engine.stored.connection != .unpaired)
    await engine.stop()
}

@Test func networkReturnNeverRestartsTerminalKeyChangedOrUnpaired() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    actor Hits {
        var count = 0
        func bump() { count += 1 }
    }
    let hits = Hits()
    let transport = ProofTransport { _ in
        await hits.bump()
        throw ServerKeyChanged(seen: "other")
    }
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    await engine.start()
    try await awaitProof { await engine.stored.connection == .keyChanged }
    let before = await hits.count
    await engine.setNetwork(false)
    await engine.setNetwork(true)
    await engine.setForeground(true)
    await Task.yield()
    #expect(await engine.stored.connection == .keyChanged)
    #expect(await hits.count == before)
    await engine.stop()
}

@Test func reconnectNowResetsTransportBackoffOnlyWhenRunning() async throws {
    final class CountingTransport: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private var resets = 0
        var resetCount: Int { lock.withLock { resets } }
        var routesInternally: Bool { true }
        func resetBackoff() async { lock.withLock { resets += 1 } }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.cannotConnectToHost) }
        func socket(_ request: URLRequest) -> any SocketConnection { ProofSocket() }
    }
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let transport = CountingTransport()
    let engine = SyncEngine(endpoint: try proofEndpoint(), credentials: ProofKeys(),
                            outbox: try Outbox(file: dir.appendingPathComponent("queue")),
                            transport: transport, now: { 100 })
    await engine.reconnectNow()
    #expect(transport.resetCount == 0)
    await engine.start()
    await engine.reconnectNow()
    #expect(transport.resetCount == 1)
    await engine.stop()
}

@Test func immediateReconnectSnapshotStillDrainsQueuedOutbox() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let outbox = try Outbox(file: dir.appendingPathComponent("queue"))
    actor Counter {
        var posts = 0
        func hit() { posts += 1 }
    }
    let counter = Counter()
    let transport = ProofTransport { request in
        if request.url?.path == "/v1/hello" { return (200, try Fixtures.data("Hello.paired")) }
        if request.httpMethod == "POST" { await counter.hit(); return (200, Data()) }
        return (404, Data())
    }
    let engine = try proofEngine(transport, outbox: outbox)
    let hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    await engine.start()
    let first = try #require(await sockets.next())
    try handshake(first, hello: hello, replay: false)
    try await awaitProof {
        let state = await engine.stored
        return state.caughtUp && state.connection.isLive
    }
    // Enqueue while triggering an immediate reconnect (4008) where stored.caughtUp stayed true.
    try await outbox.enqueue(.reply("you", RemoteReply(text: "Queued"), id: "q-1", macID: "you", now: 100))
    first.close(code: 4008, reason: nil)
    let second = try #require(await sockets.next())
    try handshake(second, hello: hello, replay: false)
    try await awaitProof { await counter.posts == 1 }
    await engine.stop()
}

@Test func welcomeAwaitingRESTSnapshotDoesNotMarkLiveUntilSnapshotApplies() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    actor Gate {
        var sawStateRequest = false
        var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            sawStateRequest = true
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { continuation?.resume(); continuation = nil }
    }
    let gate = Gate()
    let transport = ProofTransport { request in
        if request.url?.path == "/v1/state" {
            await gate.wait()
            return (200, try JSONEncoder().encode(StateSnapshot(seq: 5, epoch: "e2")))
        }
        return (200, try Fixtures.data("Hello.paired"))
    }
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    await engine.start()
    let socket = try #require(await sockets.next())
    try socket.push(EventEnvelope(at: 1, event: .welcome(Welcome(epoch: "e2", seq: 5, replay: false, snapshotOverREST: true, hello: hello))))
    try await awaitProof { await gate.sawStateRequest }
    // While /v1/state is in flight, engine must NOT claim .live.
    #expect(!(await engine.stored.connection.isLive))
    await gate.release()
    try await awaitProof {
        let state = await engine.stored
        return state.connection.isLive && state.caughtUp && state.seq == 5
    }
    await engine.stop()
}



@Test(arguments: [true, false])
func theSocketOpensBesideTheHelloWhichStillDecides(paired: Bool) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    actor Gate {
        private var open = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func pass() async { if !open { await withCheckedContinuation { waiting.append($0) } } }
        func release() {
            open = true
            for waiter in waiting { waiter.resume() }
            waiting = []
        }
    }
    actor Opened {
        private(set) var sockets: [ProofSocket] = []
        func add(_ socket: ProofSocket) { sockets.append(socket) }
    }
    var fields = try #require(try JSONSerialization.jsonObject(with: Fixtures.data("Hello.paired")) as? [String: Any])
    fields["paired"] = paired
    let answer = try JSONSerialization.data(withJSONObject: fields)
    let hello = try JSONDecoder().decode(Hello.self, from: answer)
    let gate = Gate(), opened = Opened()
    let transport = ProofTransport { _ in
        await gate.pass()
        return (200, answer)
    }
    let collecting = Task { for await socket in transport.sockets.stream { await opened.add(socket) } }
    defer { collecting.cancel() }
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    await engine.start()
    // Open and greeted while `GET /v1/hello` is still out.
    #expect(await eventually { await opened.sockets.first?.output.count == 1 })
    let socket = try #require(await opened.sockets.first)
    try handshake(socket, hello: hello, replay: false)
    for _ in 0..<100 { await Task.yield() }
    #expect(await engine.stored.connection == .connecting)

    await gate.release()
    #expect(await eventually { let now = await engine.stored.connection; return paired ? now.isLive : now == .unpaired })
    #expect(socket.closedCode == (paired ? nil : 1000))
    #expect(await opened.sockets.count == 1)
    await engine.stop()
}
