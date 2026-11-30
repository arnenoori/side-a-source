import Foundation

/// What a call has already done, so nothing is done twice. OpenAI replays the last 3 s to a control socket that attaches
/// again, with each event's original `event_id`: a repeated id is dropped. Each tool call's outcome is kept by `call_id`
/// for the life of the call; a call seen again is never run again, whatever became of it the first time.
public struct LiveCallLedger: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// Being answered now, or waiting for the phone.
        case running
        /// Its result went out on the socket.
        case answered(String)
        /// Its result was ready but the socket failed while sending it: OpenAI may or may not have it. It is sent again
        /// (the same bytes; a duplicate is refused, never acted on twice), never worked out again.
        case unknown(String)
    }

    /// Enough for many minutes of events; ids older than this are long past any replay.
    public static let remembered = 4_096

    private var seen: Set<String> = []
    private var order: [String] = []
    private var outcomes: [String: Outcome] = [:]

    public init() {}

    /// True the first time an event id comes (and for an event with none, which OpenAI never replays).
    public mutating func first(_ eventID: String?) -> Bool {
        guard let eventID, !eventID.isEmpty else { return true }
        guard seen.insert(eventID).inserted else { return false }
        order.append(eventID)
        if order.count > Self.remembered { seen.remove(order.removeFirst()) }
        return true
    }

    /// True when this tool call is new and may run; false for one already seen, whatever its outcome.
    public mutating func begin(_ callID: String) -> Bool {
        guard outcomes[callID] == nil else { return false }
        outcomes[callID] = .running
        return true
    }

    public func outcome(_ callID: String) -> Outcome? { outcomes[callID] }

    public mutating func answered(_ callID: String, _ output: String) { outcomes[callID] = .answered(output) }

    public mutating func lost(_ callID: String, _ output: String) { outcomes[callID] = .unknown(output) }

    /// Results to send again once the socket is back: those whose sending failed.
    public var unsent: [(callID: String, output: String)] {
        outcomes.compactMap { id, outcome in if case .unknown(let output) = outcome { (id, output) } else { nil } }.sorted { $0.callID < $1.callID }
    }

    /// Tool calls that started and have no result yet.
    public var running: [String] { outcomes.compactMap { $0.value == .running ? $0.key : nil }.sorted() }
}

/// Best-effort limits on what calls spend: minutes in the last hour across the Mac, and tool rounds in one call. Not a
/// spending ceiling: OpenAI's own bill is the truth.
public struct LiveCallBudget: Sendable {
    public static let window: Double = 3_600
    public static let minutesPerHour: Double = 60
    public static let roundsPerCall = 60

    private var spans: [(start: Double, end: Double)] = []

    public init() {}

    /// Seconds of calls in the hour before `now`, the running one counted up to `now` when it began at `running`.
    public func used(now: Double, running: Double? = nil) -> Double {
        let from = now - Self.window
        let closed = spans.reduce(0) { $0 + max(0, $1.end - max($1.start, from)) }
        return closed + (running.map { max(0, now - max($0, from)) } ?? 0)
    }

    /// Seconds left this hour.
    public func left(now: Double, running: Double? = nil) -> Double { max(0, Self.minutesPerHour * 60 - used(now: now, running: running)) }

    public mutating func record(start: Double, end: Double) {
        spans.append((start, max(start, end)))
        spans.removeAll { $0.end < end - Self.window }
    }
}
