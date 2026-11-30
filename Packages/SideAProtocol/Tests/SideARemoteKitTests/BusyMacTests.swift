import Foundation
@testable import SideARemoteKit
import SideAProtocol
import Testing

/// Side A on the fake Mac, stuck or not: while stuck it answers 503 `busy` to everything but ping, and ping says so.
private final class SideA: @unchecked Sendable {
    private let lock = NSLock()
    private var _stuck = true
    private var _pingFails = false
    var stuck: Bool {
        get { lock.withLock { _stuck } }
        set { lock.withLock { _stuck = newValue } }
    }
    /// Ping goes unanswered too: the Mac is out of reach, not stuck.
    var pingFails: Bool {
        get { lock.withLock { _pingFails } }
        set { lock.withLock { _pingFails = newValue } }
    }

    static let stall = Stall(what: .main, seconds: 12)
    static let busy = FakeMac.Reply(status: 503, body: Data(#"""
        {"error":{"code":"busy","message":"Side A on the Mac isn't responding right now.","retryable":true,"details":{"what":"main","seconds":"12"}}}
        """#.utf8), headers: ["Retry-After": "0.05"])

    func answer(_ request: URLRequest) -> FakeMac.Reply {
        if request.url?.path == "/v1/ping" {
            return pingFails ? .init(status: 0) : .init(body: json(Ping(t: 1, stall: stuck ? Self.stall : nil)))
        }
        if stuck { return Self.busy }
        return request.httpMethod == "POST" ? .init(body: Data("{}".utf8)) : .init(status: 404)
    }
}

private var pinging: Hello {
    var said = hello
    said.capabilities.insert(.ping)
    return said
}

private func replies(_ mac: FakeMac) -> [URLRequest] { mac.calls.filter { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/reply") == true } }

private func live(_ mac: FakeMac, _ sync: SyncEngine, socket index: Int = 0) async throws {
    let socket = try await mac.socket(index)
    socket.push(nil, .welcome(Welcome(epoch: "e", seq: 0, replay: false, snapshotOverREST: false, hello: pinging)))
    try await until("live") { await sync.state.connection.isLive }
}

/// The events socket stays up while the Mac's main thread is stuck, since the server answers its pings itself. A reply
/// sent then is refused `busy`, which says the Mac is stuck rather than gone; it waits under its key, and goes once.
@Test func aReplyMeetingABusyMacWaitsUnderItsKeyAndTheMacIsStuckNotGone() async throws {
    let mac = FakeMac()
    let side = SideA()
    side.stuck = false
    mac.hello(.init(body: json(pinging)))
    mac.respond(side.answer)
    let sync = try engine(mac)
    await sync.start()
    try await live(mac, sync)
    side.stuck = true
    await sync.reply("s1", RemoteReply(text: "go on"))
    try await until("stuck") { await sync.state.stall == SideA.stall }
    #expect(await sync.state.connection.isLive)
    try await until("pinged while stuck") { mac.calls.contains { $0.url?.path == "/v1/ping" } }
    let refused = replies(mac).count
    side.stuck = false
    try await until("running") { await sync.state.stall == nil }
    try await until("delivered") { await sync.state.pending.isEmpty }
    let sent = replies(mac)
    // Nothing sent while it was known to be stuck; then the same key, once more.
    #expect(sent.count == refused + 1)
    #expect(Set(sent.compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count == 1)
    await sync.stop()
}

/// A hello answered `busy`: the Mac is up but stuck. Not offline as if out of reach, no other address, no pairing again;
/// it comes back as soon as a ping says it runs, not after the backoff.
@Test func aHelloAnsweredBusyIsNotRespondingUntilAPingSaysItRuns() async throws {
    var timing = fastTiming
    timing.backoffBase = 30
    timing.backoffCap = 30
    let mac = FakeMac()
    let side = SideA()
    mac.hello(SideA.busy)
    mac.respond(side.answer)
    let sync = try engine(mac, timing: timing)
    await sync.start()
    try await until("not responding") { await sync.state.connection.cause == .notResponding }
    #expect(await sync.state.stall == SideA.stall)
    try await until("pinged") { mac.calls.contains { $0.url?.path == "/v1/ping" } }
    #expect(Set(mac.requests.map { $0.url?.host }).count == 1)

    mac.hello(.init(body: json(pinging)))
    side.stuck = false
    try await live(mac, sync)
    #expect(await sync.state.stall == nil)
    #expect(await sync.state.connection.cause == .unknown)
    await sync.stop()
}

/// A Mac with `ping` says when it's stuck, so a request it took and never answered is Not Responding only when ping
/// says so; without ping, the second-connection guess stands.
@Test func aMacWithPingIsNotRespondingOnlyWhenItSaysSo() async throws {
    let mac = FakeMac()
    let side = SideA()
    side.stuck = false
    mac.hello(.init(body: json(pinging)))
    mac.respond(side.answer)
    let sync = try engine(mac)
    await sync.start()
    try await live(mac, sync)

    side.pingFails = true
    mac.helloFails(URLError.unanswered())
    try await mac.socket(0).serverClose(1006)
    try await until("asked ping") { mac.calls.contains { $0.url?.path == "/v1/ping" } }
    try await until("another round") { mac.requests.filter { $0.url?.path == "/v1/hello" }.count >= 4 }
    #expect(await sync.state.connection.cause != .notResponding)

    side.pingFails = false
    side.stuck = true
    try await until("not responding") { await sync.state.connection.cause == .notResponding }
    #expect(await sync.state.stall == SideA.stall)
    await sync.stop()
}

@Test func aBusyAnswerCarriesWhatStoppedAndForHowLong() {
    let error = APIError(code: .busy, message: "", retryable: true, details: ["what": "tasks", "seconds": "7"])
    #expect(Stall(busy: error) == Stall(what: .tasks, seconds: 7))
    let stalls = MacStall()
    stalls.heard(.running)
    #expect(stalls.stall == nil)
    stalls.heard(.stuck(Stall(busy: error), retryAfter: 5))
    #expect(stalls.stall?.seconds == 7 && stalls.retryAfter == 5)
    stalls.heard(.unknown)
    #expect(stalls.stall == nil && !stalls.endedRunning)
}
