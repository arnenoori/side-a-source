import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

enum CallSpeaker: Hashable, Sendable { case you, voice }

/// One line of what was said. A line still being spoken comes again under its id with more words.
struct CallCaption: Hashable, Sendable, Identifiable {
    let id: String
    let speaker: CallSpeaker
    var text: String
    var final = true

    static func merge(_ caption: CallCaption, into lines: [CallCaption], keeping limit: Int) -> [CallCaption] {
        var lines = lines
        if let index = lines.firstIndex(where: { $0.id == caption.id }) { lines[index] = caption } else { lines.append(caption) }
        return Array(lines.suffix(limit))
    }
}

/// 0 to 1 for each side, as the transport hears them.
struct CallLevels: Hashable, Sendable {
    var you: Float
    var voice: Float

    static let silent = Self(you: 0, voice: 0)
    static let speaking: Float = 0.08

    /// The voice wins a tie: it talks over you only when you interrupt it, and then it stops.
    var speaker: CallSpeaker? { voice >= Self.speaking ? .voice : you >= Self.speaking ? .you : nil }

    var loudest: Float { max(you, voice) }
}

enum CallEnd: Error, Hashable, Sendable {
    case hungUp
    /// The app left the foreground: calls run only while it is on screen.
    case left
    case microphone
    case dropped
    case failed(String)
    /// The host ended it, for its own reason.
    case closed(CallEndReason)
    /// It broke on this phone's side, or the host refused to start it: where, and why (`CallTrouble`).
    case trouble(CallTrouble)
}

@MainActor extension CallEndReason {
    /// What the ended call screen says. Nil for the hang-up this phone asked for.
    func words(_ host: HostOS) -> String? {
        switch self {
        case .hungUp: nil
        case .leaseLapsed, .lostMac: "Lost the connection to \(host.your())."
        case .revoked: "This \(ThisDevice.kind) was removed from \(host.your())."
        case .keyRemoved: "The OpenAI key was removed from \(host.your())."
        case .callsOff: "Calls were turned off on \(host.your())."
        case .remoteOff: "Remote was turned off on \(host.your())."
        case .sleep: "Your \(host.noun) went to sleep."
        case .tooLong: "The call reached its time limit."
        case .sessionEnded: "The session ended."
        case .provider: "OpenAI ended the call."
        default: "The call ended on \(host.your())."
        }
    }
}

/// Where the call itself is, on this phone. The host's own word for its side is the wire's `CallState`.
enum CallPhase: Hashable, Sendable {
    case idle
    case connecting
    case live(since: Date)
    /// Hanging up, for the reason it ends with whatever the line says on the way down.
    case ending(CallEnd)
    case ended(CallEnd)

    enum Input: Hashable, Sendable {
        case dial
        case connected(Date)
        /// This phone ends it.
        case end(CallEnd)
        /// It is over: the line went down or finished hanging up.
        case ended(CallEnd)
    }

    /// Nothing moves an ended call, and the first reason to end one is the one it keeps.
    func after(_ input: Input) -> CallPhase {
        switch (self, input) {
        case (.idle, .dial): .connecting
        case (.connecting, .connected(let at)): .live(since: at)
        case (.idle, .end(let reason)), (.connecting, .end(let reason)), (.live, .end(let reason)): .ending(reason)
        case (.idle, .ended(let reason)), (.connecting, .ended(let reason)), (.live, .ended(let reason)): .ended(reason)
        case (.ending(let reason), .ended): .ended(reason)
        default: self
        }
    }

    var isOver: Bool { if case .ended = self { true } else { false } }

    var isEnding: Bool { if case .ending = self { true } else { false } }

    var isLive: Bool { if case .live = self { true } else { false } }

    var end: CallEnd? {
        switch self {
        case .ending(let reason), .ended(let reason): reason
        default: nil
        }
    }
}

@MainActor extension CallDelivery {
    /// How the composer would send it among what the session takes right now. Nil sends it as a plain reply, which
    /// the host's delivery table places (an idle session's next prompt).
    func delivery(offered: [Delivery]) -> Delivery? {
        switch self {
        case .afterTurn: offered.contains(.afterTurn) ? .afterTurn : nil
        case .restart: offered.contains(.interrupt) ? .interrupt : nil
        default: [Delivery.steer, .nextStep].first(where: offered.contains)
        }
    }

    /// What Send does with it: the proposed delivery when the session takes it, otherwise the one the composer would
    /// send with. Nil: the next prompt of a session that isn't working.
    func sends(offered: [Delivery]) -> Delivery? {
        delivery(offered: offered) ?? offered.first { $0 != .interrupt }
    }
}

struct CallHandoff: Hashable {
    enum Decision: Hashable {
        case open
        /// The reply's bubble, by id, whose stages this follows. Nil when none could be found to follow.
        case sent(turn: String?)
        case discarded
    }

    enum State: Hashable {
        case proposed, sending, queued, sent, read, discarded
        /// Taken out of the session before the agent read it.
        case takingBack, takenBack
        case failed(String)
    }

    /// As the host last said it stands.
    var proposal: CallProposal
    var decision: Decision = .open
    /// Send waits for a tap, which asks for Face ID: the reply route wants it for these words. Hands-free otherwise.
    var asks = false
    /// Take Back was asked for: once its bubble has gone unread, that is what became of it.
    var takenBack = false

    var turn: String? { if case .sent(let turn) = decision { turn } else { nil } }

    /// `failed` for `confirm_required` isn't a failure: the reply route wants Face ID for these words, so the proposal
    /// still waits, on the card, for Send.
    static func waitsForSend(_ proposal: CallProposal) -> Bool {
        proposal.state == .failed && proposal.reason == ErrorCode.confirmRequired.rawValue
    }

    /// The line over the card: what Send will do, by the delivery `CallDelivery.sends(offered:)` picked.
    static func when(_ delivery: Delivery?) -> (title: String, symbol: String) {
        switch delivery {
        case .nextStep?: ("After this step", Delivery.nextStep.symbol)
        case .afterTurn?: ("After this turn", Delivery.afterTurn.symbol)
        case .interrupt?: ("Restarts the turn", Delivery.interrupt.symbol)
        case .steer?, nil: ("Now", Delivery.steer.symbol)
        }
    }

    /// Read off the reply as the transcript keeps it, so the card says what the session's own bubble says. `shown`: the
    /// host's transcript holds it now, which is past read. Without a bubble to follow, where the host says it stands.
    func state(outgoing: [TranscriptStore.Outgoing], shown: Bool, unsent: TranscriptStore.Unsent?) -> State {
        switch decision {
        case .open: return Self.state(proposal)
        case .discarded: return .discarded
        case .sent(nil): return Self.after(proposal)
        case .sent(let turn?):
            if let bubble = outgoing.first(where: { $0.id == turn }) {
                switch bubble.state {
                case .sending: return Self.further(.sending, proposal)
                case .queued, .held, .note: return Self.further(.queued, proposal)
                case .sent: return Self.further(.sent, proposal)
                case .read: return .read
                case .unsent: return .failed(unsent?.reason ?? "")
                case .takingBack: return .takingBack
                case .withdrawn: return .takenBack
                }
            }
            if shown { return .read }
            if let unsent, unsent.text.contains(proposal.text) { return .failed(unsent.reason) }
            if takenBack, proposal.state != .read { return .takenBack }
            return Self.after(proposal)
        }
    }

    /// One this phone hasn't answered: on screen, or settled by the host (it found the reply in its own record, or the
    /// proposal lapsed or the call ended first).
    static func state(_ proposal: CallProposal) -> State {
        switch proposal.state {
        case .sent: .sent
        case .queued: .queued
        case .read: .read
        case .failed: .failed(proposal.reason ?? "")
        // Its turn moved on before it went: never sent, and nothing takes its place.
        case .stale: .failed(proposal.reason ?? "The session moved on.")
        case .discarded, .withdrawn: .discarded
        default: .proposed
        }
    }

    /// Both follow the same receipts, forward only, so whichever heard further along is right; a failure is this phone's
    /// own to say.
    private static func further(_ own: State, _ proposal: CallProposal) -> State {
        let order: [State] = [.sending, .sent, .queued, .read]
        let theirs = state(proposal)
        guard let mine = order.firstIndex(of: own), let said = order.firstIndex(of: theirs), said > mine else { return own }
        return theirs
    }

    /// Sent from here, with nothing on this phone to follow: the host's word past sent, or sent.
    private static func after(_ proposal: CallProposal) -> State {
        switch proposal.state {
        case .queued, .read, .failed: state(proposal)
        case .withdrawn: .takenBack
        default: .sent
        }
    }
}
