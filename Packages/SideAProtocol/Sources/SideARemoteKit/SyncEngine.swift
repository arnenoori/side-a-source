import Foundation
import SideAProtocol

public enum Connection: Sendable, Equatable {
    case idle, connecting, live(since: Timestamp)
    case offline(retryAt: Timestamp, reason: String, cause: Cause = .unknown)
    case unpaired, needsUpdate(mac: Bool)
    /// Every address answered with a TLS key other than the pinned one: pair again. Nothing more is sent.
    case keyChanged

    public enum Cause: Sendable, Equatable {
        case unknown
        case macAsleep
        /// Side A was quit there.
        case macQuit
        /// Remote was turned off there.
        case remoteOff
        case relayRefused
        /// iOS doesn't let this app use the local network, and the Mac has no other route.
        case localNetworkOff
        /// The phone itself has no network: the loop waits for the path monitor rather than its backoff.
        case noNetwork
        /// The Mac took the connection, its pinned key and all, and never answered the request on it: Side A there is
        /// open but stuck, which neither waiting nor another network fixes.
        case notResponding

        /// What the Mac's `bye` says about why it's gone, for the reasons worth repeating until it answers again.
        init?(goodbye reason: String) {
            switch reason {
            case ServerEvent.byeSleep: self = .macAsleep
            case ServerEvent.byeQuit: self = .macQuit
            case ServerEvent.byeOff: self = .remoteOff
            default: return nil
            }
        }
    }

    public var isLive: Bool { if case .live = self { true } else { false } }

    public var cause: Cause { if case .offline(_, _, let cause) = self { cause } else { .unknown } }

    var isTerminal: Bool {
        switch self {
        case .unpaired, .needsUpdate, .keyChanged: true
        default: false
        }
    }
}

public enum OutboxOutcome: Sendable, Equatable {
    case delivered(Data)
    case answeredElsewhere(RequestResolution?)
    /// 409 `outcome_unknown`: it may or may not have reached the Mac. Never retried; the row offers a Retry with a new key.
    case unknown
    case failed(APIError)
    case notDelivered
}

public enum Slice: String, Sendable, Codable { case requests, accounts }

public struct RemoteState: Sendable, Equatable {
    public var hello: Hello?
    public func macCan(_ capability: Capability) -> Bool { hello?.capabilities.contains(capability) == true }
    public var connection: Connection = .idle
    public var epoch: String?
    public var seq: Int = 0
    /// The snapshot, or every event the replay promised, has landed since the latest welcome. Until then the sessions are
    /// still as they were before the drop.
    public var caughtUp = false
    public var sessions: [SessionKey: RemoteSession] = [:]
    public var finished: [SessionKey: FinishedSession] = [:]
    public var queueDrops: [SessionKey: Int] = [:]
    public var droppedReplies: [DroppedReply] = []
    public var requests: [RequestID: RemoteRequest] = [:]
    public var resolved: [RequestID: RequestResolution] = [:]
    public var hosted: [String: HostedSession] = [:]
    public var accounts: [String: RemoteAccount] = [:]
    public var mac: MacState?
    public var incidents: [Incident] = []
    /// From the snapshot and `autopilot.update`; nil from a Mac without `rotation`.
    public var autopilot: AutopilotState?
    public var attention: [String: HostedAttention] = [:]
    /// Sessions whose key changed (`session.remove{replacedBy}`: `/clear`, a resume, a Codex thread starting), from the
    /// old key to the latest one, so a page open on the old key can follow the session. The last 50.
    public var replaced: [SessionKey: SessionKey] = [:]
    /// How fresh each slice refreshed over REST is; never moves `seq`.
    public var sliceSeq: [Slice: Int] = [:]
    public var pending: [Outbox.Item] = []
    public var outcomes: [String: OutboxOutcome] = [:]
    public var retries: [String: [String]] = [:]
    // This is the engine's rotation address; routed requests may use another path.
    public var address: URL?
    public var stall: Stall?
    /// When the Mac was last heard on the events socket; nil before the first time. A pong moves it without publishing, so it
    /// is exact in the state that says the connection is gone.
    public var heardAt: Timestamp?
    /// The latest `call.update` this device's events socket carried. The Mac sends it to the calling device alone, with no
    /// `seq`, and never replays it: after a reconnect the call is read back (`RemoteClient.call(_:)`), not waited for.
    public var call: CallUpdate?
    public init() {}

    public func latestOutcome(of id: String) -> OutboxOutcome? {
        outcomes[retries[id]?.last ?? id]
    }
}

public struct SyncTiming: Sendable {
    public var backoffBase: Double = 0.5
    public var backoffCap: Double = 30
    public var jitter: Double = 0.2
    public var resetAfter: Double = 30
    public var firstLoss: Double = 0.25
    public var ping: Double = 10
    public var pongWithin: Double = 8
    public var foregroundPong: Double = 4
    public var resumePong: Double = 1.5
    public var longAway: Double = 10
    public var provenFor: Double = 25
    /// The Mac closes a socket this silent.
    public var macForgets: Double = SocketTiming.silentFor
    /// Off the LAN one lost packet can stall a live socket for a second or two, so it must stay silent this long while
    /// the Mac answers a fresh hello before it counts as dead.
    public var silentCheck: Double = 0.5
    public var silentFor: Double = 2.5
    /// The path monitor can be wrong about there being no network.
    public var noNetworkRecheck: Double = 60
    /// The Mac answers a hello on a connection it took at once; one this late is stuck, and the attempt says so rather
    /// than wait out a request's 30 s.
    public var hello: Double = 10
    public var pingWithin: Double = 3
    public var stallRecheck: Double = 5
    public var presence: Double = 30
    public var coalesce: Double = 0.016
    /// How often to ask a Mac that was too old whether it has updated. Nothing tells the phone when it does.
    public var updateCheck: Double = 15
    /// The least wait before an item past its `expiresAt` is looked at again, so one another process still holds isn't asked about in a spin.
    public var expiryRecheck: Double = 1
    /// How often to look again at a queue whose items another process holds, once a drain has nothing it may take.
    public var claimRecheck: Double = 5
    public init() {}
    public static let standard = SyncTiming()

    func backoff(_ attempt: Int) -> Double {
        let delay = min(backoffCap, backoffBase * pow(2, Double(min(attempt, 30))))
        return delay * (1 + Double.random(in: -jitter...jitter))
    }
}

public actor SyncEngine {
    public private(set) var endpoint: Endpoint
    public nonisolated let updates: AsyncStream<RemoteState>
    public private(set) var client: RemoteClient

    private let outbox: Outbox
    let info: ClientInfo
    let timing: SyncTiming
    let now: @Sendable () -> Timestamp
    private let owner = UUID().uuidString.lowercased()
    var observers: [UUID: AsyncStream<RemoteState>.Continuation] = [:]
    private let continuation: AsyncStream<RemoteState>.Continuation

    var recon = Reconciler()
    var stored: RemoteState {
        get { recon.state }
        _modify { yield &recon.state }
    }
    var outcomeOrder: [String] = []
    var settled: [String: Outbox.Item] = [:]
    private var lastClockKey: Int64 = 0
    var feeds: [SessionKey: TranscriptFeed] = [:]
    var foreground = true
    var viewing: SessionKey?
    var recentWindows: [SessionKey: TranscriptWindow] = [:]
    var recentWindowOrder: [SessionKey] = []
    var watcherCount: [SessionKey: Int] = [:]
    private var run: Task<Void, Never>?
    var socket: (any SocketConnection)?
    private var waiting: Task<Void, Never>?
    private var addressIndex = 0
    private var bye: String?
    private var draining = false
    /// Something asked for a drain while one ran, so the empty claim that ends it may have missed that item.
    private var drainAgain = false
    private var afterEmptyClaim: (@Sendable () async -> Void)?
    private var afterQueueRead: (@Sendable () async -> Void)?
    private var drainAttempt = 0
    private var drainRetry: Task<Void, Never>?
    /// Counts reads of the queue into `pending`; only the latest one started may apply its result.
    private var pendingReads = 0
    private var expiry: Task<Void, Never>?
    private var flushing = false
    /// Explicit lifecycle state: prevents background/network callbacks from reviving terminal states.
    private enum Lifecycle: Equatable {
        case stopped
        case running
        case terminal(Connection)
    }

    private var lifecycle: Lifecycle = .stopped
    var isRunningLifecycle: Bool { lifecycle == .running }
    /// Which connection `socket` is; a late pong failure from an earlier one changes nothing.
    var socketGeneration = 0
    private var relayRefusals = 0
    /// What the Mac or the relay last said about why it can't be reached, until the Mac next answers. It is shown by the
    /// `offline` connection, which keeps it through the attempts in between instead of reading `connecting`.
    var cause: Connection.Cause = .unknown
    var heardAt: Timestamp = 0
    var heard = 0
    private var welcomed = false
    var liveSince: Timestamp = 0
    private var backgroundedAt: Timestamp?
    private var networkUp = true
    private var resetLadder = false
    var probe: Task<Void, Never>?
    var stallWatch: Task<Void, Never>?
    var stallWatchGeneration: UInt64 = 0
    private var flushTask: Task<Void, Never>?
    private var flushGeneration: UInt64 = 0

    /// Without a transport, one that pins `endpoint.serverKeyHash` on every connection.
    public init(endpoint: Endpoint, credentials: any CredentialStore, outbox: Outbox, transport: (any Transport)? = nil,
                info: ClientInfo = .current, timing: SyncTiming = .standard, now: @escaping @Sendable () -> Timestamp = { Date().timeIntervalSince1970 }) {
        self.endpoint = endpoint; self.outbox = outbox; self.info = info; self.timing = timing; self.now = now
        client = RemoteClient(endpoint: endpoint, credentials: credentials, transport: transport, info: info)
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public var state: RemoteState { stored }

    public func start() {
        lifecycle = .running; watchStalls()
        guard run == nil else { return }
        run = Task { await self.loop() }
    }

    public func stop() {
        lifecycle = .stopped
        expiry?.cancel()
        halt()
    }

    private func halt(to finalConnection: Connection = .idle) {
        run?.cancel()
        run = nil
        waiting?.cancel()
        probe?.cancel()
        stallWatchGeneration &+= 1
        stallWatch?.cancel()
        stallWatch = nil
        flushGeneration &+= 1
        flushTask?.cancel()
        flushTask = nil
        let hadPendingFlush = flushing
        flushing = false
        socketGeneration += 1
        socket?.close(code: 1000, reason: nil)
        socket = nil
        drainRetry?.cancel()
        drainRetry = nil
        cause = .unknown
        if stored.connection != finalConnection {
            stored.connection = finalConnection
            recon.project()
            flush()
        } else if hadPendingFlush {
            recon.project()
            flush()
        }
    }

    public func reconnectNow(fromTerminal: Bool = true) async {
        switch lifecycle {
        case .stopped: return
        case .terminal(.keyChanged): return
        case .terminal where !fromTerminal: return
        case .running, .terminal: break
        }
        resetLadder = true
        await client.transport.resetBackoff()
        if run == nil {
            start()
        } else if stored.connection.isLive, client.stalls.stall != nil {
            // The socket outlives a stuck Mac, so there's no wait to end: ask it again.
            await pingMac()
        } else {
            waiting?.cancel()
        }
    }

    public func setNetwork(_ up: Bool) {
        guard up != networkUp else { return }
        networkUp = up
        if up { return networkReturned() }
        if case .offline(let retryAt, let reason, .unknown) = stored.connection { set(.offline(retryAt: retryAt, reason: reason, cause: .noNetwork)) }
    }

    public func setForeground(_ foreground: Bool) async {
        self.foreground = foreground
        let away = backgroundedAt.map { now() - $0 } ?? 0
        backgroundedAt = foreground ? nil : now()
        if foreground {
            if run == nil {
                if case .terminal(let connection) = lifecycle, connection != .keyChanged {
                    await reconnectNow(fromTerminal: true)
                } else if lifecycle == .running {
                    start()
                }
            } else if stored.connection.isLive {
                checkSocket(away: away)
            } else if lifecycle == .running {
                await reconnectNow()
            }
        }
        await sendPresence()
    }

    public func setViewing(_ session: SessionKey?) async {
        viewing = session
        await sendPresence()
    }

    public func transcript(_ session: SessionKey) -> TranscriptFeed {
        if let feed = feeds[session] { return feed }
        let feed = TranscriptFeed(sessionID: session,
                                  fetch: { [weak self] page in
                                      guard let self else { throw CancellationError() }
                                      return try await self.feedPage(session, page)
                                  },
                                  subscribe: { [weak self] key, cursor in await self?.subscribe([key: cursor]) },
                                  unsubscribe: { [weak self] key in await self?.unsubscribe(key) })
        feeds[session] = feed
        return feed
    }

    /// `agent`: a subagent of `session`, whose rows have a generation of their own.
    public func message(_ session: SessionKey, seq: Int, agent: String? = nil) async throws -> TranscriptMessage {
        if let agent {
            let generation = try await client.transcript(session, .latest, limit: 1, agent: agent).generation
            return try await client.message(session, seq: seq, generation: generation, agent: agent)
        }
        var generation = await feeds[session]?.window.generation ?? ""
        if generation.isEmpty { generation = try await client.transcript(session, .latest, limit: 1).generation }
        return try await client.message(session, seq: seq, generation: generation)
    }

    private func subscribe(_ sessions: [SessionKey: Cursor?]) async {
        guard stored.connection.isLive, !sessions.isEmpty else { return }
        await send(.subscribe(sessions: sessions))
    }

    private func unsubscribe(_ session: SessionKey) async {
        // Watched again while the last feed closed: the new one keeps the subscription.
        guard watcherCount[session] == nil else { return }
        feeds[session] = nil
        if stored.connection.isLive { await send(.unsubscribe(sessions: [session])) }
    }

    /// `confirm` is the `X-SideA-Confirm` value the app signed for this answer, when the request's gate needs one.
    /// `mode` with `.allow` also switches the session's mode (`AnswerBody.mode`); its confirm signs
    /// `ConfirmMessage.subject(requestID:allowMode:)`.
    @discardableResult public func answer(_ request: RequestID, _ answer: RemoteAnswer, mode: PermissionMode? = nil,
                                          confirm: String? = nil) async -> Outbox.Item {
        // The same key a notification action uses, so a retried tap is a replay. A tap after a refusal is a new attempt:
        // that key could only replay the refusal, or read as its outcome here.
        let first = Outbox.Item.answerID(request, answer, mode: mode)
        let id = switch stored.outcomes[first] {
        case .failed?, .unknown?, .notDelivered?: "\(first):a\(clockKey())"
        default: first
        }
        return await enqueue(.answer(request, answer, mode: mode, id: id, macID: endpoint.macID, now: now(), confirm: confirm))
    }

    /// A reply to a finished session needs its `FinishedSession.turnID`.
    /// `confirm` signs it (`ConfirmPolicy.reply`), so an item queued past the signature's two minutes is refused and signed again.
    /// `id` is the Idempotency-Key, for a caller that recorded it first; `key` sends it under an earlier attempt's instead
    /// (`Outbox.Item.key`), with that attempt's very body, which the Mac's record checks.
    @discardableResult public func reply(_ session: SessionKey, _ reply: RemoteReply, confirm: String? = nil,
                                         id: String = UUID().uuidString.lowercased(), key: String? = nil) async -> Outbox.Item {
        await enqueue(.reply(session, reply, id: id, macID: endpoint.macID, now: now(), confirm: confirm, key: key))
    }

    /// `.nextStep` is Stop Before Next Step: stop mail, hosted or not.
    /// `send`: a reply follows (Interrupt and Send), so the Mac keeps what the stop takes back to go with it.
    /// `resend`: none follows, and the Mac sends what the stop takes back again by itself.
    @discardableResult public func interrupt(_ session: SessionKey, when: InterruptRequest.When = .now, send: Bool = false,
                                             resend: Bool = false) async -> Outbox.Item {
        let plain = when == .now && !send && !resend
        let body = plain ? Data() : (try? RemoteClient.encoder.encode(InterruptRequest(when: when, send: send ? true : nil, resend: resend ? true : nil))) ?? Data()
        return await enqueue(Outbox.Item(macID: endpoint.macID, method: QueuedRoutes.interrupt.method, path: QueuedRoutes.interrupt.path(session),
                                         body: body, createdAt: now(), expiresAt: now() + Outbox.Item.stopLifetime))
    }

    /// Take Back: `DELETE /v1/sessions/{id}/mail`, withdrawing what the composer queued. Queued behind that
    /// session's earlier items, so a Take Back right after a Note reaches the Mac after it. The key is
    /// `<session>:takeback:<n>`, `n` from the clock so it is never reused across launches.
    @discardableResult public func takeBack(sessionID session: SessionKey) async -> Outbox.Item {
        await enqueue(Outbox.Item(id: "\(session):takeback:\(clockKey())", macID: endpoint.macID, method: QueuedRoutes.takeBack.method,
                                  path: QueuedRoutes.takeBack.path(session), createdAt: now(), expiresAt: now() + 600))
    }

    /// From the clock, so a key made with it is never reused across launches.
    private func clockKey() -> Int64 {
        lastClockKey = max(lastClockKey + 1, Int64(now() * 1000))
        return lastClockKey
    }

    /// Retry, from the user's tap only and never on its own: the item settled as `.unknown` or `.notDelivered`
    /// goes again as `<first id>:r<n>`, under a new key. The first attempt and its outcome stay; `state.retries`
    /// links them. For an answer this is harmless: if the first one landed, the retry gets `.answeredElsewhere`
    /// and the row reads Answered. A reply that ran out of time may have been typed with nobody hearing so, and nothing
    /// on the Mac would tell a new key from a new message: it goes under its own key, which the Mac's record replays.
    /// (`.unknown` is that record saying it doesn't know, so the same key would only say so again.)
    /// Nil when the item didn't settle that way, or has aged out of `outcomes`.
    /// `confirm` is a fresh `X-SideA-Confirm` for an item that carried one: a signature lasts two minutes, so the tap
    /// that retries signs again.
    @discardableResult public func retry(itemID: String, confirm: String? = nil) async -> Outbox.Item? {
        guard let item = settled[itemID], [.unknown, .notDelivered].contains(stored.outcomes[itemID]) else { return nil }
        let first = item.retryOf ?? item.id
        let sameKey = stored.outcomes[itemID] == .notDelivered && QueuedRoutes.reply.id(inPath: item.path) != nil
        let again = item.retried((stored.retries[first]?.count ?? 0) + 1, now: now(), confirm: confirm, sameKey: sameKey)
        stored.retries[first, default: []].append(again.id)
        return await enqueue(again)
    }

    public func upload(_ data: Data, mime: String) async throws -> Upload {
        let request = try await client.request("POST", "/v1/uploads", body: data, contentType: mime, idempotencyKey: UUID().uuidString.lowercased())
        return try JSONDecoder().decode(Upload.self, from: try await client.send(request).0)
    }

    /// `GET /v1/state`: a complete snapshot, so it replaces everything and sets `epoch` and `seq`,
    /// unless the stream is already further along in the same epoch.
    public func refresh() async throws {
        let asked = stored.epoch
        let snapshot: StateSnapshot = try await client.get("/v1/state")
        let wasCaughtUp = stored.caughtUp
        guard recon.refreshed(snapshot, askedEpoch: asked) else { return }
        publish()
        if !wasCaughtUp, stored.caughtUp { Task { await self.drain() } }
    }

    /// The Mac's own list, also when it can't replace the one held: a relaunched Mac's waits for its next snapshot.
    @discardableResult public func refreshRequests() async throws -> RequestList {
        let asked = stored.epoch
        let list = try await client.requests()
        if recon.replace(list, asked: asked) { publish() }
        return list
    }

    public func refreshAccounts() async throws {
        let asked = stored.epoch
        apply(try await client.accounts(), asked: asked)
    }

    public func useAccount(_ id: String, confirm: String) async throws {
        let asked = stored.epoch
        apply(try await client.useAccount(id, confirm: confirm), asked: asked, own: true)
    }

    public func setPriority(_ id: String, _ priority: PriorityLevel, confirm: String) async throws {
        let asked = stored.epoch
        apply(try await client.setPriority(id, priority, confirm: confirm), asked: asked, own: true)
    }

    public func setAuto(_ id: String, _ enabled: Bool, confirm: String) async throws {
        let asked = stored.epoch
        apply(try await client.setAuto(id, enabled, confirm: confirm), asked: asked, own: true)
    }

    private func apply(_ list: AccountList, asked: String?, own: Bool = false) {
        guard recon.replace(list, asked: asked, own: own) else { return }
        publish()
    }

    private func enqueue(_ item: Outbox.Item) async -> Outbox.Item {
        do {
            try await outbox.enqueue(item)
        } catch {
            KitLog.log(.sync, "outbox enqueue failed: \(error)")
            settled[item.id] = item
            record(item.id, .notDelivered)
            await reloadPending()
            return item
        }
        await reloadPending()
        Task { await self.drain() }
        return item
    }

    enum Next: Equatable { case stop(Connection), now, after(Double, String), backoff(String), nextAddress(String, keyChanged: Bool = false, refused: Bool = false) }

    private func loop() async {
        var attempt = 0
        var keyChanged = 0
        var triedInRound = 0
        var refused = false
        var immediate = 0
        while !Task.isCancelled {
            await reloadPending()
            let token: String?
            do {
                token = try await client.credentials.token(for: endpoint.macID)
            } catch {
                if Task.isCancelled { return }
                let delay = timing.backoff(attempt)
                attempt += 1
                offline(retryAt: now() + delay, reason: "Waiting for Keychain access")
                await sleepBackoff(delay, attempt: &attempt)
                continue
            }
            if Task.isCancelled { return }
            guard token != nil else { return finish(.unpaired) }
            if !stored.connection.isLive, !stored.connection.isTerminal, stored.connection.cause == .unknown { set(.connecting) }
            let opened = now()
            let next: Next
            let early = await dialEarly()
            if let greeted = await greet() {
                early?.socket.close(code: 1000, reason: nil)
                next = greeted
            } else {
                keyChanged = 0
                triedInRound = 0
                next = await connect(early)
            }
            // Halted while awaiting: `socket`, `run` and the connection may already be the next run's.
            if Task.isCancelled { return }
            socket = nil
            if now() - opened >= timing.resetAfter {
                attempt = 0
                immediate = 0
            }
            let dropped = welcomed && attempt == 0 && bye == nil && cause == .unknown
            welcomed = false
            let delay: Double
            switch next {
            case .stop(.needsUpdate(mac: true)):
                set(.needsUpdate(mac: true))
                delay = timing.updateCheck
            case .stop(let connection):
                // A normal close after a goodbye that said why: the loop ends, and that is still why.
                let final = (connection == .idle && cause != .unknown)
                    ? Connection.offline(retryAt: now(), reason: "Side A on the Mac closed", cause: cause)
                    : connection
                return finish(final)
            case .now:
                immediate += 1
                if immediate <= Self.immediateReconnects { continue }
                delay = timing.backoff(attempt)
                attempt += 1
                offline(retryAt: now() + delay, reason: "Connection kept dropping")
            case .nextAddress(let reason, let changed, let turnedAway):
                if client.transport.routesInternally {
                    if changed { return finish(.keyChanged) }
                    delay = recordRefusalAndBackoff(turnedAway: turnedAway, reason: reason, attempt: &attempt)
                } else {
                    if changed { keyChanged += 1 }
                    if turnedAway { refused = true }
                    triedInRound += 1
                    addressIndex += 1
                    client = client.at(endpoint.addresses[addressIndex % endpoint.addresses.count])
                    if triedInRound < endpoint.addresses.count { continue }
                    // One stray network can sit in the middle; every address saying so means the Mac's key is new.
                    if keyChanged == endpoint.addresses.count { return finish(.keyChanged) }
                    keyChanged = 0
                    triedInRound = 0
                    let roundRefused = refused
                    refused = false
                    delay = recordRefusalAndBackoff(turnedAway: roundRefused, reason: reason, attempt: &attempt)
                }
            case .after(let seconds, let reason): delay = seconds; offline(retryAt: now() + seconds, reason: reason)
            case .backoff(let reason):
                delay = dropped ? timing.firstLoss * Double.random(in: 0.5...1) : timing.backoff(attempt)
                attempt += 1
                offline(retryAt: now() + delay, reason: reason)
            }
            await sleepBackoff(delay, attempt: &attempt)
        }
    }

    private func finish(_ connection: Connection) {
        lifecycle = connection.isTerminal ? .terminal(connection) : .stopped
        run = nil
        set(connection)
    }

    private func recordRefusalAndBackoff(turnedAway: Bool, reason: String, attempt: inout Int) -> Double {
        relayRefusals = turnedAway ? relayRefusals + 1 : 0
        if relayRefusals >= Self.refusalsToOfferPairing, cause == .unknown { cause = .relayRefused }
        let delay = timing.backoff(attempt)
        attempt += 1
        offline(retryAt: now() + delay, reason: reason)
        return delay
    }

    private func sleepBackoff(_ delay: Double, attempt: inout Int) async {
        let seconds = networkUp ? delay : max(delay, timing.noNetworkRecheck)
        // A reconnectNow() while the attempt ran found no wait to cancel; it skips this one instead.
        let asked = resetLadder
        let wait = Task { if !asked { _ = try? await Task.sleep(for: .seconds(seconds)) } }
        waiting = wait
        await wait.value
        if resetLadder {
            resetLadder = false
            attempt = 0
        }
    }

    static let refusalsToOfferPairing = 3

    static let immediateReconnects = 3

    private func answered() {
        cause = .unknown; stallChanged()
        if case .offline(let retryAt, let reason, _) = stored.connection { set(.offline(retryAt: retryAt, reason: reason)) }
    }

    func offline(retryAt: Timestamp, reason: String) {
        if !stored.connection.isTerminal { set(.offline(retryAt: retryAt, reason: reason, cause: cause == .unknown && !networkUp ? .noNetwork : cause)) }
    }

    private func greet() async -> Next? {
        // Only ever about the last try: the next one finds out again.
        if cause == .localNetworkOff { cause = .unknown }
        let hello: Hello
        do { hello = try await client.hello(within: timing.hello) } catch let failure as RemoteFailure {
            if failure.status == 503 { stallChanged(); return .backoff(failure.error.message) }
            return failure.status == 426 ? .stop(.needsUpdate(mac: failure.error.code == .upgradeMac)) : .backoff(failure.error.message)
        } catch is ServerKeyChanged {
            return .nextAddress("\(endpoint.name) has a new security key", keyChanged: true)
        } catch let refused as RelayRefused {
            return .nextAddress(refused.localizedDescription, refused: true)
        } catch is LocalNetworkDenied where endpoint.localNetworkOnly {
            cause = .localNetworkOff
            return .nextAddress("Local Network access is off")
        } catch {
            return await unanswered(error)
        }
        guard !Task.isCancelled else { return .stop(.idle) }
        stored.hello = hello
        stored.address = await client.transport.activeAddress() ?? client.address
        answered()
        relayRefusals = 0
        // A trusted hello's addresses (a LAN one learned after pairing) join the rotation now, not at next launch. Only
        // one that knows this phone carries any.
        if hello.paired == true {
            await client.transport.learned(hello.endpoints)
            let learned = endpoint.updated(with: hello.endpoints)
            if learned != endpoint {
                endpoint = learned
                addressIndex = learned.addresses.firstIndex(of: client.address) ?? 0
            }
        }
        publish()
        if let side = hello.needsUpdate(clientBuild: info.build) { return .stop(.needsUpdate(mac: side == .mac)) }
        if hello.paired == false { return .stop(.unpaired) }
        if !hello.remoteOn { return .backoff("Remote is off on \(endpoint.name)") }
        return nil
    }

    private func connect(_ early: Dialed?) async -> Next {
        let dialed: Dialed
        if let early { dialed = early } else {
            do { dialed = try await dial() } catch { return .backoff(error.localizedDescription) }
        }
        let socket = dialed.socket
        guard !Task.isCancelled else {
            socket.close(code: 1000, reason: nil)
            return .stop(.idle)
        }
        self.socket = socket
        bye = nil
        socketGeneration += 1
        let generation = socketGeneration
        let keepalive = Task { await self.keepalive(socket, generation) }
        defer {
            keepalive.cancel()
            probe?.cancel()
            if !Task.isCancelled { socketGeneration += 1 }
        }
        do {
            // The hello got through and this didn't, so it was on a path the hello has since left.
            do { try await dialed.hello.value } catch let lost as URLError where early != nil && RoutedTransport.lost.contains(lost.code) { return .now }
            while !Task.isCancelled {
                let message = try await socket.receive()
                guard !Task.isCancelled else { return .stop(.idle) }
                proven()
                guard let text = Self.frameText(message) else { continue }
                guard let envelope = try? JSONDecoder.reader().decode(EventEnvelope.self, from: Data(text.utf8)) else {
                    if let next = await skipped(Data(text.utf8)) { socket.close(code: 1000, reason: nil); return next }
                    continue
                }
                if let next = await handle(envelope, text) {
                    socket.close(code: 1000, reason: nil)
                    return next
                }
            }
            return .stop(.idle)
        } catch let closed as SocketClosed {
            return Self.next(after: closed, bye: bye)
        } catch {
            return .backoff(error.localizedDescription)
        }
    }

    static func next(after closed: SocketClosed, bye: String?) -> Next {
        switch closed.code {
        case 1000: .backoff(bye.map { "Side A on the Mac closed (\($0))" } ?? "Connection closed (1000)")
        case 4008: .now
        case 4401: .stop(.unpaired)
        case 4426: .stop(.needsUpdate(mac: closed.reason?.contains("mac") ?? false))
        case 4429: .after(10, "Too many connections to the Mac")
        case 1001: .backoff(bye.map { "Side A on the Mac closed (\($0))" } ?? "Side A on the Mac closed")
        default: .backoff(closed.reason.flatMap { $0.isEmpty ? nil : $0 } ?? "Connection closed (\(closed.code))")
        }
    }

    private func handle(_ envelope: EventEnvelope, _ text: String) async -> Next? {
        let event = envelope.event
        switch event {
        case .welcome(let welcome):
            recon.welcomed(welcome)
            cause = .unknown
            welcomed = true
            liveSince = now()
            if welcome.snapshotOverREST {
                do {
                    let snapshot = try await client.get("/v1/state", as: StateSnapshot.self)
                    guard !Task.isCancelled else { return .stop(.idle) }
                    recon.apply(snapshot)
                } catch { return .backoff(error.localizedDescription) }
                set(.live(since: liveSince))
                publish()
            } else if !recon.awaitingSnapshot {
                set(.live(since: liveSince))
            }
            var cursors: [SessionKey: Cursor?] = [:]
            for (key, feed) in feeds {
                cursors[key] = await feed.cursor
                await feed.reloadNow()
            }
            guard !Task.isCancelled else { return .stop(.idle) }
            if !recon.awaitingSnapshot {
                await subscribe(cursors)
                await sendPresence()
                drainAttempt = 0
                Task { await self.drain() }
            }
            return nil
        case .snapshot(let snapshot):
            let wasAwaiting = recon.awaitingSnapshot
            let wasCaughtUp = stored.caughtUp
            recon.apply(snapshot)
            let becameLive = !stored.connection.isLive
            if becameLive || wasAwaiting { set(.live(since: liveSince)) }
            publish()
            if becameLive || wasAwaiting {
                var cursors: [SessionKey: Cursor?] = [:]
                for (key, feed) in feeds { cursors[key] = await feed.cursor }
                await subscribe(cursors)
                await sendPresence()
                drainAttempt = 0
                Task { await self.drain() }
            } else if !wasCaughtUp, stored.caughtUp {
                drainAttempt = 0
                Task { await self.drain() }
            }
            return nil
        case .bye(let reason):
            bye = reason
            if let said = Connection.Cause(goodbye: reason) { cause = said }
            return nil
        case .transcriptAppend(let delta), .transcriptReplace(let delta):
            await feeds[delta.sessionID]?.receive(event)
            return nil
        case .transcriptReset(let session, _):
            await feeds[session]?.receive(event)
            return nil
        case .unknown(type: CallUpdateFrame.type): return direct(text)
        default: break
        }
        let wasCaughtUp = stored.caughtUp
        switch recon.receive(seq: envelope.seq, event) {
        case .ignored: return nil
        case .reflected:
            if !wasCaughtUp && stored.caughtUp { Task { await self.drain() } }
            return nil
        // A skipped event: reconnect with lastSeq and let the server repair from its ring or a snapshot.
        case .gap: return .now
        case .applied(let effects):
            settle(effects)
            publish()
            if !wasCaughtUp && stored.caughtUp { Task { await self.drain() } }
            return nil
        }
    }

    private func settle(_ effects: [Reconciler.Effect]) {
        for effect in effects {
            switch effect {
            case .settle(let item, let resolution):
                record(item.id, .answeredElsewhere(resolution))
                let outbox = outbox
                Task { await outbox.remove(item.id) }
            }
        }
    }

    func drain() async {
        guard stored.connection.isLive, stored.caughtUp, client.stalls.stall == nil else { return }
        guard !draining else {
            drainAgain = true
            return
        }
        draining = true
        drainAgain = false
        defer { draining = false }
        // Targets whose oldest item is waiting to be retried: only their later items wait with it.
        var held: Set<String> = []
        var retryIn: Double?
        var emptied = false
        defer {
            if let retryIn {
                drainRetry?.cancel()
                drainRetry = Task {
                    try? await Task.sleep(for: .seconds(retryIn))
                    if !Task.isCancelled { await self.drain() }
                }
            }
        }
        while stored.connection.isLive, stored.caughtUp, client.stalls.stall == nil {
            // Claimed in one transaction, so another process (a notification action, an intent) never posts it too.
            guard var item = await outbox.claim(for: endpoint.macID, by: owner, now: now(), skipping: held) else {
                await afterEmptyClaim?()
                if !drainAgain { await syncPending() }
                await afterQueueRead?()
                guard drainAgain else {
                    emptied = true
                    break
                }
                drainAgain = false
                continue
            }
            if item.deadline <= now() {
                _ = await finishOrHold(item, .notDelivered, held: &held, retryIn: &retryIn)
                continue
            }
            do {
                var request = try await client.request(item.method, item.path, body: item.body.isEmpty ? nil : item.body, idempotencyKey: item.idempotencyKey)
                if let confirm = item.confirm { request.setValue(confirm, forHTTPHeaderField: ConfirmSignature.header) }
                if await finishOrHold(item, .delivered(try await client.send(request).0), held: &held, retryIn: &retryIn) {
                    drainAttempt = 0
                }
            } catch let failure as RemoteFailure where failure.status == 401
                        && [.confirmRequired, .confirmInvalid].contains(failure.error.code) {
                // The answer needed a signature it didn't carry (or one that ran out): the device is still paired.
                _ = await finishOrHold(item, .failed(failure.error), held: &held, retryIn: &retryIn)
            } catch let failure as RemoteFailure where failure.status == 401 {
                await outbox.release(item.id)
                guard lifecycle == .running else { return }
                lifecycle = .terminal(.unpaired)
                halt(to: .unpaired)
                return
            } catch let failure as RemoteFailure where failure.status == 409 && failure.error.code == .alreadyResolved {
                _ = await finishOrHold(item, .answeredElsewhere(nil), held: &held, retryIn: &retryIn)
            } catch let failure as RemoteFailure where failure.status == 409 && failure.error.code == .outcomeUnknown {
                _ = await finishOrHold(item, .unknown, held: &held, retryIn: &retryIn)
            } catch let failure as RemoteFailure where !failure.retryable {
                _ = await finishOrHold(item, .failed(failure.error), held: &held, retryIn: &retryIn)
            } catch {
                item.attempts += 1
                item.lastError = (error as? RemoteFailure)?.error ?? APIError(code: ErrorCode(rawValue: "network"), message: error.localizedDescription, retryable: true)
                await outbox.update(item)
                await outbox.release(item.id)
                await reloadPending()
                held.insert(item.target)
                if retryIn == nil {
                    retryIn = (error as? RemoteFailure)?.retryAfter ?? timing.backoff(drainAttempt)
                    drainAttempt += 1
                }
            }
        }
        // Nothing left it may take. What is still queued is another process's, or waits behind it, and nothing tells this
        // drain when that process lets go: its claim lapses, it gives the item back, or it finishes it.
        if emptied, stored.connection.isLive, retryIn == nil, !stored.pending.isEmpty { retryIn = timing.claimRecheck }
    }

    private func finishOrHold(_ item: Outbox.Item, _ outcome: OutboxOutcome, held: inout Set<String>, retryIn: inout Double?) async -> Bool {
        if await finish(item, outcome) { return true }
        held.insert(item.target)
        if retryIn == nil {
            retryIn = timing.backoff(drainAttempt)
            drainAttempt += 1
        }
        return false
    }

    func setAfterEmptyClaim(_ hook: (@Sendable () async -> Void)?) { afterEmptyClaim = hook }
    func setAfterQueueRead(_ hook: (@Sendable () async -> Void)?) { afterQueueRead = hook }
    func markCaughtUpForTest() {
        lifecycle = .running
        stored.caughtUp = true
    }
    func installSocketForTest(_ testSocket: any SocketConnection) { socket = testSocket }

    func applyHelloForTest(_ hello: Hello) { stored.hello = hello }

    @discardableResult
    private func finish(_ item: Outbox.Item, _ outcome: OutboxOutcome) async -> Bool {
        // Taken, or already settled: the Mac no longer has it open, whichever of the response and its event comes first.
        switch outcome {
        case .delivered, .answeredElsewhere: if let request = item.answering { recon.closed(request) }
        default: break
        }
        var removed = await outbox.remove(item.id)
        if !removed {
            removed = await outbox.remove(item.id)
            if !removed { KitLog.log(.sync, "outbox remove failed twice for \(item.id)") }
        }
        settled[item.id] = item
        record(item.id, outcome)
        await reloadPending()
        return removed
    }

    private func reloadPending() async {
        await loadPending()
        publish()
        watchExpiry()
    }

    /// Reads the queue into `pending`. A read that failed leaves the last good list, and one that a later read overtook
    /// is dropped, so an older answer never replaces a newer one.
    private func loadPending() async {
        pendingReads += 1
        let read = pendingReads
        guard let rows = await outbox.read(for: endpoint.macID), read == pendingReads else { return }
        stored.pending = rows
    }

    private func syncPending() async {
        let before = stored.pending
        await loadPending()
        guard stored.pending != before else { return }
        publish()
        watchExpiry()
    }

    /// An item past its `expiresAt` settles as undelivered even when the engine can't connect: a stopped one never
    /// drains, and the screens wait for an outcome.
    private func watchExpiry() {
        expiry?.cancel()
        guard let soonest = stored.pending.map(\.deadline).min() else { return expiry = nil }
        let wait = max(timing.expiryRecheck, soonest - now())
        expiry = Task {
            try? await Task.sleep(for: .seconds(wait))
            if !Task.isCancelled { await self.settleExpired() }
        }
    }

    private func settleExpired() async {
        let expired = await outbox.claimExpired(for: endpoint.macID, by: owner, now: now())
        for item in expired { await finish(item, .notDelivered) }
        guard expired.isEmpty else { return }
        // Past its time but held: another process claimed it (its claim is younger than `Outbox.claimLifetime`), or it
        // finished it. Nothing else may touch the queue from here (a stopped engine never drains), so look again, and drop
        // from `pending` what the queue no longer holds.
        await syncPending()
        watchExpiry()
    }

    func sendPresence() async {
        guard stored.connection.isLive else { return }
        await send(.presence(foreground: foreground, viewing: viewing))
    }

    func set(_ connection: Connection) {
        guard stored.connection != connection else { return }
        stored.connection = connection
        publish()
    }

    func publish() {
        recon.project()
        guard !flushing else { return }
        flushing = true
        flushGeneration &+= 1
        let generation = flushGeneration
        flushTask = Task {
            if timing.coalesce > 0 { try? await Task.sleep(for: .seconds(timing.coalesce)) }
            guard !Task.isCancelled, generation == self.flushGeneration else { return }
            flush()
        }
    }

    private func flush() {
        flushing = false
        flushTask = nil
        continuation.yield(stored)
        for observer in observers.values { observer.yield(stored) }
    }
}
