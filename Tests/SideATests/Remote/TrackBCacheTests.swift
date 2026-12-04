import Foundation
@testable import SideA
import Testing
import SideACore
import SideAProtocol
import SideARemoteKit

private final class CacheClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_000)
    func now() -> Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time.addTimeInterval(seconds) } }
}

private actor ListingGate {
    var runs = 0
    private var waiting: CheckedContinuation<Void, Never>?
    func next() async -> Int {
        runs += 1
        let run = runs
        if run == 2 { await withCheckedContinuation { waiting = $0 } }
        return run
    }
    func release() { waiting?.resume(); waiting = nil }
}

@Test func staleCacheReturnsImmediatelyWhileOneRefreshRuns() async throws {
    let clock = CacheClock(), gate = ListingGate()
    let cache = RemoteCache(now: { clock.now() })
    let make: @Sendable () async throws -> Int = { await gate.next() }
    #expect(try await cache.value("swr", ttl: 30, staleTTL: 120, make) == 1)
    clock.advance(31)
    for _ in 0..<20 { #expect(try await cache.value("swr", ttl: 30, staleTTL: 120, make) == 1) }
    #expect(await eventually { await gate.runs == 2 })
    await gate.release()
    #expect(await eventually { await cache.peek("swr", as: Int.self) == 2 })
    #expect(await gate.runs == 2)
    // Generations never serve a stale value, even within the stale window.
    #expect(try await cache.value("swr", ttl: 30, staleTTL: 120, generation: 1, make) == 3)
}

@Test func cacheClearCannotBeUndoneByAnOldRefresh() async throws {
    let clock = CacheClock(), gate = ListingGate()
    let cache = RemoteCache(now: { clock.now() })
    let make: @Sendable () async throws -> Int = { await gate.next() }
    _ = try await cache.value("swr", ttl: 30, make)
    clock.advance(31)
    #expect(try await cache.value("swr", ttl: 30, staleTTL: 120, make) == 1)
    #expect(await eventually { await gate.runs == 2 })
    await cache.clear()
    #expect(try await cache.value("swr", ttl: 30, make) == 3)
    await gate.release()
    #expect(await cache.peek("swr", as: Int.self) == 3)
}

@Test func concurrentMentionsShareOneFileListing() async {
    let gate = ListingGate()
    // The gate's second call blocks; seed it so the listing itself is that call.
    _ = await gate.next()
    let mentions = FileMentions(listing: { _ in
        _ = await gate.next()
        return FileMentions.Listing(paths: ["Sources/Main.swift", "README.md"], git: true)
    })
    let first = Task { await mentions.matches("main", in: "/fixture") }
    #expect(await eventually { await gate.runs == 2 })
    let second = Task { await mentions.matches("read", in: "/fixture") }
    await gate.release()
    #expect(await first.value == ["Sources/Main.swift"])
    #expect(await second.value == ["README.md"])
    #expect(await mentions.paths(in: "/fixture", gitOnly: true) == ["Sources/Main.swift", "README.md"])
    #expect(await gate.runs == 2)
    let walked = FileMentions(listing: { _ in FileMentions.Listing(paths: ["personal.txt"], git: false) })
    #expect(await walked.paths(in: "/fixture", gitOnly: true).isEmpty)
}

@Test func aFailedRevalidationKeepsTheStaleValue() async throws {
    struct Offline: Error {}
    let clock = CacheClock(), cache = RemoteCache(now: { clock.now() })
    #expect(try await cache.value("swr", ttl: 30) { 1 } == 1)
    clock.advance(31)
    #expect(try await cache.value("swr", ttl: 30, staleTTL: 120) { () throws -> Int in throw Offline() } == 1)
    #expect(await cache.peek("swr", as: Int.self) == 1)
    clock.advance(121)
    await #expect(throws: Offline.self) {
        try await cache.value("swr", ttl: 30, staleTTL: 120) { () throws -> Int in throw Offline() }
    }
}

private final class QueueFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var set: Bool { lock.withLock { flag } }
    func mark() { lock.withLock { flag = true } }
}

@Test func idempotencyAccessSuspendsWithoutOccupyingTheCallingQueue() async {
    let sqlite = DispatchQueue(label: "test.sqlite")
    let calling = DispatchQueue(label: "test.http")
    let store = IdempotencyStore(url: nil, queue: sqlite)
    sqlite.suspend()
    let began = QueueFlag(), available = QueueFlag(), finished = QueueFlag()
    let task = Task {
        await withCheckedContinuation { continuation in
            calling.async {
                Task {
                    let result = await store.begin(device: "d", key: "k", method: "POST", path: "/p", body: Data(), now: 1)
                    finished.mark()
                    continuation.resume(returning: result)
                }
                began.mark()
            }
        }
    }
    #expect(await eventually { began.set })
    calling.async { available.mark() }
    #expect(await eventually { available.set })
    #expect(!finished.set)
    sqlite.resume()
    #expect(await task.value == .run)
    await store.finish(device: "d", key: "k", status: 204, contentType: nil, body: Data())
    #expect(await store.begin(device: "d", key: "k", method: "POST", path: "/p", body: Data(), now: 1) == .replay(status: 204, contentType: nil, body: Data()))
}

@MainActor @Test func aReplayWelcomeDoesNotBuildASnapshot() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let server = RemoteServer(identity: identity, epoch: "e1") { _, _ in HTTPResponse(status: 404) }
    var snapshots = 0
    let hub = EventHub(queue: server.queue, epoch: "e1", snapshot: {
        snapshots += 1
        return { seq, epoch in StateSnapshot(seq: seq, epoch: epoch) }
    }, hello: {
        Hello(app: "", build: 0, mac: MacInfo(id: "", name: ""), capabilities: [], epoch: "e1", serverTime: 0,
              remoteOn: true, endpoints: Endpoints(tailnet: ""), keyID: "")
    })
    server.queue.sync { hub.record(.bye(reason: "fixture"), at: 1) }
    server.opened = { peer in hub.attach(peer) }
    let token = DeviceToken.make()
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    defer { server.stop() }
    let port = try await listening(server)
    var request = URLRequest(url: try #require(URL(string: "wss://127.0.0.1:\(port)/v1/ws/events")))
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let transport = URLSessionTransport(trust: PinnedTrust(.pinned(identity.spkiHash.base64URL)))
    for replay in [true, false] {
        let socket = transport.socket(request)
        defer { socket.close(code: 1000, reason: nil) }
        let hello = ClientMessage.hello(epoch: replay ? "e1" : nil, lastSeq: replay ? 0 : nil, capabilities: [.events])
        try await socket.send(.text(String(decoding: try JSONEncoder().encode(hello), as: UTF8.self)))
        let received = try await socket.receive()
        guard case .text(let text) = received,
              case .welcome(let welcome) = try JSONDecoder().decode(EventEnvelope.self, from: Data(text.utf8)).event else {
            Issue.record("Expected a welcome"); return
        }
        #expect(welcome.replay == replay)
        #expect(snapshots == (replay ? 0 : 1))
    }
}

private final class RequestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    var value: Bool { lock.withLock { seen } }
    func mark() { lock.withLock { seen = true } }
}

@Test func aRequestWaitingForSQLiteDoesNotBlockOtherHTTPRequests() async throws {
    let keychain = try TestKeychain()
    let identity = try #require(try keychain.store.identity())
    let sqlite = DispatchQueue(label: "test.remote.sqlite")
    let records = IdempotencyStore(url: nil, queue: sqlite)
    let server = RemoteServer(identity: identity, epoch: "e1", idempotency: records) { _, _ in HTTPResponse(status: 204) }
    let seen = RequestFlag()
    server.authenticated = { _ in seen.mark() }
    let token = DeviceToken.make()
    server.setDevices([(id: "d1", hash: DeviceToken.hash(token))])
    defer { server.stop() }
    let port = try await listening(server)
    let transport = NWTransport(trust: PinnedTrust(.pinned(identity.spkiHash.base64URL)))
    var post = URLRequest(url: try #require(URL(string: "https://127.0.0.1:\(port)/v1/sessions/s/reply")))
    post.httpMethod = "POST"
    post.httpBody = Data("{}".utf8)
    post.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    post.setValue("queue-test", forHTTPHeaderField: "Idempotency-Key")
    sqlite.suspend()
    let request = post
    let waiting = Task { try await transport.send(request, fresh: true) }
    #expect(await eventually { seen.value })
    let other = PinnedClient(port: port, pin: identity.spkiHash)
    other.send("GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
    let response = await other.text(until: "\r\n\r\n")
    sqlite.resume()
    #expect(response.hasPrefix("HTTP/1.1 204"))
    let (_, finished) = try await waiting.value
    #expect(finished.statusCode == 204)
    other.close()
}
