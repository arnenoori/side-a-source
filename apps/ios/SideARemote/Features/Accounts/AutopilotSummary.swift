import Foundation
import SideAProtocol
import SideARemoteShared

/// What the Autopilot card at the top of Accounts says: what it is holding, who is waiting, and where it moves next.
struct AutopilotSummary: Equatable {
    struct Line: Equatable, Identifiable {
        enum Kind: Equatable { case held, waiting, next, stuck }
        let id: String
        let kind: Kind
        let title: String
        let detail: String?

        var symbol: String {
            switch kind {
            case .held: "pause.circle.fill"
            case .waiting: "hourglass"
            case .next: "arrow.left.arrow.right"
            case .stuck: "exclamationmark.triangle.fill"
            }
        }
    }

    let enabled: Bool
    let lines: [Line]
    /// The held move Move Now runs.
    let pending: AutopilotDecision?

    /// `waiting` counts the sessions stopped at a limit; `soonest` is the account they wait on that is back first, from the
    /// sessions themselves, for a Mac that sends no summary (as when Autopilot is off).
    init(_ state: AutopilotState, waiting: Int, soonest: WaitingSummary? = nil, now: Date) {
        enabled = state.enabled
        pending = state.pending
        var lines: [Line] = []
        if let pending = state.pending { lines.append(Self.held(pending)) }
        if waiting > 0 {
            let back = (state.waiting ?? soonest).flatMap { summary -> String? in
                guard summary.at > now.timeIntervalSince1970 else { return nil }
                let until = Formatting.until(Date(timeIntervalSince1970: summary.at), now: now)
                // A reset given only in words is the longest it could take.
                guard summary.worstCase else { return "\(summary.account) back \(until)" }
                return "\(summary.account) back " + (until.hasPrefix("in ") ? "within \(until.dropFirst(3))" : "by \(until)")
            }
            lines.append(Line(id: "waiting", kind: .waiting, title: "\(waiting) \(waiting == 1 ? "session" : "sessions") waiting", detail: back))
        }
        if state.enabled {
            let next = state.next ?? []
            // The move already held for a login is the card's first line; its estimate would only repeat it.
            for move in next where move.from != state.pending?.from {
                lines.append(Self.next(move, several: next.count > 1))
            }
        }
        self.lines = lines
    }

    /// The account waiting sessions get back first, read from the sessions themselves.
    static func soonest(_ sessions: [RemoteSession], accounts: [RemoteAccount], now: Date) -> WaitingSummary? {
        let waits = sessions.filter { $0.waitingOnLimit(at: now) }.compactMap { session -> WaitingSummary? in
            guard let limit = session.limit, let until = limit.until else { return nil }
            let name = accounts.first { $0.id == limit.accountID }?.name ?? session.accountName ?? limit.accountID
            return WaitingSummary(account: name, at: until, worstCase: limit.worstCase)
        }
        return waits.min { $0.at < $1.at }
    }

    /// One line under the route, so Move Now fits beside it: the Mac's own reason ("Waiting for its sessions to pause, so
    /// they keep their cache") is on Autopilot's page.
    private static func held(_ pending: AutopilotDecision) -> Line {
        let route = [pending.from, pending.to].compactMap { $0 }
        guard route.count == 2 else { return Line(id: "held-\(pending.id)", kind: .held, title: pending.title, detail: "Waits for a pause") }
        return Line(id: "held-\(pending.id)", kind: .held, title: route.joined(separator: " → "), detail: "Waits for a pause")
    }

    static func next(_ move: NextMove, several: Bool) -> Line {
        guard let to = move.to else {
            return Line(id: "next-\(move.id)", kind: .stuck, title: several ? "No free account after \(move.from)" : "No free account to move to", detail: nil)
        }
        let title = several ? "\(move.from) → \(to)" : "Next: \(to)"
        if move.held { return Line(id: "next-\(move.id)", kind: .next, title: title, detail: "After a pause") }
        let at = "At \(Remaining.text(Remaining.left(usedThreshold: move.atPercent)))"
        return Line(id: "next-\(move.id)", kind: .next, title: title, detail: at + (move.minutes.map { ", in about \(estimate($0))" } ?? ""))
    }

    /// The Mac's reason for a move names the window that filled with how much was used ("5-hour 96%", from `MoveReason`),
    /// so it is said the way the tab says limits ("5 hours had 4% left"). Any other reason is shown as written.
    static func reason(_ text: String) -> String {
        guard let match = text.wholeMatch(of: #/(\d+)-hour (\d{1,3})%|Weekly(?: ([A-Za-z0-9.]+))? (\d{1,3})%/#) else { return text }
        let out = match.output
        if let hours = out.1, let used = out.2.flatMap({ Int($0) }) {
            return "\(hours == "1" ? "1 hour" : "\(hours) hours") had \(Remaining.text(Remaining.left(usedThreshold: used)))"
        }
        guard let used = out.4.flatMap({ Int($0) }) else { return text }
        return "\(out.3.map(String.init) ?? "Week") had \(Remaining.text(Remaining.left(usedThreshold: used)))"
    }

    /// "40m", "1h 20m", "2h": the way every duration on Accounts is written.
    static func estimate(_ minutes: Int) -> String {
        guard minutes >= 60 else { return "\(minutes)m" }
        return minutes.isMultiple(of: 60) ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m"
    }

    /// The Move Now confirmation: which sessions move where, and what it costs them.
    static func moveMessage(_ pending: AutopilotDecision) -> String {
        let titles = pending.sessions.map { "“\($0.title)”" }.formatted(.list(type: .and))
        let route = pending.from.flatMap { from in pending.to.map { " from \(from) to \($0)" } } ?? ""
        let verb = pending.sessions.count == 1 ? "moves" : "move"
        let cost = pending.recacheTokens.map { "\(pending.sessions.count == 1 ? "It loses its" : "They lose their") prompt cache, about \($0.formatted(.number.notation(.compactName))) tokens to write again." }
        return [titles.isEmpty ? nil : "\(titles) \(verb)\(route).", cost ?? "\(pending.sessions.count == 1 ? "It loses its" : "They lose their") prompt cache."]
            .compactMap { $0 }.joined(separator: " ")
    }
}
