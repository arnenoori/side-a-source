import Foundation
import Network
import SideAProtocol
import SideAProtocolFixtures
@testable import SideARemoteKit
import Testing

private final class WarmTransport: Transport, @unchecked Sendable {
    let mac = ProofTransport()
    private let lock = NSLock()
    private var kept: [(path: String, seconds: TimeInterval)] = []
    var warmed: [(path: String, seconds: TimeInterval)] { lock.withLock { kept } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await mac.send(request) }
    func socket(_ request: URLRequest) -> any SocketConnection { mac.socket(request) }
    func keepWarm(_ request: URLRequest, for seconds: TimeInterval) async {
        lock.withLock { kept.append((request.url?.path ?? "", seconds)) }
    }
}

@Test(arguments: [false, true])
func aConnectionIsKeptWhileTheAppIsInFrontAndLetGoBehind(pings: Bool) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let transport = WarmTransport()
    var timing = SyncTiming()
    timing.coalesce = 0
    timing.ping = 0.01
    let engine = SyncEngine(endpoint: try proofEndpoint(), credentials: ProofKeys(), outbox: try Outbox(file: dir.appendingPathComponent("queue")),
                            transport: transport, info: ClientInfo(version: "1", build: 41, system: "iOS", capabilities: [.events]), timing: timing, now: { 100 })
    var sockets = transport.mac.sockets.stream.makeAsyncIterator()
    await engine.start()
    _ = try #require(await sockets.next())
    // Only then does the hello set below stay: the one read while connecting would replace it.
    #expect(await eventually { await engine.stored.hello != nil })
    var hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    hello.capabilities = pings ? hello.capabilities.union([.ping]) : hello.capabilities.subtracting([.ping])
    await engine.applyHelloForTest(hello)
    // The first few went by the hello read while connecting; the last one goes by the one set here.
    #expect(await eventually { transport.warmed.last?.path == (pings ? "/v1/ping" : "/v1/hello") })
    #expect(transport.warmed.last?.seconds == timing.ping)

    await engine.setForeground(false)
    // One heartbeat may have been under way; after the next, whatever it started has been counted.
    var heard = await engine.heard
    #expect(await eventually { await engine.heard > heard + 2 })
    let behind = transport.warmed.count
    heard = await engine.heard
    #expect(await eventually { await engine.heard > heard + 5 })
    #expect(transport.warmed.count == behind)
    await engine.stop()
}

@Test func aKeptConnectionLastsPastTheNextHeartbeatButNotTheOneAfter() async throws {
    let listener = try NWListener(using: .tcp, on: .any)
    let queue = DispatchQueue(label: "warm.test")
    listener.newConnectionHandler = { $0.start(queue: queue) }
    listener.start(queue: queue)
    defer { listener.cancel() }
    #expect(await eventually { (listener.port?.rawValue ?? 0) != 0 })
    let connection = NWConnection(host: "127.0.0.1", port: try #require(listener.port), using: .tcp)
    let stream = HTTPStream(connection: connection, queue: queue)
    defer { stream.cancel() }
    try await stream.ready(timeout: 60, mismatch: { nil })

    let transport = NWTransport(trust: PinnedTrust(.pinned("pin")))
    let used = Date(timeIntervalSince1970: 1_000), beat = SyncTiming.standard.ping
    #expect(!transport.holds("you:443", for: beat, now: used))
    transport.put(stream, "you:443", now: used)
    #expect(transport.holds("you:443", for: beat, now: used + beat))
    #expect(!transport.holds("you:443", for: beat, now: used + 2 * beat))
    #expect(!transport.holds("alex:443", for: beat, now: used))
    // Still there for a tap until then.
    #expect(transport.take("you:443", now: used + 2 * beat) === stream)
}
