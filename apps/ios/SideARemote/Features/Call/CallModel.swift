import Foundation
import Observation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// One call about one session: its state, what was said, and the instruction it proposed. What the session is doing and
/// what it asks are read from the session's own stores, so the call screen and the transcript never disagree.
@Observable
final class CallModel: Identifiable {
    nonisolated deinit {}

    let id = UUID()
    let sessionID: SessionKey
    let macID: String

    private(set) var state: CallPhase = .idle
    private(set) var muted = false
    private(set) var captions: [CallCaption] = []
    private(set) var levels = CallLevels.silent
    private(set) var handoff: CallHandoff?
    private(set) var connectedAt: Date?
    private(set) var endedAt: Date?
    /// Take Back refused by the Mac, for the card's haptic.
    private(set) var takeBackFailures = 0
    /// Taking the reply out of the Mac's queue, which its bubble doesn't show until the Mac has answered.
    private(set) var removing = false
    /// The host took this call's hands-free grant, given with Face ID at the start, and nothing has ended it since: only
    /// the start turns it on, and only for this call; the host's word, a tap on the notice or the call's end turns it off.
    private(set) var handsFree = false
    /// Face ID is up for the grant, before the host has answered the start.
    private(set) var askingHandsFree = false

    @ObservationIgnored weak var model: AppModel?
    /// Once, when it is over.
    @ObservationIgnored var onEnd: ((CallModel) -> Void)?
    @ObservationIgnored private var line: CallLine?
    /// The host said the grant is off before the start's answer arrived: that answer can't turn it on.
    @ObservationIgnored private var grantWithdrawn = false
    @ObservationIgnored private var dialing: Task<Void, Never>?
    @ObservationIgnored private var listening: [Task<Void, Never>] = []
    @ObservationIgnored private let now: () -> Date
    /// What this phone did with each proposal, so one delivered again (a reconnect, the read-back) shows what became of
    /// it and is never sent twice.
    @ObservationIgnored private var answered: [String: CallHandoff.Decision] = [:]
    /// Proposals whose words came back for Face ID: from then on they go only with a tap, however often they arrive.
    @ObservationIgnored private var waitingForTap: Set<String> = []
    /// The bubble of the reply this call sent last: the next proposal waits until the reply route has answered it.
    @ObservationIgnored private var flying: String?
    @ObservationIgnored private var watchingFlight = false
    /// The host said its side is ending or over: nothing more goes hands-free.
    @ObservationIgnored private var hostEnding = false
    /// The host's id for the call, which a reply sent under its grant names.
    @ObservationIgnored private var callID: String?

    static let captionsKept = 3

    init(sessionID: SessionKey, macID: String, model: AppModel?, now: @escaping () -> Date = Date.init) {
        self.sessionID = sessionID; self.macID = macID; self.model = model; self.now = now
    }

    var session: RemoteSession? { model?.sessions.session(sessionID) }

    /// Every instruction this call hands over waits on its card for Face ID, by the reply route's rule: the session's
    /// permission mode is permissive or not known. Read for plain words, so a `!` command alone doesn't make it so.
    var confirmsEach: Bool { model?.replyAsksFaceID("Go on.", to: sessionID) == true }

    /// The permission the session waits on, for Allow and Deny on the call screen. Questions stay in the transcript.
    var request: RemoteRequest? {
        guard let model, let session else { return nil }
        return session.openRequests.compactMap(model.requests.request).first { !$0.isQuestion }
    }

    var handoffState: CallHandoff.State? {
        guard let handoff else { return nil }
        let held: CallHandoff.State
        if let transcripts = model?.transcripts {
            let shown = handoff.turn.map { turn in
                transcripts.echoed[sessionID]?.values.contains(turn) == true || transcripts.shownAway[sessionID]?.contains { $0.id == turn } == true
            } ?? false
            held = handoff.state(outgoing: transcripts.outgoing[sessionID] ?? [], shown: shown, unsent: transcripts.unsent[sessionID])
        } else {
            held = handoff.state(outgoing: [], shown: false, unsent: nil)
        }
        if removing, held == .queued { return .takingBack }
        // Hands-free, one that needs no tap is on its way: it goes as it arrives, or once the last reply is answered.
        guard held == .proposed, !handoff.asks, handoff.proposal.state == .proposed, state.isLive, !hostEnding else { return held }
        return .sending
    }

    /// From connecting to the end, or how long it lasted once over. Nil until it connects.
    func elapsed(at date: Date) -> TimeInterval? {
        guard let connectedAt else { return nil }
        return max(0, (endedAt ?? date).timeIntervalSince(connectedAt))
    }

    /// `connect` brings the line up: asking for the microphone first on a live call.
    func dial(_ connect: @escaping () async -> Result<CallLine, CallEnd>) {
        guard state == .idle else { return }
        move(.dial)
        dialing = Task { [weak self] in
            let result = await connect()
            guard let self else { return }
            switch result {
            case .failure(let reason): move(.ended(reason))
            case .success(let line) where state.end != nil:
                await line.transport.end()
                await line.host.hangUp()
            case .success(let line): await attach(line)
            }
        }
    }

    private func attach(_ line: CallLine) async {
        self.line = line
        listening = [
            Task { [weak self] in for await event in line.transport.events { self?.apply(event) } },
            Task { [weak self] in for await update in line.host.updates { self?.apply(update) } },
        ]
        line.transport.setMuted(muted)
        let host = line.host
        let reason = host.takesHandsFree ? handsFreeReason : nil
        askingHandsFree = reason != nil
        grantWithdrawn = false
        do {
            try await line.transport.start { [weak self] offer in
                defer { self?.askingHandsFree = false }
                let answer = try await host.exchange(offer, handsFree: reason)
                // The host's word that it ended may have come first: the answer is then out of date.
                if answer.handsFree, self?.state.isOver == false, self?.grantWithdrawn == false { self?.handsFree = true }
                return answer.sdp
            }
        } catch is CancellationError {
            // Expected while hanging up; otherwise nothing else will ever end it, and it would sit on Connecting.
            if !state.isOver, !state.isEnding { hungUp(.trouble(CallTrouble(.audioFailed, at: .offer, code: "cancelled"))) }
        } catch let reason as CallEnd {
            hungUp(reason)
        } catch {
            hungUp(.trouble(CallTrouble(.audioFailed, at: .offer, code: CallTrouble.code(error))))
        }
    }

    func apply(_ event: CallTransportEvent) {
        switch event {
        case .connecting: move(.dial)
        case .connected: move(.connected(now()))
        case .levels(let heard):
            guard state.isLive else { return }
            levels = CallLevels(you: muted ? 0 : heard.you, voice: heard.voice)
        case .caption(let caption):
            guard !state.isOver else { return }
            captions = CallCaption.merge(caption, into: captions, keeping: Self.captionsKept)
        case .ended(let reason): hungUp(reason)
        }
    }

    func apply(_ update: CallUpdate) {
        guard !state.isOver else { return }
        callID = update.callID
        hostEnding = update.state != .live
        // The host ended the grant (the phone's tap, a mode it can't read, the call's end): it never comes back on this call.
        if update.handsFree != true {
            handsFree = false
            grantWithdrawn = true
        }
        if let proposal = update.proposal { show(proposal) }
        sendIfDue()
        guard update.state == .ended else { return }
        hungUp(update.ended.map { $0 == .hungUp ? .hungUp : .closed($0) } ?? .hungUp)
    }

    /// One proposal on screen at a time. A new one takes the card, as do the same words shown again for a newer turn;
    /// one already answered here only updates where it stands.
    private func show(_ said: CallProposal) {
        var proposal = said
        let waits = CallHandoff.waitsForSend(said)
        if waits {
            proposal.state = .proposed
            proposal.reason = nil
        }
        if var shown = handoff, shown.proposal.id == proposal.id {
            if proposal.state == .withdrawn, shown.decision == .open { return handoff = nil }
            shown.proposal = proposal
            if waits { reopen(&shown) }
            handoff = shown
        } else if proposal.state == .proposed {
            var fresh = CallHandoff(proposal: proposal, decision: answered[proposal.id] ?? .open)
            fresh.asks = waitingForTap.contains(proposal.id)
            if waits { reopen(&fresh) }
            handoff = fresh
        } else if ![.withdrawn, .stale].contains(proposal.state), (handoff?.decision ?? .open) == .open {
            // Settled while this phone wasn't listening (read back after a reconnect).
            handoff = CallHandoff(proposal: proposal, decision: answered[proposal.id] ?? .open)
        }
    }

    /// Back on the card for Send: the reply route wants Face ID for the words that went hands-free, so they came back
    /// unsent and the host still waits for them. Not while the reply they went as is still on its way.
    private func reopen(_ handoff: inout CallHandoff) {
        if let turn = handoff.turn, model?.transcripts.outgoing[sessionID]?.contains(where: { $0.id == turn }) == true { return }
        handoff.decision = .open
        handoff.asks = true
        handoff.takenBack = false
        answered[handoff.proposal.id] = nil
        waitingForTap.insert(handoff.proposal.id)
    }

    /// Hands-free: the proposal goes as Send would send it, the moment it may. That is on a live call, once per proposal,
    /// never over a reply of this call's the reply route hasn't answered yet, and never when the reply route would ask
    /// Face ID for its words: that one waits on the card for a tap. Nothing but `proposed` is ever sent.
    private func sendIfDue() {
        guard var handoff, handoff.decision == .open, !handoff.asks, handoff.proposal.state == .proposed, answered[handoff.proposal.id] == nil,
              state.isLive, !hostEnding, line != nil else { return }
        guard let model, goesUnderGrant(handoff.proposal) || !model.replyAsksFaceID(handoff.proposal.text, to: sessionID) else {
            handoff.asks = true
            self.handoff = handoff
            return
        }
        // `followFlight` comes back once it has been answered.
        guard !flightPending else { return }
        deliver(tapped: false)
    }

    /// The reply route hasn't answered the reply this call sent last.
    private var flightPending: Bool {
        guard let flying else { return false }
        return model?.transcripts.outgoing[sessionID]?.contains { $0.id == flying && $0.state == .sending } == true
    }

    /// Follows the reply this call sent last until the reply route has answered it, then lets the next proposal go.
    private func followFlight() {
        guard !watchingFlight, flightPending else { return }
        watchingFlight = true
        withObservationTracking { _ = flightPending } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.watchingFlight = false
                self?.flightMoved()
            }
        }
    }

    private func flightMoved() {
        if flightPending { return followFlight() }
        if var handoff, let turn = handoff.turn, turn == flying, let unsent = model?.transcripts.unsent[sessionID],
           unsent.refusal?.code == .confirmRequired, unsent.text.contains(handoff.proposal.text) {
            reopen(&handoff)
            self.handoff = handoff
        }
        sendIfDue()
    }

    /// Idempotent: a second End, or an end the line reports while hanging up, changes nothing.
    func end(_ reason: CallEnd = .hungUp) {
        guard !state.isOver, !state.isEnding else { return }
        move(.end(reason))
        dialing?.cancel()
        let line = line
        Task { [weak self] in
            await line?.transport.end()
            // Over once the audio is: an unreachable Mac would hold "Ending…" for its request's whole timeout. Its lease
            // ends the call there if the hang-up never lands.
            self?.move(.ended(reason))
            await line?.host.hangUp()
        }
    }

    /// The line went down by itself; the host still hears that the call is over.
    private func hungUp(_ reason: CallEnd) {
        guard !state.isOver, !state.isEnding else { return }
        let line = line
        move(.ended(reason))
        Task {
            await line?.transport.end()
            await line?.host.hangUp()
        }
    }

    func toggleMute() {
        guard !state.isOver else { return }
        muted.toggle()
        if muted { levels.you = 0 }
        line?.transport.setMuted(muted)
    }

    /// Tapped on the notice: from now on each instruction waits on its card for Send, as without the grant. The host hears
    /// at once, so the voice says what really waits. It isn't turned back on during this call.
    func confirmEachFromNow() {
        guard handsFree, !state.isOver else { return }
        handsFree = false
        line?.host.stopHandsFree()
        // One on the card that hasn't gone yet now waits for a tap like the rest.
        guard var handoff, handoff.decision == .open, !handoff.asks, handoff.proposal.state == .proposed,
              model?.replyAsksFaceID(handoff.proposal.text, to: sessionID) == true else { return }
        handoff.asks = true
        self.handoff = handoff
    }

    /// What Send will do with the proposal in the session as it is now: the card shows this, not what was proposed.
    var sends: Delivery? {
        guard let model, let handoff else { return nil }
        return handoff.proposal.delivery.sends(offered: model.deliveries(sessionID))
    }

    /// Send, tapped on a card that waits for it.
    func send() { deliver(tapped: true) }

    /// The proposal, word for word, through the same reply path as the composer: signed by this phone, under the same
    /// Face ID rules, following the session's delivery choices. No photo from the composer's tray goes with it, and it
    /// carries the turn the host proposed it in, so a turn that has moved on refuses it. Untapped, Face ID never asks.
    private func deliver(tapped: Bool) {
        guard let model, var handoff, handoff.decision == .open, handoff.proposal.state == .proposed, answered[handoff.proposal.id] == nil,
              !state.isOver else { return }
        let text = handoff.proposal.text
        let grant = !tapped && goesUnderGrant(handoff.proposal) ? callID.map { CallReply(callID: $0, proposalID: handoff.proposal.id) } : nil
        let source = ReplySource.call(seen: handoff.proposal.seen, tapped: tapped, grant: grant)
        // The same words back unsent for Face ID go now as this reply, not again from the composer.
        if model.transcripts.unsent[sessionID]?.text == text { model.letGoUnsent(sessionID) }
        let before = Bubbles(model.transcripts, sessionID)
        if let delivery = sends {
            model.send(text, to: sessionID, as: delivery, from: source)
        } else {
            model.reply(text, to: sessionID, from: source)
        }
        sent(&handoff, as: before.turn(after: model.transcripts, sessionID))
    }

    private func sent(_ handoff: inout CallHandoff, as turn: String?) {
        handoff.decision = .sent(turn: turn)
        answered[handoff.proposal.id] = handoff.decision
        flying = turn
        self.handoff = handoff
        line?.host.sent(handoff.proposal, turn: turn)
        followFlight()
    }

    func discard() {
        guard var handoff, handoff.decision == .open else { return }
        if let model, model.transcripts.unsent[sessionID]?.text == handoff.proposal.text { model.letGoUnsent(sessionID) }
        handoff.decision = .discarded
        answered[handoff.proposal.id] = .discarded
        self.handoff = handoff
        line?.host.discarded(handoff.proposal)
    }

    /// A reply this phone sent that didn't go, which the composer's Retry would send again; the host takes `sent` after
    /// its `failed`. One the host gave up on before it went (stale, or lapsed) has nothing of this phone's to send again.
    var canRetry: Bool {
        guard line?.host.takesRetry == true, case .sent? = handoff?.decision, case .failed? = handoffState,
              handoff.map({ ![.stale, .withdrawn, .discarded].contains($0.proposal.state) }) == true else { return false }
        return model?.transcripts.unsent[sessionID] != nil
    }

    /// Not sent: the composer's Retry, followed here as the reply it sends again, which the host follows instead.
    func retry() {
        guard let model, var handoff, canRetry else { return }
        let before = Bubbles(model.transcripts, sessionID)
        model.retryUnsent(sessionID, from: .call(seen: handoff.proposal.seen, tapped: true))
        sent(&handoff, as: before.turn(after: model.transcripts, sessionID))
    }

    private enum TakeBack {
        /// A note the agent reads at its next step.
        case note
        /// In the Mac's queue for the end of the turn.
        case queued(QueuedReply)
    }

    /// The session's own Take Back for the reply this call sent, while the agent hasn't read it: Delete on a waiting
    /// note, or Remove from the Mac's queue.
    private var takeBackPath: TakeBack? {
        guard let model, !model.mac.isOffline, let turn = handoff?.turn,
              let bubble = model.transcripts.outgoing[sessionID]?.first(where: { $0.id == turn }) else { return nil }
        switch bubble.state {
        case .note where model.transcripts.pendingNote(sessionID)?.id == turn: return .note
        case .queued: return model.sessions.session(sessionID)?.queued?.first { $0.text == bubble.text }.map(TakeBack.queued)
        default: return nil
        }
    }

    var canTakeBack: Bool { takeBackPath != nil }

    func takeBack() {
        guard let model, var handoff, let path = takeBackPath else { return }
        handoff.takenBack = true
        self.handoff = handoff
        let proposal = handoff.proposal
        switch path {
        case .note:
            model.takeBack(sessionID, keepText: false) { [weak self] taken in self?.tookBack(taken, proposal) }
        case .queued(let reply):
            removing = true
            Task { [weak self, sessionID] in
                var removed = false
                do { removed = try await model.removeQueued(reply, in: sessionID) } catch {
                    RemoteLog.log(.sync, "call take-back not taken: \(MacTools.message(error))")
                    self?.takeBackFailures += 1
                }
                self?.removing = false
                self?.tookBack(removed, proposal)
            }
        }
    }

    /// Taken back, the host hears it, so the voice doesn't say it went. Not taken (refused, too late, or already gone),
    /// the card follows the reply again.
    private func tookBack(_ taken: Bool, _ proposal: CallProposal) {
        if taken {
            line?.host.withdrawn(proposal)
            return
        }
        guard var handoff, handoff.proposal.id == proposal.id else { return }
        handoff.takenBack = false
        self.handoff = handoff
    }

    /// The host said it takes these words without Face ID under the grant this phone still holds, and the reply rule
    /// agrees for the session as this phone sees it: never a `!` command, keys or a mode it can't read.
    private func goesUnderGrant(_ proposal: CallProposal) -> Bool {
        guard sendsFree, proposal.handsFree == true, callID != nil,
              Self.sendsAsProposed(proposal.delivery, sends: proposal.delivery.sends(offered: model?.deliveries(sessionID) ?? [])) else { return false }
        return ConfirmPolicy.reply(RemoteReply(text: proposal.text), sessionMode: session?.settings?.mode, granted: true) == .unlock
    }

    private func move(_ input: CallPhase.Input) {
        let next = state.after(input)
        guard next != state else { return }
        state = next
        if case .live(let since) = next {
            connectedAt = since
            sendIfDue()
        }
        if next.isOver { finish() }
    }

    private func finish() {
        dialing?.cancel()
        for task in listening { task.cancel() }
        listening = []
        line = nil
        handsFree = false
        askingHandsFree = false
        levels = .silent
        if connectedAt != nil { endedAt = now() }
        noteEnd()
        onEnd?(self)
        onEnd = nil
    }
}

/// A session's bubbles as a reply is about to go, to find the one it goes as: a new bubble, or the note still waiting to
/// be read that it joins. Joined, that note is sending again and no longer reads as waiting, so it is noted beforehand.
private struct Bubbles {
    let ids: Set<String>
    let note: String?

    init(_ transcripts: TranscriptStore, _ session: SessionKey) {
        ids = Set((transcripts.outgoing[session] ?? []).map(\.id))
        note = transcripts.pendingNote(session)?.id
    }

    func turn(after transcripts: TranscriptStore, _ session: SessionKey) -> String? {
        transcripts.outgoing[session]?.last { !ids.contains($0.id) }?.id ?? note
    }
}
