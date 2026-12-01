import Foundation

// A call the phone couldn't start never reaches the Mac's start route, so the Mac's log can't say it happened. The phone
// tells it where the start stopped, in a word and a short code, so the next report of a call that "just died" comes with
// both sides' record. Never words said, an offer, a title or a device's name.

public extension Capability {
    /// The Mac logs a call this phone couldn't start (`POST /v1/sessions/{id}/call/failed`, `CallStartFailure`).
    static let callReport = Self(rawValue: "call.report")
}

public extension CallRoute {
    /// `POST` `CallStartFailure` (capability `call.report`) → 204. Only the pairing, like ending a call: it writes one line
    /// to the Mac's log and changes nothing else.
    static func failed(_ session: SessionKey) -> String { "/v1/sessions/\(session)/call/failed" }
}

/// Where on the phone a call stopped.
public struct CallStartStage: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// The microphone permission, or the microphone itself.
    public static let microphone = Self(rawValue: "microphone")
    /// The page that carries the call's audio: loading it, a secure context, WebRTC there.
    public static let page = Self(rawValue: "page")
    /// The WebRTC offer.
    public static let offer = Self(rawValue: "offer")
    /// The signature that starts the call.
    public static let sign = Self(rawValue: "sign")
    /// The host's start route, or reaching it.
    public static let host = Self(rawValue: "host")
    /// The audio, after the host answered, never connected.
    public static let connect = Self(rawValue: "connect")
    /// It was connected, then broke.
    public static let live = Self(rawValue: "live")
}

public struct CallStartFailure: Codable, Hashable, Sendable {
    public let stage: CallStartStage
    /// A short code for the log: the error's name or number (`NotReadableError`, `call_off`, `URLError -1001`), never its
    /// words. Letters, digits, space and `._:-` only, at most `longestCode` characters (`plain`).
    public var code: String?

    public init(stage: CallStartStage, code: String? = nil) {
        self.stage = stage
        self.code = code.flatMap(Self.plain)
    }

    public static let longestCode = 48

    /// What of `code` a log line takes: nil when nothing is left.
    public static func plain(_ code: String) -> String? {
        let kept = code.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || " ._:-".unicodeScalars.contains($0)) }
        let text = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : String(text.prefix(longestCode))
    }
}
