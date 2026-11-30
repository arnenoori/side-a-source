import Foundation

public extension Capability {
    /// `GET /v1/ping`, and 503 `busy` for a request the Mac can't get to.
    static let ping = Self(rawValue: "ping")
}

public extension ErrorCode {
    /// 503: the part of the Mac that would answer has stopped running work (`details.what` is a `Stall.Part`,
    /// `details.seconds` how long). Nothing was started for this attempt. An earlier attempt with the same
    /// Idempotency-Key may still finish later and keep its answer for that key, so a retry sends the same key.
    static let busy = Self(rawValue: "busy")
}

/// `GET /v1/ping`: answered by the server itself, never queued behind the Mac's main thread, so it gets through while
/// every other route would wait.
public struct Ping: Codable, Hashable, Sendable {
    public let t: Timestamp
    /// Absent while the Mac answers normally.
    public let stall: Stall?
    public init(t: Timestamp, stall: Stall? = nil) { self.t = t; self.stall = stall }
}

public struct Stall: Codable, Hashable, Sendable {
    public struct Part: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        /// The app's main thread, which every route but `ping` goes through.
        public static let main = Self(rawValue: "main")
        /// The pool async work runs on, which every route starts on.
        public static let tasks = Self(rawValue: "tasks")
    }

    public let what: Part
    /// Whole seconds it has gone without running anything.
    public let seconds: Int
    public init(what: Part, seconds: Int) { self.what = what; self.seconds = seconds }
}
