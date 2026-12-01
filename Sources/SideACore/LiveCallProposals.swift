import Foundation
import SideAProtocol

/// What `tell_agent` became. The Mac never sends it: the phone signs the exact words and sends them through the ordinary
/// reply route as soon as the proposal reaches it, or, when that route needs Face ID for them, once the user confirms on
/// the phone. One proposal at a time, each bound to the call, the session, the turn it was made in and what asked for it.
/// The phone reads the Face ID rule itself (`ConfirmPolicy.reply`); the Mac reads the same rule to tell the voice, and,
/// under the call's hands-free grant, its reply route lifts Face ID only for the hands-free proposal waiting here.
public struct LiveCallProposals: Sendable {
    public struct Proposal: Sendable, Equatable {
        public let id: String
        public let callID: String
        public let sessionID: SessionKey
        /// The function call or client delegation that asked for it.
        public let asker: String
        public let text: String
        public let delivery: CallDelivery
        public let turnID: String?
        /// The session's mark (`ReplyMark.marks`) when it was made.
        public let seen: String?
        public let at: Double
        public var state: CallProposalState
        /// The reply route needs Face ID for these words in this session, so the user confirms it on the phone; or the
        /// phone sent it and the route asked for that (`confirm_required`).
        public var confirm: Bool
        /// The call's hands-free grant covers it (`LiveCallGrant.covers`): the phone sends it at once, and the reply route
        /// takes it with the unlock key while it is still the one waiting.
        public var handsFree = false
        /// The reply it became, once sent.
        public var replyKey: String?
        public var reason: String?

        public var wire: CallProposal {
            CallProposal(id: id, text: text, delivery: delivery, turnID: turnID, seen: seen, state: state, reason: reason, handsFree: handsFree ? true : nil)
        }

        /// What the asker is told at once: a function call's result, and a client delegation's spoken answer. Whether it
        /// went comes later, from the phone and the reply's receipts (`report`).
        public var started: (json: String, spoken: String) {
            let quoted = LiveCallDigest.quote(text, limit: 600)
            if confirm {
                return (LiveCallProposals.json(["status": .string("needs_confirm"), "message": .string(text),
                                                "note": .string("It is on the user's phone, waiting for them to confirm it with Face ID. Tell them to confirm it there. Nothing is sent until they do.")]),
                        "This one needs the user to confirm it on their phone before it goes (quoted): \(quoted). Tell them it's on their screen and to confirm it there. Nothing is sent until they do.")
            }
            return (LiveCallProposals.json(["status": .string("sending"), "message": .string(text),
                                            "note": .string("The user's phone is sending it to the agent now. Tell the user it's going now and, in a few words, what it says. Whether it was sent, queued or read comes later: don't say it was done.")]),
                    "Sending this to the agent now from the user's phone (quoted): \(quoted). Tell the user it's going now and, in a few words, what it says. You'll be told when it has gone; don't say it's done.")
        }

        /// What the voice is told once the proposal moved on, from what really happened; nil while it waits.
        public var report: String? {
            let quoted = LiveCallDigest.quote(text, limit: 300)
            switch state {
            case .sent: return "The instruction was sent to the agent: \(quoted). Tell the user in a few words. The agent hasn't necessarily read it yet."
            case .queued: return "The instruction is queued: the agent reads it when its current turn ends. \(quoted)"
            case .read: return "The agent has read the instruction: \(quoted)."
            case .failed: return "The instruction was not sent: \(reason ?? "the phone couldn't send it"). Tell the user. \(quoted)"
            case .discarded: return "The user discarded the instruction on their phone, so nothing was sent: \(quoted)."
            case .stale: return "The instruction was not sent: the session moved on before it went. Ask the user whether to send it now. \(quoted)"
            // Taken back by voice is said by the withdraw itself; this is Take Back on the phone, after it went.
            case .withdrawn where replyKey != nil: return "The user took the instruction back on their phone before the agent read it: \(quoted)."
            default: return nil
            }
        }
    }

    public enum Refusal: Error, Sendable, Equatable {
        /// Another proposal is still waiting to go.
        case busy
        case empty
        case tooLong
        /// Not the proposal waiting: unknown, withdrawn, moved on, or answered differently already.
        case gone
    }

    /// Longer than this isn't something said on a call.
    public static let longest = 2_000

    public let callID: String
    public let sessionID: SessionKey
    /// With the phone, being sent or waiting for the user to confirm it.
    public private(set) var pending: Proposal?
    /// The last one answered, followed through its receipts.
    public private(set) var last: Proposal?
    private var retired: [String: Proposal] = [:]

    public init(callID: String, sessionID: SessionKey) { self.callID = callID; self.sessionID = sessionID }

    /// `confirm`: the reply route would need Face ID for these words in this session (`ConfirmPolicy.reply`), so the phone
    /// waits for the user instead of sending it on its own. `handsFree`: the call's grant lifts that for these words.
    public mutating func propose(id: String, asker: String, text: String, delivery: CallDelivery, turnID: String?, seen: String?, confirm: Bool,
                                 handsFree: Bool = false, at: Double) -> Result<Proposal, Refusal> {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pending == nil else { return .failure(.busy) }
        guard !words.isEmpty else { return .failure(.empty) }
        guard words.count <= Self.longest else { return .failure(.tooLong) }
        var proposal = Proposal(id: id, callID: callID, sessionID: sessionID, asker: asker, text: words, delivery: delivery,
                                turnID: turnID, seen: seen, at: at, state: .proposed, confirm: confirm && !handsFree)
        proposal.handsFree = handsFree
        pending = proposal
        return .success(proposal)
    }

    /// The phone's answer. The same answer again (a retried request) is the same success; a different one, or one for a
    /// proposal that isn't waiting, is refused, but for three that are the truth arriving later: a reply that went after
    /// all (the phone's Retry after its own `failed`, or the route taking one the Mac had given up on) is sent; Take Back
    /// on the phone after it went is withdrawn; and `confirm_required` leaves it waiting for the user's Face ID.
    public mutating func acknowledge(_ id: String, _ outcome: CallProposalOutcome, key: String? = nil, reason: String? = nil) -> Result<Proposal, Refusal> {
        guard var proposal = pending, proposal.id == id else {
            if let settled = (last?.id == id ? last : nil) ?? retired[id], Self.matches(settled, outcome, key: key) {
                return .success(settled)
            }
            guard var later = last, later.id == id else { return .failure(.gone) }
            if outcome == .sent, let key, !key.isEmpty, [.stale, .failed].contains(later.state) {
                later.state = .sent
                later.replyKey = key
                later.reason = nil
            } else if outcome == .withdrawn, [.sent, .queued].contains(later.state) {
                later.state = .withdrawn
            } else {
                return .failure(.gone)
            }
            last = later
            return .success(later)
        }
        switch outcome {
        case .sent:
            guard let key, !key.isEmpty else { return .failure(.gone) }
            proposal.state = .sent
            proposal.replyKey = key
        case .discarded, .withdrawn:
            // Off the phone before it went: nothing was sent.
            proposal.state = .discarded
        case .failed where reason == Self.confirmRequired:
            proposal.confirm = true
            proposal.handsFree = false
            pending = proposal
            return .success(proposal)
        case .failed:
            proposal.state = .failed
            proposal.reason = reason.map { String($0.prefix(120)) }
        default:
            // An outcome this Mac doesn't know says nothing it can act on: the proposal waits, and the phone looks again.
            return .failure(.gone)
        }
        settle(proposal)
        return .success(proposal)
    }

    /// The reply route's code for words that need Face ID: the phone kept them for the user to confirm.
    public static let confirmRequired = ErrorCode.confirmRequired.rawValue

    private static func matches(_ proposal: Proposal, _ outcome: CallProposalOutcome, key: String?) -> Bool {
        switch outcome {
        case .sent:
            guard let key, let sent = proposal.replyKey else { return false }
            return [.sent, .queued, .read].contains(proposal.state) && ReplyReceipt.family(key) == ReplyReceipt.family(sent)
        case .discarded: return proposal.state == .discarded
        case .withdrawn: return [.withdrawn, .discarded].contains(proposal.state)
        case .failed: return proposal.state == .failed
        default: return false
        }
    }

    /// The call's grant ended with this one still with the phone: it now waits for Face ID like any other. Nil when there
    /// is none, or it never went hands-free.
    public mutating func confirmEach() -> Proposal? {
        guard var proposal = pending, proposal.handsFree else { return nil }
        proposal.handsFree = false
        proposal.confirm = true
        pending = proposal
        return proposal
    }

    /// The turn a proposal was made in has moved on exactly when the reply route would now refuse a reply naming its mark
    /// (`ReplyAdmission`, 409 `session_moved_on`): one rule, so the Mac never gives up on what it would still take, nor
    /// keeps waiting on what it would refuse.
    public static func stale(_ seen: String?, in session: RemoteSession) -> Bool {
        guard let seen else { return false }
        return !ReplyAdmission.admits(seen: seen, marks: Set(ReplyMark.marks(session, nil)), working: session.status == .working, chained: false)
    }

    /// The session's turn moved on before the phone sent it. Nothing sends it again on its own: with no tap between a
    /// proposal and its sending, showing it again for the new turn would send words meant for the old one. The voice asks.
    public mutating func movedOn() -> Proposal? {
        guard var proposal = pending else { return nil }
        proposal.state = .stale
        settle(proposal)
        return proposal
    }

    public enum Withdrawal: Sendable, Equatable {
        /// Taken back before the phone sent it; nothing was sent.
        case withdrawn(Proposal)
        /// Already sent: only Take Back on the phone can stop it now.
        case alreadySent(Proposal)
        case nothing
    }

    public mutating func withdraw() -> Withdrawal {
        if var proposal = pending {
            proposal.state = .withdrawn
            settle(proposal)
            return .withdrawn(proposal)
        }
        if let last, [.sent, .queued].contains(last.state) { return .alreadySent(last) }
        return .nothing
    }

    /// Where the sent reply stands, by its receipt. Only forward: sent, then queued, then read; or failed.
    public mutating func receipt(_ stage: ReplyReceipt.Stage, key: String, reason: String? = nil) -> Proposal? {
        guard var proposal = last, let replyKey = proposal.replyKey, ReplyReceipt.family(key) == ReplyReceipt.family(replyKey) else { return nil }
        let next: CallProposalState
        switch stage {
        case .held: next = .queued
        case .read: next = .read
        case .unsent: next = .failed
        default: return nil
        }
        let order: [CallProposalState] = [.sent, .queued, .read]
        // Taken back, or failed and not retried: its receipts say nothing more about it.
        guard let now = order.firstIndex(of: proposal.state), proposal.state != .read,
              next == .failed || (order.firstIndex(of: next) ?? 0) > now else { return nil }
        proposal.state = next
        if next == .failed { proposal.reason = reason.map { String($0.prefix(120)) } ?? "The agent didn't take it." }
        last = proposal
        return proposal
    }

    /// The reply route's own answer for a sent proposal (`ReplyResult.delivery`): queued replies wait for the turn's end.
    public mutating func delivered(_ delivery: ReplyResult.Delivery?) -> Proposal? {
        guard delivery == .queued, var proposal = last, proposal.state == .sent else { return nil }
        proposal.state = .queued
        last = proposal
        return proposal
    }

    /// The call ended with a proposal still with the phone: it can no longer be sent from the call.
    public mutating func end() -> Proposal? {
        guard var proposal = pending else { return nil }
        proposal.state = .failed
        proposal.reason = "The call ended before it was sent."
        settle(proposal)
        return proposal
    }

    private mutating func settle(_ proposal: Proposal) {
        pending = nil
        if let last { retired[last.id] = last }
        last = proposal
    }

    static func json(_ object: [String: CodexAppServer.JSON]) -> String {
        String(decoding: (try? LiveCall.encoder.encode(CodexAppServer.JSON.object(object))) ?? Data(), as: UTF8.self)
    }
}
