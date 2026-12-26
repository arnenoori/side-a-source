import Foundation
import SideAProtocol
import SideAProtocolFixtures
@testable import SideARemoteKit
import Testing

@Test func forgettingOneMacReleasesOnlyItsPaths() async throws {
    let ids = ["you-path", "alex-path"]
    let endpoints = try ids.map { try proofEndpoint($0) }
    defer { for id in ids { Paths.forget(macID: id) } }
    for (index, endpoint) in endpoints.enumerated() {
        let other = endpoints[1 - index]
        let held = Paths.shared(for: endpoint, credentials: ProofKeys())
        let bystander = Paths.shared(for: other, credentials: ProofKeys())
        #expect(held !== bystander)
        #expect(Paths.shared(for: endpoint, credentials: ProofKeys()) === held)
        Paths.forget(macID: endpoint.macID)
        try await awaitProof { await held.path() == nil }
        #expect(Paths.shared(for: endpoint, credentials: ProofKeys()) !== held)
        #expect(Paths.shared(for: other, credentials: ProofKeys()) === bystander)
    }
}

@Test func anErrorSaysTheNameThePersonGaveTheMac() async throws {
    let paths = Paths(endpoint: try proofEndpoint("alex-mac"), monitorNetwork: false)
    #expect(await paths.unreachable.localizedDescription.hasPrefix("Can't reach alex-mac right now."))
    await paths.setShownName("Work")
    #expect(await paths.unreachable.localizedDescription.hasPrefix("Can't reach Work right now."))
    #expect(await paths.endpoint.name == "alex-mac")
}

private func terminalInput(_ socket: ProofSocket) -> [UInt32] {
    socket.output.compactMap {
        if case .data(let bytes) = $0, case .input(let seq, _)? = TermFrame(bytes) { return seq }
        return nil
    }
}

@Test(arguments: [false, true], [nil, 0, 1, 2] as [UInt32?])
func terminalReplayRequiresAnEpochAndAnAppliedWatermark(sameEpoch: Bool, applied: UInt32?) async throws {
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let file = dir.appendingPathComponent("term.sqlite")
    let transport = ProofTransport()
    let client = RemoteClient(endpoint: try proofEndpoint(), credentials: ProofKeys(), transport: transport)
    let first = try Outbox(file: file)
    let term = TerminalSession(client: client, name: "sa-app", viewer: "you", outbox: first)
    var sockets = transport.sockets.stream.makeAsyncIterator()
    var events = term.events.makeAsyncIterator()
    try await term.open(cols: 80, rows: 24)
    let original = try #require(await sockets.next())
    #expect(!(await term.input(Data("early".utf8))))
    try original.push(TermControl.ready(epoch: "e1", applied: nil, cols: 80, rows: 24, owner: "you"))
    #expect(await events.next() == .size(cols: 80, rows: 24, owner: "you"))
    for input in ["one\r", "two\r", "three\r"] { #expect(await term.input(Data(input.utf8))) }
    #expect(terminalInput(original) == [1, 2, 3])
    try original.push(TermControl.ack(seq: 1, error: nil))
    try original.push(TermControl.size(cols: 100, rows: 30, owner: "you"))
    #expect(await events.next() == .size(cols: 100, rows: 30, owner: "you"))
    #expect(await first.terminalInput(viewer: "you").map(\.seq) == [2, 3])
    await term.close()

    let reopened = try Outbox(file: file)
    let again = TerminalSession(client: client, name: "sa-app", viewer: "you", outbox: reopened)
    var next = again.events.makeAsyncIterator()
    try await again.open(cols: 80, rows: 24)
    let socket = try #require(await sockets.next())
    #expect(!(await again.input(Data("early".utf8))))
    try socket.push(TermControl.ready(epoch: sameEpoch ? "e1" : "e2", applied: applied, cols: 80, rows: 24, owner: "you"))
    let safe = sameEpoch && applied != nil
    if !safe { #expect(await next.next() == .notice(TerminalSession.restartNotice)) }
    #expect(await next.next() == .size(cols: 80, rows: 24, owner: "you"))
    let replay: [UInt32] = safe ? [2, 3].filter { $0 > (applied ?? 0) } : []
    #expect(terminalInput(socket) == replay)
    #expect(await reopened.terminalInput(viewer: "you").map(\.seq) == replay)
    #expect(await again.input(Data("fresh".utf8)))
    #expect(terminalInput(socket) == replay + [safe ? 4 : 1])
    await again.close()
}


@Test(arguments: [false, true], [false, true])
func pairingInvitationRequiresBothIdentityAndPin(hasID: Bool, hasPin: Bool) throws {
    let fragment = "v=2&a=127.0.0.1&c=K7QF-29XM" + (hasID ? "&m=you" : "") + (hasPin ? "&fp=pin" : "")
    let url = try #require(URL(string: "https://getsidea.com/pair#" + fragment))
    #expect((PairingClient.Invitation(url: url) != nil) == (hasID && hasPin))
}

@Test func pairingResponseIsBoundToThePinnedInvitationIdentity() async throws {
    let pending = try Fixtures.data("PairPending.basic")
    let body = try Fixtures.data("PairResponse.relay")
    let device = try JSONDecoder().decode(PairRequest.self, from: Fixtures.data("PairRequest.qr")).device
    let id = try JSONDecoder().decode(PairResponse.self, from: body).mac.id
    let transport = ProofTransport { request in
        switch request.url?.path {
        case "/v1/hello": return (200, try Fixtures.data("Hello.paired"))
        case "/v1/pair": return (200, pending)
        default: return (200, body)
        }
    }
    let info = ClientInfo(version: "1", build: 41, system: "iOS", capabilities: [.events])
    for name in [id, "alex", nil] {
        let invite = PairingClient.Invitation(address: "127.0.0.1", fp: "pin", macID: name, code: "K7QF-29XM")
        let client = PairingClient(invitation: invite, device: device, transport: transport)
        let attempt = try await client.start(info: info)
        if name == id {
            #expect(try await client.wait(attempt).endpoint.macID == id)
        } else {
            await #expect(throws: PairingClient.WrongMac.self) { try await client.wait(attempt) }
        }
    }
    let invite = PairingClient.Invitation(address: "127.0.0.1", lans: ["127.0.0.2"], fp: "pin", macID: id, code: "K7QF-29XM")
    let rekeyed = ProofTransport { request in
        #expect(request.url?.host == "127.0.0.1" && request.url?.path == "/v1/hello")
        throw ServerKeyChanged(seen: "alex")
    }
    await #expect(throws: ServerKeyChanged.self) { try await PairingClient(invitation: invite, device: device, transport: rekeyed).probe() }
}

@Test func responseCacheKeepsEveryMacTokenAndQuerySeparate() throws {
    let cache = ResponseCache()
    for mac in ["you", "alex"] {
        for token in ["you", "alex"] {
            for query in ["you", "alex"] {
                let url = try #require(URL(string: "https://127.0.0.1/v1/options?q=\(query)"))
                var request = URLRequest(url: url)
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                let key = try #require(ResponseCache.key(macID: mac, request))
                #expect(cache.entry(key) == nil)
                #expect(!key.contains("Bearer"))
                cache.store(key, etag: "tag", body: Data(query.utf8))
            }
        }
    }
    #expect(cache.count == 8)
    cache.forget(macID: "you")
    #expect(cache.count == 4)
    cache.forget(macID: "alex")
    #expect(cache.count == 0)
}

@Test func terminalReadErrorClearsSocketAndReadinessBeforeEmittingClosed() async throws {
    final class FailingSocket: SocketConnection, @unchecked Sendable {
        private let stream = AsyncStream<Result<SocketMessage, Error>>.makeStream()
        func send(_ message: SocketMessage) async throws {}
        func sendPing() async throws {}
        func close(code: Int, reason: String?) { stream.continuation.finish() }
        func receive() async throws -> SocketMessage {
            for await item in stream.stream { return try item.get() }
            throw URLError(.networkConnectionLost)
        }
        func push(_ value: some Encodable) throws {
            stream.continuation.yield(.success(.text(String(decoding: try JSONEncoder().encode(value), as: UTF8.self))))
        }
        func fail() { stream.continuation.yield(.failure(URLError(.networkConnectionLost))) }
    }
    let failing = FailingSocket()
    final class SingleSocketTransport: Transport, @unchecked Sendable {
        let socketInstance: FailingSocket
        init(_ socket: FailingSocket) { self.socketInstance = socket }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.unsupportedURL) }
        func socket(_ request: URLRequest) -> any SocketConnection { socketInstance }
    }
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let client = RemoteClient(endpoint: try proofEndpoint(), credentials: ProofKeys(), transport: SingleSocketTransport(failing))
    let term = TerminalSession(client: client, name: "sa-app", viewer: "you", outbox: try Outbox(file: dir.appendingPathComponent("t.sqlite")))
    var events = term.events.makeAsyncIterator()
    try await term.open(cols: 80, rows: 24)
    try failing.push(TermControl.ready(epoch: "e1", applied: nil, cols: 80, rows: 24, owner: "you"))
    #expect(await events.next() == .size(cols: 80, rows: 24, owner: "you"))
    #expect(await term.input(Data("a".utf8)))
    failing.fail()
    #expect(await events.next() == .closed(code: 1006))
    #expect(!(await term.input(Data("b".utf8))))
    await term.close()
}

@Test func nwTransportRefusesNilDialOverrideInsteadOfLeakingInvalidDNS() async throws {
    let transport = NWTransport(trust: PinnedTrust(.pinned("pin")), poolSize: 1) { _ in nil }
    let request = URLRequest(url: Paths.relayBase.appendingPathComponent("v1/hello"))
    do {
        _ = try await transport.send(request)
        Issue.record("Expected cannotConnectToHost when dial override returns nil")
    } catch let error as URLError {
        #expect(error.code == .cannotConnectToHost)
    }
}

@Test func terminalCloseDuringAsyncConfirmDiscardsStaleSocket() async throws {
    actor Gate {
        var entered = false
        var continuation: CheckedContinuation<String?, Never>?
        func wait() async -> String? {
            entered = true
            return await withCheckedContinuation { continuation = $0 }
        }
        func release() { continuation?.resume(returning: "sig"); continuation = nil }
    }
    let gate = Gate()
    let transport = ProofTransport()
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let client = RemoteClient(endpoint: try proofEndpoint(), credentials: ProofKeys(), transport: transport)
    let term = TerminalSession(client: client, name: "sa-app", viewer: "you",
                               outbox: try Outbox(file: dir.appendingPathComponent("t.sqlite")),
                               confirm: { _ in await gate.wait() })
    var sockets = transport.sockets.stream.makeAsyncIterator()
    let openTask = Task { try await term.open(cols: 80, rows: 24) }
    try await awaitProof { await gate.entered }
    await term.close()
    await gate.release()
    try await openTask.value
    let orphaned = try #require(await sockets.next())
    #expect(orphaned.closedCode == 1000)
    #expect(orphaned.output.isEmpty)
}

@Test func terminalEndsAPasteARestartCutShort() async throws {
    let transport = ProofTransport()
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let client = RemoteClient(endpoint: try proofEndpoint(), credentials: ProofKeys(), transport: transport)
    let term = TerminalSession(client: client, name: "sa-app", viewer: "you", outbox: try Outbox(file: dir.appendingPathComponent("paste.sqlite")))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    var events = term.events.makeAsyncIterator()
    try await term.open(cols: 80, rows: 24)
    try (try #require(await sockets.next())).push(TermControl.ready(epoch: "e1", applied: nil, cols: 80, rows: 24, owner: "you"))
    _ = await events.next()
    #expect(await term.input(Data("\u{1B}[200~one\rtwo\u{1B}[201~".utf8)))
    try await term.open(cols: 80, rows: 24)
    let restarted = try #require(await sockets.next())
    try restarted.push(TermControl.ready(epoch: "e2", applied: nil, cols: 80, rows: 24, owner: "you"))
    #expect(await events.next() == .notice(TerminalSession.restartNotice))
    _ = await events.next()
    #expect(restarted.output.last == .data(TermFrame.input(seq: 1, bytes: Data("\u{1B}[201~".utf8)).data))
    await term.close()
}

@Test func terminalEndsAPasteItIsClosedIn() async throws {
    let transport = ProofTransport()
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let client = RemoteClient(endpoint: try proofEndpoint(), credentials: ProofKeys(), transport: transport)
    let term = TerminalSession(client: client, name: "sa-app", viewer: "you", outbox: try Outbox(file: dir.appendingPathComponent("cut.sqlite")))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    var events = term.events.makeAsyncIterator()
    try await term.open(cols: 80, rows: 24)
    let socket = try #require(await sockets.next())
    try socket.push(TermControl.ready(epoch: "e1", applied: nil, cols: 80, rows: 24, owner: "you"))
    _ = await events.next()
    #expect(await term.input(Data("\u{1B}[200~one".utf8)))
    await term.close()
    #expect(await events.next() == .pasteEnded)
    #expect(socket.output.last == .data(TermFrame.input(seq: 2, bytes: Data("\u{1B}[201~".utf8)).data))
}

@Test func terminalCapsConsecutive4008Reconnects() async throws {
    let transport = ProofTransport()
    let dir = try proofDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { Issue.record(error) } }
    let client = RemoteClient(endpoint: try proofEndpoint(), credentials: ProofKeys(), transport: transport)
    let term = TerminalSession(client: client, name: "sa-app", viewer: "you",
                               outbox: try Outbox(file: dir.appendingPathComponent("t4008.sqlite")))
    var sockets = transport.sockets.stream.makeAsyncIterator()
    var events = term.events.makeAsyncIterator()
    try await term.open(cols: 80, rows: 24)
    for _ in 0...TerminalSession.maxImmediateReconnects {
        let socket = try #require(await sockets.next())
        socket.close(code: 4008, reason: "path changed")
    }
    #expect(await events.next() == .closed(code: 4008))
    await term.close()
}

@Test func pathsIgnoresStaleGenerationFailure() async throws {
    let endpoint = try proofEndpoint("gen-test")
    let paths = Paths(endpoint: endpoint, monitorNetwork: false)
    let path = Paths.Path.direct(endpoint.addresses[0])
    await paths.switchTo(path)
    let staleGen = await paths.generation
    // Advance generation by switching away and back to the same path.
    await paths.switchTo(.relay)
    await paths.switchTo(path)
    #expect(await paths.generation > staleGen)
    let kept = await paths.failed(path, generation: staleGen)
    #expect(kept == path)
    #expect(await paths.current == path)
}
