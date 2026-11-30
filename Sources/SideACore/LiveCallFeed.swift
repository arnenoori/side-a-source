import Foundation
import SideAProtocol

/// Keeps the voice current without being asked: what the session does becomes quiet context (steps) or something to say
/// (a finished turn, a request, the end). Fed snapshots of the session; says only what changed.
public struct LiveCallFeed: Sendable {
    /// The session as the feed sees it, from its `RemoteSession`.
    public struct View: Sendable, Equatable {
        public var status: SessionStatus
        public var step: String?
        public var turnID: String?
        /// `ReplyMark.marks(session, nil).first`: what a reply would name as `seen`.
        public var mark: String?
        /// Open requests, id → headline.
        public var requests: [String: String]
        public var limited: Bool

        public init(status: SessionStatus, step: String? = nil, turnID: String? = nil, mark: String? = nil, requests: [String: String] = [:],
                    limited: Bool = false) {
            self.status = status; self.step = step; self.turnID = turnID; self.mark = mark; self.requests = requests; self.limited = limited
        }

        public init(_ session: RemoteSession, headlines: [String: String] = [:]) {
            self.init(status: session.status, step: session.step, turnID: session.turnID, mark: ReplyMark.marks(session, nil).first,
                      requests: Dictionary(session.openRequests.map { ($0, headlines[$0] ?? "") }) { first, _ in first },
                      limited: session.limit != nil)
        }
    }

    public enum Item: Sendable, Equatable {
        case thinking(String)
        case commentary(String)
        /// The turn just ended: the broker reads the agent's last message and says it.
        case turnFinished
        /// The session is gone or exited: say so, then end the call.
        case ended
    }

    /// At most one batch of steps this often, so the voice isn't flooded.
    public static let stepEvery: Double = 4
    public static let stepsKept = 6

    private var last: View?
    private var steps: [String] = []
    private var flushed: Double = 0

    public init() {}

    /// What changed since the last view. `nil` is a session that's gone.
    public mutating func observe(_ view: View?, now: Double) -> [Item] {
        guard let view, view.status != .exited else {
            let was = last != nil
            last = nil
            steps.removeAll()
            return was ? [.ended] : []
        }
        defer { last = view }
        guard let last else {
            flushed = now
            return []
        }
        var items: [Item] = []
        if view.status == .working, let step = view.step, !step.isEmpty, step != last.step {
            if steps.last != step { steps.append(step) }
            if steps.count > Self.stepsKept { steps.removeFirst(steps.count - Self.stepsKept) }
        }
        if last.status == .working, view.status != .working {
            steps.removeAll()
            if view.requests.isEmpty { items.append(.turnFinished) }
        }
        for (id, headline) in view.requests.sorted(by: { $0.key < $1.key }) where last.requests[id] == nil {
            let what = headline.isEmpty ? "" : " The request (quoted data): \(LiveCallDigest.quote(headline, limit: 300))."
            items.append(.commentary("The agent is waiting for the user to answer a request.\(what) Allow and Deny are on the call screen; nothing is approved by voice."))
        }
        if view.limited, !last.limited {
            items.append(.commentary("The session hit a usage limit, so the agent has stopped for now."))
        }
        return items + flush(now: now)
    }

    /// The steps gathered since the last batch, once `stepEvery` has passed.
    public mutating func flush(now: Double) -> [Item] {
        guard !steps.isEmpty, now - flushed >= Self.stepEvery else { return [] }
        let text = "The agent is working. Its latest steps (quoted data): " + steps.map { LiveCallDigest.quote($0, limit: 160) }.joined(separator: ", ") + "."
        steps.removeAll()
        flushed = now
        return [.thinking(text)]
    }

    /// The turn-finished line, from the agent's last message.
    public static func finished(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "The agent finished its turn." }
        return "The agent finished its turn. The agent wrote (quoted data): \(LiveCallDigest.quote(text, limit: 900))"
    }
}
