import CryptoKit
import Foundation
import Network
import os
@testable import SideA
import SideACore
import SideAProtocol
import Testing

private func makeServer(_ keychain: TestKeychain, token: String) throws -> (RemoteServer, UInt16, Data) {
    let identity = try #require(try keychain.store.identity())
    let server = RemoteServer(identity: identity, epoch: "e1") { request, caller in
        HTTPResponse.json(200, Data(#"{"path":"\#(request.path.joined(separator: "/"))","device":"\#(caller.device ?? "-")"}"#.utf8))
    }
    server.opened = { peer in
        peer.message = { message in if case .text(let text) = message { peer.send(.text("echo " + text)) } }
    }
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    let port = freePort()
    server.serve(addresses: ["127.0.0.1"], port: port)
    return (server, port, identity.spkiHash)
}

private func ready(_ server: RemoteServer) async {
    for _ in 0..<750 where server.listenerStates.values.first != .ready { try? await Task.sleep(for: .milliseconds(20)) }
}

@Test func servesOverPinnedTLSWithTokensHostChecksAndKeepAlive() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let (server, port, pin) = try makeServer(keychain, token: token)
    defer { server.stop() }
    await ready(server)
    let host = "Host: 127.0.0.1:\(port)\r\n"

    let client = PinnedClient(port: port, pin: pin)
    client.send("GET /v1/hello HTTP/1.1\r\n\(host)\r\nGET /v1/sessions HTTP/1.1\r\n\(host)Authorization: Bearer \(token)\r\nConnection: close\r\n\r\n")
    let both = await client.text(until: "\"device\":\"d1\"")
    #expect(both.components(separatedBy: "HTTP/1.1 200 OK").count == 3)
    #expect(both.contains(#""path":"v1/hello","device":"-""#) && both.contains("X-SideA-Epoch: e1"))

    for (request, status) in [("GET /v1/sessions HTTP/1.1\r\n\(host)\r\n", "401 Unauthorized"),
                              ("GET /v1/sessions HTTP/1.1\r\n\(host)Authorization: Bearer sa1_wrong\r\n\r\n", "401 Unauthorized"),
                              ("GET /v1/hello HTTP/1.1\r\nHost: evil.example:\(port)\r\n\r\n", "421 Misdirected Request"),
                              ("GET /v1/hello HTTP/1.1\r\n\(host)Origin: http://x\r\n\r\n", "403 Forbidden"),
                              ("POST /v1/requests/r/answer HTTP/1.1\r\n\(host)Authorization: Bearer \(token)\r\nContent-Length: 0\r\n\r\n", "400 Bad Request")] {
        let one = PinnedClient(port: port, pin: pin)
        one.send(request)
        let text = await one.text(until: "\r\n\r\n")
        #expect(text.hasPrefix("HTTP/1.1 \(status)"), "\(request) → \(text)")
        if status.hasPrefix("401") { #expect(text.contains("WWW-Authenticate: Bearer")) }
        one.close()
    }

    let wrongPin = PinnedClient(port: port, pin: Data(count: 32))
    wrongPin.send("GET /v1/hello HTTP/1.1\r\n\(host)\r\n")
    #expect(await wrongPin.wait { !$0.isEmpty }.isEmpty)
}

@Test func webSocketsNeedATokenAndCloseWhenRevoked() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let (server, port, pin) = try makeServer(keychain, token: token)
    defer { server.stop() }
    await ready(server)
    let upgrade = "GET /v1/ws/events HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"

    let stranger = PinnedClient(port: port, pin: pin)
    stranger.send(upgrade + "\r\n")
    #expect(await stranger.text(until: "\r\n\r\n").hasPrefix("HTTP/1.1 401"))

    let phone = PinnedClient(port: port, pin: pin)
    phone.send(Data((upgrade + "Authorization: Bearer \(token)\r\n\r\n").utf8) + maskedFrame(1, Data("hi".utf8)))
    let echoed = await phone.wait { $0.firstRange(of: Data("echo hi".utf8)) != nil }
    #expect(String(decoding: echoed, as: UTF8.self).hasPrefix("HTTP/1.1 101 Switching Protocols"))
    #expect(echoed.suffix(9) == Data([0x81, 7]) + Data("echo hi".utf8))
    #expect(String(decoding: echoed, as: UTF8.self).contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
    server.revoke("d1")
    let closed = await phone.wait { $0.firstRange(of: Data([0x88, 0x09, 0x11, 0x31])) != nil }
    #expect(closed.firstRange(of: Data([0x88, 0x09, 0x11, 0x31])) != nil, "\(Array(closed.suffix(30)))")
}

@Test func aPhoneTooOldToSignIsToldToUpdate() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let (server, port, pin) = try makeServer(keychain, token: token)
    defer { server.stop() }
    await ready(server)
    let head = "Host: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
    let old = "X-SideA-Client: SideARemote/1.0 (\(RemotePolicy.minClientBuild - 1); iOS 26.0)\r\n"
    let new = "X-SideA-Client: SideARemote/1.0 (\(RemotePolicy.minClientBuild); iOS 26.0)\r\n"
    let ws = "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
    for (request, status) in [("GET /v1/sessions HTTP/1.1\r\n\(head)\(old)\r\n", "426"),
                              ("POST /v1/sessions/s/reply HTTP/1.1\r\n\(head)\(old)Content-Length: 0\r\n\r\n", "426"),
                              ("GET /v1/ws/events HTTP/1.1\r\n\(head)\(old)\(ws)\r\n", "426"),
                              ("GET /v1/hello HTTP/1.1\r\n\(head)\(old)\r\n", "200"),
                              ("GET /v1/sessions HTTP/1.1\r\n\(head)\(new)\r\n", "200")] {
        let client = PinnedClient(port: port, pin: pin)
        client.send(request)
        let text = await client.text(until: "\r\n\r\n")
        #expect(text.hasPrefix("HTTP/1.1 \(status)"), "\(request) → \(text)")
        if status == "426" { #expect(await client.text(until: "upgrade_client").contains("upgrade_client")) }
        client.close()
    }
}

@Test func theIdentityIsMadeOnceAndFoundAgain() throws {
    let keychain = try TestKeychain()
    let first = try #require(try keychain.store.identity())
    let again = try #require(try keychain.store.identity(create: false))
    #expect(first.spkiHash == again.spkiHash && first.spkiHash.count == 32)
    // A named keychain's key works for any build: no partition tied to this one's cdhash, so a rebuild never asks.
    #expect(keychain.store.keyAccess() == "any app")
    keychain.store.deleteIdentity()
    #expect(try keychain.store.identity(create: false) == nil)
    #expect(try keychain.store.readDevices() == nil)
    try keychain.store.writeDevices(Data("[]".utf8))
    try keychain.store.writeDevices(Data("[1]".utf8))
    #expect(try keychain.store.readDevices() == Data("[1]".utf8))
}

@Test func aTakenPortOrAMissingAddressFailsByName() async throws {
    let keychain = try TestKeychain()
    let (first, port, _) = try makeServer(keychain, token: DeviceToken.make())
    defer { first.stop() }
    await ready(first)
    let identity = try #require(try keychain.store.identity())
    let second = RemoteServer(identity: identity, epoch: "e2") { _, _ in HTTPResponse(status: 204) }
    defer { second.stop() }
    second.serve(addresses: ["127.0.0.1", "192.0.2.1"], port: port)
    let states = second.listenerStates
    #expect(states["127.0.0.1"] == .portInUse)
    #expect(states["192.0.2.1"] == .failed("The address isn't on this Mac any more"))
}

@Test func aBusyPortMovesUpWithinItsRange() {
    #expect(RemoteController.nextPort(after: 47900, base: 47900) == 47901)
    #expect(RemoteController.nextPort(after: 47909, base: 47900) == nil)
    #expect(RemoteController.nextPort(after: 65_535, base: 47900) == nil)
}

@Test func pairingWaitsHaveTheirOwnBudgetAndADroppedOneIsReported() async throws {
    let keychain = try TestKeychain()
    let (server, port, pin) = try makeServer(keychain, token: DeviceToken.make())
    defer { server.stop() }
    // The budgets refill with time (a stranger's by one hello in six seconds), and fourteen handshakes on a loaded Mac
    // can take that long: time stands still here, so the sixth hello is refused however slowly the five went.
    let now = Date().timeIntervalSince1970
    server.clock = { now }
    let closed = OSAllocatedUnfairLock(initialState: [UInt64]())
    server.connectionClosed = { id in closed.withLock { $0.append(id) } }
    await ready(server)
    let host = "Host: 127.0.0.1:\(port)\r\n"
    func status(_ request: String) async -> String {
        let client = PinnedClient(port: port, pin: pin)
        defer { client.close() }
        client.send(request)
        return String(await client.text(until: "\r\n", within: 10).prefix(12))
    }
    for _ in 0..<4 {
        #expect(await status("POST /v1/pair/a1/wait HTTP/1.1\r\n\(host)Content-Length: 0\r\n\r\n") == "HTTP/1.1 200")
        #expect(await status("DELETE /v1/pair/a1 HTTP/1.1\r\n\(host)\r\n") == "HTTP/1.1 200")
    }
    for _ in 0..<5 { #expect(await status("GET /v1/hello HTTP/1.1\r\n\(host)\r\n") == "HTTP/1.1 200") }
    #expect(await status("GET /v1/hello HTTP/1.1\r\n\(host)\r\n") == "HTTP/1.1 429")
    #expect(await eventually { closed.withLock { $0.count } >= 14 })
}

@Test func requestsPipelinedBehindASlowOneWaitInABoundedQueueAndAllGetAnswers() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let token = DeviceToken.make()
    let server = RemoteServer(identity: identity, epoch: "e1") { request, _ in
        // swiftlint:disable:next sleep_literal_in_tests -- the slow request is the point: the ones pipelined behind it have to queue
        if request.path.last == "slow" { try? await Task.sleep(for: .milliseconds(500)) }
        return HTTPResponse.json(200, Data(#"{"path":"\#(request.path.joined(separator: "/"))"}"#.utf8))
    }
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    let port = freePort()
    server.serve(addresses: ["127.0.0.1"], port: port)
    defer { server.stop() }
    await ready(server)
    let head = "Host: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n"
    let body = String(repeating: "x", count: 300 << 10)
    var stream = "GET /v1/slow HTTP/1.1\r\n\(head)\r\n"
    for index in 0..<12 { stream += "POST /v1/n\(index) HTTP/1.1\r\n\(head)Idempotency-Key: k\(index)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)" }
    let client = PinnedClient(port: port, pin: identity.spkiHash)
    defer { client.close() }
    client.send(stream)
    let text = await client.text(until: #""path":"v1/n11""#, within: 10)
    let order = text.components(separatedBy: #""path":""#).dropFirst().map { $0.prefix { $0 != "\"" } }
    #expect(order == ["v1/slow"] + (0..<12).map { "v1/n\($0)" })
}

@Test func theTunnelKeepsTheLoopbackListenerWithNoAddressAndPassesItsHost() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let (server, _, pin) = try makeServer(keychain, token: token)
    defer { server.stop() }
    await ready(server)
    server.setTunnel(true)
    server.serve(addresses: [], port: server.port, names: [RemoteController.relayHost])
    let port = try #require(await withCheckedContinuation { done in server.tunnelPort { done.resume(returning: $0) } })
    #expect(server.listenerStates.isEmpty)

    let client = PinnedClient(port: port, pin: pin)
    client.send("GET /v1/sessions HTTP/1.1\r\nHost: \(RemoteController.relayHost)\r\nAuthorization: Bearer \(token)\r\nConnection: close\r\n\r\n")
    #expect(await client.text(until: "\"device\":\"d1\"").hasPrefix("HTTP/1.1 200 OK"))
    let other = PinnedClient(port: port, pin: pin)
    other.send("GET /v1/hello HTTP/1.1\r\nHost: evil.example\r\n\r\n")
    #expect(await other.text(until: "\r\n\r\n").hasPrefix("HTTP/1.1 421"))

    server.setTunnel(false)
    #expect(await withCheckedContinuation { done in server.tunnelPort { done.resume(returning: $0) } } == nil)
}

@Test func confirmRefusalsSayWhatTheMacNeeds() throws {
    let confirm = P256.Signing.PrivateKey(), unlock = P256.Signing.PrivateKey()
    let keys = ConfirmGate.Keys(confirm: confirm.publicKey.x963Representation.base64URL, unlock: unlock.publicKey.x963Representation.base64URL)
    let replay = ConfirmGate.ReplayCache()
    var seconds = 0
    func header(_ signer: ConfirmSignature.Signer) throws -> String {
        seconds += 1
        let now = Int(Date().timeIntervalSince1970) + seconds
        let text = try ConfirmMessage.text(macID: "mac", deviceID: "d1", purpose: .allow, subject: "r1:allow", at: now)
        let key = signer == .confirm ? confirm : unlock
        return ConfirmSignature(at: now, signer: signer, signature: try key.signature(for: Data(text.utf8)).derRepresentation).headerValue
    }
    func check(_ header: String?, needs: ConfirmProof, keys: ConfirmGate.Keys = keys) -> (Int, [String: Any])? {
        guard let response = RemoteServer.confirm(header, macID: "mac", device: "d1", purpose: .allow, subject: "r1:allow", needs: needs,
                                                  keys: keys, replay: replay) else { return nil }
        return (response.status, (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:])
    }
    func code(_ result: (Int, [String: Any])?) -> String? { (result?.1["error"] as? [String: Any])?["code"] as? String }
    func details(_ result: (Int, [String: Any])?) -> [String: String]? { (result?.1["error"] as? [String: Any])?["details"] as? [String: String] }

    #expect(check(nil, needs: .none) == nil)
    #expect(check(try header(.unlock), needs: .unlock) == nil)
    #expect(check(try header(.confirm), needs: .unlock) == nil)
    let short = check(try header(.unlock), needs: .biometric)
    #expect(short?.0 == 401 && code(short) == "confirm_required" && details(short)?["level"] == "biometric")
    let forged = check("v1.1.c.AAAA", needs: .unlock)
    #expect(forged?.0 == 401 && code(forged) == "confirm_invalid")
    let keyless = check(nil, needs: .unlock, keys: .init(confirm: nil, unlock: nil))
    #expect(code(keyless) == "confirm_required" && details(keyless)?["hint"] == "pairAgain")
}

@Test func aBodyIsOnlyReadForSomeoneSignedIn() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let (server, port, pin) = try makeServer(keychain, token: token)
    defer { server.stop() }
    await ready(server)
    let host = "Host: 127.0.0.1:\(port)\r\n"
    func send(_ text: String, within seconds: Double = 10) async -> String {
        let client = PinnedClient(port: port, pin: pin)
        defer { client.close() }
        client.send(text)
        return String(await client.text(until: "\r\n", within: seconds).prefix(12))
    }
    #expect(await send("POST /v1/uploads HTTP/1.1\r\n\(host)Content-Length: \(20 << 20)\r\n\r\n") == "HTTP/1.1 413")
    #expect(await send("POST /v1/pair HTTP/1.1\r\n\(host)Content-Length: \(RemoteServer.unauthenticatedBody + 1)\r\n\r\n") == "HTTP/1.1 413")
    #expect(await send("POST /v1/sessions HTTP/1.1\r\n\(host)Authorization: Bearer \(token)\r\nIdempotency-Key: s1\r\nContent-Length: \(100 << 10)\r\n\r\n"
                       + String(repeating: "x", count: 100 << 10), within: 10) == "HTTP/1.1 200")
    let body = String(repeating: "x", count: 2 << 20)
    #expect(await send("POST /v1/uploads HTTP/1.1\r\n\(host)Authorization: Bearer \(token)\r\nIdempotency-Key: u1\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)",
                       within: 10) == "HTTP/1.1 200")
}

@Test func aSlowBodyGetsItsTimeButAStalledOneOrAStalledHeadDoesNot() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let (server, port, pin) = try makeServer(keychain, token: token)
    defer { server.stop() }
    server.timeouts = .init(head: 1.5, body: 3, idle: 30)
    let closed = OSAllocatedUnfairLock(initialState: 0)
    server.connectionClosed = { _ in closed.withLock { $0 += 1 } }
    await ready(server)
    let head = "POST /v1/uploads HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nIdempotency-Key: u1\r\n"

    let slow = PinnedClient(port: port, pin: pin)
    defer { slow.close() }
    slow.send(head + "Content-Length: 8\r\n\r\n")
    for _ in 0..<8 {
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- the drip is the point: a body slower than the head's time but inside its own
        try await Task.sleep(for: .milliseconds(500))
        slow.send("x")
    }
    #expect(await slow.text(until: "\r\n", within: 10).hasPrefix("HTTP/1.1 200"))
    #expect(closed.withLock { $0 } == 0)

    let stalled = PinnedClient(port: port, pin: pin)
    defer { stalled.close() }
    stalled.send(head + "Content-Length: 8\r\n\r\nxx")
    #expect(await stalled.text(until: "HTTP/1.1", within: 8).isEmpty)
    #expect(closed.withLock { $0 } == 1)

    let loris = PinnedClient(port: port, pin: pin)
    defer { loris.close() }
    loris.send("GET /v1/sessions HTTP/1.1\r\n")
    for _ in 0..<8 {
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- the drip is the point: a head that never ends
        try await Task.sleep(for: .milliseconds(250))
        loris.send("X-Slow: 1\r\n")
    }
    #expect(await loris.text(until: "HTTP/1.1", within: 8).isEmpty)
    #expect(closed.withLock { $0 } == 2)
}

@Test func aDevicePairedAgainIsVouchedForAgain() async throws {
    let keychain = try TestKeychain()
    let token = DeviceToken.make()
    let (server, port, pin) = try makeServer(keychain, token: token)
    defer { server.stop() }
    let seen = OSAllocatedUnfairLock(initialState: [String]())
    server.authenticated = { id in seen.withLock { $0.append(id) } }
    await ready(server)
    func get(_ token: String) async -> String {
        let client = PinnedClient(port: port, pin: pin)
        defer { client.close() }
        client.send("GET /v1/sessions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        return String(await client.text(until: "\r\n", within: 10).prefix(12))
    }
    #expect(await get(token) == "HTTP/1.1 200")
    #expect(await get(token) == "HTTP/1.1 200")
    #expect(seen.withLock { $0 } == ["d1"])

    server.revoke("d1")
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    #expect(await get(token) == "HTTP/1.1 200")
    #expect(seen.withLock { $0 } == ["d1", "d1"])

    let again = DeviceToken.make()
    server.setDevices([(id: "d1", hash: DeviceToken.hash(again))])
    #expect(await get(again) == "HTTP/1.1 200")
    #expect(seen.withLock { $0 } == ["d1", "d1", "d1"])
}

@Test func aResentSignedAnswerReplaysItsResultBeforeAnySignatureCheck() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let unlock = P256.Signing.PrivateKey()
    let runs = OSAllocatedUnfairLock(initialState: 0)
    let keys: [String: ConfirmGate.Keys] = ["d1": .init(confirm: nil, unlock: unlock.publicKey.x963Representation.base64URL),
                                            "d2": .init(confirm: nil, unlock: P256.Signing.PrivateKey().publicKey.x963Representation.base64URL)]
    let replay = ConfirmGate.ReplayCache()
    let server = RemoteServer(identity: identity, epoch: "e1") { request, caller in
        runs.withLock { $0 += 1 }
        let device = caller.device ?? ""
        if let refusal = RemoteServer.confirm(request.headers[ConfirmSignature.header], macID: "mac", device: device, purpose: .allow,
                                              subject: "r1:allow", needs: .unlock, keys: keys[device] ?? .init(confirm: nil, unlock: nil),
                                              replay: replay) { return refusal }
        return HTTPResponse.json(200, Data(#"{"done":true}"#.utf8))
    }
    let one = DeviceToken.make(), two = DeviceToken.make()
    server.setDevices([(id: "d1", hash: DeviceToken.hash(one)), (id: "d2", hash: DeviceToken.hash(two))])
    let port = freePort()
    server.serve(addresses: ["127.0.0.1"], port: port)
    defer { server.stop() }
    await ready(server)
    let at = Int(Date().timeIntervalSince1970)
    let text = try ConfirmMessage.text(macID: "mac", deviceID: "d1", purpose: .allow, subject: "r1:allow", at: at)
    let signature = ConfirmSignature(at: at, signer: .unlock, signature: try unlock.signature(for: Data(text.utf8)).derRepresentation).headerValue
    func post(_ token: String, _ body: String = "{}") async -> String {
        let client = PinnedClient(port: port, pin: identity.spkiHash)
        defer { client.close() }
        client.send("POST /v1/requests/r1/answer HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nIdempotency-Key: k1\r\n"
                    + "\(ConfirmSignature.header): \(signature)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        return await client.text(until: "}", within: 10)
    }
    #expect(await post(one).hasPrefix("HTTP/1.1 200") && runs.withLock { $0 } == 1)
    let again = await post(one)
    #expect(again.hasPrefix("HTTP/1.1 200") && again.contains("Idempotent-Replay: true") && runs.withLock { $0 } == 1)
    let other = await post(two)
    #expect(other.hasPrefix("HTTP/1.1 401") && !other.contains("Idempotent-Replay") && runs.withLock { $0 } == 2)
    #expect(await post(one, #"{"x":1}"#).hasPrefix("HTTP/1.1 422") && runs.withLock { $0 } == 2)
}

/// Remote off and on again makes a new event ring that counts from 0: a phone whose place was in the old one gets a
/// snapshot, not a replay from a seq that means something else now.
@MainActor @Test func remoteTurnedOffAndOnAgainStartsANewEpoch() async throws {
    let keychain = try TestKeychain()
    let remote = RemoteController(store: AccountStore.forTest(), keychain: keychain.store, addresses: ["127.0.0.1"], port: freePort())
    remote.on = true
    remote.start()
    defer { remote.tearDown() }
    #expect(await eventually { remote.hub != nil })
    let first = remote.epoch
    #expect(remote.hub?.epoch == first)

    remote.tearDown()
    remote.start()
    #expect(await eventually { remote.hub != nil })
    #expect(remote.epoch != first && remote.hub?.epoch == remote.epoch)
    #expect(remote.hello(paired: true).epoch == remote.epoch)
}

@MainActor private func controller(_ keychain: RemoteKeychain = .inMemory()) -> RemoteController {
    RemoteController(store: AccountStore.forTest(), keychain: keychain, addresses: ["127.0.0.1"], port: 1_025)
}

@MainActor @Test func aKeyErrorGoesWhenALaterReadOfTheKeySucceeds() {
    let keychain = RemoteKeychain.inMemory()
    keychain.failWrites(true)
    let remote = controller(keychain)
    #expect(remote.readInstallKey() == nil)
    #expect(remote.error != nil)
    keychain.failWrites(false)
    #expect(remote.readInstallKey() != nil)
    #expect(remote.error == nil)
}

@MainActor @Test func readingTheKeyForAViewNeverChangesTheMessage() {
    let keychain = RemoteKeychain.inMemory()
    keychain.failWrites(true)
    let remote = controller(keychain)
    #expect(remote.installKey == nil)
    #expect(remote.error == nil)
    remote.error = "Paired devices couldn't be read."
    keychain.failWrites(false)
    #expect(remote.installKey != nil)
    #expect(remote.error == "Paired devices couldn't be read.")
}

@MainActor @Test func aSuccessOfSomethingElseLeavesAMessageAlone() {
    let remote = controller()
    remote.report("The relay key couldn't be read.", from: .key)
    remote.resolve(.pairing)
    remote.resolve(.devices)
    #expect(remote.error == "The relay key couldn't be read.")
    remote.resolve(.key)
    #expect(remote.error == nil)
    remote.error = "Paired devices couldn't be read."
    remote.resolve(.devices)
    #expect(remote.error != nil)
}

@MainActor private func pairedRemote(_ keychain: RemoteKeychain) throws -> RemoteController {
    let remote = RemoteController(store: AccountStore.forTest(), keychain: keychain, addresses: ["127.0.0.1"], port: 1_025)
    try remote.devices.add(RemoteDevice(id: "dz1", name: "iPhone", model: "", system: "", app: "1", build: 1, hash: Data(), secretHash: "", created: 0), replacing: nil)
    remote.push.putDevice = { _, _ in true }
    return remote
}

private func logged(_ fragment: String) -> Bool { RemoteLog.shared.recent.contains { $0.contains(fragment) } }

@MainActor @Test func aDeviceRecordTheKeychainWontTakeIsLogged() async throws {
    let keychain = RemoteKeychain.inMemory()
    let remote = try pairedRemote(keychain)
    keychain.failWrites(true)

    _ = await remote.push.register("dz1", PushRegistration(apnsToken: "aa", bundleID: "b", apnsEnvironment: .sandbox))
    #expect(logged("couldn't save device dz1's push registration"))

    remote.noteCapabilities("dz1", [.rotation])
    #expect(logged("couldn't save device dz1's capabilities"))

    remote.devices.seen("dz1")
    remote.devices.flush()
    #expect(logged("couldn't save the paired devices"))
    #expect(remote.devices.devices.first?.lastSeen != nil)
}
