import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import Testing

/// A phone's terminal over the real hub, with a private tmux server and the fake agent.
@MainActor private final class PhoneTerminal {
    let fixture: HostedFixture
    let hosted: HostedSessions
    let server: RemoteServer
    let hub: TerminalHub
    let name: String
    private let keychain: TestKeychain
    private let request: URLRequest
    private let trust: PinnedTrust
    private(set) var modes: [Bool] = []
    private var seq: UInt32 = 0
    private var socket: (any SocketConnection)?

    init() async throws {
        let fixture = try HostedFixture()
        let hosted = HostedSessions(root: fixture.root, environment: fixture.environment, bridge: fixture.bridge)
        await hosted.install()
        let name = try await hosted.start(.init(agent: .claude, cwd: fixture.base.appendingPathComponent("app").path, mode: .new(model: nil)))
        await hosted.refresh()
        let keychain = try TestKeychain()
        let identity = try #require(try keychain.store.identity())
        let server = RemoteServer(identity: identity, epoch: "e1") { _, _ in HTTPResponse(status: 404) }
        let hub = TerminalHub(queue: server.queue, epoch: "e1") { [weak hosted] in hosted }
        server.opened = { hub.attach($0, name: name) }
        let token = DeviceToken.make()
        server.setDevices([(id: "alex", hash: DeviceToken.hash(token))])
        let port = try await listening(server)
        var request = URLRequest(url: try #require(URL(string: "wss://127.0.0.1:\(port)/v1/ws/events")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        self.request = request
        trust = PinnedTrust(.pinned(identity.spkiHash.base64URL))
        self.fixture = fixture
        self.keychain = keychain
        self.server = server
        self.hub = hub
        self.hosted = hosted
        self.name = name
    }

    func open() async throws {
        let socket = URLSessionTransport(trust: trust).socket(request)
        self.socket = socket
        seq = 0
        try await send(.hello(viewer: UUID().uuidString, cols: 60, rows: 20))
        Task { [weak self] in
            while let message = try? await socket.receive() {
                if case .text(let text) = message, case .mode(let copy)? = try? JSONDecoder().decode(TermControl.self, from: Data(text.utf8)) {
                    self?.modes.append(copy)
                }
            }
        }
        // The client is up once tmux counts it.
        try #require(await eventually { await self.hosted.clients(self.name).contains(where: \.phone) })
    }

    func send(_ control: TermControl) async throws {
        try await socket?.send(.text(String(decoding: try JSONEncoder().encode(control), as: UTF8.self)))
    }

    func type(_ bytes: [UInt8]) async throws {
        seq += 1
        try await socket?.send(.data(TermFrame.input(seq: seq, bytes: Data(bytes)).data))
    }

    func close() {
        socket?.close(code: 1000, reason: nil)
        socket = nil
    }

    func pane(_ format: String) async -> String {
        await hosted.command(["display-message", "-p", "-t", "=\(name):", format]).output.trimmingCharacters(in: .newlines)
    }

    func stop() {
        close()
        server.stop()
        fixture.stop()
        keychain.unlock()
    }
}

@MainActor @Test func aSwipeOnThePhoneShowsTheHistoryAndLiveLeavesIt() async throws {
    let phone = try await PhoneTerminal()
    defer { phone.stop() }
    try await phone.open()
    // The first word on a connection, which the phone's keys wait for.
    try #require(await eventually { phone.modes == [false] })

    let swiped = Date()
    try await phone.type(TermMouse.wheel(up: true, column: 5, row: 5))
    try #require(await eventually { phone.modes.last == true })
    #expect(Date().timeIntervalSince(swiped) < TerminalHub.evaluateEvery - 1, "the phone waited for the next round")

    try await phone.send(.live)
    #expect(await eventually { phone.modes.last == false })
    #expect(await phone.pane("#{pane_in_mode}") == "0")

    // Nothing to leave: the session isn't touched.
    try await phone.send(.live)
    #expect(await phone.pane("#{pane_in_mode}") == "0")
}

@MainActor @Test func aPhoneThatVanishesWhileScrolledBackGivesTheTabBack() async throws {
    let phone = try await PhoneTerminal()
    defer { phone.stop() }
    phone.server.queue.sync { phone.hub.scrollKept = 0.5 }
    try await phone.open()
    try await phone.type(TermMouse.wheel(up: true, column: 5, row: 5))
    try #require(await eventually { phone.modes.last == true })
    phone.close()
    #expect(await eventually { await phone.pane("#{pane_in_mode}") == "0" })
}

@MainActor @Test func scrollingTheMacStartedIsNotThePhonesToEnd() async throws {
    let phone = try await PhoneTerminal()
    defer { phone.stop() }
    try await phone.open()
    _ = await phone.hosted.command(["copy-mode", "-e", "-t", "=\(phone.name):"])
    phone.server.queue.sync { phone.hub.evaluateAll() }
    try #require(await eventually { phone.modes.last == true })
    #expect(phone.server.queue.sync { phone.hub.scrolled.isEmpty }, "the Mac's tab would jump back when the phone leaves")
}
