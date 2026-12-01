import Foundation
import os
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

private actor Ends {
    var welcomed = false
    var talker: Int?
    var silent: Int?
    func welcome() { welcomed = true }
    func closed(talker code: Int) { talker = code }
    func closed(silent code: Int) { silent = code }
}

/// The events socket's deadline is for a phone that never says hello. One that did waits for its welcome on the main
/// actor, which a loaded Mac can hold past the deadline; that one used to be closed too, as if it had said nothing.
@MainActor @Test func aSocketThatSaidHelloIsKeptWhileItsWelcomeWaitsForTheMainActor() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let server = RemoteServer(identity: identity, epoch: "e1") { _, _ in HTTPResponse(status: 404) }
    let silentEnded = DispatchSemaphore(value: 0)
    let hub = EventHub(queue: server.queue, epoch: "e1", snapshot: { { seq, epoch in StateSnapshot(seq: seq, epoch: epoch) } }, hello: {
        // The main actor is held until a socket opened after this one's hello has met its own deadline, so this one's has
        // passed too: both are timers on the server's queue with the same wait.
        _ = silentEnded.wait(timeout: .now() + 60)
        return Hello(app: "", build: 0, mac: MacInfo(id: "", name: ""), capabilities: [], epoch: "e1", serverTime: 0, remoteOn: true,
                     endpoints: Endpoints(tailnet: ""), keyID: "")
    })
    hub.helloWait = 2
    server.opened = { peer in hub.attach(peer) }
    let token = DeviceToken.make()
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    defer { server.stop() }
    let port = try await listening(server)
    let transport = URLSessionTransport(trust: PinnedTrust(.pinned(identity.spkiHash.base64URL)))
    var request = URLRequest(url: try #require(URL(string: "wss://127.0.0.1:\(port)/v1/ws/events")))
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let ends = Ends()

    hub.greeted = { [request] _, _ in
        Task.detached {
            let silent = transport.socket(request)
            do { for _ in 0..<100 { _ = try await silent.receive() } } catch {
                await ends.closed(silent: (error as? SocketClosed)?.code ?? -1)
            }
            silentEnded.signal()
        }
    }
    let talker = transport.socket(request)
    Task.detached {
        do {
            for _ in 0..<100 {
                guard case .text(let text) = try await talker.receive(),
                      let envelope = try? JSONDecoder().decode(EventEnvelope.self, from: Data(text.utf8)), case .welcome = envelope.event else { continue }
                await ends.welcome()
            }
        } catch {
            await ends.closed(talker: (error as? SocketClosed)?.code ?? -1)
        }
    }
    try await talker.send(.text(String(decoding: try JSONEncoder().encode(ClientMessage.hello(epoch: nil, lastSeq: nil, capabilities: [.events])), as: UTF8.self)))

    #expect(await eventually { await ends.silent != nil })
    #expect(await ends.silent == 4400, "a socket that never says hello is still closed at the deadline")
    #expect(await eventually { await ends.welcomed })
    #expect(await ends.talker == nil)
    talker.close(code: 1000, reason: nil)
}
