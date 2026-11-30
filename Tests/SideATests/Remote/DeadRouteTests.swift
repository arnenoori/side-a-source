import Foundation
import Network
@testable import SideA
import SideAProtocol
@testable import SideARemoteKit
import Testing

/// A way to the test Mac that can go dead as a route does when the phone changes network: what it carries stops getting
/// through, and connections it takes afterwards never reach the Mac.
final class Link: @unchecked Sendable {
    enum Cut { case none, new, all }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "Link")
    private var cut = Cut.none
    private var held: [NWConnection] = []
    private var taken = 0

    init(to port: UInt16) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] inbound in self?.take(inbound, to: port) }
        listener.start(queue: queue)
    }

    deinit { stop() }

    func stop() {
        listener.cancel()
        queue.sync {
            for connection in held { connection.cancel() }
            held = []
        }
    }

    func url() async throws -> URL {
        for _ in 0..<400 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        guard let port = listener.port?.rawValue, port != 0, let url = URL(string: "https://127.0.0.1:\(port)") else { throw URLError(.cannotConnectToHost) }
        return url
    }

    /// Connections taken so far, carried or not.
    var connections: Int { queue.sync { taken } }

    func go(_ cut: Cut) { queue.sync { self.cut = cut } }

    private func take(_ inbound: NWConnection, to port: UInt16) {
        taken += 1
        held.append(inbound)
        inbound.start(queue: queue)
        guard cut == .none, let port = NWEndpoint.Port(rawValue: port) else { return }
        let outbound = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        held.append(outbound)
        outbound.start(queue: queue)
        pump(inbound, outbound)
        pump(outbound, inbound)
    }

    private func pump(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self, cut != .all else { return }
            if let data, !data.isEmpty { to.send(content: data, completion: .idempotent) }
            if complete || error != nil { return to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
            pump(from, to)
        }
    }
}

extension PathsTests {
    /// Whether something listens on `port` of the loopback address.
    func connects(_ port: UInt16) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { connection.cancel() }
        return (try? await withCheckedThrowingContinuation { (done: CheckedContinuation<Bool, Error>) in
            let once = Once(done)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(returning: true)
                case .failed, .waiting, .cancelled: once.resume(returning: false)
                default: break
                }
            }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.resume(returning: false) }
        }) ?? false
    }

    /// A transport that dials the Mac through `link`, so requests still name the Mac's own address.
    func through(_ link: Link, to mac: Mac) async throws -> NWTransport {
        let port = try #require(try await link.url().port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
        return NWTransport(trust: PinnedTrust(.pinned(mac.pin))) { _ in .hostPort(host: .ipv4(.loopback), port: port) }
    }

    /// A Mac reached through a link, with a connection kept on it.
    func linked(_ mac: Mac, timing: Paths.Timing) async throws -> (Link, URL, Paths, RemoteClient) {
        try await mac.listening()
        let link = try Link(to: mac.port)
        let url = try await link.url()
        let (paths, client) = paths([url], pin: mac.pin, timing: timing)
        #expect(await paths.path() == .direct(url))
        // Any answer leaves a connection kept on the link, the Mac's refusal of an address that isn't its own included.
        _ = try await client.transport.send(URLRequest(url: url.appendingPathComponent("v1/hello")))
        return (link, url, paths, client)
    }

    /// Long enough for a loaded Mac's handshake, short against a request's 30 s.
    var quick: Paths.Timing {
        var timing = Paths.Timing()
        timing.directTimeout = 2
        return timing
    }

    @Test func aRouteThatDiedInANetworkChangeIsntKept() async throws {
        let mac = try Mac()
        defer { mac.server.stop() }
        let (link, _, paths, client) = try await linked(mac, timing: quick)
        defer { link.stop() }
        link.go(.all)
        await paths.networkChanged()
        #expect(await paths.current == nil)
        // The next request races for a way in instead of waiting out its timeout on the connection kept on the dead one.
        let start = ContinuousClock.now
        await #expect(throws: URLError.self) { let _: Ok = try await client.get("/v1/hello") }
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test func theMacComingBackOnTheRelayChecksTheDirectPathInUse() async throws {
        let mac = try Mac()
        defer { mac.server.stop() }
        let (link, _, paths, _) = try await linked(mac, timing: quick)
        defer { link.stop() }
        link.go(.all)
        // Only the Mac coming back says its network may have moved; the phone's own relay socket opening doesn't.
        await paths.macJoinedRelay()
        #expect(await paths.current != nil)
        await paths.macJoinedRelay(returned: true)
        #expect(await paths.current == nil)
    }

    @Test func aSocketThatStoppedAnsweringPingsGivesUpItsPath() async throws {
        let mac = try Mac()
        defer { mac.server.stop() }
        let (link, url, paths, client) = try await linked(mac, timing: quick)
        defer { link.stop() }
        let socket = client.transport.socket(URLRequest(url: url.appendingPathComponent("v1/sync")))
        link.go(.all)
        // What the sync engine does when a ping gets no pong.
        socket.close(code: 4008, reason: "no pong")
        #expect(await eventually(5) { await paths.current == nil })
    }

    @Test func openingTheAppStartsTheRelaysBackoffOver() async throws {
        let lines = Lines()
        KitLog.sink = { _, line in lines.add(line) }
        defer { KitLog.sink = nil }
        let relay = RelayRoute(url: try #require(URL(string: "http://127.0.0.1:\(freePort())")), installID: "i1", deviceID: "d1")
        let endpoint = Endpoint(macID: "mac", baseURL: refusing(), serverKeyHash: "pin", name: "Mac", relay: relay)
        var timing = Paths.Timing()
        timing.settle = 0
        let paths = Paths(endpoint: endpoint, timing: timing, monitorNetwork: false, authorization: { "Bearer d1.i1.d1.x" })
        #expect(await paths.path() == nil)
        _ = try await lines.first { $0.hasPrefix("relay didn't answer; skipping it for 5 s") }
        await paths.foreground()
        #expect(await paths.path() == nil)
        let rests = lines.count { $0.hasPrefix("relay didn't answer; skipping it for ") }
        #expect(rests == 2)
        #expect(lines.count { $0.hasPrefix("relay didn't answer; skipping it for 5 s") } == rests)
    }

    @Test func aRelayProxyWhoseListenerEndsListensAgain() async throws {
        let bridge = RelayBridge(route: RelayRoute(url: try #require(URL(string: "http://127.0.0.1:\(freePort())")), installID: "i1"), authorization: { nil })
        let first = try await bridge.port()
        #expect(await connects(first))
        bridge.cancelListener()
        await eventually(2) { bridge.listeningPort != first }
        let second = try await bridge.port()
        #expect(await connects(second))
    }

    /// The Mac got the request and nothing came back, which from the phone is also a link that stalled after the
    /// handshake. With the link now taking no new connection either, the phone can't say the Mac is stuck.
    @Test func aLinkThatStallsAfterTheHandshakeIsntSideANotResponding() async throws {
        let stuck = Stuck()
        let mac = try Mac(stuck: stuck)
        defer { stuck.on = false; mac.server.stop() }
        try await mac.listening()
        let link = try Link(to: mac.port)
        defer { link.stop() }
        let transport = try await through(link, to: mac)
        var request = URLRequest(url: mac.url.appendingPathComponent("v1/hello"))
        request.timeoutInterval = 3
        stuck.on = true
        async let reply = transport.send(request, fresh: true)
        #expect(await eventually(5) { link.connections == 1 })
        link.go(.new)
        do {
            _ = try await reply
            Issue.record("a stuck Mac answered")
        } catch {
            let timedOut = try #require(error as? URLError)
            #expect(timedOut.code == .timedOut)
            #expect(!timedOut.isUnanswered)
        }
    }

    @Test func aMacThatSitsOnTheRequestWhileItsLinkIsFineIsNotResponding() async throws {
        let stuck = Stuck()
        let mac = try Mac(stuck: stuck)
        defer { stuck.on = false; mac.server.stop() }
        try await mac.listening()
        let link = try Link(to: mac.port)
        defer { link.stop() }
        let transport = try await through(link, to: mac)
        var request = URLRequest(url: mac.url.appendingPathComponent("v1/hello"))
        request.timeoutInterval = 3
        stuck.on = true
        await #expect { _ = try await transport.send(request, fresh: true) } throws: { error in
            (error as? URLError)?.isUnanswered == true
        }
    }
}
