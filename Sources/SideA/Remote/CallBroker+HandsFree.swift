import Foundation
import SideACore
import SideAProtocol

/// A call's hands-free grant on the Mac (capability `call.handsFree`, docs/remote/call.md). The phone's Face ID at the
/// start, checked by the route, is held on the call and nowhere else. The Mac, not the phone's screen, decides what it
/// covers: which proposals may go without Face ID, and, at the reply route, whether a reply naming one is that proposal.
extension CallBroker {
    /// Taken only for a session the Mac itself reads as running without asking: anywhere else it would change nothing.
    func grant(_ call: Call) {
        let mode = sources.mode(call.session).flatMap { $0 }
        guard ConfirmPolicy.handsFreeHelps(sessionMode: mode) else {
            return log("call \(call.id.suffix(6)) hands-free not taken: the session's mode is \(mode?.rawValue ?? "unknown")")
        }
        call.grant = LiveCallGrant(on: true)
    }

    /// The phone turned it off (`DELETE …/hands-free`). Ending one that already ended answers the same.
    func stopHandsFree(_ sessionID: SessionKey, _ callID: String, device: String) -> Result<CallUpdate, CallFailure> {
        owned(sessionID, callID, device).map { call in
            endHandsFree(call, "turned off on the phone")
            return call.update
        }
    }

    /// For the rest of the call: nothing turns it back on but a new call and a new Face ID.
    func endHandsFree(_ call: Call, _ why: String) {
        guard call.grant.on else { return }
        call.grant.end()
        grantEnded(call.id)
        log("call \(call.id.suffix(6)) hands-free ended: \(why)")
        // One still with the phone now waits for Face ID like any other, and the voice says so rather than "sending".
        if let waiting = call.proposals.confirmEach() { say(call, [.commentary(waiting.started.spoken)]) }
        publish(call.update, call.device)
    }

    /// The grant was for a session that runs without asking. Whenever the Mac reads its mode under the grant (each tick, each
    /// proposal, each reply naming the call, each follow-up it queued) and can't read the mode, or reads any other, the
    /// grant ends, and a later switch back doesn't bring it back: the Face ID at the start was for the mode the caller saw
    /// then. A session it can't find doesn't hold the grant either; that ends it once a second tick in a row can't find it
    /// (`tick`), as one reading of the list can miss a session whose file Claude Code was writing. False when it doesn't hold.
    @discardableResult
    func followGrant(_ call: Call, tick: Bool = false) -> Bool {
        guard call.grant.on else { return false }
        let mode = sources.mode(call.session)
        if mode != nil { call.unfound = 0 } else if tick { call.unfound += 1 }
        switch mode {
        case .none: if call.unfound >= 2 { endHandsFree(call, "the session can't be found") }
        case .some(.none): endHandsFree(call, "the session's mode can't be read")
        case .some(.some(let mode)) where !PermissionMode.withoutAsking.contains(mode):
            endHandsFree(call, PermissionMode.known.contains(mode) ? "the session now asks before it acts" : "the session's mode is one Side A doesn't know")
        case .some(.some): return true
        }
        return false
    }

    /// What the log says of a proposal under a grant: why one waits for Face ID all the same. Never its words.
    static func grantNote(_ call: Call, confirm: Bool, handsFree: Bool, _ message: String, _ mode: PermissionMode?) -> String {
        if handsFree { return " hands-free" }
        guard confirm, call.grant.on else { return "" }
        let lifts = ConfirmPolicy.reply(RemoteReply(text: message), sessionMode: mode, granted: true) == .unlock
        return lifts ? " for Face ID: no fresh turn of the caller's own to send it on" : " for Face ID: not something the grant covers"
    }

    /// Whether the grant covers a reply the phone sent naming a proposal: this phone's live call on this session, its
    /// grant still on, and the reply exactly the hands-free proposal waiting there: word for word, code point for code
    /// point, from the turn it was made in (`seen`), no sooner than proposed (`CallDelivery.admits`, against the session as
    /// the reply's planner reads it: `working`, `agent`), with nothing added, and under the one idempotency key that took
    /// it, if one has.
    func grantCovers(_ reply: RemoteReply, session: SessionKey, device: String, key: String?, working: Bool, agent: AgentProvider?) -> Bool {
        guard let named = reply.call, let key, let call = held(session, device: device), call.id == named.callID,
              let waiting = call.proposals.pending, waiting.id == named.proposalID, waiting.handsFree, waiting.state == .proposed,
              waiting.text.unicodeScalars.elementsEqual(reply.text.unicodeScalars), let seen = waiting.seen, reply.seen == seen,
              waiting.delivery.admits(reply, working: working, agent: agent), reply.attachments.isEmpty, reply.replaces == nil, reply.promotes == nil
        else { return false }
        return call.grantTaken.map { $0.proposal != waiting.id || $0.key == key } ?? true
    }

    /// `grantCovers`, and the proposal is this key's from now on: a reply under another key naming it wants Face ID.
    func takeGrant(_ reply: RemoteReply, session: SessionKey, device: String, key: String?, working: Bool, agent: AgentProvider?) -> Bool {
        guard grantCovers(reply, session: session, device: device, key: key, working: working, agent: agent), let named = reply.call, let key,
              let call = current else { return false }
        call.grantTaken = (named.proposalID, key)
        return true
    }

    /// Where a reply goes: the grant still holds, the proposal it names is the one this key took, and that proposal is still
    /// the hands-free one waiting: taken back by voice, or lapsed, since it was taken, the voice has said it didn't go.
    func grantHeld(_ reply: RemoteReply, session: SessionKey, device: String, key: String?) -> Bool {
        guard let named = reply.call, let key, let call = held(session, device: device), call.id == named.callID,
              let taken = call.grantTaken, let waiting = call.proposals.pending, waiting.id == named.proposalID, waiting.handsFree,
              waiting.state == .proposed else { return false }
        return taken.proposal == named.proposalID && taken.key == key
    }

    /// A follow-up queued under a call's grant counts as Face ID only while that call is the live one, its grant on, and
    /// the session still runs without asking.
    func grantHolds(_ callID: String, session: SessionKey, device: String) -> Bool {
        held(session, device: device)?.id == callID
    }

    /// The live call on this session from this phone, while its grant is on and the session runs without asking. Reading
    /// the mode here is a reading like any other: one that doesn't run without asking ends the grant (`followGrant`).
    func held(_ session: SessionKey, device: String) -> Call? {
        guard let call = current, call.state == .live, call.session == session, call.device == device, followGrant(call) else { return nil }
        return call
    }
}
