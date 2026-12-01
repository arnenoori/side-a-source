#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation

// "Call your agent" (docs/remote/call.md): the phone carries the audio straight to OpenAI; the Mac creates the call with
// its own key, holds the call's control socket, and proposes what the phone sends, signed, through the ordinary reply
// route. Nothing here lets the Mac type.

public extension Capability {
    /// The Mac can host a call on a session: it holds an OpenAI key and Calls is on in its settings.
    static let call = Self(rawValue: "call")
    /// The Mac takes a call's hands-free grant (`CallStart.handsFree`): one Face ID at the start lets that call's
    /// instructions to a session that runs without asking go without Face ID each (`ConfirmPolicy.reply(_:sessionMode:granted:)`).
    static let callHandsFree = Self(rawValue: "call.handsFree")
}

public extension ConfirmPurpose {
    /// `POST /v1/sessions/{id}/call`: a call spends the Mac's OpenAI credit, so a token alone can't start one.
    static let call = Self(rawValue: "call")
}

public extension ConfirmMessage {
    /// The `.call` subject, `<sessionID>:<base64url SHA-256 of the offer SDP's UTF-8>`: the session and the exact offer.
    static func subject(callSession sessionID: SessionKey, offer sdp: String) throws -> String {
        guard !sessionID.contains(":") else { throw Invalid.separator("sessionID") }
        guard !sessionID.contains("\n") else { throw Invalid.newline("sessionID") }
        return "\(sessionID):\(Data(SHA256.hash(data: Data(sdp.utf8))).base64URL)"
    }

    /// The `.call` subject of a start that asks for the hands-free grant, `<sessionID>:<offer digest>:handsFree`, which the
    /// Mac takes only from the confirm key: a signature for a plain start never grants it.
    static func subject(callSession sessionID: SessionKey, offer sdp: String, handsFree: Bool) throws -> String {
        let plain = try subject(callSession: sessionID, offer: sdp)
        return handsFree ? plain + ":handsFree" : plain
    }
}

public extension PermissionMode {
    /// The modes that run tools without asking, as Side A names them: Claude's bypass, auto and don't-ask, Codex's full
    /// access and never asking, and Approve for me (read as `auto`). The only ones a call's hands-free grant covers; a mode
    /// that can't be read, or one this build doesn't know, is none of them.
    static let withoutAsking: Set<Self> = [.bypassPermissions, .auto, .dontAsk, .dangerFullAccess, .never]
}

public extension ConfirmPolicy {
    /// What a call's hands-free grant leaves of `reply(_:sessionMode:)`: the Face ID asked only because the session runs
    /// without asking comes down to the unlock key, for words `grantable` takes. A `!` or `/` command, keys, hidden
    /// characters, a mode that can't be read and one this build doesn't know still take Face ID, granted or not.
    static func reply(_ reply: RemoteReply, sessionMode: PermissionMode?, granted: Bool) -> ConfirmLevel {
        let level = Self.reply(reply, sessionMode: sessionMode)
        guard granted, level == .biometric, reply.mode != .keys, grantable(reply.text), let mode = sessionMode,
              PermissionMode.withoutAsking.contains(mode) else { return level }
        return .unlock
    }

    /// Words a hands-free grant may send: plain words, nothing an agent reads as a command. Not a `!` shell command, nor a
    /// `/` command (Claude Code's own, such as `/logout`, `/clear` or `/permissions`, and a repository's, which can run
    /// shell), each read by its first code point (`lead`); and no control or format character but a newline or a tab,
    /// which the screen doesn't show and which could change what the agent reads.
    static func grantable(_ text: String) -> Bool {
        guard !runsShell(text), lead(text) != "/" else { return false }
        return !text.unicodeScalars.contains { scalar in
            scalar != "\n" && scalar != "\t" && [.control, .format].contains(scalar.properties.generalCategory)
        }
    }

    /// Each instruction a call hands this session would wait for Face ID only because the session runs without asking:
    /// the one case a hands-free grant changes, so the only one the phone asks for it.
    static func handsFreeHelps(sessionMode: PermissionMode?) -> Bool { sessionMode.map(PermissionMode.withoutAsking.contains) ?? false }
}

public extension ErrorCode {
    /// 503: Calls is off on the Mac, or it holds no OpenAI key.
    static let callOff = Self(rawValue: "call_off")
    /// 409: the Mac already has a call. One at a time, whichever session it is on.
    static let callBusy = Self(rawValue: "call_busy")
    /// 404: no call by that id on this session, or none at all.
    static let callNotFound = Self(rawValue: "call_not_found")
    /// 403: only the device that started a call may read, renew, end or answer for it.
    static let callNotOwner = Self(rawValue: "call_not_owner")
    /// 502: OpenAI refused the Mac's key.
    static let callKeyRefused = Self(rawValue: "call_key_refused")
    /// 504: the Mac couldn't reach OpenAI.
    static let callUnreachable = Self(rawValue: "call_unreachable")
    /// 502: OpenAI answered, but the call couldn't be set up (or its control socket couldn't be attached).
    static let callFailed = Self(rawValue: "call_failed")
    /// 429: this hour's call minutes are spent. Best effort, not a spending ceiling.
    static let callLimited = Self(rawValue: "call_limited")
    /// 409: that proposal isn't the one waiting: it was shown again for a newer turn, withdrawn, or already answered.
    static let callProposalGone = Self(rawValue: "call_proposal_gone")
}

/// The routes, all under the session the call is about. Every POST and DELETE carries an `Idempotency-Key` as usual.
public enum CallRoute {
    /// `POST` starts (`CallStart` → 201 `CallStarted`), signed `.call` with the unlock key; `GET` reads it back (`CallUpdate`).
    public static func call(_ session: SessionKey) -> String { "/v1/sessions/\(session)/call" }
    /// `POST`, no body: renews the lease (`CallLease`).
    public static func lease(_ session: SessionKey, _ callID: String) -> String { "/v1/sessions/\(session)/call/\(callID)/lease" }
    /// `DELETE`: hangs up (204).
    public static func end(_ session: SessionKey, _ callID: String) -> String { "/v1/sessions/\(session)/call/\(callID)" }
    /// `POST` `CallProposalAck`: what the phone did with a proposal (→ `CallUpdate`).
    public static func proposal(_ session: SessionKey, _ callID: String, _ proposalID: String) -> String {
        "/v1/sessions/\(session)/call/\(callID)/proposals/\(proposalID)"
    }
    /// `DELETE` (capability `call.handsFree`): the call's hands-free grant ends, and every instruction from then on waits
    /// for Face ID on the phone (→ `CallUpdate`).
    public static func handsFree(_ session: SessionKey, _ callID: String) -> String { "/v1/sessions/\(session)/call/\(callID)/hands-free" }

    /// The largest offer the Mac passes on.
    public static let largestOffer = 64 << 10
    /// How long a lease runs; the phone renews well inside it.
    public static let leaseSeconds = 30
    /// The longest call the Mac keeps going.
    public static let longestSeconds = 20 * 60
    /// OpenAI replays this much of a call to a control socket that attaches again; a longer gap ends the call.
    public static let replayWindow: Double = 3
}

public struct CallStart: Codable, Hashable, Sendable {
    /// The phone's WebRTC offer, with its `oai-events` data channel.
    public let sdp: String
    /// One of OpenAI's voice names; the Mac ignores one it doesn't know.
    public var voice: String?
    /// Capability `call.handsFree`: this call's instructions to this session go without Face ID each. Signed by the confirm
    /// key over `ConfirmMessage.subject(callSession:offer:handsFree:)`.
    // swiftlint:disable:next discouraged_optional_boolean -- absent: a plain start, as every phone sent before the grant
    public var handsFree: Bool?

    // swiftlint:disable:next discouraged_optional_boolean -- see `handsFree`
    public init(sdp: String, voice: String? = nil, handsFree: Bool? = nil) { self.sdp = sdp; self.voice = voice; self.handsFree = handsFree }
}

public struct CallStarted: Codable, Hashable, Sendable {
    public let callID: String
    /// OpenAI's answer, for `setRemoteDescription`.
    public let sdp: String
    public let leaseSeconds: Int
    /// From the start: the Mac ends the call then.
    public var maxSeconds: Int?
    /// The Mac took the hands-free grant `CallStart.handsFree` asked for.
    // swiftlint:disable:next discouraged_optional_boolean -- absent: no grant (not asked, the Mac doesn't read the session as running without asking, or an older Mac)
    public var handsFree: Bool?

    // swiftlint:disable:next discouraged_optional_boolean -- see `handsFree`
    public init(callID: String, sdp: String, leaseSeconds: Int, maxSeconds: Int? = nil, handsFree: Bool? = nil) {
        self.callID = callID; self.sdp = sdp; self.leaseSeconds = leaseSeconds; self.maxSeconds = maxSeconds; self.handsFree = handsFree
    }
}

public struct CallLease: Codable, Hashable, Sendable {
    public let leaseSeconds: Int
    public let state: CallState

    public init(leaseSeconds: Int, state: CallState) { self.leaseSeconds = leaseSeconds; self.state = state }
}

public struct CallState: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let live = Self(rawValue: "live")
    /// The Mac asked OpenAI to close it and is waiting to hear it closed.
    public static let ending = Self(rawValue: "ending")
    public static let ended = Self(rawValue: "ended")
}

/// When the session's agent gets the instruction.
public struct CallDelivery: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Into the running turn (a steer), or as the next prompt when the agent is idle.
    public static let now = Self(rawValue: "now")
    /// Once the agent finishes its turn.
    public static let afterTurn = Self(rawValue: "afterTurn")
    /// Interrupt, then send. Not offered yet: the voice model has no way to ask for it.
    public static let restart = Self(rawValue: "restart")
}

public extension CallDelivery {
    /// Whether a reply sends a hands-free proposal no sooner than it was proposed: the form the grant may send it in, for a
    /// session that is `working` (in a turn, as the Mac's planner reads it) and runs `agent`. `afterTurn` waits for the turn
    /// or is the next prompt of a session between turns: a `followUp` always waits; `submit: queue` waits only in Codex's
    /// own queue (Claude Code reads queued input at its next step); a plain reply waits only when no turn is running; a
    /// note never does (the agent reads it at its next step). `now` goes any way but keys; `restart` (a stop) and anything
    /// newer never go hands-free.
    func admits(_ reply: RemoteReply, working: Bool, agent: AgentProvider?) -> Bool {
        guard reply.mode != .keys else { return false }
        switch self {
        case .now: return true
        case .afterTurn:
            switch reply.mode {
            case .followUp: return true
            case .auto: return !working || reply.submit == .queue && agent == .codex
            default: return false
            }
        default: return false
        }
    }
}

public struct CallProposalState: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Not sent yet. The phone signs these exact words and sends them through the reply route at once, with no tap, unless
    /// that route would need Face ID for them (`ConfirmPolicy.reply`: a `!` command, a permissive or unknown-mode
    /// session) and the proposal isn't `handsFree`: then it shows them with Send and Discard and waits for the user.
    public static let proposed = Self(rawValue: "proposed")
    /// The phone sent it through the reply route.
    public static let sent = Self(rawValue: "sent")
    /// The agent will read it when its current step or turn ends.
    public static let queued = Self(rawValue: "queued")
    /// The agent's own transcript shows it.
    public static let read = Self(rawValue: "read")
    public static let failed = Self(rawValue: "failed")
    public static let discarded = Self(rawValue: "discarded")
    /// The turn it was made in moved on before it was sent. It is not sent, and nothing takes its place on its own: the
    /// voice asks whether to send it now.
    public static let stale = Self(rawValue: "stale")
    /// Taken back: by voice before it was sent, or with Take Back on the phone (`CallProposalOutcome.withdrawn`) before
    /// the agent read it.
    public static let withdrawn = Self(rawValue: "withdrawn")
}

public struct CallProposal: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    /// Exactly what the phone signs and sends.
    public let text: String
    public let delivery: CallDelivery
    /// The session's turn when it was made (`RemoteSession.turnID`).
    public var turnID: String?
    /// The mark (`ReplyMark.marks`) the reply carries as `RemoteReply.seen`, so a turn that moved on is refused 409.
    public var seen: String?
    public var state: CallProposalState
    /// Why it failed, in words for the call screen.
    public var reason: String?
    /// The Mac takes these words without Face ID under the call's hands-free grant: the phone that holds the grant sends
    /// them at once, signed by the unlock key and naming this proposal (`RemoteReply.call`).
    // swiftlint:disable:next discouraged_optional_boolean -- absent: no grant covers it, and the phone reads `ConfirmPolicy.reply` as before
    public var handsFree: Bool?

    public init(id: String, text: String, delivery: CallDelivery, turnID: String? = nil, seen: String? = nil, state: CallProposalState = .proposed,
                // swiftlint:disable:next discouraged_optional_boolean -- the initialiser mirrors the optional field
                reason: String? = nil, handsFree: Bool? = nil) {
        self.id = id; self.text = text; self.delivery = delivery; self.turnID = turnID; self.seen = seen; self.state = state; self.reason = reason
        self.handsFree = handsFree
    }
}

/// `RemoteReply.call`: the call proposal a reply's words are, sent under the call's hands-free grant.
public struct CallReply: Codable, Hashable, Sendable {
    public let callID: String
    public let proposalID: String

    public init(callID: String, proposalID: String) { self.callID = callID; self.proposalID = proposalID }
}

public struct CallEndReason: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Ended from the phone.
    public static let hungUp = Self(rawValue: "hungUp")
    /// The phone stopped renewing.
    public static let leaseLapsed = Self(rawValue: "leaseLapsed")
    /// The phone that started it was removed.
    public static let revoked = Self(rawValue: "revoked")
    public static let keyRemoved = Self(rawValue: "keyRemoved")
    public static let callsOff = Self(rawValue: "callsOff")
    public static let remoteOff = Self(rawValue: "remoteOff")
    public static let sleep = Self(rawValue: "sleep")
    /// It reached `CallStarted.maxSeconds`, or the Mac's hourly minutes.
    public static let tooLong = Self(rawValue: "tooLong")
    /// The Mac's control socket was gone longer than OpenAI replays.
    public static let lostMac = Self(rawValue: "lostMac")
    public static let sessionEnded = Self(rawValue: "sessionEnded")
    /// OpenAI ended it: its own limit, a safety filter, or the phone's connection.
    public static let provider = Self(rawValue: "provider")
}

/// The `call.update` event's data, and `GET /v1/sessions/{id}/call`.
public struct CallUpdate: Codable, Hashable, Sendable {
    public let callID: String
    public let sessionID: SessionKey
    public let state: CallState
    /// The proposal on screen, or the last one with where it stands.
    public var proposal: CallProposal?
    /// With `state` ended.
    public var ended: CallEndReason?
    /// The call's hands-free grant holds.
    // swiftlint:disable:next discouraged_optional_boolean -- absent: none, or it ended (turned off, the mode became unknown, the call ended), or an older Mac
    public var handsFree: Bool?

    // swiftlint:disable:next discouraged_optional_boolean -- see `handsFree`
    public init(callID: String, sessionID: SessionKey, state: CallState, proposal: CallProposal? = nil, ended: CallEndReason? = nil, handsFree: Bool? = nil) {
        self.callID = callID; self.sessionID = sessionID; self.state = state; self.proposal = proposal; self.ended = ended; self.handsFree = handsFree
    }
}

/// `call.update` on `/v1/ws/events`, framed like every event (`{"at": …, "type": "call.update", "data": …}`) but sent only
/// to the device on the call, with no `seq`, and never replayed: `GET /v1/sessions/{id}/call` reads it back. A phone
/// without this decodes it as `ServerEvent.unknown`.
public struct CallUpdateFrame: Codable, Hashable, Sendable {
    public static let type = "call.update"
    public let at: Timestamp
    public let type: String
    public let data: CallUpdate

    public init(at: Timestamp, update: CallUpdate) { self.at = at; type = Self.type; data = update }

    /// Nil for any other frame.
    public init?(frame: Data) {
        guard let decoded = try? JSONDecoder().decode(Self.self, from: frame), decoded.type == Self.type else { return nil }
        self = decoded
    }
}

public struct CallProposalOutcome: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// The reply route took it; `item` says under which key. Also taken after the phone's own `failed` for the same
    /// proposal, when its Retry got the reply through.
    public static let sent = Self(rawValue: "sent")
    public static let discarded = Self(rawValue: "discarded")
    /// The reply route refused it (`reason`, the route's error code). `confirm_required` is not a failure: the phone kept
    /// it unsent for the user to confirm with Face ID, and the proposal waits for that.
    public static let failed = Self(rawValue: "failed")
    /// Take Back on the phone removed the sent reply before the agent read it (after `sent`).
    public static let withdrawn = Self(rawValue: "withdrawn")
}

/// The reply a proposal became.
public struct CallSentItem: Codable, Hashable, Sendable {
    /// The reply's `Idempotency-Key`, which its receipts (`ReplyReceipt.id`) report under.
    public let key: String
    public var delivery: ReplyResult.Delivery?

    public init(key: String, delivery: ReplyResult.Delivery? = nil) { self.key = key; self.delivery = delivery }
}

public struct CallProposalAck: Codable, Hashable, Sendable {
    public let outcome: CallProposalOutcome
    /// With `sent`.
    public var item: CallSentItem?
    /// With `failed`: the reply route's error code, `confirm_required` among them.
    public var reason: String?

    public init(outcome: CallProposalOutcome, item: CallSentItem? = nil, reason: String? = nil) {
        self.outcome = outcome; self.item = item; self.reason = reason
    }
}
