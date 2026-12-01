import Foundation
import Network
@testable import SideARemoteKit
import Testing

/// A plain TCP listener on port 0 that does `serve` with each connection it takes.
private final class Listener: @unchecked Sendable {
    let listener: NWListener
    let queue = DispatchQueue(label: "http.cancel.listener")
    private var taken: [NWConnection] = []

    init(serve: @escaping @Sendable (NWConnection) -> Void) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.taken.append(connection)
            connection.start(queue: .global())
            serve(connection)
        }
        listener.start(queue: queue)
    }

    func port() async throws -> NWEndpoint.Port {
        try await until("listening") { self.listener.port != nil && self.listener.state == .ready }
        return try #require(listener.port)
    }

    func stop() {
        listener.cancel()
        queue.sync { for connection in taken { connection.cancel() } }
    }

    /// Reads the request, then closes without a reply.
    static func hangUp(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

private let queue = DispatchQueue(label: "http.cancel")

private func plain(_ port: NWEndpoint.Port) -> HTTPStream {
    HTTPStream(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp), queue: queue)
}

private func cancelled(_ connection: NWConnection) async throws {
    try await until("cancelled") { connection.state == .cancelled }
}

@Test func aReplyThatNeverComesCancelsTheConnection() async throws {
    let server = try Listener(serve: Listener.hangUp)
    defer { server.stop() }
    let stream = plain(try await server.port())
    try await stream.ready(timeout: 5, mismatch: { nil })
    await #expect(throws: HTTPStream.Failure.closedBeforeResponse) { try await stream.exchange(Data("GET / HTTP/1.1\r\n\r\n".utf8), timeout: 5) }
    try await cancelled(stream.connection)
}

@Test func anIdleConnectionPastItsTimeIsCancelledWhenDropped() async throws {
    let server = try Listener { _ in }
    defer { server.stop() }
    let port = try await server.port()
    let transport = NWTransport(trust: PinnedTrust(.pinned("pin")))
    let stale = plain(port)
    try await stale.ready(timeout: 5, mismatch: { nil })
    transport.put(stale, "k")
    #expect(transport.take("k", now: Date().addingTimeInterval(NWTransport.idleFor + 1)) == nil)
    try await cancelled(stale.connection)
}

@Test func aStreamLetGoOfCancelsItsConnection() async throws {
    let server = try Listener { _ in }
    defer { server.stop() }
    var stream: HTTPStream? = plain(try await server.port())
    try await stream?.ready(timeout: 5, mismatch: { nil })
    let connection = try #require(stream?.connection)
    stream = nil
    try await cancelled(connection)
}
