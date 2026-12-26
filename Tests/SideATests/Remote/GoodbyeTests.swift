import CryptoKit
import Foundation
import Network
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

/// What a connected phone hears as the Mac leaves, over the real listener, hub and socket.
@MainActor
private final class ServingMac {
    let remote: RemoteController
    private let store = AccountStore.forTest()
    private let keychain: TestKeychain
    private let token = DeviceToken.make()

    init() async throws {
        keychain = try TestKeychain()
        let prefs = RemotePrefs(defaults: temporaryDefaults())
        prefs.enabled = true
        prefs.anywhere = false
        remote = RemoteController(store: store, keychain: keychain.store, prefs: prefs, addresses: ["127.0.0.1"], port: 0)
        remote.start()
        try #require(await eventually { self.remote.listening["127.0.0.1"] == .ready }, "not listening: \(remote.listening)")
        remote.server?.setDevices([(id: "alex", hash: DeviceToken.hash(token))])
    }

    /// A phone's events socket, greeted.
    func phone() async throws -> any SocketConnection {
        let server = try #require(remote.server), pin = try #require(remote.spki)
        var request = URLRequest(url: try #require(URL(string: "wss://127.0.0.1:\(server.queue.sync { server.port })/v1/ws/events")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let socket = URLSessionTransport(trust: PinnedTrust(.pinned(pin.base64URL))).socket(request)
        try await socket.send(.text(String(decoding: try JSONEncoder().encode(ClientMessage.hello(epoch: nil, lastSeq: nil, capabilities: [.events])), as: UTF8.self)))
        for _ in 0..<50 { if case .welcome = try await Self.event(socket) { return socket } }
        throw CocoaError(.coderInvalidValue)
    }

    /// The reason in the socket's `bye`. A socket that closes without one throws.
    static func goodbye(_ socket: any SocketConnection) async throws -> String {
        for _ in 0..<50 { if case .bye(let reason) = try await event(socket) { return reason } }
        throw CocoaError(.coderInvalidValue)
    }

    private static func event(_ socket: any SocketConnection) async throws -> ServerEvent {
        guard case .text(let text) = try await socket.receive() else { throw CocoaError(.coderInvalidValue) }
        return try JSONDecoder().decode(EventEnvelope.self, from: Data(text.utf8)).event
    }
}

@MainActor @Test func turningRemoteOffTellsAConnectedPhone() async throws {
    let mac = try await ServingMac()
    let phone = try await mac.phone()
    mac.remote.setEnabled(false)
    #expect(try await ServingMac.goodbye(phone) == ServerEvent.byeOff)
}

@MainActor @Test func aShutdownCalledOffIsForgotten() async throws {
    let remote = RemoteController(store: AccountStore.forTest(), keychain: try TestKeychain().store, prefs: RemotePrefs(defaults: temporaryDefaults()))
    remote.shutdownWithin = .milliseconds(10)
    remote.macWillPowerOff()
    #expect(remote.leaving == ServerEvent.byeShutdown)
    #expect(await eventually { remote.leaving == ServerEvent.byeQuit })
}

private enum Ending: CaseIterable { case quit, update, abandonedUpdate, shutdown }

@MainActor @Test(arguments: Ending.allCases)
private func quittingSaysQuitUnlessAnUpdateOrAShutdownEndsTheApp(_ ending: Ending) async throws {
    let mac = try await ServingMac()
    defer { mac.remote.tearDown() }
    if ending == .update || ending == .abandonedUpdate {
        let phone = try await mac.phone()
        mac.remote.handOff()
        #expect(try await ServingMac.goodbye(phone) == ServerEvent.byeUpdate)
    }
    if ending == .abandonedUpdate { mac.remote.cancelHandOff() }
    if ending == .shutdown { mac.remote.macWillPowerOff() }
    // Back before the app has gone, as a phone's quick retry can be.
    let phone = try await mac.phone()
    mac.remote.appWillQuit()
    let expected = switch ending {
    case .quit, .abandonedUpdate: ServerEvent.byeQuit
    case .update: ServerEvent.byeUpdate
    case .shutdown: ServerEvent.byeShutdown
    }
    #expect(try await ServingMac.goodbye(phone) == expected)
}

/// The server's goodbye still has to cross loopback when the tunnel is told to leave: a phone away from home hears it only
/// if its stream outlives it.
@Test(arguments: [true, false])
func whatTheServerSaidLastGoesOutBeforeTheTunnel(quitting: Bool) async throws {
    let relay = try StandIn(webSocket: true), server = try StandIn(webSocket: false)
    defer { relay.stop(); server.stop() }
    let relayPort = try await relay.port(), port = try await server.port()
    var client: TunnelClient? = TunnelClient(base: try #require(URL(string: "http://127.0.0.1:\(relayPort)")), key: Curve25519.Signing.PrivateKey(),
                                            register: {}, target: { $0(port) })
    client?.lastWords = 60
    client?.start()
    defer { client?.stop() }
    try #require(await eventually { client?.status == .connected })
    relay.send(TunnelFrame(.open, 1 << 16).encoded)
    try #require(await eventually { server.connected && client?.streams == 1 })
    let goodbye = TunnelControl.goodbye(quitting ? TunnelControl.Goodbye.quit : TunnelControl.Goodbye.off).text
    if quitting, let client {
        DispatchQueue.global().async { client.goodbye(TunnelControl.Goodbye.quit, flush: true) }
    } else {
        // As turning Remote off does: nobody holds the client from here on.
        client?.stop(goodbye: TunnelControl.Goodbye.off)
        client = nil
    }
    server.send(Data("bye".utf8), thenClose: true)
    try #require(await eventually { relay.heard.contains("bye") }, "\(relay.heard)")
    // Last of all, so the relay's word for why holds; and its phone has the bytes by then.
    #expect(await eventually { relay.heard.last == goodbye }, "\(relay.heard)")
}

/// One local listener and the last connection to it: the relay, which hears WebSocket messages, or the server behind the tunnel.
private final class StandIn: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.standin")
    private let webSocket: Bool
    private var connection: NWConnection?
    private var messages: [String] = []

    init(webSocket: Bool) throws {
        self.webSocket = webSocket
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        if webSocket { parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0) }
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
    }

    var connected: Bool { queue.sync { connection != nil } }
    /// Each text, and what a data frame carried.
    var heard: [String] { queue.sync { messages } }

    func port() async throws -> UInt16 {
        try #require(await eventually { self.queue.sync { self.listener.state == .ready } })
        return try #require(listener.port?.rawValue)
    }

    func send(_ data: Data, text: Bool = false, thenClose: Bool = false) {
        queue.async { [self] in
            let context = NWConnection.ContentContext(identifier: "message", metadata: webSocket ? [NWProtocolWebSocket.Metadata(opcode: text ? .text : .binary)] : [])
            connection?.send(content: data, contentContext: webSocket ? context : .defaultMessage, isComplete: webSocket, completion: .contentProcessed { [connection] _ in
                if thenClose { connection?.cancel() }
            })
        }
    }

    func stop() {
        queue.sync {
            connection?.cancel()
            listener.cancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: queue)
        if webSocket { receive(connection) }
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil, let data else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .text {
                let text = String(decoding: data, as: UTF8.self)
                if text == "ping" { send(Data("pong".utf8), text: true) } else { messages.append(text) }
            } else if let frame = TunnelFrame(data), frame.kind == .data {
                messages.append(String(decoding: frame.payload, as: UTF8.self))
            }
            receive(connection)
        }
    }
}
