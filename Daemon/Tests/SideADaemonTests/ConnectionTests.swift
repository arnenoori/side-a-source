import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import SideACore
import Testing
@testable import SideADaemonKit

/// `HTTPConnection` on a plain socket, or behind TLS, without the 30 s idle timer the server puts in front of it.
private func withConnection(tls: Bool = false, closes: Closes = Closes(), _ handler: @escaping DaemonServer.Handler,
                            _ body: (_ server: any Channel, _ client: any Channel, Received) async throws -> Void) async throws {
    var trusting = TLSConfiguration.makeClientConfiguration()
    trusting.certificateVerification = .none
    let server = tls ? try NIOSSLContext(configuration: try DaemonIdentity.generate().serverConfiguration()) : nil
    let client = tls ? try NIOSSLContext(configuration: trusting) : nil
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let accepted = group.next().makePromise(of: (any Channel).self)
        let listener = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            accepted.succeed(channel)
            return channel.eventLoop.makeCompletedFuture {
                if let server { try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: server)) }
                try channel.pipeline.syncOperations.addHandler(closes)
                try channel.pipeline.syncOperations.addHandler(HTTPConnection(id: 1, handler: handler, stamp: { _ in }))
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        let received = Received()
        let connected = try await ClientBootstrap(group: group).channelOption(ChannelOptions.autoRead, value: false)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let client { try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: client, serverHostname: nil)) }
                    try channel.pipeline.syncOperations.addHandler(Collector(received))
                }
            }
            .connect(to: try #require(listener.localAddress)).get()
        try await body(try await accepted.futureResult.get(), connected, received)
        try await listener.close().get()
    } catch {
        try await group.shutdownGracefully()
        throw error
    }
    try await group.shutdownGracefully()
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func add(_ bytes: ByteBuffer) { lock.withLock { data.append(contentsOf: bytes.readableBytesView) } }
    var count: Int { lock.withLock { data.count } }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

/// Sees the server give up on a connection. TLS holds the close back for some seconds while bytes are waiting.
private final class Closes: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = ByteBuffer
    private let lock = NSLock()
    private var closed = false
    var any: Bool { lock.withLock { closed } }
    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        lock.withLock { closed = true }
        context.close(mode: mode, promise: promise)
    }
}

private final class Collector: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    let received: Received
    init(_ received: Received) { self.received = received }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) { received.add(unwrapInboundIn(data)) }
}

@Test func aRequestThatCantBeReadIsAnsweredAfterTheOnesBeforeIt() async throws {
    try await withConnection({ request, _ in
        // Long enough for the refusal to overtake it, if it could.
        // swiftlint:disable:next sleep_literal_in_tests -- the slow handler itself; nothing waits on its length.
        if request.path == ["1"] { try? await Task.sleep(for: .milliseconds(200)) }
        return .response(HTTPResponse(status: 200, body: Data("answer \(request.path[0])".utf8)))
    }, { _, client, received in
        try await client.setOption(ChannelOptions.autoRead, value: true).get()
        try await client.writeAndFlush(ByteBuffer(string: "GET /1 HTTP/1.1\r\n\r\nGET /2 HTTP/1.1\r\n\r\nPUT /3 HTTP/1.1\r\n\r\n")).get()
        #expect(await eventually { !client.isActive })
        let text = received.text
        let places = ["answer 1", "answer 2", "HTTP/1.1 405"].compactMap { text.range(of: $0)?.lowerBound }
        #expect(places.count == 3 && places == places.sorted(), "\(text)")
    })
}

/// A client reading a long answer sends nothing, which the idle timer took for a connection nobody used.
@Test func aLongAnswerTakenSlowlyIsNotCutOffAndOneNobodyTakesIs() async throws {
    let size = 24 << 20
    let handler: DaemonServer.Handler = { _, _ in .response(HTTPResponse(status: 200, body: Data(count: size))) }
    try await withConnection(handler) { server, client, received in
        try await client.writeAndFlush(ByteBuffer(string: "GET / HTTP/1.1\r\n\r\n")).get()
        #expect(await eventually { client.read(); return received.count > 1 << 20 })
        server.pipeline.fireUserInboundEventTriggered(IdleStateHandler.IdleStateEvent.read)
        try await client.setOption(ChannelOptions.autoRead, value: true).get()
        #expect(await eventually { received.count > size || !client.isActive })
        #expect(received.count > size, "cut off at \(received.count)")
        server.pipeline.fireUserInboundEventTriggered(IdleStateHandler.IdleStateEvent.read)
        #expect(await eventually { !client.isActive }, "an idle connection stays")
    }
    try await withConnection(handler) { server, client, received in
        try await client.writeAndFlush(ByteBuffer(string: "GET / HTTP/1.1\r\n\r\n")).get()
        #expect(await eventually { client.read(); return received.count > 0 })
        // Until the sockets hold all they can, each check finds something written; after that nothing moves.
        #expect(await eventually {
            server.pipeline.fireUserInboundEventTriggered(IdleStateHandler.IdleStateEvent.read)
            return !server.isActive
        })
    }
}

/// TLS makes one write of all that one flush covers, so an answer flushed whole shows no progress until its end.
@Test func aLongAnswerTakenSlowlyOverTLSOutlivesManyIdleChecks() async throws {
    let size = 24 << 20, closes = Closes()
    try await withConnection(tls: true, closes: closes, { _, _ in .response(HTTPResponse(status: 200, body: Data(count: size))) }, { server, client, received in
        // One read at a time from the start, handshake included: reading freely, a busy machine takes it all at once.
        client.writeAndFlush(ByteBuffer(string: "GET / HTTP/1.1\r\n\r\n"), promise: nil)
        #expect(await eventually { client.read(); return received.count > 0 })
        for check in 1...4 {
            let taken = received.count
            #expect(await eventually { client.read(); return received.count > taken + 2 << 20 }, "stopped before check \(check)")
            server.pipeline.fireUserInboundEventTriggered(IdleStateHandler.IdleStateEvent.read)
        }
        try await server.eventLoop.submit {}.get()
        #expect(!closes.any)
        try await client.setOption(ChannelOptions.autoRead, value: true).get()
        #expect(await eventually { received.count > size || !client.isActive })
        #expect(received.count > size, "cut off at \(received.count)")
    })
}
