import Foundation
import os
import SideACore

/// `/v1/ws/events`: every events socket, the ring of recent state events, replay and snapshots. Runs on the server's
/// queue. State events arrive from the main actor in order (each through `queue.async`), so the ring's order is theirs.
final class EventHub: @unchecked Sendable {
    static let helloTime: TimeInterval = 5
    static let maxSubscriptions = 8
    static let presenceLease: TimeInterval = 45

    struct Presence: Sendable, Equatable {
        let foreground: Bool
        let viewing: SessionKey?
        let at: Date
    }

    private let queue: DispatchQueue
    private var ring: EventRing<Data>
    private var clients: [UInt64: Client] = [:]
    private let clientSnapshot = OSAllocatedUnfairLock(initialState: ClientSnapshot())
    /// Built on the main actor in one pass; the hub stamps it with the seq at the moment it lands on the queue.
    private let snapshot: @MainActor @Sendable () -> @Sendable (Int, String) -> StateSnapshot
    private let hello: @MainActor @Sendable () -> Hello
    var socketsChanged: (@Sendable ([String: Int]) -> Void)?
    /// A phone said whether it is in front and which session it has open.
    var presenceChanged: (@Sendable (String) -> Void)?
    var subscribed: (@Sendable (_ client: UInt64, _ sessions: [SessionKey: Cursor?]) -> Void)?
    var greeted: (@Sendable (_ device: String, _ capabilities: Set<Capability>) -> Void)?
    /// How long a socket may stay without a `hello` (`helloTime`; a test's shorter).
    var helloWait = EventHub.helloTime
    /// How long a phone waits for the main thread before it gets what was saved.
    static let savedWait: TimeInterval = 0.3
    /// The way to the main thread; a test's can hold work back, as a frozen app does.
    var onMain: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { work in Task { @MainActor in work() } }

    /// The last greeting and state the main thread built, the state stamped with its place in the ring. With the events
    /// since, that is what a phone already connected holds, so one that opens while the app is frozen is given the same.
    private var savedGreeting: Hello?
    private var savedState: (state: StateSnapshot, at: TimeInterval)?
    private var recordedAt: TimeInterval = 0

    private final class Client {
        let peer: WebSocketPeer
        var ready = false
        /// It named capability `gzip` in its hello: frames over `Gzip.threshold` go as gzipped binary.
        var gzip = false
        /// Its `hello` came; the welcome follows a main-actor hop, and a second `hello` meanwhile gets none.
        var greeted = false
        var subscriptions = EventSubscriptions()
        var presence: Presence?
        init(peer: WebSocketPeer) { self.peer = peer }
    }

    private struct ClientSnapshot {
        var subscriptions: Set<SessionKey> = []
        var cursors: [SessionKey: [UInt64: Cursor?]] = [:]
        var presence: [String: Presence] = [:]
    }

    /// Prepare the copy on the server queue before taking the lock readers share.
    private func publishClients() {
        var snapshot = ClientSnapshot()
        for (id, client) in clients {
            snapshot.subscriptions.formUnion(client.subscriptions.keys)
            if client.ready {
                for (session, cursor) in client.subscriptions.cursors {
                    snapshot.cursors[session, default: [:]][id] = .some(cursor)
                }
            }
            let device = client.peer.device
            if let presence = client.presence, presence.at > (snapshot.presence[device]?.at ?? .distantPast) {
                snapshot.presence[device] = presence
            }
        }
        clientSnapshot.withLock { [snapshot] in $0 = snapshot }
    }

    var epoch: String { ring.epoch }
    var seq: Int { ring.seq }

    func recorded(after seq: Int) -> [ServerEvent] {
        queue.sync {
            (ring.replay(epoch: ring.epoch, after: seq, now: Date().timeIntervalSince1970) ?? [])
                .compactMap(Self.decode)
        }
    }

    private static func decode(_ data: Data) -> ServerEvent? { try? JSONDecoder().decode(EventEnvelope.self, from: data).event }

    init(queue: DispatchQueue, epoch: String, snapshot: @escaping @MainActor @Sendable () -> @Sendable (Int, String) -> StateSnapshot,
         hello: @escaping @MainActor @Sendable () -> Hello) {
        self.queue = queue
        ring = EventRing(epoch: epoch)
        self.snapshot = snapshot
        self.hello = hello
    }

    func attach(_ peer: WebSocketPeer) {
        let client = Client(peer: peer)
        clients[peer.id] = client
        peer.message = { [weak self] message in self?.received(message, from: peer.id) }
        peer.ending = { [weak self] in
            self?.clients[peer.id] = nil
            self?.publishClients()
            self?.reportSockets()
        }
        // Its hello, not the welcome: that waits on the main actor, which a busy Mac can hold up past the deadline.
        queue.asyncAfter(deadline: .now() + helloWait) { [weak self, weak peer] in
            guard let self, let peer, let client = self.clients[peer.id], !client.greeted else { return }
            peer.close(4400, "no hello")
        }
        reportSockets()
    }

    private func reportSockets() {
        socketsChanged?(clients.values.reduce(into: [:]) { $0[$1.peer.device, default: 0] += 1 })
    }

    private func received(_ message: WebSocketCodec.Message, from id: UInt64) {
        guard let client = clients[id] else { return }
        guard case .text(let text) = message, let decoded = try? JSONDecoder().decode(ClientMessage.self, from: Data(text.utf8)) else {
            if !client.ready { client.peer.close(4400, "bad hello") }
            return
        }
        switch decoded {
        case .hello(let epoch, let lastSeq, let capabilities):
            guard !client.greeted else { return }
            client.greeted = true
            client.gzip = capabilities.contains(.gzip)
            greeted?(client.peer.device, capabilities)
            welcome(client, epoch: epoch, lastSeq: lastSeq)
        case .subscribe(let sessions):
            client.subscriptions.subscribe(sessions, limit: Self.maxSubscriptions)
            publishClients()
            subscribed?(id, sessions)
        case .unsubscribe(let sessions):
            client.subscriptions.unsubscribe(sessions)
            publishClients()
        case .presence(let foreground, let viewing):
            client.presence = Presence(foreground: foreground, viewing: viewing, at: Date())
            publishClients()
            presenceChanged?(client.peer.device)
        case .unknown:
            break
        }
    }

    /// Replay when the ring still holds everything after `lastSeq` in this epoch; otherwise one snapshot. Both are
    /// checked again after the greeting hop, so events recorded during it are included too.
    private func welcome(_ client: Client, epoch: String?, lastSeq: Int?) {
        let snapshot = snapshot, hello = hello
        let id = client.peer.id
        let needsSnapshot = ring.replay(epoch: epoch, after: lastSeq, now: Date().timeIntervalSince1970) == nil
        queue.asyncAfter(deadline: .now() + Self.savedWait) { [weak self] in self?.welcomeFromSaved(id, epoch: epoch, lastSeq: lastSeq) }
        onMain {
            let greeting = hello()
            let build = needsSnapshot ? snapshot() : nil
            self.queue.async { [self] in
                keep(greeting, build)
                guard let client = clients[id] else { return }
                if client.ready {
                    // Welcomed from what was saved: the fresh state follows now that it's here.
                    if let state = savedState?.state, build != nil { sendState(state, to: client) }
                    return
                }
                if let events = ring.replay(epoch: epoch, after: lastSeq, now: Date().timeIntervalSince1970) {
                    ready(client)
                    send(client, .welcome(SideAProtocol.Welcome(epoch: ring.epoch, seq: ring.seq, replay: true, hello: greeting)))
                    for event in events { deliver(event, to: client) }
                    return
                }
                // The ring can expire during the actor hop; retry with a snapshot instead of dropping events.
                guard let build else { return welcome(client, epoch: nil, lastSeq: nil) }
                ready(client)
                // Over 512 KiB the snapshot would fill the socket's send budget (4008, and a reconnect into the same
                // snapshot): the phone reads it from GET /v1/state instead.
                guard let snapshot = Self.encode(EventEnvelope(seq: nil, at: Date().timeIntervalSince1970, event: .snapshot(build(ring.seq, ring.epoch).scoped(to: client.peer.device)))),
                      snapshot.count <= Self.snapshotLimit else {
                    return send(client, .welcome(SideAProtocol.Welcome(epoch: ring.epoch, seq: ring.seq, replay: false, snapshotOverREST: true, hello: greeting)))
                }
                send(client, .welcome(SideAProtocol.Welcome(epoch: ring.epoch, seq: ring.seq, replay: false, hello: greeting)))
                deliver(snapshot, to: client)
            }
        }
    }

    private func welcomeFromSaved(_ id: UInt64, epoch: String?, lastSeq: Int?) {
        guard let client = clients[id], !client.ready, let greeting = savedHello() else { return }
        if let events = ring.replay(epoch: epoch, after: lastSeq, now: Date().timeIntervalSince1970) {
            ready(client)
            send(client, .welcome(SideAProtocol.Welcome(epoch: ring.epoch, seq: ring.seq, replay: true, hello: greeting)))
            for event in events { deliver(event, to: client) }
            return
        }
        // Counted from the last event: nothing is recorded while the app is frozen, however long that lasts.
        ready(client)
        guard let state = savedState?.state, let events = ring.replay(epoch: state.epoch, after: state.seq, now: recordedAt),
              let snapshot = Self.encode(EventEnvelope(seq: nil, at: Date().timeIntervalSince1970,
                                                       event: .snapshot(state.opening(events.compactMap(Self.decode)).scoped(to: client.peer.device)))),
              snapshot.count <= Self.snapshotLimit else {
            // Asked for over REST, the state is answered `busy` while the app is stuck, which the phone can say; silence it can't.
            return send(client, .welcome(SideAProtocol.Welcome(epoch: ring.epoch, seq: ring.seq, replay: false, snapshotOverREST: true, hello: greeting)))
        }
        send(client, .welcome(SideAProtocol.Welcome(epoch: state.epoch, seq: state.seq, replay: false, hello: greeting)))
        deliver(snapshot, to: client)
        for event in events { deliver(event, to: client) }
    }

    private func sendState(_ state: StateSnapshot, to client: Client) {
        let event = ServerEvent.snapshot(state.scoped(to: client.peer.device))
        guard let snapshot = Self.encode(EventEnvelope(seq: nil, at: Date().timeIntervalSince1970, event: event)), snapshot.count <= Self.snapshotLimit else { return }
        deliver(snapshot, to: client)
    }

    /// On the queue: the last greeting, with the time now.
    func savedHello() -> Hello? { savedGreeting?.at(Date().timeIntervalSince1970) }

    private func keep(_ greeting: Hello, _ build: (@Sendable (Int, String) -> StateSnapshot)?) {
        savedGreeting = greeting
        if let build { savedState = (build(ring.seq, ring.epoch), Date().timeIntervalSince1970) }
    }

    /// A phone may have just changed what the greeting says, as by turning calls on, and reads it again right after.
    func keepGreeting() {
        onMain {
            let greeting = self.hello()
            self.queue.async { [self] in if savedGreeting != nil { savedGreeting = greeting } }
        }
    }

    /// From the main actor, when events start being recorded: what was saved before then has a gap after it.
    func forgetState() {
        queue.async { [self] in savedGreeting = nil; savedState = nil }
    }

    /// Every so often: the greeting afresh, since it holds the Mac's addresses, and the state again before the ring lets go
    /// of the events after it.
    @MainActor func keepState() {
        let greeting = hello()
        queue.async { [self] in
            savedGreeting = greeting
            if let saved = savedState {
                let missed = ring.seq - saved.state.seq, age = Date().timeIntervalSince1970 - saved.at
                guard missed > ring.capacity / 2 || (missed > 0 && age > ring.maxAge / 2) else { return }
            }
            let snapshot = snapshot
            onMain {
                let build = snapshot()
                self.queue.async { self.keep(greeting, build) }
            }
        }
    }

    private func ready(_ client: Client) {
        client.ready = true
        guard !client.subscriptions.isEmpty else { return }
        publishClients()
        subscribed?(client.peer.id, client.subscriptions.cursors)
    }

    private func send(_ client: Client, _ event: ServerEvent, seq: Int? = nil) {
        guard let data = Self.encode(EventEnvelope(seq: seq, at: Date().timeIntervalSince1970, event: event)) else { return }
        deliver(data, to: client)
    }

    /// One event's JSON to one socket: text, or gzipped binary for a phone that asked and a frame big enough to gain.
    private func deliver(_ data: Data, to client: Client, packed: Data? = nil, prepared: Bool = false) {
        #if canImport(Compression)
        if client.gzip, data.count >= Gzip.threshold, let packed = prepared ? packed : Gzip.compress(data), packed.count < data.count {
            return client.peer.send(.binary(packed))
        }
        #endif
        client.peer.send(.text(String(decoding: data, as: UTF8.self)))
    }

    static func encode(_ envelope: EventEnvelope) -> Data? { try? RemoteRoutes.encoder.encode(envelope) }

    static let snapshotLimit = 512 << 10

    func record(_ event: ServerEvent, at: Timestamp) {
        let now = Date().timeIntervalSince1970
        recordedAt = now
        var encoded: Data?
        ring.append(at: now) { seq in
            let data = Self.encode(EventEnvelope(seq: seq, at: at, event: event)) ?? Data()
            encoded = data
            return data
        }
        guard let encoded else { return }
        #if canImport(Compression)
        // Once for every phone that takes it, not once each.
        let packed = encoded.count >= Gzip.threshold && clients.values.contains { $0.ready && $0.gzip } ? Gzip.compress(encoded) : nil
        #else
        let packed: Data? = nil
        #endif
        for client in clients.values where client.ready { deliver(encoded, to: client, packed: packed, prepared: true) }
    }

    /// Transcript events go only to the sockets named, and never into the ring.
    /// From the main actor: the sends happen on the hub's queue, where sockets attach and go.
    func transcript(_ events: [ServerEvent], to ids: [UInt64], session: SessionKey, from: Cursor, advanceTo: Cursor? = nil) {
        queue.async { [self] in
            let targets = ids.compactMap { clients[$0] }.filter { $0.ready && $0.subscriptions.cursor(for: session) == .some(from) }
            guard !targets.isEmpty else { return }
            for event in events {
                guard let data = Self.encode(EventEnvelope(seq: nil, at: Date().timeIntervalSince1970, event: event)) else { continue }
                #if canImport(Compression)
                let packed = data.count >= Gzip.threshold && targets.contains(where: \.gzip) ? Gzip.compress(data) : nil
                #else
                let packed: Data? = nil
                #endif
                for client in targets { deliver(data, to: client, packed: packed, prepared: true) }
            }
            if let advanceTo {
                for client in targets where clients[client.peer.id] != nil { client.subscriptions.advance(session: session, from: from, to: advanceTo) }
                publishClients()
            }
        }
    }

    /// A frame for one device's sockets alone, never into the ring: a call's state belongs to its caller.
    /// From the main actor.
    func direct(_ frame: Data, to device: String) {
        queue.async { [self] in
            for client in clients.values where client.ready && client.peer.device == device { deliver(frame, to: client) }
        }
    }

    /// Each subscribed socket's cursor for a session, from the main actor.
    func cursors(_ session: SessionKey) -> [UInt64: Cursor?] {
        clientSnapshot.withLock { $0.cursors[session] ?? [:] }
    }

    func advance(_ ids: [UInt64], session: SessionKey, from: Cursor?, to: Cursor) {
        queue.async { [self] in
            let targets = ids.compactMap { clients[$0] }.filter { $0.subscriptions.cursor(for: session) == .some(from) }
            guard !targets.isEmpty else { return }
            for client in targets { client.subscriptions.advance(session: session, from: from, to: to) }
            publishClients()
        }
    }

    /// Every session some socket is subscribed to, from the main actor.
    var subscriptions: Set<SessionKey> { clientSnapshot.withLock { $0.subscriptions } }

    /// From the main actor; the hub's state belongs to its queue.
    func presence(_ device: String) -> Presence? {
        guard let presence = clientSnapshot.withLock({ $0.presence[device] }), -presence.at.timeIntervalSinceNow < Self.presenceLease else { return nil }
        return presence
    }

    func farewell(_ peer: WebSocketPeer, reason: String) {
        guard let client = clients[peer.id] else { return }
        send(client, .bye(reason: reason))
    }
}

private extension Hello {
    func at(_ time: Timestamp) -> Hello {
        Hello(protocolVersion: protocolVersion, minProtocol: minProtocol, maxProtocol: maxProtocol, app: app, build: build, mac: mac,
              capabilities: capabilities, minClientBuild: minClientBuild, epoch: epoch, serverTime: time, paired: paired, remoteOn: remoteOn,
              endpoints: endpoints, keyID: keyID)
    }
}
