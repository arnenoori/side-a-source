import Foundation
import SideAProtocol

/// The Live server events the broker acts on, read off the call's control (sideband) socket. Everything else is named and
/// passed over; reflected audio is recognised by its type and dropped before anything reads it. The shapes were checked
/// against the API on 2026-11-28 (docs/remote/call.md).
public enum LiveEvent: Sendable, Equatable {
    case started
    /// `session.delegation.created`: the voice model handed work to its backend.
    case delegated(LiveDelegation)
    /// Nested `response.created`.
    case responseCreated(delegationID: String?, responseID: String)
    /// Nested `response.output_item.done` with a finished `function_call` item: the only place its `call_id`, name and
    /// arguments are complete.
    case functionCall(delegationID: String?, LiveFunctionCall)
    /// Nested `response.completed`, `.failed`, `.incomplete` or `.cancelled`.
    case responseDone(delegationID: String?, responseID: String?, status: String)
    /// The caller's words, a piece at a time; `at` and `end` are the piece's `start_ms` and `end_ms` in the call's audio.
    case heard(String, at: Int?, end: Int?)
    /// The voice's words, likewise.
    case said(String, at: Int?, end: Int?)
    /// `session.thinking.appended`, `session.commentary.appended`, `session.instructions.appended`.
    case appended(clientEventID: String?)
    /// `session.usage.updated`: seconds billed so far, of which active and on standby.
    case usage(seconds: Int, active: Int?, paused: Int?)
    case paused
    case resumed
    /// `session.closed`: the call is over, for `reason`.
    case closed(reason: String, seconds: Int?)
    case error(code: String?, message: String, clientEventID: String?)
    case other(String)
}

/// One `session.delegation.created`. `target` is "client" when the Mac must answer it (`session.commentary.append` with
/// this id), "responses" when OpenAI's delegated model does. A client delegation carries no task text: what was asked is
/// in the transcript, up to `offset` ms into the call.
public struct LiveDelegation: Sendable, Equatable {
    public let id: String
    public let target: String?
    public let responseID: String?
    public let offset: Int?

    public init(id: String, target: String?, responseID: String? = nil, offset: Int? = nil) {
        self.id = id; self.target = target; self.responseID = responseID; self.offset = offset
    }

    public var forClient: Bool { target == "client" }
}

public struct LiveFunctionCall: Sendable, Equatable {
    public let callID: String
    public let name: String
    /// The raw JSON string the model wrote.
    public let arguments: String
    public init(callID: String, name: String, arguments: String) { self.callID = callID; self.name = name; self.arguments = arguments }
}

public enum LiveFrame: Sendable, Equatable {
    /// Reflected input or output audio: never decoded, logged, kept or passed on.
    case audio
    case event(id: String?, LiveEvent)
    case unreadable
}

public enum LiveFrames {
    public typealias JSON = CodexAppServer.JSON

    public static let audioTypes: Set<String> = ["session.input_audio.append", "session.output_audio.delta"]

    /// Reflected audio named in the frame's first bytes, which is where OpenAI writes `type`: such a frame isn't parsed at all.
    public static func isAudio(_ text: String) -> Bool {
        let head = text.utf8.prefix(160)
        let start = String(decoding: head, as: UTF8.self)
        return audioTypes.contains { start.contains("\"type\":\"\($0)\"") || start.contains("\"type\": \"\($0)\"") }
    }

    private struct Kind: Decodable { let type: String }

    public static func parse(_ text: String) -> LiveFrame {
        if isAudio(text) { return .audio }
        let data = Data(text.utf8)
        // A frame that put `type` later still never has its audio field decoded: only `type` is read first.
        guard let kind = try? JSONDecoder().decode(Kind.self, from: data) else { return .unreadable }
        if audioTypes.contains(kind.type) { return .audio }
        guard let json = try? JSONDecoder().decode(JSON.self, from: data) else { return .unreadable }
        return .event(id: json["event_id"]?.string, event(kind.type, json))
    }

    static func event(_ type: String, _ json: JSON) -> LiveEvent {
        switch type {
        case "session.started": return .started
        case "session.delegation.created":
            guard let delegation = json["delegation"], let id = delegation["id"]?.string, !id.isEmpty else { return .other(type) }
            return .delegated(LiveDelegation(id: id, target: delegation["target"]?.string, responseID: delegation["response_id"]?.string,
                                             offset: json["offset_ms"]?.int))
        case "response.event":
            return nested(json["event"] ?? .null, delegationID: json["delegation_id"]?.string)
        case "session.input_transcript.delta": return .heard(json["delta"]?.string ?? "", at: json["start_ms"]?.int, end: json["end_ms"]?.int)
        case "session.output_transcript.delta": return .said(json["delta"]?.string ?? "", at: json["start_ms"]?.int, end: json["end_ms"]?.int)
        case "session.thinking.appended", "session.commentary.appended", "session.instructions.appended":
            return .appended(clientEventID: json["client_event_id"]?.string)
        case "session.usage.updated":
            let usage = json["usage"]
            return .usage(seconds: usage?["seconds"]?.int ?? 0, active: usage?["active_seconds"]?.int, paused: usage?["paused_seconds"]?.int)
        case "session.paused": return .paused
        case "session.resumed": return .resumed
        case "session.closed": return .closed(reason: json["reason"]?.string ?? "", seconds: json["usage"]?["seconds"]?.int)
        case "error":
            let error = json["error"]
            return .error(code: error?["code"]?.string, message: String((error?["message"]?.string ?? "").prefix(200)),
                          clientEventID: error?["client_event_id"]?.string ?? json["client_event_id"]?.string)
        default: return .other(type)
        }
    }

    static func nested(_ event: JSON, delegationID: String?) -> LiveEvent {
        let type = event["type"]?.string ?? ""
        switch type {
        case "response.created":
            guard let id = event["response"]?["id"]?.string else { return .other(type) }
            return .responseCreated(delegationID: delegationID, responseID: id)
        case "response.output_item.done":
            guard let item = event["item"], item["type"]?.string == "function_call", let callID = item["call_id"]?.string, !callID.isEmpty,
                  let name = item["name"]?.string else { return .other(type) }
            return .functionCall(delegationID: delegationID, LiveFunctionCall(callID: callID, name: name, arguments: item["arguments"]?.string ?? ""))
        case "response.completed", "response.failed", "response.incomplete", "response.cancelled":
            return .responseDone(delegationID: delegationID, responseID: event["response"]?["id"]?.string,
                                 status: event["response"]?["status"]?.string ?? String(type.dropFirst("response.".count)))
        default: return .other(type)
        }
    }
}

/// The client events the broker sends on the control socket.
public enum LiveCommand: Sendable, Equatable {
    /// Quiet context the voice may use when asked.
    case thinking(String)
    /// Something for the voice to say, in its own words.
    case commentary(String)
    /// The answer to a client delegation: `session.commentary.append` naming it.
    case answer(delegationID: String, text: String)
    /// An empty `session.thinking.append` naming a client delegation, sent as soon as it comes: any thinking or
    /// commentary cancels the acknowledgement OpenAI would otherwise have the voice speak before anything is decided.
    case hold(delegationID: String)
    /// The result of a function call (`response.item.create` with a `function_call_output`).
    case output(callID: String, output: String)
    /// `response.create`: continue the delegated response once every pending result is in.
    case resume
    case close

    public var type: String {
        switch self {
        case .thinking, .hold: "session.thinking.append"
        case .commentary, .answer: "session.commentary.append"
        case .output: "response.item.create"
        case .resume: "response.create"
        case .close: "session.close"
        }
    }

    /// The function call or delegation this settles, with what it says: the ledger keeps it until it is known sent.
    public var settles: (id: String, payload: String)? {
        switch self {
        case .output(let callID, let output): (callID, output)
        case .answer(let delegationID, let text): (delegationID, text)
        default: nil
        }
    }

    /// The frame's JSON. `delegation_id` is required: null for what is about the call rather than one delegation.
    public func encoded(eventID: String) -> String {
        var object: [String: CodexAppServer.JSON] = ["type": .string(type), "event_id": .string(eventID)]
        switch self {
        case .thinking(let text), .commentary(let text):
            object["delegation_id"] = .null
            object["content"] = .string(String(text.prefix(LiveCall.appendLimit)))
        case .answer(let delegationID, let text):
            object["delegation_id"] = .string(delegationID)
            object["content"] = .string(String(text.prefix(LiveCall.appendLimit)))
        case .hold(let delegationID):
            object["delegation_id"] = .string(delegationID)
            object["content"] = .string("")
        case .output(let callID, let output):
            object["item"] = .object(["type": .string("function_call_output"), "call_id": .string(callID), "output": .string(output)])
        case .resume, .close:
            break
        }
        let data = (try? LiveCall.encoder.encode(CodexAppServer.JSON.object(object))) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
