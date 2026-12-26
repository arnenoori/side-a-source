import Foundation
import os
import SideACore
import SideAProtocol

/// Every route but `ping` waits on the main thread, and starts on the task pool. While either has stopped, a request is
/// answered `busy` at once instead of after the phone has given up; a GET already waiting when one stops is answered so
/// within `busyPoll` of the watchdog noticing, and its own answer, if it ever comes, is dropped. POST and DELETE are
/// only refused before they start, so `busy` always means this attempt did nothing. What opening the phone's app takes,
/// `GET /v1/hello` and the events socket, is answered from what the main thread last built (`EventHub.savedHello`).
extension RemoteServer {
    static let busyPoll: DispatchTimeInterval = .milliseconds(250)
    static let busyRetry = 5

    /// On the queue: `ping`'s answer, which waits on nothing, or `busy` for anything else while something is stuck.
    func answeredHere(_ request: HTTPRequest, device: String?) -> HTTPResponse? {
        if request.method == "GET", request.path == ["v1", "ping"] {
            return RemoteRoutes.json(200, Ping(t: Date().timeIntervalSince1970, stall: watchdog.stall()))
        }
        guard let stall = watchdog.stall() else { return nil }
        if device != nil, let hello = savedHello?() {
            if Self.isHello(request) { return RemoteRoutes.json(200, hello) }
            if request.path == ["v1", "ws", "events"] { return nil }
        }
        return Self.busy(stall)
    }

    private static func isHello(_ request: HTTPRequest) -> Bool { request.method == "GET" && request.path == ["v1", "hello"] }

    static func busy(_ stall: Stall) -> HTTPResponse {
        error(503, .busy, "Side A on the Mac isn't responding right now.",
              details: ["what": stall.what.rawValue, "seconds": String(stall.seconds)], retryAfter: busyRetry)
    }

    /// A GET's reply, answered `busy` instead if what it waits on stops first.
    func untilStalled(_ request: HTTPRequest, device: String?, _ reply: @escaping @Sendable (HTTPResponse) -> Void) -> @Sendable (HTTPResponse) -> Void {
        guard request.method == "GET" else { return reply }
        let once = FirstAnswer(reply, path: RemoteLog.path(request))
        if device != nil, Self.isHello(request) {
            queue.asyncAfter(deadline: .now() + EventHub.savedWait) { [weak self] in
                if !once.answered, let hello = self?.savedHello?() { once.answer(RemoteRoutes.json(200, hello)) }
            }
        }
        watchStall(once)
        return { once.answer($0) }
    }

    private func watchStall(_ once: FirstAnswer) {
        queue.asyncAfter(deadline: .now() + Self.busyPoll) { [weak self] in
            guard let self, !once.answered else { return }
            if let stall = watchdog.stall() { once.answer(Self.busy(stall), busy: true) } else { watchStall(once) }
        }
    }
}

/// Whichever of a route's answer and `busy` comes first; a route that answers after its `busy` says so in the log, as
/// that is when the Mac came back.
final class FirstAnswer: Sendable {
    private let reply: @Sendable (HTTPResponse) -> Void
    private let path: String
    private let state = OSAllocatedUnfairLock<(answered: Bool, busyAt: Date?)>(initialState: (false, nil))

    init(_ reply: @escaping @Sendable (HTTPResponse) -> Void, path: String) { self.reply = reply; self.path = path }

    var answered: Bool { state.withLock { $0.answered } }

    func answer(_ response: HTTPResponse, busy: Bool = false) {
        let (first, busyAt) = state.withLock { state -> (Bool, Date?) in
            defer { if !state.answered { state = (true, busy ? Date() : nil) } }
            return (!state.answered, state.busyAt)
        }
        if first { return reply(response) }
        if let busyAt {
            RemoteLog.shared("GET \(path) answered \(response.status) \(Int(Date().timeIntervalSince(busyAt) * 1000)) ms after its busy reply")
        }
    }
}
