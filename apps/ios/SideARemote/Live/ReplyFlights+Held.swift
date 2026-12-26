import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

extension ReplyFlights {
    static func holds(_ connection: Connection) -> Bool {
        switch connection {
        case .idle, .connecting, .offline: true
        default: false
        }
    }

    static let catchUpLimit: Double = 20
    private static let catchingUpStart = "Not sent yet: Side A Remote is still catching up with "
    private var catchingUpNotice: String { "\(Self.catchingUpStart)\(macName). It sends once it has." }

    /// Shown under whatever name the computer had then, so a rename meanwhile doesn't leave it standing.
    private func saysCatchingUp(_ session: SessionKey) -> Bool {
        model?.transcripts.notices[session]?.hasPrefix(Self.catchingUpStart) == true
    }

    /// True only for a reply that has never left the phone (excludes `.unanswered` flights that were already posted).
    static func isLocallyHeld(_ flight: ReplyFlight) -> Bool {
        flight.phase == .waiting && flight.key == nil && flight.queuedAt == nil
    }

    func hasHeld(turn: String) -> Bool {
        flights.values.contains { $0.turn == turn && Self.isLocallyHeld($0) }
    }

    /// Cancels a reply still held locally before it ever reached the outbox, returning any photos to the tray.
    @discardableResult
    func cancelHeld(turn: String) -> Bool {
        guard let (item, flight) = flights.first(where: { $0.value.turn == turn && Self.isLocallyHeld($0.value) }) else { return false }
        model?.tools.attachments.giveBack(flight.body.attachments, of: flight.turn, to: flight.session)
        setFlight(nil, item: item)
        if !flights.values.contains(where: { $0.session == flight.session && $0.phase == .waiting }),
           saysCatchingUp(flight.session) {
            model?.transcripts.notice(nil, in: flight.session)
        }
        return true
    }

    func hold(_ body: RemoteReply, turn: String, session: SessionKey, needs: ConfirmLevel?, key: String? = nil, wire: String? = nil,
                      since: String?? = nil, ceiling: ConfirmLevel? = nil) {
        let flight = ReplyFlight(session: session, turn: turn, body: body, at: Date.now.timeIntervalSince1970, phase: .waiting, needs: needs,
                                 since: since ?? mark(session), key: wire, ceiling: ceiling)
        setFlight(flight, item: key ?? UUID().uuidString.lowercased())
    }

    func mark(_ session: SessionKey) -> String? {
        if state.epoch != nil { return ReplyMark.marks(state.sessions[session], state.finished[session]).first }
        return ReplyMark.marks(model?.sessions.session(session), cachedFinished?[session]).first
    }

    func deliverWaiting() {
        guard flights.values.contains(where: { $0.phase == .waiting }) else { return }
        guard case .live(let since) = state.connection, state.epoch != nil else { return }
        // Until the replay or snapshot lands the sessions are as they were before the drop, and moved-on can't be judged.
        let (next, effects) = heldDelivery.next(.asked(caughtUp: state.caughtUp))
        heldDelivery = next
        if effects.contains(.restartTimer) {
            let left = since + Self.catchUpLimit - Date.now.timeIntervalSince1970
            catchingUp?.cancel()
            catchingUp = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(left, 0)))
                if !Task.isCancelled { self?.sayStillCatchingUp() }
            }
        }
        if effects.contains(.cancelTimer) {
            catchingUp?.cancel()
            catchingUp = nil
        }
        guard effects.contains(.deliver) else { return }
        let waiting = flights.filter { $0.value.phase == .waiting }.sorted { $0.value.at < $1.value.at }
        Task { [engine] in
            // One that must wait longer keeps the later ones of its session behind it, so they arrive in order.
            var blocked: Set<SessionKey> = []
            for (item, flight) in waiting where state.connection.isLive && flights[item]?.phase == .waiting {
                guard !blocked.contains(flight.session) else { continue }
                if saysCatchingUp(flight.session) { model?.transcripts.notice(nil, in: flight.session) }
                if received(flight) {
                    setFlight(nil, item: item)
                    continue
                }
                if let reason = unsendable(flight) {
                    settleUnsent(item, reason: reason)
                    continue
                }
                // One that was posted goes as it went: the Mac's record checks the body under its key.
                let body = flight.key == nil ? refreshed(flight) : flight.body
                if signingLevel(body, session: flight.session, asked: flight.needs) == .biometric, flight.ceiling != .unlock, !inFront {
                    blocked.insert(flight.session)
                    continue
                }
                flights[item]?.move(.send)
                setFlight(flights[item], item: item)
                let confirm: String?
                switch await signature(body, session: flight.session, level: flight.needs, ceiling: flight.ceiling) {
                case .declined where !inFront:
                    guard link?.stopped != true, flights[item] != nil else { continue }
                    flights[item]?.move(.deferred)
                    setFlight(flights[item], item: item)
                    blocked.insert(flight.session)
                    continue
                case .declined:
                    guard link?.stopped != true else { continue }
                    settleUnsent(item, reason: "Not confirmed.")
                    continue
                case .needsFaceID:
                    guard link?.stopped != true else { continue }
                    settleNeedingFaceID(item)
                    continue
                case .notRequired: confirm = nil
                case .signed(let header): confirm = header
                }
                guard link?.stopped != true, let turn = flights[item]?.turn else { continue }
                guard state.connection.isLive, state.caughtUp else {
                    flights[item]?.move(.deferred)
                    setFlight(flights[item], item: item)
                    blocked.insert(flight.session)
                    continue
                }
                // Face ID can take a while, and the session may move on meanwhile.
                if let reason = unsendable(flight) {
                    settleUnsent(item, reason: reason)
                    continue
                }
                // Gone once already without an answer: a new item, so the first one's outcome isn't read as this one's, under
                // the first one's key, which the Mac's record answers from the first attempt if that one landed.
                let key = state.outcomes[item] == nil ? item : Self.retryKey(item)
                if key != item { setFlight(nil, item: item) }
                setFlight(ReplyFlight(session: flight.session, turn: turn, body: body, at: flight.at, phase: .queued(resigned: false), needs: flight.needs,
                                      since: flight.since, queuedAt: Date.now.timeIntervalSince1970, key: flight.key, ceiling: flight.ceiling,
                                      carryAt: flight.carryAt),
                          item: key)
                await flightWrites?.value
                guard link?.stopped != true, flights[key] != nil else { continue }
                await engine.reply(flight.session, body, confirm: confirm, id: key, key: flight.key)
            }
            // Read before settling what went, which asks too: only an ask from elsewhere while this ran (a reply held
            // since, the app coming to the front, the link back) runs it again.
            let done = heldDelivery.next(.done)
            track(state)
            heldDelivery = done.state
            if done.effects.contains(.askAgain) { deliverWaiting() }
        }
    }

    private func sayStillCatchingUp() {
        guard state.connection.isLive, !state.caughtUp, let transcripts = model?.transcripts else { return }
        for session in Set(flights.values.filter { $0.phase == .waiting }.map(\.session)) where transcripts.notices[session] == nil {
            transcripts.notice(catchingUpNotice, in: session)
        }
    }

    private func received(_ flight: ReplyFlight) -> Bool {
        guard let key = flight.key, let receipts = state.sessions[flight.session]?.receipts else { return false }
        return receipts.contains { $0.answers(key) }
    }

    private func unsendable(_ flight: ReplyFlight) -> String? {
        if Date.now.timeIntervalSince1970 - flight.at > ReplyFlight.waitingLifetime {
            return "It waited too long for \(macName). Send it again if it still fits."
        }
        let session = state.sessions[flight.session], finished = state.finished[flight.session]
        if session == nil, finished == nil { return "The session ended before this could go." }
        // Nothing on this phone showed the session when it was sent, so no turn can be told from one the person never saw.
        if flight.since == nil { return "This phone didn't know yet where the session stood when you sent this. Read it, then send it again." }
        if flight.movedOn(Set(ReplyMark.marks(session, finished))) {
            // Posted once, perhaps typed, perhaps the very thing that moved the session on: under its first key the Mac
            // replays that attempt if it landed, and otherwise refuses it by its `seen` as this would.
            if flight.key != nil, flight.body.seen != nil, state.macCan(.repliesSeen) { return nil }
            if flight.key != nil {
                return "The session moved on while this waited, and \(macName) may already have it. Read what it did before you retry."
            }
            return "The session moved on while this waited. Read what it did, then send it again."
        }
        return nil
    }

    func refreshed(_ flight: ReplyFlight) -> RemoteReply {
        let old = flight.body
        let mode = old.mode == .auto ? model?.replyMode(flight.session) ?? .auto : old.mode
        var body = RemoteReply(text: old.text, mode: mode, keys: old.keys, attachments: old.attachments, turnID: old.turnID, submit: old.submit)
        body.replaces = old.replaces
        body.seen = old.seen
        body.promotes = old.promotes
        // A call's instruction held through a reconnect still goes under the call's grant, not as one waiting for Face ID.
        body.call = state.macCan(.callHandsFree) ? old.call : nil
        return body
    }
}
