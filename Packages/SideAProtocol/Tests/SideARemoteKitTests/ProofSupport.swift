import Foundation
import SideAProtocol
import SideAProtocolFixtures
@testable import SideARemoteKit
import Testing

struct ProofRandom {
    var state: UInt64

    mutating func next(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 32) % UInt64(bound))
    }
}

// The frozen SQLite fixtures are shared with the app's historical outbox schema.
func temporaryOutbox() throws -> (Outbox, URL) {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID().uuidString).sqlite")
    return (try Outbox(file: file), file)
}

func proofDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

func proofEndpoint(_ id: String = "you") throws -> Endpoint {
    Endpoint(macID: id, baseURL: try #require(URL(string: "https://127.0.0.1")), serverKeyHash: "pin", name: id)
}

struct ProofKeys: CredentialStore {
    func token(for macID: String) async throws -> String? { "sa1_token" }
    func setToken(_ token: String?, for macID: String) async throws {}
}

final class ProofSocket: SocketConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [SocketMessage] = []
    private var _closedCode: Int?
    private let messages = AsyncStream<Result<SocketMessage, SocketClosed>>.makeStream()

    var output: [SocketMessage] { lock.withLock { sent } }
    var closedCode: Int? { lock.withLock { _closedCode } }
    func send(_ message: SocketMessage) async throws { lock.withLock { sent.append(message) } }
    func sendPing() async throws {}
    func close(code: Int, reason: String?) {
        lock.withLock { if _closedCode == nil { _closedCode = code } }
        messages.continuation.yield(.failure(SocketClosed(code: code, reason: reason)))
        messages.continuation.finish()
    }

    func receive() async throws -> SocketMessage {
        for await message in messages.stream { return try message.get() }
        throw SocketClosed(code: 1006)
    }

    func push(_ value: some Encodable) throws {
        let text = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        messages.continuation.yield(.success(.text(text)))
    }
}

final class ProofTransport: Transport, @unchecked Sendable {
    private let response: @Sendable (URLRequest) async throws -> (Int, Data)
    let sockets = AsyncStream<ProofSocket>.makeStream()

    init(response: @escaping @Sendable (URLRequest) async throws -> (Int, Data) = { request in
        switch request.url?.path {
        case "/v1/hello": return (200, try Fixtures.data("Hello.paired"))
        default: return (404, Data())
        }
    }) {
        self.response = response
    }

    func socket(_ request: URLRequest) -> any SocketConnection {
        let socket = ProofSocket()
        sockets.continuation.yield(socket)
        return socket
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, data) = try await response(request)
        let url = try #require(request.url)
        return (data, try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)))
    }
}

func proofEngine(_ transport: ProofTransport, outbox: Outbox, endpoint: Endpoint? = nil) throws -> SyncEngine {
    var timing = SyncTiming()
    timing.coalesce = 0
    timing.ping = 3_600
    return SyncEngine(endpoint: try endpoint ?? proofEndpoint(), credentials: ProofKeys(), outbox: outbox, transport: transport,
                      info: ClientInfo(version: "1", build: 41, system: "iOS", capabilities: [.events]), timing: timing, now: { 100 })
}

func awaitProof(_ condition: () async -> Bool) async throws {
    for _ in 0..<10_000 {
        if await condition() { return }
        await Task.yield()
    }
    try #require(await condition())
}

/// Waits for `condition`, checking every 20 ms: for what crosses a real queue or socket, which `awaitProof`'s yields can
/// outrun. Six times `seconds` on a loaded Mac, as in `Tests/SideATests/Eventually.swift`.
@discardableResult
func eventually(_ seconds: Double = 10, isolation: isolated (any Actor)? = #isolation, _ condition: () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds * 6)
    while Date() < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
