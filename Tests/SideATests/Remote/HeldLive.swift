import Foundation
@testable import SideA
import SideACore

/// FakeLive's transport with holds the test lets go: an attach that waits, as one over a slow network does while a call
/// starts, and sends that wait, then go or fail, as a dying connection's do.
final class HeldLive: LiveTransport, @unchecked Sendable {
    private let inner: OpenAILive
    private let lock = NSLock()
    private var holdingAttach = false
    private var attaching: [CheckedContinuation<Void, Never>] = []
    private var holdingSends = false
    private var sending: [CheckedContinuation<Bool, Never>] = []

    init(_ inner: OpenAILive) { self.inner = inner }

    var attachesHeld: Int { lock.withLock { attaching.count } }
    var sendsHeld: Int { lock.withLock { sending.count } }

    func holdAttach() { lock.withLock { holdingAttach = true } }

    func releaseAttach() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holdingAttach = false
            defer { attaching = [] }
            return attaching
        }
        for one in waiting { one.resume() }
    }

    func holdSends() { lock.withLock { holdingSends = true } }

    /// `failing`: each held send throws, as one on a dropped connection does. Sends after this go at once.
    func releaseSends(failing: Bool) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            holdingSends = false
            defer { sending = [] }
            return sending
        }
        for one in waiting { one.resume(returning: !failing) }
    }

    func create(_ body: Data, key: String) async throws(CallFailure) -> LiveCall.Created { try await inner.create(body, key: key) }

    func attach(_ id: String, key: String) async throws(CallFailure) -> any LiveSocket {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let held = lock.withLock { () -> Bool in
                if holdingAttach { attaching.append(done) }
                return holdingAttach
            }
            if !held { done.resume() }
        }
        return Socket(try await inner.attach(id, key: key), held: self)
    }

    func hangup(_ id: String, key: String) async { await inner.hangup(id, key: key) }

    func respond(_ body: Data, key: String, timeout: Double) async throws(CallFailure) -> Data {
        try await inner.respond(body, key: key, timeout: timeout)
    }

    /// Whether a send may go: at once unless sends are held, else when they are let go.
    fileprivate func mayGo() async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let held = lock.withLock { () -> Bool in
                if holdingSends { sending.append(done) }
                return holdingSends
            }
            if !held { done.resume(returning: true) }
        }
    }

    private final class Socket: LiveSocket, @unchecked Sendable {
        let inner: any LiveSocket
        let held: HeldLive

        init(_ inner: any LiveSocket, held: HeldLive) { self.inner = inner; self.held = held }

        func send(_ text: String) async throws {
            guard await held.mayGo() else { throw URLError(.networkConnectionLost) }
            try await inner.send(text)
        }

        func receive() async throws -> String { try await inner.receive() }
        func ping() async throws { try await inner.ping() }
        func close() { inner.close() }
    }
}
