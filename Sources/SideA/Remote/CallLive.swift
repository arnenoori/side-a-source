import Foundation
import os
import SideACore
import SideAProtocol

/// Why a call route didn't do what it was asked, as the phone hears it and as the log names it (never OpenAI's words in
/// the log, which could quote the request).
enum CallFailure: Error, Equatable {
    case off, busy, noSession, badOffer, notFound, notOwner, proposalGone
    case refused, unreachable
    case provider(String)
    case limited(retryAfter: Int)

    var response: HTTPResponse {
        switch self {
        case .off: RemoteServer.error(503, .callOff, "Turn on Calls and add an OpenAI key in Side A's Settings on the Mac.")
        case .busy: RemoteServer.error(409, .callBusy, "The Mac is already on a call.")
        case .noSession: RemoteRoutes.noSession
        case .badOffer: RemoteServer.error(400, .badRequest, "Send the call's WebRTC offer, under \(CallRoute.largestOffer >> 10) KB.")
        case .notFound: RemoteServer.error(404, .callNotFound, "That call isn't on the Mac any more.")
        case .notOwner: RemoteServer.error(403, .callNotOwner, "Another device started this call.")
        case .proposalGone: RemoteServer.error(409, .callProposalGone, "That instruction isn't the one waiting any more. Look again.")
        case .refused: RemoteServer.error(502, .callKeyRefused, "OpenAI refused the Mac's key.")
        case .unreachable: RemoteServer.error(504, .callUnreachable, "The Mac couldn't reach OpenAI.")
        case .provider(let message): RemoteServer.error(502, .callFailed, message)
        case .limited(let wait): RemoteServer.error(429, .callLimited, "This hour's call minutes are used up.", retryAfter: wait)
        }
    }

    var logName: String {
        switch self {
        case .off: "off"
        case .busy: "busy"
        case .noSession: "no session"
        case .badOffer: "bad offer"
        case .notFound: "not found"
        case .notOwner: "not owner"
        case .proposalGone: "proposal gone"
        case .refused: "key refused"
        case .unreachable: "unreachable"
        case .provider: "provider error"
        case .limited: "hourly limit"
        }
    }
}

/// How the broker reaches OpenAI: the request that creates a Live session, and the control (sideband) socket it attaches
/// to that session. Injected, so tests talk to a fake Live server on this Mac and nothing reaches the real API.
protocol LiveTransport: Sendable {
    func create(_ body: Data, key: String) async throws(CallFailure) -> LiveCall.Created
    /// Returns once the socket is open: the broker holds it before the phone hears the answer.
    func attach(_ id: String, key: String) async throws(CallFailure) -> any LiveSocket
    /// Best effort, when the control socket is gone and `session.close` can't be sent.
    func hangup(_ id: String, key: String) async
    /// `POST /v1/responses` for the Mac's own fallback delegate: the response's body.
    func respond(_ body: Data, key: String, timeout: Double) async throws(CallFailure) -> Data
}

protocol LiveSocket: AnyObject, Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    /// Returns on the pong.
    func ping() async throws
    func close()
}

/// OpenAI's Live API over URLSession, ephemeral: no cache, no cookies, nothing of the call on disk.
struct OpenAILive: LiveTransport {
    let base: URL?
    let session: URLSession
    /// The socket's handshake must finish this soon after attaching.
    let opening: Double

    static let urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    init(base: URL? = LiveCall.base, session: URLSession = OpenAILive.urlSession, opening: Double = 5) {
        self.base = base; self.session = session; self.opening = opening
    }

    func create(_ body: Data, key: String) async throws(CallFailure) -> LiveCall.Created {
        guard let url = base?.appendingPathComponent(LiveCall.createPath) else { throw .unreachable }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw .unreachable }
        guard let http = response as? HTTPURLResponse else { throw .unreachable }
        switch http.statusCode {
        case 200..<300:
            guard let created = LiveCall.created(data) else { throw .provider("OpenAI's answer couldn't be read.") }
            return created
        case 401, 403: throw .refused
        case 429: throw .provider("OpenAI is busy, or the account is out of credit.")
        default: throw .provider(LiveCall.said(data).map { "OpenAI: \($0)" } ?? "OpenAI answered \(http.statusCode).")
        }
    }

    func attach(_ id: String, key: String) async throws(CallFailure) -> any LiveSocket {
        guard let url = base.flatMap({ Self.socketURL($0.appendingPathComponent(LiveCall.attachPath(id))) }) else { throw .unreachable }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 4 << 20
        let socket = URLSessionLiveSocket(task)
        task.resume()
        do { try await socket.opened(within: opening) } catch {
            socket.close()
            throw .provider("The Mac couldn't attach to the call.")
        }
        return socket
    }

    func hangup(_ id: String, key: String) async {
        guard let url = base?.appendingPathComponent(LiveCall.hangupPath(id)) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do { _ = try await session.data(for: request) } catch { return }
    }

    func respond(_ body: Data, key: String, timeout: Double) async throws(CallFailure) -> Data {
        guard let url = base?.appendingPathComponent(LiveCall.responsesPath) else { throw .unreachable }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch { throw .unreachable }
        guard let http = response as? HTTPURLResponse else { throw .unreachable }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw .refused
        default: throw .provider("OpenAI answered \(http.statusCode).")
        }
    }

    static func socketURL(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = parts.scheme == "http" ? "ws" : "wss"
        return parts.url
    }
}

final class URLSessionLiveSocket: LiveSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let opening = Opening()

    /// Before `resume()`: the task tells its own delegate when the handshake is done.
    init(_ task: URLSessionWebSocketTask) {
        self.task = task
        task.delegate = opening
    }

    /// Open is the handshake done, not a pong: OpenAI replays the last 3 s at once, and a pong would queue behind those
    /// frames until someone reads them.
    func opened(within seconds: Double) async throws {
        let task = task
        let timer = Task {
            try await Task.sleep(for: .seconds(seconds))
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { timer.cancel() }
        try await opening.wait()
    }

    private final class Opening: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Void, Error>?
        private var outcome: Result<Void, Error>?

        func wait() async throws {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                let known = lock.withLock { () -> Result<Void, Error>? in
                    if outcome == nil { waiting = done }
                    return outcome
                }
                if let known { done.resume(with: known) }
            }
        }

        private func settle(_ result: Result<Void, Error>) {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard outcome == nil else { return nil }
                outcome = result
                return waiting.take()
            }
            waiter?.resume(with: result)
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) { settle(.success(())) }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            settle(.failure(error ?? URLError(.networkConnectionLost)))
        }
    }

    func send(_ text: String) async throws { try await task.send(.string(text)) }

    func ping() async throws {
        let task = task
        // URLSession can call a ping's handler a second time when the socket closes under it, and a second resume traps.
        let answered = OSAllocatedUnfairLock(initialState: false)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                guard answered.withLock({ was in defer { was = true }; return !was }) else { return }
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
    }

    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}
