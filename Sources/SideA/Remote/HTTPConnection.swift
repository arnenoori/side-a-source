import Foundation
import Network
import SideACore

/// One TCP connection: TLS from Network.framework, HTTP/1.1 from `HTTPParser`, and after an upgrade, WebSocket frames.
/// Requests are answered strictly in order; the next starts only once the last response is written.
final class HTTPConnection: @unchecked Sendable {
    let id: UInt64
    private let connection: NWConnection
    private weak var server: RemoteServer?
    private lazy var parser = HTTPParser { [weak self] head in
        guard let self else { return RemoteServer.unauthenticatedBody }
        return headIn(head)
    }
    private var unfinished = 0
    private var queued: [HTTPRequest] = []
    static let maxQueued = 4
    static let maxQueuedBytes = 2 << 20
    private var queuedBytes = 0
    private var paused = false
    private var busy = false
    private var served = 0
    private var closing = false
    private var headTimer: DispatchWorkItem?
    private var bodyTimer: DispatchWorkItem?
    private var idleTimer: DispatchWorkItem?
    private(set) var lastActive = Date()
    private var peer: WebSocketPeer?
    private var ended = false
    /// Its last words are on their way out, and it closes itself once they have gone.
    private(set) var leaving = false
    /// Runs once the connection has closed, last words and all.
    var gone: (@Sendable () -> Void)?
    private var bytesIn = 0
    private var bytesOut = 0
    private let from: String
    /// The bare address behind it, for per-address limits. A tunnel stream's slot may be recorded only once its side
    /// is ready, after the accept, so a loopback peer is looked up again on first use.
    private var known: String
    private var loopback: UInt16?
    var source: String {
        if let port = loopback, let spliced = SplicedPeers.shared.take(port) { known = spliced.source }
        loopback = nil
        return known
    }
    private let opened = Date()
    private var secured = false

    var idle: Bool { !busy && queued.isEmpty && peer == nil && unfinished == 0 }

    init(id: UInt64, connection: NWConnection, server: RemoteServer, peer: String = "", source: String = "", loopback: UInt16? = nil) {
        self.id = id; self.connection = connection; self.server = server; from = peer; known = source; self.loopback = loopback
    }

    private func milliseconds(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    private var queue: DispatchQueue { server?.queue ?? .main }
    private var timeouts: RemoteServer.Timeouts { server?.timeouts ?? RemoteServer.Timeouts() }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                secured = true
                RemoteLog.shared("#\(id) TLS ok in \(milliseconds(since: opened)) ms from \(from)")
            case .waiting(let error):
                RemoteLog.shared("#\(id) TLS waiting after \(milliseconds(since: opened)) ms from \(from): \(error)")
            case .failed(let error):
                RemoteLog.shared("#\(id) \(secured ? "failed" : "TLS failed") after \(milliseconds(since: opened)) ms from \(from): \(error)")
                finish()
                gone?()
            case .cancelled:
                finish()
                gone?()
            default: break
            }
        }
        connection.start(queue: queue)
        armIdle()
        receive()
    }

    func cancel() { connection.cancel(); finish() }

    private func finish() {
        guard !ended else { return }
        ended = true
        RemoteLog.shared("#\(id) closed after \(milliseconds(since: opened)) ms, \(served) request\(served == 1 ? "" : "s"), "
                         + "\(Traffic.size(bytesOut)) out, \(Traffic.size(bytesIn)) in" + (secured ? "" : ", before TLS finished"))
        headTimer?.cancel(); bodyTimer?.cancel(); idleTimer?.cancel()
        server?.closed(id)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.bytesIn += data.count; self.received(data) }
            if let error, !self.ended {
                RemoteLog.shared("#\(self.id) \(self.secured ? "read failed" : "TLS failed") after \(self.milliseconds(since: self.opened)) ms from \(self.from): \(error)")
            }
            if complete || error != nil { self.cancel(); return }
            guard !self.ended else { return }
            if self.peer == nil, self.queued.count >= Self.maxQueued || self.queuedBytes >= Self.maxQueuedBytes { self.paused = true } else { self.receive() }
        }
    }

    private func resume() {
        guard paused, !ended else { return }
        paused = false
        receive()
    }

    private func received(_ data: Data) {
        lastActive = Date()
        if let peer { peer.received(data); return }
        guard !closing else { return }
        if headTimer == nil && !busy && unfinished == 0 { headTimer = cancel(after: timeouts.head) }
        for result in parser.feed(data) {
            switch result {
            case .success(let request):
                unfinished -= 1
                queued.append(request)
                queuedBytes += request.body.count
            case .failure(let error):
                RemoteLog.shared("#\(id) unreadable request: \(error.status) \(error.message)")
                queued.removeAll()
                queuedBytes = 0
                closing = true
                write(RemoteServer.error(error.status, .badRequest, error.message), close: true)
                return
            }
        }
        bodyTimer?.cancel()
        bodyTimer = unfinished > 0 ? cancel(after: timeouts.body) : nil
        next()
    }

    /// On the queue, from the parser: the head is in. Only an upload's clock changes, to one long enough for a
    /// photo over cellular; anything else still has to arrive whole within the head's time, so a stranger
    /// can't hold a connection by sending a byte now and then.
    private func headIn(_ head: HTTPRequest) -> Int? {
        unfinished += 1
        // Nil from the server means the parser's usual limit; no server, a stranger's.
        guard let server else { return RemoteServer.unauthenticatedBody }
        let limit = server.bodyLimit(head)
        if limit == RemoteServer.uploadBody || limit == RemoteServer.recordingBody {
            headTimer?.cancel()
            headTimer = cancel(after: timeouts.upload)
        }
        return limit
    }

    private func cancel(after seconds: TimeInterval) -> DispatchWorkItem {
        let timer = DispatchWorkItem { [weak self] in self?.cancel() }
        queue.asyncAfter(deadline: .now() + seconds, execute: timer)
        return timer
    }

    private func next() {
        guard !busy, !closing, !queued.isEmpty, let server else { return }
        let request = queued.removeFirst()
        queuedBytes -= request.body.count
        if queued.count < Self.maxQueued && queuedBytes < Self.maxQueuedBytes { resume() }
        busy = true
        headTimer?.cancel(); headTimer = nil
        idleTimer?.cancel()
        served += 1
        let started = Date(), line = "#\(id) \(request.method) \(RemoteLog.path(request))"
        server.handle(request, on: self) { [weak self] plain in
            guard let self else { return }
            let response = RemoteServer.compressed(plain, for: request)
            RemoteLog.shared("\(line) \(response.status) \(milliseconds(since: started)) ms"
                             + (response.body.isEmpty ? "" : ", \(Traffic.size(response.body.count))"))
            self.queue.async {
                guard self.peer == nil else { return }
                let close = !request.keepAlive || self.served >= RemoteServer.requestsPerConnection
                let sent = self.write(response, close: close)
                Traffic.shared.add(Traffic.key(method: request.method, path: request.path), count: 1, received: request.wireSize, sent: sent)
                self.busy = false
                if close { self.closing = true; return }
                self.armIdle()
                self.next()
            }
        }
    }

    private func armIdle() {
        idleTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.idle else { return }
            self.cancel()
        }
        idleTimer = timer
        queue.asyncAfter(deadline: .now() + timeouts.idle, execute: timer)
    }

    @discardableResult private func write(_ response: HTTPResponse, close: Bool) -> Int {
        var response = response
        server?.stamp(&response)
        let data = response.encoded(close: close)
        bytesOut += data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            if close { self?.cancel() }
        })
        return data.count
    }

    /// Writes the 101, then hands every later byte, including any already read, to the socket.
    func upgrade(_ response: HTTPResponse, to peer: WebSocketPeer, attach: () -> Void) {
        self.peer = peer
        busy = false
        idleTimer?.cancel(); headTimer?.cancel(); bodyTimer?.cancel()
        let head = response.encoded(close: false)
        bytesOut += head.count
        connection.send(content: head, completion: .contentProcessed { _ in })
        attach()
        let rest = parser.takeRemainder()
        if !rest.isEmpty { peer.received(rest) }
        resume()
    }

    func send(_ data: Data, done: @escaping @Sendable () -> Void) {
        bytesOut += data.count
        connection.send(content: data, completion: .contentProcessed { _ in done() })
    }

    func sendThenClose(_ data: Data) {
        leaving = true
        bytesOut += data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in self?.cancel() })
    }
}
