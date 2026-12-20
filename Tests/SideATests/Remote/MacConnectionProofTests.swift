import CryptoKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

@Test func tunnelBackoffDoesNotCollapseOnRepeatedEvictions() {
    var previous: TimeInterval = 0
    for attempt in 0..<8 {
        let delay = TunnelClient.backoffDelay(attempt: attempt, minimumWait: 2, jitter: 1.0)
        #expect(delay >= 2 && delay <= TunnelClient.backoffCap)
        #expect(delay >= previous)
        previous = delay
    }
    #expect(TunnelClient.backoffDelay(attempt: 6, minimumWait: 2, jitter: 1.0) == TunnelClient.backoffCap)
    #expect(TunnelClient.backoffDelay(attempt: 0, wait: 300, jitter: 1.0) == 300)
}

@Test func suspendedTunnelIgnoresNetworkChangesUntilResume() async throws {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func hit() { lock.withLock { count += 1 } }
    }
    let counter = Counter()
    let client = TunnelClient(base: try #require(URL(string: "https://relay.invalid")),
                              key: Curve25519.Signing.PrivateKey(),
                              register: {
                                  counter.hit()
                                  throw URLError(.notConnectedToInternet)
                              },
                              target: { $0(nil) })
    client.start()
    #expect(await eventually { counter.value == 1 })
    client.suspend(goodbye: TunnelControl.Goodbye.sleep)
    #expect(await eventually { client.status == .off })
    client.networkChanged()
    client.queue.sync {}
    #expect(counter.value == 1)
    #expect(client.status == .off)
    client.resume()
    #expect(await eventually { counter.value == 2 })
    client.stop()
}

@MainActor @Test func overlappingRefreshProbesNeverClobberNewerReadyTailscale() async throws {
    let keychain = try TestKeychain()
    let controller = RemoteController(store: AccountStore.forTest(), keychain: keychain.store)
    controller.on = true

    final class ProbeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var call = 0
        private var firstContinuation: CheckedContinuation<TailscaleStatus, Never>?
        private var secondFinished = false

        func next() async -> TailscaleStatus {
            let number = lock.withLock { () -> Int in call += 1; return call }
            if number == 1 {
                return await withCheckedContinuation { continuation in
                    lock.withLock { firstContinuation = continuation }
                }
            }
            lock.withLock { secondFinished = true }
            var status = TailscaleStatus(state: .ready)
            status.addresses = ["100.64.0.9"]
            status.dnsName = "alex.ts.net"
            status.tailnet = "alex"
            return status
        }

        func releaseFirstStopped() {
            let continuation = lock.withLock { firstContinuation }
            continuation?.resume(returning: TailscaleStatus(state: .stopped))
        }

        var isSecondDone: Bool { lock.withLock { secondFinished } }
    }

    let gate = ProbeGate()
    controller.probe = { await gate.next() }
    controller.refresh()
    controller.refresh()
    #expect(await eventually { gate.isSecondDone && controller.tailscale?.state == .ready })
    gate.releaseFirstStopped()
    await Task.yield()
    #expect(controller.tailscale?.state == .ready)
    #expect(controller.tailscale?.addresses == ["100.64.0.9"])
}

@MainActor @Test func pairReadinessRequiresConnectedTunnelWhenNoDirectListenerIsReady() throws {
    let keychain = try TestKeychain()
    let controller = RemoteController(store: AccountStore.forTest(), keychain: keychain.store)
    controller.on = true
    #expect(controller.pairReadiness != .ready)
}

@Test func fifthSocketFromSameDeviceEvictsOldestInsteadOfRateLimiting() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let token = DeviceToken.make()
    let server = RemoteServer(identity: identity, epoch: "e1") { _, _ in HTTPResponse.json(200, Data("{}".utf8)) }
    server.opened = { peer in peer.message = { if case .text(let text) = $0 { peer.send(.text("echo " + text)) } } }
    server.setDevices([(id: "d-evict", hash: DeviceToken.hash(token))])
    let port = freePort()
    server.serve(addresses: ["127.0.0.1"], port: port)
    defer { server.stop() }
    #expect(await eventually { server.listenerStates["127.0.0.1"] == .ready })

    let transport = URLSessionTransport(trust: PinnedTrust(.pinned(identity.spkiHash.base64URL)))
    var sockets: [any SocketConnection] = []
    defer { for socket in sockets { socket.close(code: 1000, reason: nil) } }

    for index in 0..<(RemoteServer.socketsPerDevice + 1) {
        var request = URLRequest(url: try #require(URL(string: "wss://127.0.0.1:\(port)/v1/ws/events")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let socket = transport.socket(request)
        sockets.append(socket)
        try await socket.send(.text("hi-\(index)"))
        #expect(try await socket.receive() == .text("echo hi-\(index)"))
    }
}
