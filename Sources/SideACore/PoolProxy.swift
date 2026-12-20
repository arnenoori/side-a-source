#if canImport(Network)
import Foundation
import Network

@MainActor public protocol PoolDecisions: AnyObject {
    func poolAccount(_ provider: AgentProvider, session: String?, excluding: Set<String>) -> String?
    /// `refused`: the token the service just turned down, so renew it unless a session already did.
    func poolToken(_ account: String, refused: PoolCredential?) async throws -> PoolCredential
    func poolTokenFailed(_ account: String, _ error: any Error)
    func poolAnswered(_ account: String, status: Int, headers: HTTPHeaders)
    /// A request the pool answered itself, with no account's reply.
    /// `session`: the conversation, when the refusal was every account being out.
    func poolRefused(_ provider: AgentProvider?, session: String?, status: Int, message: String)
    /// What `GET /side-a/health` reports to a Mac using this pool.
    func poolHealthReport() -> [String: Int]
}

public struct PoolCredential: Equatable, Sendable {
    public let token: String
    /// Codex's ChatGPT workspace, sent as chatgpt-account-id.
    public var accountID: String?
    public init(token: String, accountID: String? = nil) { self.token = token; self.accountID = accountID }
}

/// One service the pool serves: where its requests go and how its client is told apart.
public struct PoolService: Sendable {
    public let provider: AgentProvider
    public let base: URL
    public let prefix: String
    public let client: String
    public let admits: @Sendable (HTTPHeaders) -> Bool
    public let session: @Sendable (HTTPHeaders, Data) -> String?

    public init(provider: AgentProvider, base: URL, prefix: String, client: String, admits: @escaping @Sendable (HTTPHeaders) -> Bool,
                session: @escaping @Sendable (HTTPHeaders, Data) -> String?) {
        self.provider = provider; self.base = base; self.prefix = prefix; self.client = client; self.admits = admits; self.session = session
    }

    public static let claude = PoolService(provider: .claude, base: URL(string: "https://api.anthropic.com")!, prefix: "/v1/", client: "Claude Code",
                                    admits: Pool.fromClaudeCode, session: Pool.session)
    public static let codex = PoolService(provider: .codex, base: URL(string: "https://chatgpt.com/backend-api")!, prefix: "/codex/", client: "Codex",
                                   admits: Pool.fromCodex, session: { headers, _ in Pool.codexSession(headers) })
}

/// Who may use a listener: its key, and for a shared one, which peers.
public struct PoolGate: Sendable {
    public let key: String
    public let admit: (@Sendable (String) async -> Bool)?
    /// The real peer of a connection that reached the listener through a splice, by its loopback port: the one the
    /// splice recorded, never the loopback relay. Nil for a listener clients reach directly.
    public var peer: (@Sendable (UInt16) -> String?)?
    public var patience: TimeInterval = PoolProxy.requestTime

    public init(key: String, admit: (@Sendable (String) async -> Bool)?, peer: (@Sendable (UInt16) -> String?)? = nil,
                patience: TimeInterval = PoolProxy.requestTime) {
        self.key = key; self.admit = admit; self.peer = peer; self.patience = patience
    }
}

/// What carries a shared pool's outside connections to its loopback listener.
public protocol PoolFront: AnyObject, Sendable {
    var port: UInt16 { get }
    func cancel()
}

public final class PoolProxy: @unchecked Sendable {
    public static let preferredPort: UInt16 = 47317
    public static let bodyLimit = 40 << 20
    /// What a caller without the key may send: its refusal needs nothing more.
    public static let strangerBody = 64 << 10
    /// 40 MiB at about 3 Mbit/s.
    public static let requestTime: TimeInterval = 120
    static let dropped: Set<String> = ["host", "authorization", "x-api-key", "connection", "content-length", "accept-encoding",
                                       "transfer-encoding", "keep-alive", "proxy-authorization", "proxy-connection", "te", "upgrade",
                                       "chatgpt-account-id"]

    public let key: String
    private let services: [PoolService]
    private let queue = DispatchQueue(label: "sidea.pool")
    private var listener: NWListener?
    private var shared: (front: any PoolFront, inner: NWListener)?
    private weak var decisions: (any PoolDecisions)?
    private let upstream = PoolUpstream()
    private let session: URLSession

    /// How long a request waits for this Mac's network to come back before its client is told. A Wi-Fi roam or a wake
    /// from sleep takes seconds, and a turn that fails on one stops the session.
    public var patience: TimeInterval = 90

    private let servingLock = NSLock()
    private var serving = 0
    private var draining = false
    private var stopping = false
    private var invalidated = false
    /// Set once the service turns a gzip body down; every request after goes plain until this process ends.
    private var plainOnly = false
    /// Requests being answered right now, streams included; a relaunch would cut them off.
    public var inFlight: Int { servingLock.withLock { serving } }
    public var isDraining: Bool { servingLock.withLock { draining } }

    /// Stops accepting new requests while allowing in-flight streams to finish before an update relaunch.
    public func beginDrain() { servingLock.withLock { draining = true } }

    /// Resumes accepting requests if a quiet update aborts before termination.
    public func cancelDrain() { servingLock.withLock { draining = false } }

    /// Waits up to `timeout` seconds for all in-flight pool requests to complete.
    public func waitForDrain(timeout: TimeInterval) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while inFlight > 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return inFlight == 0
    }

    public init(key: String, decisions: any PoolDecisions, services: [PoolService] = [.claude, .codex]) {
        self.key = key
        self.services = services
        self.decisions = decisions
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 3600
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: upstream, delegateQueue: nil)
    }

    /// A fixed port, so sessions started before an update reach the relaunched app. `exactly`: fail rather than take
    /// another port when it's in use.
    public func start(port preferred: UInt16 = PoolProxy.preferredPort, exactly: Bool = false) async throws -> UInt16 {
        let gate = PoolGate(key: key, admit: nil)
        let port = try await { () async throws -> (NWListener, UInt16) in
            do { return try await listen(.ipv4(.loopback), NWEndpoint.Port(rawValue: preferred)!, gate) } catch {
                if exactly { throw error }
                return try await listen(.ipv4(.loopback), .any, gate)
            }
        }()
        listener = port.0
        return port.1
    }

    /// Also serves the connections `front` carries to a loopback listener, behind `gate`, which names their real peers.
    public func share(gate: PoolGate, front: (_ queue: DispatchQueue, _ innerPort: UInt16) throws -> any PoolFront) async throws -> UInt16 {
        unshare()
        let (inner, innerPort) = try await listen(.ipv4(.loopback), .any, gate)
        do {
            let front = try front(queue, innerPort)
            shared = (front, inner)
            return front.port
        } catch {
            inner.cancel()
            throw error
        }
    }

    public var isShared: Bool { shared != nil }

    public func unshare() {
        shared?.front.cancel()
        shared?.inner.cancel()
        shared = nil
    }

    /// Replies already streaming finish; nothing new is accepted. The session is let go only once the last request is
    /// done: one between retries still opens tasks on it, and a task on an invalidated session aborts the process.
    public func stop() {
        unshare()
        listener?.cancel()
        listener = nil
        if servingLock.withLock({ stopping = true; return closable() }) { session.finishTasksAndInvalidate() }
    }

    /// Under `servingLock`.
    private func closable() -> Bool {
        guard stopping, serving == 0, !invalidated else { return false }
        invalidated = true
        return true
    }

    private func listen(_ host: NWEndpoint.Host, _ port: NWEndpoint.Port, _ gate: PoolGate) async throws -> (NWListener, UInt16) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: port)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, gate) }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run { continuation.resume(returning: (listener, listener.port?.rawValue ?? port.rawValue)) }
                case .failed(let error), .waiting(let error):
                    // Waiting would never end for a loopback listener: the start would stay "Starting…" for good.
                    listener.cancel()
                    once.run { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection, _ gate: PoolGate) {
        let key = gate.key
        let client = PoolClient(connection: connection, queue: queue, patience: gate.patience) { head in
            Self.authorized(head, key: key) ? Self.bodyLimit : Self.strangerBody
        }
        var peer = ""
        if case .hostPort(let host, let port) = connection.endpoint {
            peer = gate.peer.map { $0(port.rawValue) ?? "" } ?? "\(host)".components(separatedBy: "%").first ?? ""
        }
        client.onRequest = { [weak self, weak client] request in
            guard let self, let client else { return }
            let task = Task { await self.serve(request, to: client, key: gate.key) }
            client.onClose = { task.cancel() }
        }
        guard let admit = gate.admit else { return client.start() }
        // Asked before a byte is read: someone else on the tailnet gets no buffer here at all.
        client.start(reading: false)
        Task { [peer] in
            guard await admit(peer) else { return client.fail(403, "permission_error", "This Mac's pool is only shared with your own devices on Tailscale.") }
            client.read()
        }
    }

    private static func authorized(_ request: HTTPRequest, key: String) -> Bool {
        let bearer = request.headers["Authorization"].map { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : $0 }
        return [bearer, request.headers["x-api-key"]].contains { $0.map { Self.equal($0, key) } ?? false }
    }

    private static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func serve(_ request: HTTPRequest, to client: PoolClient, key: String) async {
        // A connection accepted before stop can still finish its request after the session was let go.
        guard servingLock.withLock({ () -> Bool in
            guard !invalidated, !draining else { return false }
            serving += 1
            return true
        }) else { return client.fail(503, "overloaded_error", "Side A's pool is restarting.", retry: true) }
        defer {
            if servingLock.withLock({ serving -= 1; return closable() }) { session.finishTasksAndInvalidate() }
        }
        let service = services.first { request.target.hasPrefix($0.prefix) }
        let refuse = { [weak self] (status: Int, type: String, message: String) async in
            await self?.decisions?.poolRefused(service?.provider, session: nil, status: status, message: message)
            client.fail(status, type, message)
        }
        guard Self.authorized(request, key: key) else { return client.fail(401, "authentication_error", "Side A's pool key is missing or wrong.") }
        if request.method == "GET", request.target == "/side-a/health" {
            let health = await decisions?.poolHealthReport() ?? [:]
            return client.reply(HTTPResponse.json(200, (try? JSONSerialization.data(withJSONObject: health)) ?? Data("{}".utf8)))
        }
        guard let service else { return await refuse(404, "not_found_error", "Side A's pool only forwards Claude Code's and Codex's API routes.") }
        guard service.admits(request.headers) else {
            return await refuse(403, "permission_error", "Side A's pool only serves \(service.client).")
        }
        guard let url = Pool.upstream(request.target, base: service.base, prefix: service.prefix) else {
            return await refuse(404, "not_found_error", "Side A's pool only forwards \(service.client)'s API routes.")
        }
        let conversation = service.session(request.headers, request.body)
        var excluded: Set<String> = []
        while !Task.isCancelled, let account = await decisions?.poolAccount(service.provider, session: conversation, excluding: excluded) {
            excluded.insert(account)
            do {
                var credential = try await token(account, refused: nil)
                var answer = try await reach(request, to: url, as: service.provider, credential)
                if answer.response.statusCode == 401 {
                    answer.cancel()
                    let renewed = try await self.token(account, refused: credential)
                    if renewed != credential {
                        credential = renewed
                        answer = try await reach(request, to: url, as: service.provider, credential)
                    }
                }
                let headers = Self.headers(answer.response)
                await decisions?.poolAnswered(account, status: answer.response.statusCode, headers: headers)
                if [401, 403, 429].contains(answer.response.statusCode) { answer.cancel(); continue }
                await client.stream(status: answer.response.statusCode, headers: headers, answer)
                return
            } catch let error as PoolTokenError {
                await decisions?.poolTokenFailed(account, error.underlying)
                // Every other account would fail the same way, and "all at their limit" would be untrue.
                guard Self.networkAway(error.underlying) else { continue }
                let message = "Side A couldn't renew a login while this Mac was offline: \(error.underlying.localizedDescription)"
                await decisions?.poolRefused(service.provider, session: nil, status: 502, message: message)
                return client.fail(502, "api_error", message, retry: true)
            } catch where Self.cancelled(error) {
                return client.close()
            } catch {
                let host = service.provider == .claude ? "Anthropic" : "OpenAI"
                let message = "Side A couldn't reach \(host): \(error.localizedDescription)"
                await decisions?.poolRefused(service.provider, session: nil, status: 502, message: message)
                // Talking to the service itself, the client would retry a dropped connection or a timeout too: its call.
                return client.fail(502, "api_error", message, retry: Self.unsent(error) || Self.cutOff(error))
            }
        }
        if Task.isCancelled { return client.close() }
        let message = "Every \(service.provider.title) account in Side A's pool is at its limit or needs a sign-in."
        await decisions?.poolRefused(service.provider, session: conversation, status: 429, message: message)
        client.fail(429, "rate_limit_error", message)
    }

    private struct PoolTokenError: Error { let underlying: any Error }

    private func token(_ account: String, refused: PoolCredential?) async throws -> PoolCredential {
        guard let decisions else { throw CancellationError() }
        do { return try await decisions.poolToken(account, refused: refused) } catch { throw PoolTokenError(underlying: error) }
    }

    /// `send`, tried again while the network is away, for as long as `patience`. A client that hangs up ends the wait.
    private func reach(_ request: HTTPRequest, to url: URL, as provider: AgentProvider, _ credential: PoolCredential) async throws -> PoolAnswer {
        let deadline = Date().addingTimeInterval(patience)
        var pause = 0.5
        var resent = !Self.resends(request.target, method: request.method)
        while true {
            do {
                return try await send(request, to: url, as: provider, credential)
            } catch where Self.unsent(error) && Date().addingTimeInterval(pause) < deadline {
                try await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 5)
            } catch let error as URLError where error.code == .networkConnectionLost && !resent {
                // Usually a kept connection the server had closed. The server may have had it all the same, so a resend can
                // bill a turn twice; that's the price of not failing a conversation for it, and only these routes pay it.
                resent = true
                try await Task.sleep(for: .seconds(0.5))
            }
        }
    }

    private static func cancelled(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func send(_ request: HTTPRequest, to url: URL, as provider: AgentProvider, _ credential: PoolCredential) async throws -> PoolAnswer {
        var outgoing = URLRequest(url: url)
        outgoing.httpMethod = request.method
        let body = url.path == "/v1/messages" ? Pool.hourLongCache(request.body) : request.body
        let packed = servingLock.withLock { plainOnly } ? nil : Self.squeezed(body, as: provider, headers: request.headers)
        outgoing.httpBody = body.isEmpty ? nil : packed ?? body
        var betas: [String] = []
        for (name, value) in request.headers.fields where !Self.dropped.contains(name.lowercased()) {
            if provider == .claude, name.lowercased() == "anthropic-beta" { betas += value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } } else {
                outgoing.addValue(value, forHTTPHeaderField: name)
            }
        }
        if provider == .claude {
            // A subscription login is only accepted with the OAuth beta, which Claude Code sends only with its own login.
            if !betas.contains("oauth-2025-04-20") { betas.append("oauth-2025-04-20") }
            outgoing.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
        }
        if let workspace = credential.accountID { outgoing.setValue(workspace, forHTTPHeaderField: "chatgpt-account-id") }
        outgoing.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        outgoing.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if packed != nil { outgoing.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }
        let answer = try await upstream.send(outgoing, on: session)
        let http = answer.response
        guard packed != nil, [400, 415].contains(http.statusCode) else { return answer }
        let read = try await Self.drained(answer)
        guard Self.refusedEncoding(http.statusCode, read.held) else { return read }
        servingLock.withLock { plainOnly = true }
        return try await send(request, to: url, as: provider, credential)
    }

    private static func headers(_ response: HTTPURLResponse) -> HTTPHeaders {
        HTTPHeaders(response.allHeaderFields.compactMap { name, value in
            guard let name = name as? String, !dropped.contains(name.lowercased()), name.lowercased() != "content-encoding" else { return nil }
            return (name, "\(value)")
        })
    }
}

private final class PoolClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var parser: HTTPParser
    private let patience: TimeInterval
    private var started = false
    private var ended = false
    var onRequest: ((HTTPRequest) -> Void)?
    var onClose: (() -> Void)?

    init(connection: NWConnection, queue: DispatchQueue, patience: TimeInterval, bodyLimit: @escaping @Sendable (HTTPRequest) -> Int?) {
        self.connection = connection
        self.queue = queue
        self.patience = patience
        parser = HTTPParser(bodyLimit: bodyLimit)
    }

    func start(reading: Bool = true) {
        // Holds the client until the connection ends; finish() lets go.
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: self.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + patience) { [weak self] in
            guard let self, !self.started, !self.ended else { return }
            self.fail(408, "invalid_request_error", "The request took too long to arrive.")
        }
        if reading { receive() }
    }

    func read() { queue.async { self.receive() } }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            if let data, !data.isEmpty {
                for result in self.parser.feed(data) {
                    switch result {
                    case .success(let request) where !self.started:
                        self.started = true
                        self.onRequest?(request)
                    case .failure(let problem): self.fail(problem.status, "invalid_request_error", problem.message)
                    default: break
                    }
                }
            }
            // Kept reading after the request too: a hang-up (Esc in Claude Code) ends the connection and so the upstream call.
            if complete || error != nil { self.connection.cancel() } else { self.receive() }
        }
    }

    func stream(status: Int, headers: HTTPHeaders, _ answer: PoolAnswer) async {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reason(status))\r\n"
        for (name, value) in headers.fields { head += "\(name): \(value)\r\n" }
        head += "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        write(Data(head.utf8))
        if !answer.held.isEmpty { write(Self.framed(answer.held)) }
        do {
            if let chunks = answer.chunks {
                for try await chunk in chunks { write(Self.framed(chunk)) }
            }
            try Task.checkCancellation()
            write(Data("0\r\n\r\n".utf8))
        } catch {}
        close()
    }

    func reply(_ response: HTTPResponse) {
        write(response.encoded(close: true))
        close()
    }

    func fail(_ status: Int, _ type: String, _ message: String, retry: Bool = false) {
        let body = (try? JSONSerialization.data(withJSONObject: ["type": "error", "error": ["type": type, "message": message]])) ?? Data()
        var response = HTTPResponse.json(status, body)
        response.headers.add("x-should-retry", retry ? "true" : "false")
        write(response.encoded(close: true))
        close()
    }

    private static func framed(_ data: Data) -> Data {
        let length = String(data.count, radix: 16).utf8
        let crlf = "\r\n".utf8
        var framed = Data(capacity: length.count + data.count + 4)
        framed.append(contentsOf: length)
        framed.append(contentsOf: crlf)
        framed.append(data)
        framed.append(contentsOf: crlf)
        return framed
    }

    private func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func close() {
        connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.connection.cancel() })
    }

    private func finish() {
        guard !ended else { return }
        ended = true
        connection.stateUpdateHandler = nil
        onClose?()
        onClose = nil
        onRequest = nil
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        body()
    }
}
#endif
