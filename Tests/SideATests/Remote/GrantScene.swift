import CryptoKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// One session that runs without asking, a call on it and the reply route, for the hands-free grant's tests: the start's
/// Face ID signature, what the broker proposes under it, and the reply route lifting Face ID only for the hands-free
/// proposal waiting on this phone's live call. With `island`, the Mac's hook server runs too, so a follow-up the reply
/// queues can be handed to a Stop hook.
@MainActor
final class GrantScene {
    let store: AccountStore
    let unlocked = P256.Signing.PrivateKey(), faceID = P256.Signing.PrivateKey()
    let live: FakeLive
    let desk = CallDesk()
    let suite = "handsfree-\(UUID().uuidString)"
    var broker: CallBroker { store.remote.calls }
    /// The call's audio clock, in ms: each line the caller or the voice says is placed after the last.
    private(set) var clock = 1_000
    /// The broker's monotonic clock, in seconds, which the tests move by hand.
    var uptime: Double = 1_000
    private var hooks: [String: Int32] = [:]
    /// The session's row as the Mac's live list has it.
    private var row: [String: Any] = [:]

    /// One session, as both the reply route and the broker read it. `hosted`: the Side A pane it runs in.
    init(mode: PermissionMode? = .bypassPermissions, status: String = "idle", island: Bool = false, hosted: String? = nil) async throws {
        store = AccountStore.forTest()
        if island {
            store.island.keepsFinished = { true }
            store.island.start()
            store.island.installed[.claude] = true
        }
        live = try FakeLive()
        guard let defaults = UserDefaults(suiteName: suite) else { throw NoDefaults() }
        let base = try await live.base()
        let keys = ConfirmGate.Keys(confirm: faceID.publicKey.x963Representation.base64URL, unlock: unlocked.publicKey.x963Representation.base64URL)
        let replay = ConfirmGate.ReplayCache()
        let between = between
        store.remote.confirmCheck = { request, device, purpose, subject, needs in
            between.run()
            return RemoteServer.confirm(request.headers[ConfirmSignature.header], macID: "mac", device: device, purpose: purpose, subject: subject, needs: needs,
                                        keys: keys, replay: replay)
        }
        var object: [String: Any] = ["pid": 901, "status": status, "cwd": "/tmp/app", "started": 1_700_000_000, "agent": "claude", "id": "s1"]
        if let mode { object["mode"] = mode.rawValue }
        if let hosted { object["hosted"] = hosted }
        row = object
        store.sessions.live.append(try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object)))
        desk.mode = .some(mode)
        desk.session?.status = SessionStatus(rawValue: status)
        let desk = desk
        store.remote.calls = CallBroker(defaults: defaults, sources: desk.sources, transport: OpenAILive(base: base, session: URLSession(configuration: .ephemeral)),
                                        publish: { update, device in desk.updates.append((update, device)) })
        broker.log = RemoteLog()
        broker.timing.tick = 0.05
        // Parallel suite load can stall @MainActor past real-clock call ping/lease windows; keep them out of hands-free tests.
        broker.timing.lease = 300
        broker.timing.gap = 60
        broker.timing.ping = 60
        broker.uptime = { [weak self] in self?.uptime ?? 0 }
        broker.grantEnded = CallBroker.ungranting(store.remote)
        broker.set(true)
    }

    /// Runs on the main actor as the route checks a signature: what may change between that check and the reply going.
    let between = Between()

    final class Between: @unchecked Sendable {
        private let lock = NSLock()
        private var work: (@MainActor () -> Void)?
        func set(_ work: @escaping @MainActor () -> Void) { lock.withLock { self.work = work } }
        /// From the route, wherever it runs: the work goes on the main thread, once.
        func run() {
            guard let work = lock.withLock({ () -> (@MainActor () -> Void)? in defer { self.work = nil }; return self.work }) else { return }
            if Thread.isMainThread { MainActor.assumeIsolated { work() } } else { DispatchQueue.main.sync { MainActor.assumeIsolated { work() } } }
        }
    }

    func close() {
        broker.end(.remoteOff)
        live.stop()
        for fd in hooks.values { Darwin.close(fd) }
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func header(_ signer: ConfirmSignature.Signer, _ purpose: ConfirmPurpose, _ subject: String, device: String = "d1") throws -> String {
        let at = Int(Date().timeIntervalSince1970)
        let text = Data(try ConfirmMessage.text(macID: "mac", deviceID: device, purpose: purpose, subject: subject, at: at).utf8)
        let signature = signer == .confirm ? try faceID.signature(for: text) : try unlocked.signature(for: text)
        return ConfirmSignature(at: at, signer: signer, signature: signature.derRepresentation).headerValue
    }

    func call(_ method: String, _ path: String, _ body: Data = Data(), device: String = "d1", confirm: String? = nil, key: String? = nil) async -> HTTPResponse {
        let route = path.split(separator: "/").map(String.init)
        var headers = [("Host", "100.64.0.1:47800")]
        if let confirm { headers.append((ConfirmSignature.header, confirm)) }
        if let key { headers.append(("Idempotency-Key", key)) }
        let request = HTTPRequest(method: method, target: "/" + path, path: route, query: [:], headers: HTTPHeaders(headers), body: body)
        return await RemoteRoutes.route(request, RemoteServer.Caller(device: device, connection: 1), store.remote)
    }

    /// The start, as the phone sends it: asking for the grant signs with Face ID over the grant's own subject.
    /// `plainSubject`: signed over an ordinary start's subject instead.
    func start(handsFree: Bool, signer: ConfirmSignature.Signer? = nil, plainSubject: Bool = false, offer: String = "v=0 offer") async throws -> HTTPResponse {
        let subject = try ConfirmMessage.subject(callSession: "s1", offer: offer, handsFree: handsFree && !plainSubject)
        let body = try JSONEncoder().encode(CallStart(sdp: offer, handsFree: handsFree ? true : nil))
        return await call("POST", "v1/sessions/s1/call", body, confirm: try header(signer ?? (handsFree ? .confirm : .unlock), .call, subject))
    }

    func started(handsFree: Bool = true) async throws -> CallStarted {
        try JSONDecoder().decode(CallStarted.self, from: try await start(handsFree: handsFree).body)
    }

    // MARK: What is said

    /// The caller speaks, a piece every 200 ms of the call's audio. Returns where they stopped.
    @discardableResult
    func hear(_ words: String, at start: Int? = nil) -> Int {
        clock = start ?? clock
        for piece in words.split(separator: " ") {
            live.send(LiveEvents.heard(" " + piece, event: "ev_h\(clock)", at: clock))
            clock += 200
        }
        return clock
    }

    /// The voice speaks, likewise, without a gap.
    @discardableResult
    func say(_ words: String, at start: Int? = nil) -> Int {
        clock = start ?? clock
        for piece in words.split(separator: " ") {
            live.send(LiveEvents.said(" " + piece, event: "ev_s\(clock)", at: clock))
            clock += 200
        }
        return clock
    }

    /// The caller's turn ends: the voice hands it to its backend.
    func delegate(_ id: String, at offset: Int? = nil) {
        live.send(LiveEvents.delegated(id, at: offset ?? clock, event: "ev_d_\(id)"))
    }

    /// The caller says something, the turn ends, and the voice hands over an instruction; the proposal as the phone sees
    /// it. `heard` nil: nothing was said before it.
    func propose(_ words: String, id: String, heard: String? = "Tell it to do that", when: String = "after_turn") async -> CallProposal? {
        let before = desk.proposal?.id
        if let heard {
            hear(heard)
            delegate("del_\(id)")
        }
        live.send(LiveEvents.tell(id, words, when: when))
        let shown = await eventually(15) { self.desk.proposal?.state == .proposed && self.desk.proposal?.id != before }
        return shown ? desk.proposal : nil
    }

    // MARK: The phone's reply

    /// The phone's reply, signed. By default as the phone sends a proposal: its words, its `seen`, a key of its own.
    func reply(_ text: String, naming proposal: String?, callID: String, signer: ConfirmSignature.Signer = .unlock, device: String = "d1",
               seen: String? = nil, mode: ReplyMode = .auto, submit: ReplySubmit? = nil, key: String = UUID().uuidString.lowercased()) async throws -> HTTPResponse {
        let signed = try signedReply(text, naming: proposal, callID: callID, signer: signer, device: device, seen: seen, mode: mode, submit: submit)
        return await call("POST", "v1/sessions/s1/reply", signed.body, device: device, confirm: signed.confirm, key: key)
    }

    /// The reply's body and its signature header, as the phone sends them.
    func signedReply(_ text: String, naming proposal: String?, callID: String, signer: ConfirmSignature.Signer = .unlock, device: String = "d1",
                     seen: String? = nil, mode: ReplyMode = .auto, submit: ReplySubmit? = nil) throws -> (body: Data, confirm: String) {
        var reply = RemoteReply(text: text, mode: mode, submit: submit)
        reply.call = proposal.map { CallReply(callID: callID, proposalID: $0) }
        reply.seen = seen ?? desk.proposal.flatMap { $0.id == proposal ? $0.seen : nil }
        let subject = try ConfirmMessage.subject(action: .reply, target: "s1", body: reply)
        return (try JSONEncoder().encode(reply), try header(signer, .action, subject, device: device))
    }

    /// The session's status changes on the Mac (a turn starts, say), where the reply route's planner reads it.
    func status(_ status: String) throws {
        row["status"] = status
        let changed = try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: row))
        store.sessions.live = store.sessions.live.map { $0.pid == changed.pid ? changed : $0 }
    }

    func spoken(_ words: String) -> Bool { live.commands("session.commentary.append").contains { $0["content"]?.string?.contains(words) == true } }

    // MARK: The Stop hook

    /// The session's turn ends with Claude's Stop hook waiting for the next task, as `Hooks` in IslandFinishedTests does it.
    func stop(_ session: String) throws {
        let path = store.root.appendingPathComponent("runtime/island.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 104) { strncpy($0, path, 103) }
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(connected == 0)
        hooks[session] = fd
        let message = try JSONSerialization.data(withJSONObject: ["v": 1, "agent": "claude", "slot": "mac", "wait": true, "request": [
            "hook_event_name": "Stop", "session_id": session, "cwd": "/tmp/app", "last_assistant_message": "done",
        ]]) + Data("\n".utf8)
        _ = message.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// What the Stop hook was handed: the follow-up's words, "" for none.
    func answer(_ session: String) async throws -> String? {
        let fd = try #require(hooks[session])
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 4096)
        var count = -1
        await eventually { count = read(fd, &buffer, buffer.count); return count >= 0 || errno != EAGAIN }
        guard count > 0 else { return nil }
        let object = try JSONSerialization.jsonObject(with: Data(buffer[0..<count]).split(separator: 10).first ?? Data()) as? [String: Any]
        return object?["followUp"] as? String ?? ""
    }

    // MARK: Reading answers

    static func code(_ response: HTTPResponse) -> String? {
        ((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["error"] as? [String: Any])?["code"] as? String
    }

    static func level(_ response: HTTPResponse) -> String? {
        (((try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])?["error"] as? [String: Any])?["details"] as? [String: String])?["level"]
    }

    /// Past the signature and the grant: whatever the demo store makes of the reply, it wasn't refused for proof.
    static func admitted(_ response: HTTPResponse) -> Bool {
        response.status != 401 && ![ErrorCode.confirmRequired.rawValue, ErrorCode.confirmInvalid.rawValue, ErrorCode.gateChanged.rawValue].contains(code(response) ?? "")
    }
}
