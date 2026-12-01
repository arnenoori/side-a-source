import Foundation
import SideACore
import SideAProtocol

/// The Mac's side of a call (docs/remote/call.md). The phone's audio goes straight to OpenAI; the broker creates the Live
/// session with the key the Mac holds for dictation, attaches to its control socket before the phone gets its answer, and
/// runs everything else there. When the voice hands work over, a delegate decides what it is (Claude on the user's own
/// login, or OpenAI's delegated model), and the broker carries that out: it answers the read-only tools itself, turns
/// `tell_agent` into a proposal the phone sends, and tells the call what the session does. It never types into a session
/// or replies to one: only the phone's signed reply, through the ordinary reply route, does that.
@MainActor @Observable final class CallBroker {
    static let enabledKey = "remote.calls"
    static let voiceKey = "remote.calls.voice"
    static let defaultVoice = "marin"
    /// A Claude delegate dropped from a call sits out new calls this long, so a broken login doesn't cost every call two tries.
    static let benchedFor: Double = 900

    /// What the broker reads of the Mac, injected so tests give it a session of their own.
    struct Sources {
        /// The OpenAI key dictation uses; nil when there is none.
        var key: @MainActor () -> String?
        var session: @MainActor (SessionKey) -> RemoteSession?
        var request: @MainActor (RequestID) -> RemoteRequest?
        /// The session's recent transcript, oldest first.
        var transcript: @MainActor (SessionKey) async -> [TranscriptMessage]
        /// The key of a reply with exactly these words the reply route sent for this session at or after the time.
        var sent: @MainActor (SessionKey, String, Double) -> String?
        /// Whether the reply route is still sending a reply with these words.
        var sending: @MainActor (SessionKey, String, Double) -> Bool = { _, _, _ in false }
        /// The session's permission mode, as the reply route reads it: nil outside for no session, nil inside for a mode
        /// that can't be read, which needs Face ID like a permissive one.
        var mode: @MainActor (SessionKey) -> PermissionMode?? = { _ in .some(nil) }
        /// Claude on the user's own login, when this Mac has one a call can use; without it OpenAI's delegated model decides.
        var claude: @MainActor () async -> (any CallDelegate)? = { nil }
    }

    struct Timing {
        var lease = Double(CallRoute.leaseSeconds)
        var longest = Double(CallRoute.longestSeconds)
        /// OpenAI's replay window: a control socket gone longer than this ends the call.
        var gap = CallRoute.replayWindow
        var tick: Double = 1
        /// How often the control socket is pinged: one that stops answering for longer than `gap` is as gone as a dropped one.
        var ping: Double = 2
        /// How long a proposal waits on screen before it lapses.
        var proposalWait: Double = 120
        /// For `session.closed`, after `session.close`.
        var closing: Double = 5
        /// After saying the session ended, before ending the call.
        var grace: Double = 6
        /// How long a read-back of an ended call is kept.
        var kept: Double = 600
        /// How long a client delegation waits for the caller's last words, should they arrive after it.
        var words: Double = 0.5
        /// A decision not in by then has the voice say a short "one moment"; one in by then is the first thing it says.
        var filler: Double = 1.2
    }

    @MainActor final class Call {
        let id: String
        let session: SessionKey
        let device: String
        /// OpenAI's session id.
        let live: String
        let key: String
        let started: Date
        var lease: Date
        var state = CallState.live
        var ended: CallEndReason?
        var socket: (any LiveSocket)?
        var droppedAt: Date?
        var pinged = Date()
        var pingSent: Date?
        var reattaching = false
        var ledger = LiveCallLedger()
        var proposals: LiveCallProposals
        /// The phone's Face ID at the start, for this call's instructions to this session; never stored.
        var grant = LiveCallGrant()
        /// The hands-free proposal a reply took under the grant, and that reply's idempotency key: no other key gets it.
        var grantTaken: (proposal: String, key: String)?
        var feed = LiveCallFeed()
        var delegation = LiveCall.Delegation.responses
        /// Who decides a client delegation, in order; the first is passed over after two failures in a row.
        var delegates: [any CallDelegate] = []
        var strikes = 0
        var conversation = LiveCallConversation()
        /// Client delegations held and not yet answered.
        var deciding: Set<String> = []
        /// Decisions waiting for the caller's words up to an offset.
        var listening: [UUID: (offset: Int?, done: CheckedContinuation<Void, Never>)] = [:]
        var usage: (seconds: Int, active: Int?, paused: Int?)?
        var outbox: [LiveCommand] = []
        var pumping = false
        var sent = 0
        var rounds = 0
        var closedBySession = false
        var endAt: Date?
        /// Ticks in a row that couldn't find the session, and that couldn't find it to read its mode under the grant. One
        /// can be a registry file caught mid-write, so only the second in a row ends anything.
        var missed = 0, unfound = 0
        /// Reflected audio frames dropped unread; counted, never kept.
        var audio = 0
        var ticks = 0
        var tasks: [Task<Void, Never>] = []

        init(id: String, session: SessionKey, device: String, live: String, key: String, lease: Date) {
            self.id = id; self.session = session; self.device = device; self.live = live; self.key = key
            started = Date()
            self.lease = lease
            proposals = LiveCallProposals(callID: id, sessionID: session)
        }

        var update: CallUpdate {
            CallUpdate(callID: id, sessionID: session, state: state, proposal: (proposals.pending ?? proposals.last)?.wire, ended: ended,
                       handsFree: grant.on && state == .live ? true : nil)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var on: Bool
    /// The voice a call speaks with when the phone names none.
    private(set) var voice: String
    @ObservationIgnored var sources: Sources
    @ObservationIgnored var transport: any LiveTransport
    @ObservationIgnored var timing = Timing()
    /// Sends `call.update` to the device on the call.
    @ObservationIgnored var publish: @MainActor (CallUpdate, String) -> Void
    @ObservationIgnored var log = RemoteLog.shared
    /// Seconds on a clock that only goes forward, for the grant's window: the wall clock can be set back.
    @ObservationIgnored var uptime: @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// A call's grant ended (the phone, the mode, the call): what was queued under it can't stand in for Face ID.
    @ObservationIgnored var grantEnded: @MainActor (String) -> Void = { _ in }
    #if DEBUG
    /// Runs between the plan of a reply under the grant and its send, where a test changes what the send checks again.
    @ObservationIgnored var grantedReplyPlanned: (@MainActor () -> Void)?
    /// Runs in a ping's task before the ping goes, where a test holds it up as a main thread busy elsewhere would.
    @ObservationIgnored var pingWaits: (@MainActor () async -> Void)?
    #endif
    @ObservationIgnored private(set) var current: Call?
    /// The device whose call is starting.
    @ObservationIgnored private var starting: String?
    /// Bumped by whatever would end a call while one is still starting, with no `current` to end: the start reads it
    /// before its first wait and again once attached.
    @ObservationIgnored private var calledOff = 0
    @ObservationIgnored private var closing: [Call] = []
    @ObservationIgnored private var endedCalls: [SessionKey: (update: CallUpdate, device: String, at: Date)] = [:]
    @ObservationIgnored private var budget = LiveCallBudget()
    @ObservationIgnored var claudeBenched: Date?

    init(defaults: UserDefaults, sources: Sources, transport: any LiveTransport = OpenAILive(), publish: @escaping @MainActor (CallUpdate, String) -> Void) {
        self.defaults = defaults; self.sources = sources; self.transport = transport; self.publish = publish
        on = defaults.bool(forKey: Self.enabledKey)
        voice = defaults.string(forKey: Self.voiceKey).flatMap { LiveCall.voices.contains($0) ? $0 : nil } ?? Self.defaultVoice
    }

    /// The `call` capability: Calls on, and a key to call with. The key is only looked for once Calls is on.
    var offered: Bool { on && sources.key() != nil }

    /// A call is on or still starting.
    var onCall: Bool { current != nil || starting != nil }

    func set(_ value: Bool) {
        on = value
        defaults.set(value, forKey: Self.enabledKey)
        if !value { end(.callsOff) }
    }

    func setVoice(_ name: String) {
        guard LiveCall.voices.contains(name) else { return }
        voice = name
        defaults.set(name, forKey: Self.voiceKey)
    }

    // MARK: Routes

    /// `handsFree`: the route checked the confirm key's signature over the grant's own subject.
    func start(_ sessionID: SessionKey, _ ask: CallStart, device: String, handsFree: Bool = false) async -> Result<CallStarted, CallFailure> {
        guard on, let key = sources.key() else { return .failure(.off) }
        guard current == nil, starting == nil else { return .failure(.busy) }
        guard !ask.sdp.isEmpty, ask.sdp.utf8.count <= CallRoute.largestOffer else { return .failure(.badOffer) }
        guard let session = sources.session(sessionID) else { return .failure(.noSession) }
        let left = budget.left(now: Date().timeIntervalSince1970)
        guard left >= 60 else { return .failure(.limited(retryAfter: 300)) }
        starting = device
        defer { starting = nil }
        let generation = calledOff
        let resting = claudeBenched.map { -$0.timeIntervalSinceNow < Self.benchedFor } ?? false
        let claude = Task { [sources] in resting ? nil : await sources.claude() }
        let digest = LiveCallDigest.make(await sources.transcript(sessionID))
        let context = Self.context(session, digest: digest)
        let delegate = await claude.value
        guard generation == calledOff else { return .failure(.off) }
        let delegation: LiveCall.Delegation = delegate == nil ? .responses : .client
        guard let body = try? LiveCall.create(context, offer: ask.sdp, voice: ask.voice ?? voice, delegation: delegation) else { return .failure(.badOffer) }
        let created: LiveCall.Created, socket: any LiveSocket
        do throws(CallFailure) {
            created = try await transport.create(body, key: key)
        } catch {
            log("call refused (\(error.logName)) for session \(sessionID.prefix(8)), device \(device.prefix(6))")
            return .failure(error)
        }
        do throws(CallFailure) {
            socket = try await transport.attach(created.id, key: key)
        } catch {
            // No broker, no call: the phone never gets an answer to connect with.
            let transport = transport
            Task { await transport.hangup(created.id, key: key) }
            log("call refused (couldn't attach) for session \(sessionID.prefix(8)), device \(device.prefix(6))")
            return .failure(error)
        }
        guard generation == calledOff else {
            socket.close()
            let transport = transport
            Task { await transport.hangup(created.id, key: key) }
            log("call for session \(sessionID.prefix(8)), device \(device.prefix(6)) called off while it started; hung up")
            return .failure(.off)
        }
        let call = Call(id: "call_" + String(UInt64.random(in: 1...UInt64.max), radix: 16), session: sessionID, device: device, live: created.id,
                        key: key, lease: Date().addingTimeInterval(timing.lease))
        call.socket = socket
        call.delegation = delegation
        call.delegates = delegate.map { [$0, ResponsesCallDelegate(transport: transport, key: key)] } ?? []
        if handsFree { grant(call) }
        current = call
        for delegate in call.delegates { delegate.warm(context) }
        read(call, socket)
        call.tasks.append(Task { [weak self] in await self?.ticking(call) })
        log("call \(call.id.suffix(6)) started on session \(sessionID.prefix(8)) for device \(device.prefix(6)), \(delegate?.name ?? "openai") decides\(call.grant.on ? ", hands-free" : "")")
        publish(call.update, device)
        guard on, sources.key() != nil else {
            end(.callsOff)
            return .failure(.off)
        }
        return .success(CallStarted(callID: call.id, sdp: created.sdp, leaseSeconds: Int(timing.lease), maxSeconds: Int(min(timing.longest, left)),
                                    handsFree: call.grant.on ? true : nil))
    }

    static func context(_ session: RemoteSession, digest: String) -> LiveCall.Context {
        LiveCall.Context(title: session.title, folder: session.cwd, agent: session.agent, status: session.status, step: session.step,
                         waitingFor: session.waitingFor, digest: digest)
    }

    func readBack(_ sessionID: SessionKey, device: String) -> Result<CallUpdate, CallFailure> {
        if let call = current, call.session == sessionID {
            return call.device == device ? .success(call.update) : .failure(.notOwner)
        }
        guard let ended = endedCalls[sessionID], -ended.at.timeIntervalSinceNow < timing.kept else { return .failure(.notFound) }
        return ended.device == device ? .success(ended.update) : .failure(.notOwner)
    }

    func renew(_ sessionID: SessionKey, _ callID: String, device: String) -> Result<CallLease, CallFailure> {
        switch owned(sessionID, callID, device) {
        case .failure(let failure): return .failure(failure)
        case .success(let call):
            call.lease = Date().addingTimeInterval(timing.lease)
            return .success(CallLease(leaseSeconds: Int(timing.lease), state: call.state))
        }
    }

    func hangUp(_ sessionID: SessionKey, _ callID: String, device: String) -> Result<Void, CallFailure> {
        if let ended = endedCalls[sessionID], ended.update.callID == callID {
            return ended.device == device ? .success(()) : .failure(.notOwner)
        }
        return owned(sessionID, callID, device).map { end($0, .hungUp) }
    }

    func acknowledge(_ sessionID: SessionKey, _ callID: String, _ proposalID: String, _ ack: CallProposalAck, device: String) -> Result<CallUpdate, CallFailure> {
        let call: Call
        switch owned(sessionID, callID, device) {
        case .failure(let failure): return .failure(failure)
        case .success(let found): call = found
        }
        let before = call.proposals.pending?.id == proposalID ? call.proposals.pending : call.proposals.last
        switch call.proposals.acknowledge(proposalID, ack.outcome, key: ack.item?.key, reason: ack.reason) {
        case .failure: return .failure(.proposalGone)
        case .success(let proposal):
            guard before?.id == proposalID else { return .success(call.update) }
            // The reply route's own answer is the truer word: queued replies wait for the turn's end. It can come after the
            // route's record already had the proposal sent.
            let queued = ack.outcome == .sent ? call.proposals.delivered(ack.item?.delivery) : nil
            // The same answer again changes nothing; the first one, or the truth arriving late, settles it.
            guard before != proposal || queued != nil else { return .success(call.update) }
            if proposal.state == .proposed {
                // `confirm_required`: still the user's to send, with Face ID on the phone.
                log("call \(call.id.suffix(6)) proposal \(proposal.id.suffix(6)) waits for Face ID")
                publish(call.update, call.device)
                say(call, [.commentary(proposal.started.spoken)])
                return .success(call.update)
            }
            settled(call, queued ?? proposal)
            return .success(call.update)
        }
    }

    func owned(_ sessionID: SessionKey, _ callID: String, _ device: String) -> Result<Call, CallFailure> {
        guard let call = current, call.session == sessionID, call.id == callID else { return .failure(.notFound) }
        return call.device == device ? .success(call) : .failure(.notOwner)
    }

    // MARK: Ending

    /// Whatever call is up or starting, for a reason that isn't about one call: Remote off, sleep, the key gone, Calls off.
    func end(_ reason: CallEndReason) {
        if let current { end(current, reason) } else if let starting { callOff(starting, reason) }
    }

    func revoked(_ device: String) {
        if let current, current.device == device { end(current, .revoked) } else if starting == device { callOff(device, .revoked) }
    }

    /// A call still starting has no `current` to end: its start sees this once its waits are over, and hangs up.
    private func callOff(_ device: String, _ reason: CallEndReason) {
        calledOff += 1
        log("call starting for device \(device.prefix(6)) called off (\(reason.rawValue))")
    }

    func keyRemoved() { end(.keyRemoved) }

    func end(_ call: Call, _ reason: CallEndReason, saying last: String? = nil) {
        guard call.state == .live else { return }
        call.state = .ended
        call.ended = reason
        call.grant.end()
        grantEnded(call.id)
        for delegate in call.delegates { delegate.close() }
        call.heardAll()
        if let proposal = call.proposals.end() { log("call \(call.id.suffix(6)) ended with proposal \(proposal.id.suffix(6)) unsent") }
        budget.record(start: call.started.timeIntervalSince1970, end: Date().timeIntervalSince1970)
        if current === call { current = nil }
        endedCalls = endedCalls.filter { -$0.value.at.timeIntervalSinceNow < timing.kept }
        endedCalls[call.session] = (call.update, call.device, Date())
        let billed = call.usage.map { ", OpenAI billed \($0.seconds) s (\($0.active ?? $0.seconds) active)" } ?? ""
        log("call \(call.id.suffix(6)) ended (\(reason.rawValue)) after \(Int(-call.started.timeIntervalSinceNow)) s, \(call.rounds) tool calls\(billed), \(call.audio) audio frames dropped")
        publish(call.update, call.device)
        guard !call.closedBySession else { return finish(call) }
        closing.append(call)
        // session.close cancels what's queued, so nothing goes after it; what's already in flight still drains.
        call.outbox = (last.map { [LiveCommand.commentary($0)] } ?? []) + [.close]
        if call.socket != nil { pump(call) } else { hangUp(call) }
        call.tasks.append(Task { [weak self, wait = timing.closing, sent = call.socket != nil] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, self.closing.contains(where: { $0 === call }) else { return }
            self.log("call \(call.id.suffix(6)) closed without OpenAI confirming it")
            // A half-open socket takes session.close and says nothing: the documented hang-up, so the call doesn't run on.
            if sent { self.hangUp(call) }
            self.finish(call)
        })
    }

    /// OpenAI's REST hang-up, best effort: for a call with no socket to say session.close on, or one that never confirmed it.
    private func hangUp(_ call: Call) {
        let transport = transport
        Task { await transport.hangup(call.live, key: call.key) }
    }

    private func finish(_ call: Call) {
        closing.removeAll { $0 === call }
        call.socket?.close()
        call.socket = nil
        for task in call.tasks { task.cancel() }
        call.tasks = []
    }

    // MARK: The control socket

    private func read(_ call: Call, _ socket: any LiveSocket) {
        call.tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                let text: String
                do { text = try await socket.receive() } catch {
                    self?.dropped(call, socket)
                    return
                }
                self?.received(text, call)
            }
        })
    }

    private func received(_ text: String, _ call: Call) {
        switch LiveFrames.parse(text) {
        case .audio: call.audio += 1
        case .unreadable: break
        case .event(let id, let event):
            guard call.ledger.first(id) else { return }
            handle(event, call)
        }
    }

    private func handle(_ event: LiveEvent, _ call: Call) {
        switch event {
        case .functionCall(_, let function):
            guard call.state == .live else { return }
            tool(function, call)
        case .delegated(let delegation):
            // The caller's turn ended, whoever answers it: what the grant may send on.
            call.grant.delegated(offset: delegation.offset, at: uptime())
            // A Responses delegation is OpenAI's to answer; its function calls come as above.
            guard call.state == .live, delegation.forClient, call.delegation == .client else { return }
            delegate(delegation, call)
        case .heard(let piece, let at, let end):
            call.conversation.heard(piece, at: at)
            call.grant.heard(piece, start: at, end: end, at: uptime())
            call.heardMore()
        case .said(let piece, let at, let end):
            call.conversation.said(piece)
            call.grant.said(piece, start: at, end: end)
        case .usage(let seconds, let active, let paused): call.usage = (seconds, active, paused)
        case .closed(let reason, let seconds):
            log("call \(call.id.suffix(6)) closed by OpenAI (\(reason.isEmpty ? "no reason" : reason))\(seconds.map { ", \($0) s billed" } ?? "")")
            call.closedBySession = true
            if call.state == .live { end(call, .provider) } else { finish(call) }
        case .error(let code, _, _):
            log("call \(call.id.suffix(6)) error \(code ?? "unknown")")
        default:
            break
        }
    }

    private func dropped(_ call: Call, _ socket: any LiveSocket) {
        guard call.socket === socket else { return }
        call.socket = nil
        call.pingSent = nil
        guard call.state == .live else {
            // Gone before OpenAI said the call closed: whether session.close reached it is unknown.
            if closing.contains(where: { $0 === call }) { hangUp(call) }
            return finish(call)
        }
        call.droppedAt = Date()
        log("call \(call.id.suffix(6)) lost its control socket; attaching again")
        reattach(call)
    }

    private func reattach(_ call: Call) {
        guard !call.reattaching else { return }
        call.reattaching = true
        call.tasks.append(Task { [weak self] in
            defer { call.reattaching = false }
            for attempt in 1...6 {
                guard let self, call.state == .live, call.socket == nil else { return }
                do throws(CallFailure) {
                    let socket = try await self.transport.attach(call.live, key: call.key)
                    guard call.state == .live else { return socket.close() }
                    call.socket = socket
                    call.pinged = Date()
                    self.read(call, socket)
                    let gap = -(call.droppedAt ?? Date()).timeIntervalSinceNow
                    call.droppedAt = nil
                    if gap > self.timing.gap {
                        // What happened meanwhile wasn't all replayed: no proposal is safe to finish.
                        self.log("call \(call.id.suffix(6)) attached again after \(String(format: "%.1f", gap)) s, past the replay; ending it")
                        self.end(call, .lostMac, saying: "The connection to the Mac dropped for too long, so this call is ending. Nothing more will be proposed.")
                    } else {
                        self.log("call \(call.id.suffix(6)) attached again after \(String(format: "%.1f", gap)) s")
                        self.pump(call)
                    }
                    return
                } catch {
                    try? await Task.sleep(for: .milliseconds(150 * attempt))
                }
            }
        })
    }

    /// Sends what's queued, in order, one at a time. A send that fails stays at the front for the next socket; a function
    /// result or delegation answer whose sending failed is marked unknown, so it's sent again as it was, never worked out
    /// again.
    func pump(_ call: Call) {
        guard !call.pumping, let socket = call.socket else { return }
        call.pumping = true
        call.tasks.append(Task { [weak self] in
            defer {
                call.pumping = false
                // A socket attached while this one's send was out found the pump busy and left what's queued to it.
                if call.socket != nil, call.socket !== socket, !call.outbox.isEmpty { self?.pump(call) }
            }
            while call.socket === socket, !call.outbox.isEmpty {
                let next = call.outbox.removeFirst()
                call.sent += 1
                do { try await socket.send(next.encoded(eventID: "sa-\(call.id.suffix(6))-\(call.sent)")) } catch {
                    call.outbox.insert(next, at: 0)
                    if let settled = next.settles { call.ledger.lost(settled.id, settled.payload) }
                    return
                }
                if let settled = next.settles { call.ledger.answered(settled.id, settled.payload) }
            }
        })
    }

    func say(_ call: Call, _ commands: [LiveCommand]) {
        guard call.state == .live else { return }
        call.outbox += commands
        pump(call)
    }

    /// A function call's result, then the continuation.
    func answer(_ call: Call, _ callID: String, _ output: String) {
        say(call, [.output(callID: callID, output: output), .resume])
    }

    /// A client delegation's answer: what the voice says next.
    func answer(_ call: Call, delegation id: String, _ text: String) {
        call.deciding.remove(id)
        say(call, [.answer(delegationID: id, text: text)])
    }

    // MARK: Time

    private func ticking(_ call: Call) async {
        while call.state == .live, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(timing.tick))
            guard call.state == .live else { return }
            await tick(call)
        }
    }

    /// Timed from when it goes, not from the tick that asked for it: a main thread busy in between is not the socket's
    /// silence. `pinged` spaces them out meanwhile.
    private func ping(_ call: Call, _ socket: any LiveSocket) {
        call.pinged = Date()
        Task {
            #if DEBUG
            await pingWaits?()
            #endif
            guard call.socket === socket else { return }
            let sent = Date()
            call.pingSent = sent
            // A ping that fails is the read loop's to notice.
            do { try await socket.ping() } catch { return }
            if call.socket === socket, call.pingSent == sent { call.pingSent = nil }
        }
    }

    private func tick(_ call: Call) async {
        let now = Date()
        if now > call.lease { return end(call, .leaseLapsed) }
        if now.timeIntervalSince(call.started) >= timing.longest
            || budget.left(now: now.timeIntervalSince1970, running: call.started.timeIntervalSince1970) <= 0 { return end(call, .tooLong) }
        if call.socket == nil, let dropped = call.droppedAt, now.timeIntervalSince(dropped) > timing.gap {
            log("call \(call.id.suffix(6)) control socket gone \(String(format: "%.1f", now.timeIntervalSince(dropped))) s, past the replay; ending it")
            return end(call, .lostMac)
        }
        if let endAt = call.endAt, now >= endAt { return end(call, .sessionEnded) }
        if let socket = call.socket {
            // A half-open connection never fails a receive: only an unanswered ping shows events have stopped arriving.
            if let sent = call.pingSent, now.timeIntervalSince(sent) > timing.gap {
                log("call \(call.id.suffix(6)) control socket silent \(String(format: "%.1f", now.timeIntervalSince(sent))) s, past the replay; ending it")
                return end(call, .lostMac)
            }
            if call.pingSent == nil, now.timeIntervalSince(call.pinged) >= timing.ping { ping(call, socket) }
        }
        await observe(call, now)
        call.ticks += 1
    }
}
