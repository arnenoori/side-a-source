import Foundation
import os
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

/// The app's main thread as the hub, the routes and the watchdog see it. Frozen, it takes work and doesn't run it; the
/// tests' own main thread goes on.
private final class MainThread: Sendable {
    private struct State { var frozen = false; var held: [@MainActor @Sendable () -> Void] = [] }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func run(_ work: @escaping @MainActor @Sendable () -> Void) {
        let now = state.withLock { state in
            if state.frozen { state.held.append(work) }
            return !state.frozen
        }
        if now { Task { @MainActor in work() } }
    }

    func freeze() { state.withLock { $0.frozen = true } }

    func thaw() {
        let held = state.withLock { state in
            defer { state = State() }
            return state.held
        }
        for work in held { Task { @MainActor in work() } }
    }

    func value<T: Sendable>(_ make: @escaping @MainActor @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in run { done.resume(returning: make()) } }
    }
}

private final class FrozenMac {
    let main = MainThread()
    let keychain: TestKeychain
    let server: RemoteServer
    let hub: EventHub
    let builds = OSAllocatedUnfairLock(initialState: 0)
    let name = OSAllocatedUnfairLock(initialState: "Mac")
    private let transport: URLSessionTransport
    private let token = DeviceToken.make()
    private let pin: String
    private var port: UInt16 = 0

    init() throws {
        keychain = try TestKeychain()
        let identity = try #require(try keychain.store.identity())
        let main = main, builds = builds, name = name
        let greeting: @MainActor @Sendable () -> Hello = {
            Hello(app: "1.0", build: 7, mac: MacInfo(id: "m1", name: name.withLock { $0 }), capabilities: [.events, .ping], epoch: "e1", serverTime: 1, paired: true,
                  endpoints: Endpoints(tailnet: ""), keyID: "k1")
        }
        server = RemoteServer(identity: identity, epoch: "e1") { _, _ in RemoteRoutes.json(200, await main.value(greeting)) }
        hub = EventHub(queue: server.queue, epoch: "e1", snapshot: {
            let build = builds.withLock { $0 += 1; return $0 }
            return { seq, epoch in
                StateSnapshot(seq: seq, epoch: epoch, incidents: [Incident(id: "build-\(build)", title: "", status: .investigating, url: "")])
            }
        }, hello: greeting)
        hub.onMain = { main.run($0) }
        let hub = hub
        server.savedHello = { [weak hub] in hub?.savedHello() }
        server.opened = { hub.attach($0) }
        server.watchdog = StallWatchdog(probes: [.init(name: "main thread", part: .main) { ran in main.run { ran() } }], report: { _ in })
        server.setDevices([(id: "alex", hash: DeviceToken.hash(token))])
        pin = identity.spkiHash.base64URL
        transport = URLSessionTransport(trust: PinnedTrust(.pinned(pin)))
    }

    func listen() async throws { port = try await listening(server) }

    func request(_ path: String, scheme: String = "https", paired: Bool = true) throws -> URLRequest {
        var request = URLRequest(url: try #require(URL(string: "\(scheme)://127.0.0.1:\(port)\(path)")))
        if paired { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    func get(_ path: String, paired: Bool = true) async throws -> (body: Data, status: Int) {
        let (body, response) = try await transport.send(try request(path, paired: paired))
        return (body, response.statusCode)
    }

    func open(epoch: String? = nil, lastSeq: Int? = nil) async throws -> Phone {
        let socket = transport.socket(try request("/v1/ws/events", scheme: "wss"))
        let hello = ClientMessage.hello(epoch: epoch, lastSeq: lastSeq, capabilities: [.events])
        try await socket.send(.text(String(decoding: try JSONEncoder().encode(hello), as: UTF8.self)))
        return Phone(socket: socket)
    }

    /// The iPhone app's own engine, over a real connection.
    func engine(outbox: Outbox) throws -> SyncEngine {
        let endpoint = Endpoint(macID: "m1", baseURL: try #require(URL(string: "https://127.0.0.1:\(port)")), serverKeyHash: pin, name: "Mac")
        return SyncEngine(endpoint: endpoint, credentials: Keys(held: token), outbox: outbox, transport: transport,
                          info: ClientInfo(version: "1", build: 41, system: "iOS", capabilities: [.events]))
    }

    /// How many states had been built once this pass was through.
    func keepState() async -> Int {
        await hub.keepState()
        server.queue.sync {}
        await main.value {}
        server.queue.sync {}
        return builds.withLock { $0 }
    }

    func record(_ ids: String...) {
        server.queue.sync { for id in ids { hub.record(.accountRemove(id: id), at: 100) } }
    }
}

private struct Keys: CredentialStore {
    let held: String
    func token(for macID: String) async throws -> String? { held }
    func setToken(_ token: String?, for macID: String) async throws {}
}

private struct Phone {
    let socket: any SocketConnection

    func next() async throws -> EventEnvelope {
        guard case .text(let text) = try await socket.receive() else { throw CocoaError(.coderInvalidValue) }
        return try JSONDecoder().decode(EventEnvelope.self, from: Data(text.utf8))
    }

    func welcome() async throws -> SideAProtocol.Welcome? {
        if case .welcome(let welcome) = try await next().event { return welcome }
        return nil
    }

    func snapshot() async throws -> StateSnapshot? {
        if case .snapshot(let snapshot) = try await next().event { return snapshot }
        return nil
    }
}

@Test func aPhoneOpensWhileTheMacIsFrozenWithWhatAConnectedOneHolds() async throws {
    let mac = try FrozenMac()
    defer { mac.server.stop(); mac.server.watchdog.stop() }
    try await mac.listen()
    #expect(await mac.keepState() == 1)
    mac.record("one", "two")
    mac.main.freeze()

    // Before anyone knows the Mac is stuck, and again once the watchdog has said so.
    for stuck in [false, true] {
        if stuck {
            mac.server.watchdog.start()
            #expect(await eventually { mac.server.watchdog.stall() != nil })
            #expect(try await mac.get("/v1/state").status == 503)
            // What the Mac is called and can do is only for a phone it knows.
            #expect(try await mac.get("/v1/hello", paired: false).status == 503)
        }
        let answer = try await mac.get("/v1/hello")
        let hello = try JSONDecoder().decode(Hello.self, from: answer.body)
        #expect(answer.status == 200 && hello.paired == true && hello.epoch == "e1" && hello.keyID == "k1")
        #expect(hello.serverTime > 1_700_000_000)

        let new = try await mac.open()
        let welcome = try await new.welcome()
        #expect(welcome?.replay == false && welcome?.seq == 0 && welcome?.hello.build == 7)
        let snapshot = try await new.snapshot()
        #expect(snapshot?.seq == 0 && snapshot?.epoch == "e1" && snapshot?.incidents?.first?.id == "build-1")
        for (seq, id) in [(1, "one"), (2, "two")] {
            let event = try await new.next()
            #expect(event.seq == seq && event.event == .accountRemove(id: id))
        }
        let back = try await mac.open(epoch: "e1", lastSeq: 1)
        let replayed = try await back.welcome()
        #expect(replayed?.replay == true && replayed?.seq == 2)
        #expect(try await back.next().seq == 2)

        guard stuck else {
            new.socket.close(code: 1000, reason: nil); back.socket.close(code: 1000, reason: nil)
            continue
        }
        // The app runs again: the state as it is now, and then what happens next.
        mac.main.thaw()
        let fresh = try await new.snapshot()
        #expect(fresh?.seq == 2 && fresh?.incidents?.first?.id != "build-1")
        mac.record("three")
        #expect(try await new.next().seq == 3)
        #expect(try await back.next().seq == 3)
        new.socket.close(code: 1000, reason: nil); back.socket.close(code: 1000, reason: nil)
    }
    mac.keychain.unlock()
}

@Test func thePhonesEngineGoesLiveDuringAFreezeAndStaysSoAfterIt() async throws {
    let mac = try FrozenMac()
    defer { mac.server.stop(); mac.server.watchdog.stop() }
    try await mac.listen()
    #expect(await mac.keepState() == 1)
    mac.record("one")
    mac.main.freeze()
    mac.server.watchdog.start()
    #expect(await eventually { mac.server.watchdog.stall() != nil })

    let file = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: file) }
    let engine = try mac.engine(outbox: try Outbox(file: file))
    await engine.start()
    #expect(await eventually {
        let state = await engine.state
        return state.connection.isLive && state.caughtUp && state.seq == 1 && state.incidents.first?.id == "build-1"
    })
    // A hello says nothing about the freeze; the ping that goes with the connection does, and the connection stays up.
    #expect(await eventually { await engine.state.stall?.what == .main })
    #expect(await engine.state.connection.isLive)

    mac.main.thaw()
    #expect(await eventually { await engine.state.incidents.first?.id != "build-1" })
    mac.record("two")
    #expect(await eventually { await engine.state.seq == 2 })
    // It asks again by itself, and learns that the Mac runs.
    #expect(await eventually { await engine.state.stall == nil })
    #expect(await engine.state.connection.isLive)
    await engine.stop()
    mac.keychain.unlock()
}

/// The phone gives up an answer kept for a request its first state doesn't have, so what opened since the save is in it.
@Test func aRequestThatCameAfterTheSaveIsInTheFirstState() async throws {
    let mac = try FrozenMac()
    defer { mac.server.stop() }
    try await mac.listen()
    #expect(await mac.keepState() == 1)
    let request = RemoteRequest(id: "r1", agent: .claude, tool: "Bash", action: .command("ls"), risk: .normal, answers: [.allow, .deny], title: "Bash", arrivedAt: 1)
    mac.server.queue.sync { mac.hub.record(.requestAdd(request), at: 100) }
    mac.main.freeze()
    let phone = try await mac.open()
    _ = try await phone.welcome()
    #expect(try await phone.snapshot()?.requests.map(\.id) == ["r1"])
    #expect(try await phone.next().seq == 1)
    phone.socket.close(code: 1000, reason: nil)
    mac.main.thaw()
    mac.keychain.unlock()
}

/// Turning calls on from the phone changes what the greeting offers, and the phone reads it again at once.
@Test func aChangeFromAPhoneIsInTheSavedGreeting() async throws {
    let mac = try FrozenMac()
    defer { mac.server.stop() }
    #expect(await mac.keepState() == 1)
    mac.name.withLock { $0 = "Mac at the office" }
    mac.hub.keepGreeting()
    #expect(await eventually { mac.server.queue.sync { mac.hub.savedHello()?.mac.name } == "Mac at the office" })
}

@Test func withNothingSavedAPhoneWaitsForTheMainThread() async throws {
    let mac = try FrozenMac()
    defer { mac.server.stop() }
    try await mac.listen()
    #expect(await mac.keepState() == 1)
    // Recording stopped and began again: events in between are missing, so what was saved can't be continued.
    mac.hub.forgetState()
    mac.main.freeze()
    let phone = try await mac.open()
    #expect(await eventually { mac.server.queue.sync { mac.hub.savedHello() == nil } })
    mac.record("one")
    mac.main.thaw()
    #expect(try await phone.welcome()?.seq == 1)
    #expect(try await phone.snapshot()?.seq == 1)
    phone.socket.close(code: 1000, reason: nil)
    mac.keychain.unlock()
}

@Test func theSavedStateIsBuiltAgainBeforeTheRingLosesItsPlace() async throws {
    let mac = try FrozenMac()
    defer { mac.server.stop() }
    #expect(await mac.keepState() == 1)
    #expect(await mac.keepState() == 1)
    for _ in 0..<250 { mac.record("x") }
    #expect(await mac.keepState() == 1)
    mac.record("x")
    #expect(await mac.keepState() == 2)
    #expect(await mac.keepState() == 2)
    // The greeting holds the Mac's addresses, so it is new each time, whatever the state's age.
    mac.name.withLock { $0 = "Mac at the office" }
    #expect(await mac.keepState() == 2)
    #expect(mac.server.queue.sync { mac.hub.savedHello()?.mac.name } == "Mac at the office")
}
