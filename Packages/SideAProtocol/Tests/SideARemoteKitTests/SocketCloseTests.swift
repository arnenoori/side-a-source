import Foundation
import Network
@testable import SideARemoteKit
import Testing

/// Takes each connection and never says a word: a TLS handshake to it waits out its timeout.
private final class Mute: @unchecked Sendable {
    let listener: NWListener
    private let queue = DispatchQueue(label: "socket.close.mute")
    private var taken: [NWConnection] = []

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            taken.append(connection)
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
    }

    var dialled: Bool { queue.sync { !taken.isEmpty } }

    func port() async throws -> UInt16 {
        try await until("listening") { self.listener.port != nil && self.listener.state == .ready }
        return try #require(listener.port?.rawValue)
    }

    func stop() {
        listener.cancel()
        queue.sync { for connection in taken { connection.cancel() } }
    }
}

private final class Ended: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var error: Error?

    func set(_ error: Error?) { lock.withLock { done = true; self.error = error } }
    var finished: Bool { lock.withLock { done } }
    var thrown: Error? { lock.withLock { error } }
}

/// A path change, or the engine stopping, closes the events socket while it is still opening, on a network that no
/// longer answers. What waits on the socket hears the close then, rather than when the handshake times out.
@Test func closingASocketStillOpeningEndsItAtOnce() async throws {
    let mac = try Mute()
    defer { mac.stop() }
    let port = try await mac.port()
    var request = URLRequest(url: try #require(URL(string: "wss://127.0.0.1:\(port)/v1/ws/events")))
    request.timeoutInterval = 30
    let socket = NWSocket(request: request, transport: NWTransport(trust: PinnedTrust(.pinned("pin"))))
    let ended = Ended()
    Task {
        do {
            _ = try await socket.receive()
            ended.set(nil)
        } catch {
            ended.set(error)
        }
    }
    try await until("the handshake under way") { mac.dialled }
    socket.close(code: 4008, reason: "path changed")
    try await until("the socket ended") { ended.finished }
    #expect((ended.thrown as? SocketClosed)?.code == 4008)
}
