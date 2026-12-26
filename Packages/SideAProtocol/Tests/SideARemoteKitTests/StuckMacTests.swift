import Foundation
import SideAProtocol
import SideAProtocolFixtures
@testable import SideARemoteKit
import Testing

/// A stuck Mac answers the hello and the socket from what it last saved: the phone asks once it's connected, and doesn't
/// read Connected until the next regular ping.
@Test func openingAStuckMacSaysSoAtOnce() async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    var hello = try JSONDecoder().decode(Hello.self, from: Fixtures.data("Hello.paired"))
    hello.capabilities.insert(.ping)
    let greeting = try JSONEncoder().encode(hello), stuck = try JSONEncoder().encode(Ping(t: 100, stall: Stall(what: .main, seconds: 12)))
    let transport = ProofTransport { request in (200, request.url?.path == "/v1/ping" ? stuck : greeting) }
    let engine = try proofEngine(transport, outbox: Outbox(file: dir.appendingPathComponent("queue")))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    await engine.start()
    let socket = try #require(await sockets.next())
    try socket.push(EventEnvelope(at: 1, event: .welcome(Welcome(epoch: "you", seq: 0, replay: false, hello: hello))))
    try socket.push(EventEnvelope(at: 1, event: .snapshot(StateSnapshot(seq: 0, epoch: "you"))))
    try await awaitProof { let state = await engine.stored; return state.connection.isLive && state.stall?.what == .main }
    await engine.stop()
}
