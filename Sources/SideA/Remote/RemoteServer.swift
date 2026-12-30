import Foundation
import Network
import Security
import SideACore

/// Side A's own TLS listener for Remote: one port for REST and both WebSockets, on the tailnet address (and the LAN
/// with Wi-Fi pairing). Like `IslandServer`, everything here runs on one serial queue.
final class RemoteServer: @unchecked Sendable {
    struct Caller: Sendable {
        let device: String?
        let connection: UInt64
        var source: String = ""
        var rejected = false
    }

    typealias Handler = @Sendable (HTTPRequest, Caller) async -> HTTPResponse

    enum ListenerState: Sendable, Equatable {
        case starting, ready, portInUse, failed(String)

        var failure: String? {
            switch self {
            case .starting, .ready: nil
            case .portInUse: "Port in use"
            case .failed(let why): why
            }
        }
    }

    static let maxConnections = 64
    static let requestsPerConnection = 1_000
    static let socketsPerDevice = 4

    struct Timeouts: Sendable {
        var head: TimeInterval = 10
        var body: TimeInterval = 30
        var upload: TimeInterval = 600
        var idle: TimeInterval = 30
    }

    var timeouts = Timeouts()

    let queue = DispatchQueue(label: "com.arnenoori.sidea.remote")
    let epoch: String
    private let identity: RemoteKeychain.Identity
    private let handler: Handler
    /// Called on the queue with each new WebSocket after its 101.
    var opened: (@Sendable (WebSocketPeer) -> Void)?
    var stateChanged: (@Sendable ([String: ListenerState]) -> Void)?
    var connectionClosed: (@Sendable (UInt64) -> Void)?
    var authenticated: (@Sendable (String) -> Void)?
    private var vouched: Set<String> = []
    var active: (@Sendable () -> Void)?
    private var lastActive = 0.0

    private var listeners: [String: SocketFront] = [:]
    private var inner: NWListener?
    private var innerPort: UInt16?
    private var tunnel = false
    private var portWaiters: [@Sendable (UInt16?) -> Void] = []
    private var states: [String: ListenerState] = [:]
    private(set) var port: UInt16 = 0
    private var hosts: Set<String> = []
    private var connections: [UInt64: HTTPConnection] = [:]
    private var sockets: [UInt64: WebSocketPeer] = [:]
    private var nextID: UInt64 = 0
    /// nil: the paired devices couldn't be read, so no token is accepted.
    private var devices: [(id: String, hash: Data)]? = []
    var macID = ""
    private var confirmKeys: [String: ConfirmGate.Keys] = [:]
    let replay = ConfirmGate.ReplayCache()
    private var strangers: [String: RemotePolicy.TokenBucket] = [:]
    private var unauthenticated = RemotePolicy.TokenBucket(rate: 1, burst: 40, now: 0)
    private var attempts = RemotePolicy.TokenBucket(rate: 1, burst: 10, now: 0)
    private var perDevice: [String: RemotePolicy.TokenBucket] = [:]
    private var answers: [String: RemotePolicy.TokenBucket] = [:]
    private let idempotency: IdempotencyStore
    /// The time requests are counted by. A test's can stand still, so a rate limit doesn't refill while a loaded Mac is slow.
    var clock: @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    /// Asked before each request whether what it would wait on is stuck; the app's own, or a test's.
    var watchdog = StallWatchdog.shared
    /// On the queue: the last greeting the main thread gave, for a paired phone that asks while it is stuck.
    var savedHello: (@Sendable () -> Hello?)?
    /// After a request that may have changed what the greeting says.
    var changed: (@Sendable () -> Void)?
    private var waitingForFirst: [String: [@Sendable () -> Void]] = [:]
    /// Monotonic pairing generation per device ID; bumped on same-ID replacement or revocation.
    private var deviceGenerations: [String: UInt64] = [:]
    private var trimmed = Date()
    /// The last few failures, for Copy Diagnostics. No tokens or hashes.
    private(set) var errors: [String] = []

    init(identity: RemoteKeychain.Identity, epoch: String, idempotency: IdempotencyStore = IdempotencyStore(url: nil), handler: @escaping Handler) {
        self.identity = identity; self.epoch = epoch; self.handler = handler; self.idempotency = idempotency
        unauthenticated = RemotePolicy.TokenBucket(rate: 1, burst: 40, now: Date().timeIntervalSince1970)
        strangers = [:]
        attempts = RemotePolicy.TokenBucket(rate: 1, burst: 10, now: Date().timeIntervalSince1970)
    }

    /// One line a minute of what moved, when anything did (`Traffic`): where the bytes go, as nothing else says.
    private var trafficTimer: DispatchSourceTimer?
    static let trafficEvery = 60

    private func logTraffic() {
        guard trafficTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(Self.trafficEvery), repeating: .seconds(Self.trafficEvery))
        timer.setEventHandler {
            if let line = Traffic.summary(Traffic.shared.drain(), seconds: Self.trafficEvery) { RemoteLog.shared(line) }
        }
        timer.resume()
        trafficTimer = timer
    }

    func serve(addresses: [String], port: UInt16, names: Set<String> = []) {
        queue.async { [self] in
            logTraffic()
            if port != self.port {
                for address in Array(listeners.keys) { stopListener(address) }
                self.port = port
            }
            hosts = Set(addresses.map { $0.lowercased() }).union(names.map { $0.lowercased() })
            for address in Array(listeners.keys) where !addresses.contains(address) { stopListener(address) }
            // One that failed has no listener left, only its state, which isn't about the port asked for now.
            for address in Array(states.keys) where !addresses.contains(address) { states[address] = nil }
            for address in addresses where listeners[address] == nil { startListener(address) }
            report()
        }
    }

    /// How long a phone's connection has to take the server's last words.
    static let lastWords: TimeInterval = 0.5

    /// A connection still taking its `goodbye` closes itself, within `lastWords`. `flush` waits for that, for an app about
    /// to exit, whose unsent bytes go with it.
    func stop(flush: Bool = false) {
        let gone = DispatchGroup()
        let fronts = queue.sync {
            let fronts = Array(listeners.values)
            trafficTimer?.cancel(); trafficTimer = nil
            tunnel = false
            for address in Array(listeners.keys) { stopListener(address) }
            stopInner()
            answerPortWaiters()
            for socket in sockets.values { socket.close(1001, "") }
            for connection in connections.values where !connection.leaving { connection.cancel() }
            let leaving = connections.values.filter(\.leaving)
            for connection in leaving {
                gone.enter()
                connection.gone = { [weak connection] in
                    connection?.gone = nil
                    gone.leave()
                }
            }
            if !leaving.isEmpty { queue.asyncAfter(deadline: .now() + Self.lastWords) { for connection in leaving { connection.cancel() } } }
            connections = [:]; sockets = [:]
            report()
            return fronts
        }
        guard flush else { return }
        let deadline = DispatchTime.now() + Self.lastWords
        _ = gone.wait(timeout: deadline)
        // Closed here isn't sent yet: the fronts still copy the last bytes to the phones' own sockets.
        while fronts.contains(where: { $0.open > 0 }), DispatchTime.now() < deadline { usleep(5_000) }
    }

    func setTunnel(_ on: Bool) {
        queue.async { [self] in
            tunnel = on
            if on && inner == nil { startInner() }
            if !on && listeners.isEmpty { stopInner(); answerPortWaiters() }
        }
    }

    /// The loopback port a tunnel stream splices to, asked per stream since the listener picks a new one if it restarts.
    /// nil when it can't listen. Called back on the queue.
    func tunnelPort(_ done: @escaping @Sendable (UInt16?) -> Void) {
        queue.async { [self] in
            guard tunnel else { return done(nil) }
            if let innerPort { return done(innerPort) }
            portWaiters.append(done)
            if inner == nil { startInner() }
        }
    }

    private func answerPortWaiters() {
        let waiters = portWaiters
        portWaiters = []
        for waiter in waiters { waiter(innerPort) }
    }

    private func startListener(_ address: String) {
        if inner == nil { startInner() }
        do {
            let front = try SocketFront(address: address, port: port, queue: queue) { [weak self] in self?.innerPort }
            listeners[address] = front
            // Port 0 takes the kernel's pick (tests do, so no other process can take it first): the Host check and any
            // other address use the port it gave.
            if port == 0 { port = front.port }
        } catch {
            return fail(address, Self.failure(error))
        }
        RemoteLog.shared("listening on \(address):\(port) (\(RemoteLog.network(address)))")
        states[address] = innerPort == nil ? .starting : .ready
    }

    private func startInner() {
        let tls = NWProtocolTLS.Options()
        guard let secIdentity = sec_identity_create(identity.identity) else { return failAll(.failed("Side A's security key can't be used for TLS.")) }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch { return failAll(.failed(error.localizedDescription)) }
        inner = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.inner === listener else { return }
            switch state {
            case .ready:
                self.innerPort = listener.port?.rawValue
                RemoteLog.shared("TLS listener ready on loopback port \(listener.port?.rawValue ?? 0)")
                for address in self.listeners.keys { self.states[address] = .ready }
                self.answerPortWaiters()
            case .failed(let error), .waiting(let error):
                RemoteLog.shared("TLS listener failed: \(error)")
                self.failAll(Self.failure(error))
            default: return
            }
            self.report()
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
    }

    private func stopInner() {
        inner?.cancel()
        inner = nil; innerPort = nil
    }

    /// The tunnel's flag stays set, so its next stream starts the listener again.
    private func failAll(_ failure: ListenerState) {
        stopInner()
        answerPortWaiters()
        for address in Array(listeners.keys) { fail(address, failure) }
    }

    private func stopListener(_ address: String) {
        if listeners[address] != nil { RemoteLog.shared("stopped listening on \(address):\(port)") }
        listeners.removeValue(forKey: address)?.cancel()
        states[address] = nil
        if listeners.isEmpty && !tunnel { stopInner() }
    }

    private func fail(_ address: String, _ failure: ListenerState) {
        listeners.removeValue(forKey: address)?.cancel()
        if listeners.isEmpty && !tunnel { stopInner() }
        states[address] = failure
        let message = failure.failure ?? ""
        note("Listening on \(address):\(port) failed: \(message)")
        RemoteLog.shared("listening on \(address):\(port) failed: \(message)")
        report()
    }

    private func report() { stateChanged?(states) }

    /// A taken port is its own state: the controller moves up a port on it.
    static func failure(_ error: Error) -> ListenerState {
        let code = (error as? POSIXError)?.code ?? (error as? NWError).flatMap { if case .posix(let code) = $0 { code } else { nil } }
        switch code {
        case .EADDRINUSE?: return .portInUse
        case .EADDRNOTAVAIL?: return .failed("The address isn't on this Mac any more")
        default: return .failed(error.localizedDescription)
        }
    }

    func setDevices(_ devices: [(id: String, hash: Data)]?, keys: [String: ConfirmGate.Keys] = [:]) {
        queue.async { [self] in
            // Unreadable isn't removed: a list that can't be read says nothing about who is on it.
            guard let devices else {
                self.devices = nil
                return
            }
            let old = Dictionary((self.devices ?? []).map { ($0.id, $0.hash) }, uniquingKeysWith: { a, _ in a })
            let replaced = Set(devices.filter { device in old[device.id].map { $0 != device.hash } ?? false }.map(\.id))
            self.devices = devices
            confirmKeys = keys
            let ids = Set(devices.map(\.id))
            vouched = vouched.filter { ids.contains($0) && !replaced.contains($0) }
            for socket in sockets.values where !ids.contains(socket.device) || replaced.contains(socket.device) {
                socket.close(4401, replaced.contains(socket.device) ? "replaced" : "revoked")
            }
            for id in replaced {
                deviceGenerations[id, default: 0] &+= 1
                idempotency.enqueueForget(device: id, generation: deviceGenerations[id, default: 0])
            }
            for id in Array(perDevice.keys) where !ids.contains(id) { perDevice[id] = nil; answers[id] = nil }
            previews = previews.filter { ids.contains($0.value.device) && !replaced.contains($0.value.device) }
        }
    }

    func revoke(_ device: String) {
        queue.async { [self] in
            devices?.removeAll { $0.id == device }
            deviceGenerations[device, default: 0] &+= 1
            vouched.remove(device)
            for socket in sockets.values where socket.device == device { socket.close(4401, "revoked") }
            idempotency.enqueueForget(device: device, generation: deviceGenerations[device, default: 0])
            previews = previews.filter { $0.value.device != device }
        }
    }

    /// Before a relaunch: whoever owns each socket says goodbye first (`bye`), then 1001 so the phone reconnects quietly.
    var farewell: (@Sendable (WebSocketPeer, String) -> Void)?

    struct Preview: Sendable, Equatable {
        let port: UInt16
        var pid: Int32? = nil
        let device: String
        let expires: Date
    }

    static let previewCookie = "sidea_preview"
    private var previews: [String: Preview] = [:]
    var proxy: (@Sendable (_ request: HTTPRequest, _ port: UInt16, _ target: String, _ cookie: String?) async -> HTTPResponse)?

    /// Credentials whose link was opened once already: after that only their cookie opens them, so a shared or
    /// copied link opens nothing in another browser.
    private var spentPreviews: Set<String> = []

    func setPreviews(_ next: [String: Preview]) {
        queue.async { [self] in
            previews = next
            spentPreviews.formIntersection(next.keys)
        }
    }

    private static func hasPreviewCookie(_ request: HTTPRequest, _ token: String) -> Bool {
        (request.headers["Cookie"] ?? "").split(separator: ";").contains { $0.trimmingCharacters(in: .whitespaces) == "\(previewCookie)=\(token)" }
    }

    /// `/v1/preview/<credential>/…`, or any path outside `/v1` that carries a live credential's cookie: a page's
    /// absolute links (`/assets/app.js`) land at the root.
    private func preview(_ request: HTTPRequest) -> (token: String, preview: Preview, target: String, byPath: Bool)? {
        guard let match = previewMatch(request), devices?.contains(where: { $0.id == match.preview.device }) == true else { return nil }
        return match
    }

    private func previewMatch(_ request: HTTPRequest) -> (token: String, preview: Preview, target: String, byPath: Bool)? {
        if request.path.count >= 3, request.path[0] == "v1", request.path[1] == "preview" {
            let token = request.path[2]
            let prefix = "/v1/preview/" + token
            guard let preview = previews[token], request.target.hasPrefix(prefix) else { return nil }
            let rest = String(request.target.dropFirst(prefix.count))
            return (token, preview, rest.isEmpty ? "/" : rest.hasPrefix("?") ? "/" + rest : rest, true)
        }
        guard request.path.first != "v1", let cookies = request.headers["Cookie"] else { return nil }
        for pair in cookies.split(separator: ";") {
            let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0] == Self.previewCookie, let preview = previews[parts[1]] {
                return (parts[1], preview, request.target, false)
            }
        }
        return nil
    }

    private func servePreview(_ request: HTTPRequest, _ match: (token: String, preview: Preview, target: String, byPath: Bool),
                              reply: @escaping @Sendable (HTTPResponse) -> Void) {
        let now = Date().timeIntervalSince1970
        switch RemotePolicy.checkPreview(request.headers, hosts: hosts, port: port) {
        case .host?: return reply(Self.error(421, .badHost, "This address isn't one of the Mac's own."))
        case .browser?: return reply(Self.error(403, .forbiddenOrigin, "Only the preview's own pages can use it."))
        case nil: break
        }
        guard match.preview.expires > Date(), !request.wantsUpgrade, let proxy else {
            return reply(Self.error(404, .notFound, "This preview has ended. Open it again from the session."))
        }
        if match.byPath, !Self.hasPreviewCookie(request, match.token) {
            guard spentPreviews.insert(match.token).inserted else {
                return reply(Self.error(404, .notFound, "This preview link was already opened. Open it again from the session."))
            }
        }
        let device = match.preview.device
        if let wait = perDevice[device, default: RemotePolicy.TokenBucket(rate: 20, burst: 60, now: now)].take(now: now) { return reply(Self.limited(wait)) }
        let cookie = match.byPath ? match.token : nil
        let preview = match.preview
        Task {
            if let pid = preview.pid, !PortOwner.listens(pid: pid, port: preview.port) {
                return reply(Self.error(404, .notFound, "The dev server behind this preview has stopped. Open it again from the session."))
            }
            let response = await proxy(request, preview.port, match.target, cookie)
            // Nothing answered: the link isn't spent, so the phone can try again once the dev server is up.
            if match.byPath, response.status == 502 { queue.async { [self] in spentPreviews.remove(match.token) } }
            reply(response)
        }
    }

    var beforeRecording: (@Sendable (HTTPRequest) -> Void)?

    /// Tells every phone connected now why the Mac is leaving, and closes its sockets.
    func goodbye(_ reason: String) {
        queue.sync {
            for socket in sockets.values {
                farewell?(socket, reason)
                socket.close(1001, reason)
            }
        }
    }

    var recentErrors: [String] { queue.sync { errors } }
    var listenerStates: [String: ListenerState] { queue.sync { states } }

    func note(_ error: String) {
        errors.append("\(Date().formatted(.iso8601)) \(error)")
        if errors.count > 20 { errors.removeFirst(errors.count - 20) }
    }

    private func accept(_ nw: NWConnection) {
        if connections.count >= Self.maxConnections {
            if let idle = connections.values.filter({ $0.idle }).min(by: { $0.lastActive < $1.lastActive }) {
                idle.cancel(); connections[idle.id] = nil
            } else {
                RemoteLog.shared("refused a connection: \(Self.maxConnections) open, none idle")
                nw.cancel(); return
            }
        }
        nextID += 1
        var peer = "\(nw.endpoint)", source = "", local: UInt16?
        if case .hostPort(let host, let port) = nw.endpoint {
            source = "\(host)"
            if let outside = SplicedPeers.shared.take(port.rawValue) { (peer, source) = outside } else { local = port.rawValue }
        }
        let connection = HTTPConnection(id: nextID, connection: nw, server: self, peer: peer, source: source, loopback: local)
        connections[nextID] = connection
        connection.start()
    }

    func closed(_ id: UInt64) {
        connections[id] = nil
        sockets[id]?.ended()
        sockets[id] = nil
        connectionClosed?(id)
    }

    /// A token arrived while the device list can't be read. It gets 503, so the phone keeps its pairing and asks again.
    var devicesUnavailable: (@Sendable () -> Void)?

    static let unauthenticatedBody = 64 << 10
    static let uploadBody = 20 << 20
    static let recordingBody = TranscribeRoute.largest

    func bodyLimit(_ head: HTTPRequest) -> Int? {
        if device(head) != nil {
            if Self.unrecorded(head) { return Self.recordingBody }
            return head.method == "POST" && head.path == ["v1", "uploads"] ? Self.uploadBody : nil
        }
        if preview(head) != nil { return nil }
        return Self.unauthenticatedBody
    }

    private func stranger(_ source: String, now: TimeInterval) -> TimeInterval? {
        if strangers.count > 512 { strangers = [:] }
        if let wait = strangers[RemotePolicy.budget(source), default: RemotePolicy.TokenBucket(rate: 10.0 / 60, burst: 5, lockout: 60, now: now)].take(now: now) { return wait }
        return unauthenticated.take(now: now)
    }

    private func device(_ request: HTTPRequest) -> String? {
        guard let value = request.headers["Authorization"], value.hasPrefix("Bearer "), let devices else { return nil }
        let token = String(value.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        guard token.hasPrefix(DeviceToken.prefix), token.count < 100 else { return nil }
        return DeviceToken.match(token, in: devices.map(\.hash)).map { devices[$0].id }
    }

    private static func open(_ request: HTTPRequest) -> Bool {
        let path = request.path
        if request.method == "GET" && path == ["v1", "hello"] { return true }
        if request.method == "POST" && path == ["v1", "pair"] { return true }
        return attempt(request)
    }

    /// A POST that changes nothing and whose answer must not be kept: dictation's words would sit in the idempotency
    /// records otherwise.
    static func unrecorded(_ request: HTTPRequest) -> Bool { request.method == "POST" && request.path == ["v1", "transcribe"] }

    private static func attempt(_ request: HTTPRequest) -> Bool {
        let path = request.path
        guard path.count >= 3, path[0] == "v1", path[1] == "pair" else { return false }
        return request.method == "POST" && path.count == 4 && path[3] == "wait" || request.method == "DELETE" && path.count == 3
    }

    private static func answering(_ request: HTTPRequest) -> Bool {
        [QueuedRoutes.answer, QueuedRoutes.reply, QueuedRoutes.interrupt].contains { $0.matches(method: request.method, components: request.path) }
    }

    /// Every request, in order: a preview's own path, then Host and Origin, rate limit, auth, `ping` and `busy`,
    /// idempotency, the route.
    func handle(_ request: HTTPRequest, on connection: HTTPConnection, reply: @escaping @Sendable (HTTPResponse) -> Void) {
        if let match = preview(request) { return servePreview(request, match, reply: reply) }
        let now = clock()
        switch RemotePolicy.check(request.headers, hosts: hosts, port: port) {
        case .host?: return reply(Self.error(421, .badHost, "This address isn't one of the Mac's own."))
        case .browser?: return reply(Self.error(403, .forbiddenOrigin, "Browsers can't use Side A Remote."))
        case nil: break
        }
        let presented = request.headers["Authorization"]?.hasPrefix("Bearer ") == true
        if presented, devices == nil, request.path != ["v1", "pair"], !Self.attempt(request) {
            devicesUnavailable?()
            return reply(Self.error(503, .notReady, "Side A can't read its paired devices right now.", retryAfter: 5))
        }
        let device = device(request)
        if let device, vouched.insert(device).inserted { authenticated?(device) }
        if device != nil, now - lastActive >= 60 { lastActive = now; active?() }
        let open = Self.open(request)
        if device == nil {
            if Self.attempt(request) {
                if let wait = attempts.take(now: now) { return reply(Self.limited(wait)) }
            } else if let wait = stranger(connection.source, now: now) { return reply(Self.limited(wait)) }
            guard open else {
                var response = Self.error(401, .unauthorized, "This device isn't paired with Side A. Pair it again.")
                response.headers.add("WWW-Authenticate", "Bearer")
                return reply(response)
            }
        } else if let device {
            if let wait = perDevice[device, default: RemotePolicy.TokenBucket(rate: 20, burst: 60, now: now)].take(now: now) { return reply(Self.limited(wait)) }
            if Self.answering(request), let wait = answers[device, default: RemotePolicy.TokenBucket(rate: 0.5, burst: 30, now: now)].take(now: now) {
                return reply(Self.limited(wait))
            }
        }
        if device != nil, !open, let build = RemotePolicy.clientBuild(request.headers["X-SideA-Client"]), build < RemotePolicy.minClientBuild {
            return reply(Self.error(426, .upgradeClient, "Update Side A Remote to use it with this Mac."))
        }
        if let answer = answeredHere(request, device: device) { return reply(answer) }
        let caller = Caller(device: device, connection: connection.id, source: connection.source, rejected: device == nil && presented)
        if request.path.count >= 2, request.path[0] == "v1", request.path[1] == "ws" {
            guard let device else { return reply(Self.error(401, .unauthorized, "This device isn't paired with Side A. Pair it again.")) }
            if request.path.count == 4, request.path[2] == "term",
               let refusal = Self.confirm(request.headers[ConfirmSignature.header], macID: macID, device: device, purpose: .terminal,
                                          subject: ConfirmMessage.subject(terminal: request.path[3]), needs: .biometric,
                                          keys: confirmKeys[device] ?? ConfirmGate.Keys(confirm: nil, unlock: nil), replay: replay) {
                return reply(refusal)
            }
            if request.path.count >= 3, request.path[2] == "screen",
               let refusal = Self.confirm(request.headers[ConfirmSignature.header], macID: macID, device: device, purpose: .screen,
                                          subject: request.path.count == 4 ? ConfirmMessage.subject(screen: ScreenMode(rawValue: request.path[3])) : "",
                                          needs: .biometric, keys: confirmKeys[device] ?? ConfirmGate.Keys(confirm: nil, unlock: nil), replay: replay) {
                return reply(refusal)
            }
            return upgrade(request, device: device, on: connection, reply: reply)
        }
        if (request.method == "POST" || request.method == "DELETE"), !open, !Self.unrecorded(request), let device {
            guard let key = request.headers["Idempotency-Key"], !key.isEmpty, key.count <= IdempotencyStore.maxKey else {
                return reply(Self.error(400, .missingIdempotencyKey, "Send an Idempotency-Key."))
            }
            return idempotent(request, device: device, key: key, caller: caller, reply: reply)
        }
        run(request, caller, reply)
    }

    /// Nil when the request carries a signature for at least `needs`; otherwise the 401 to answer with. Off the queue only.
    /// `unsigned` is said in place of the usual line to a device that has keys and sent no signature.
    func confirm(_ request: HTTPRequest, device: String, purpose: ConfirmPurpose, subject: String, needs: ConfirmProof, unsigned: String? = nil) -> HTTPResponse? {
        guard needs > .none else { return nil }
        let keys = queue.sync { confirmKeys[device] } ?? ConfirmGate.Keys(confirm: nil, unlock: nil)
        return Self.confirm(request.headers[ConfirmSignature.header], macID: macID, device: device, purpose: purpose, subject: subject,
                            needs: needs, keys: keys, replay: replay, unsigned: unsigned)
    }

    static func confirm(_ header: String?, macID: String, device: String, purpose: ConfirmPurpose, subject: String, needs: ConfirmProof,
                        keys: ConfirmGate.Keys, replay: ConfirmGate.ReplayCache, unsigned: String? = nil) -> HTTPResponse? {
        guard needs > .none else { return nil }
        var details = APIError.confirmDetails(level: needs.level ?? .unlock, pairAgain: keys.isEmpty)
        let what = needs == .biometric ? "Confirm with Face ID or Touch ID." : "Unlock this device to do this."
        switch ConfirmGate.verify(header, macID: macID, deviceID: device, purpose: purpose, subject: subject, keys: keys, replay: replay) {
        case .success(let level) where level >= needs: return nil
        case .success, .failure(.missing):
            return error(401, .confirmRequired, keys.isEmpty ? "Pair this device again to do this from it." : header == nil ? unsigned ?? what : what, details: details)
        case .failure(let failure):
            details["reason"] = failure.rawValue
            return error(401, .confirmInvalid, what, details: details)
        }
    }

    private func run(_ request: HTTPRequest, _ caller: Caller, _ reply: @escaping @Sendable (HTTPResponse) -> Void) {
        let handler = handler, reply = untilStalled(request, device: caller.device, reply)
        Task { reply(await handler(request, caller)) }
    }

    private func idempotent(_ request: HTTPRequest, device: String, key: String, caller: Caller, reply: @escaping @Sendable (HTTPResponse) -> Void) {
        let generation = deviceGenerations[device, default: 0]
        let waitingKey = "\(device)\n\(generation)\n\(key)"
        // Register ownership before awaiting SQLite: a fast finish must not overtake a duplicate's begin.
        if waitingForFirst[waitingKey] != nil {
            waitingForFirst[waitingKey, default: []].append { [weak self] in
                guard let self else { return }
                guard self.deviceGenerations[device, default: 0] == generation else {
                    reply(Self.error(401, .unauthorized, "This device was revoked or replaced."))
                    return
                }
                self.idempotent(request, device: device, key: key, caller: caller, reply: reply)
            }
            return
        }
        waitingForFirst[waitingKey] = []
        let now = Date().timeIntervalSince1970
        let trim = now - trimmed.timeIntervalSince1970 > 3_600
        if trim { trimmed = Date() }
        Task {
            if trim { await idempotency.trim(now: now) }
            let lookup = await idempotency.begin(device: device, key: key, method: request.method, path: request.target, body: request.body, now: now, generation: generation)
            self.queue.async { [self] in
                guard self.deviceGenerations[device, default: 0] == generation else {
                    complete(Self.error(401, .unauthorized, "This device was revoked or replaced."), key: waitingKey, reply: reply)
                    return
                }
                switch lookup {
                case .replay(let status, let contentType, let body):
                    var response = HTTPResponse(status: status, body: body)
                    if let contentType { response.headers.add("Content-Type", contentType) }
                    response.headers.add("Idempotent-Replay", "true")
                    complete(response, key: waitingKey, reply: reply)
                case .mismatch:
                    complete(Self.error(422, .idempotencyMismatch, "This Idempotency-Key was used with another request."), key: waitingKey, reply: reply)
                case .unknown, .running:
                    complete(Self.error(409, .outcomeUnknown, "Side A quit before it could say whether this reached the Mac."), key: waitingKey, reply: reply)
                case .unavailable:
                    note("idempotency record couldn't be written")
                    complete(Self.error(503, .notReady, "Side A couldn't record this request, so it didn't run."), key: waitingKey, reply: reply)
                case .run:
                    let handler = handler, changed = changed
                    Task {
                        let response = await handler(request, caller)
                        // Not waited for: the answer mustn't hang on a main thread that stops now.
                        changed?()
                        self.queue.async { [self] in
                            guard self.deviceGenerations[device, default: 0] == generation else {
                                self.complete(response, key: waitingKey, reply: reply)
                                return
                            }
                            beforeRecording?(request)
                            Task {
                                await idempotency.finish(device: device, key: key, status: response.status, contentType: response.headers["Content-Type"], body: response.body, generation: generation)
                                self.queue.async { self.complete(response, key: waitingKey, reply: reply) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func complete(_ response: HTTPResponse, key: String, reply: @Sendable (HTTPResponse) -> Void) {
        let waiters = waitingForFirst.removeValue(forKey: key) ?? []
        reply(response)
        for waiter in waiters { waiter() }
    }

    private func upgrade(_ request: HTTPRequest, device: String, on connection: HTTPConnection, reply: @escaping @Sendable (HTTPResponse) -> Void) {
        switch WebSocketCodec.handshake(request) {
        case .failure(let error): return reply(Self.error(error.status, .badRequest, error.message))
        case .success(let response):
            let existing = sockets.values.filter { $0.device == device }
            if existing.count >= Self.socketsPerDevice,
               let stale = existing.filter({ $0.path == request.path }).min(by: { $0.id < $1.id }) ?? existing.min(by: { $0.id < $1.id }) {
                RemoteLog.shared("#\(stale.id) WebSocket evicted for new \(RemoteLog.path(request)) device \(device.prefix(6))")
                sockets.removeValue(forKey: stale.id)
                stale.close(4009, "replaced")
            }
            let peer = WebSocketPeer(id: connection.id, device: device, path: request.path, connection: connection)
            peer.source = connection.source
            sockets[connection.id] = peer
            RemoteLog.shared("#\(connection.id) WebSocket open \(RemoteLog.path(request)) device \(device.prefix(6))")
            // The 101 goes out before the owner attaches, which may refuse at once (a close frame), and the owner is attached
            // before any frame that came in the same packet as the upgrade is handed over.
            connection.upgrade(response, to: peer) { [weak self] in
                self?.opened?(peer)
                peer.startKeepalive(on: self?.queue ?? .main)
            }
        }
    }

    /// A JSON body over a kilobyte, gzipped for a client that said it takes gzip. The ETag stays the plain body's.
    static func compressed(_ response: HTTPResponse, for request: HTTPRequest) -> HTTPResponse {
        #if canImport(Compression)
        guard response.status == 200, response.body.count >= Gzip.threshold, request.headers.tokens("Accept-Encoding").contains("gzip"),
              response.headers["Content-Type"] == "application/json", response.headers["Content-Encoding"] == nil,
              let packed = Gzip.compress(response.body), packed.count < response.body.count else { return response }
        var out = HTTPResponse(status: 200, headers: response.headers, body: packed)
        out.headers.add("Content-Encoding", "gzip")
        out.headers.add("Vary", "Accept-Encoding")
        return out
        #else
        return response
        #endif
    }

    func stamp(_ response: inout HTTPResponse) {
        response.headers.add("X-SideA-Protocol", "1")
        response.headers.add("X-SideA-Epoch", epoch)
        response.headers.add("Cache-Control", response.headers["Cache-Control"] ?? "no-store")
    }

    static func error(_ status: Int, _ code: ErrorCode, _ message: String, details: [String: String]? = nil, retryAfter: Int? = nil) -> HTTPResponse {
        var error: [String: Any] = ["code": code.rawValue, "message": message, "retryable": status == 429 || status == 503 || code == .inProgress]
        if let details { error["details"] = details }
        let body = (try? JSONSerialization.data(withJSONObject: ["error": error], options: [.sortedKeys])) ?? Data()
        var response = HTTPResponse.json(status, body)
        if let retryAfter { response.headers.add("Retry-After", String(retryAfter)) }
        return response
    }

    private static func limited(_ wait: TimeInterval) -> HTTPResponse {
        error(429, .rateLimited, "Too many requests. Try again shortly.", retryAfter: max(1, Int(wait.rounded(.up))))
    }
}
