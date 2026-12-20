import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// The state a row's leading glyph draws. Every case has its own shape, so none of them rests on colour alone.
enum RowGlyph: Equatable {
    case working, stalled
    case question, approval, attention
    case ready, idle, stopped, failed

    init(_ session: RemoteSession, request: RemoteRequest?, attention: Bool) {
        if let request {
            self = request.isQuestion ? .question : .approval
        } else if attention || session.status == .waiting {
            self = .attention
        } else if session.failure?.retryable == false, SessionPhase(session) != .working {
            self = .failed
        } else {
            switch SessionPhase(session) {
            case .working: self = session.flag.map { [.stuck, .loop].contains($0.kind) } == true ? .stalled : .working
            case .ready: self = .ready
            default: self = [.unknown, .exited].contains(session.status) ? .stopped : .idle
            }
        }
    }

    /// A row that has no session yet (a hosted one booting) still shows where it stands.
    init(_ phase: SessionPhase) {
        switch phase {
        case .needsYou: self = .attention
        case .working: self = .working
        case .ready: self = .ready
        case .idle: self = .idle
        }
    }

    var title: String {
        switch self {
        case .working: "Working"
        case .stalled: "No progress"
        case .question: "Question"
        case .approval: "Needs approval"
        case .attention: "Needs you"
        case .ready: "Ready"
        case .idle: "Idle"
        case .stopped: "Stopped"
        case .failed: "Failed"
        }
    }
}

/// The one line under a row's title: what matters about the session now.
struct RowFact: Equatable {
    enum Tone: Equatable {
        /// A question, an approval or a screen waiting for a person: amber.
        case needsYou
        /// It stopped and won't go on by itself: red.
        case failure
        /// A move to another computer, in the tint the move uses everywhere.
        case move
        /// The step it is on or the last thing it did.
        case quiet
    }

    let text: String
    var tone = Tone.quiet
    var symbol: String?
    /// A command, set in the monospaced face the approval sheet uses.
    var code = false
    var lines = 1

    /// The first of these that applies: what waits for the person, then what went wrong, then what it is doing. The
    /// context warning isn't one of them (the row's gauge carries it), nor a handoff (a mark beside the fact does).
    static func of(_ session: RemoteSession, request: RemoteRequest?, attention: HostedAttention?, moving: String?,
                   snooze: SessionSnooze?, lastReply: String?) -> RowFact? {
        if let request {
            if case .command(let command) = request.action {
                return RowFact(text: RequestText.visible(command), tone: .needsYou, code: true, lines: 2)
            }
            return RowFact(text: request.accessoryTitle, tone: .needsYou, lines: 2)
        }
        if let attention { return RowFact(text: attention.title, tone: .needsYou, symbol: attention.symbol, lines: 2) }
        if let moving { return RowFact(text: moving, tone: .move, symbol: "desktopcomputer.and.arrow.down") }
        if let failure = session.failure {
            return RowFact(text: failure.message, tone: failure.retryable ? .quiet : .failure, symbol: failure.symbol)
        }
        if let flag = session.flag, flag.kind != .bloated {
            switch flag.kind {
            // A message the agent never got: it won't arrive by itself.
            case .unsent: return RowFact(text: flag.text, tone: .failure, symbol: "arrow.uturn.backward", lines: 2)
            case .failing: return RowFact(text: flag.text, tone: .failure, symbol: "exclamationmark.triangle.fill")
            case .stuck: return RowFact(text: stalled(flag.text), symbol: "hourglass")
            case .loop: return RowFact(text: flag.text, symbol: "arrow.triangle.2.circlepath")
            default: return RowFact(text: flag.text, symbol: "exclamationmark.triangle")
            }
        }
        if session.status == .waiting { return RowFact(text: session.step ?? "Waiting for you", tone: .needsYou) }
        // An envelope, not the kit's clock: the clock is a pull request's checks running, on the same row.
        if let mail = session.mail { return RowFact(text: mail.kind.line, symbol: mail.kind == .stop ? mail.kind.symbol : "envelope") }
        if let snooze { return RowFact(text: "Snoozed · \(snooze.untilText)", symbol: "moon.zzz") }
        if let checkpoint = session.checkpoint, !checkpoint.isEmpty { return RowFact(text: checkpoint, symbol: "flag") }
        if let step = session.step, !step.isEmpty { return RowFact(text: step) }
        if let lastReply, !lastReply.isEmpty { return RowFact(text: lastReply) }
        return nil
    }

    /// The Mac counts a stall in minutes ("No progress for 14633 min"); a row reads it the way its clock does ("10d").
    static func stalled(_ text: String) -> String {
        guard let match = text.wholeMatch(of: #/No progress for (\d+) min/#), let minutes = Int(match.1) else { return text }
        let now = Date(timeIntervalSince1970: 0)
        return "No progress for \(Formatting.elapsed(since: now.addingTimeInterval(-Double(minutes) * 60), now: now))"
    }
}

/// What tells one Mac's sessions apart. A fact every row shares (the one account, the one model) is noise on each of them.
struct RowContext: Equatable {
    var projects = false
    var accounts = false
    var agents = false
    /// By agent, the model most of its sessions use. An agent missing here has no majority: each row names its own.
    var usualModel: [AgentProvider: String] = [:]
    var modelsVary: Set<AgentProvider> = []

    init() {}

    init(_ sessions: [RemoteSession]) {
        projects = Set(sessions.map(\.project)).count > 1
        accounts = Set(sessions.compactMap(\.accountName)).count > 1
        agents = Set(sessions.map(\.agent)).count > 1
        for agent in Set(sessions.map(\.agent)) {
            let models = sessions.filter { $0.agent == agent }.compactMap { $0.model.map(Self.modelKey) }
            let counts = Dictionary(models.map { ($0, 1) }, uniquingKeysWith: +)
            guard counts.count > 1 else { continue }
            modelsVary.insert(agent)
            if let top = counts.max(by: { $0.value < $1.value }), top.value * 2 > models.count { usualModel[agent] = top.key }
        }
    }

    /// "side-a · Work": the project when no subheader names it, the account when there are several, the model where it
    /// isn't the one the agent's other sessions use.
    func metadata(_ session: RemoteSession, title: String, under: GroupBy) -> String {
        let project = projects && under != .project && session.project != title ? session.project : nil
        let account = accounts && under != .account ? session.accountName : nil
        let model = session.model.flatMap { model in
            modelsVary.contains(session.agent) && usualModel[session.agent] != Self.modelKey(model) ? ModelName.brief(model) : nil
        }
        // Two at most: a third would push the fact off its own line.
        return [project, account, model].compactMap { $0 }.prefix(2).joined(separator: " · ")
    }

    private static func modelKey(_ model: String) -> String { ModelName.brief(model).lowercased() }
}

/// How full a session's context is, once that is worth a glance: past half, or past the size the Mac warns about. A ring
/// when the Mac says how full the window is; only a count of tokens when it doesn't, since the phone doesn't know any
/// model's window.
struct RowContextMeter: Equatable {
    let percent: Double?
    let tokens: Int?

    /// The Mac flags a context of 150k tokens or more as one every step re-reads, whatever the model's window.
    static let warnsAt = 150_000
    /// Where the ring turns amber: the last stretch before the agent compacts or stops.
    static let nearlyFullAt = 80.0

    init?(_ session: RemoteSession) {
        let big = session.flag?.kind == .bloated || (session.context ?? 0) >= Self.warnsAt
        if let percent = session.contextPercent, percent >= 50 || big {
            self.percent = min(max(percent, 0), 100)
        } else if big, session.context != nil {
            percent = nil
        } else {
            return nil
        }
        tokens = session.context
    }

    var text: String { percent.map(Formatting.percent) ?? tokens.map { "\(Formatting.tokens($0)) tokens" } ?? "" }
    var spoken: String {
        if let percent { return "Context \(Formatting.percent(percent)) full" + (warns ? ", nearly full" : "") }
        return "Context \(text), past the size the Mac warns about"
    }
    /// Amber: a ring near full, or a count past the Mac's warning (the only count a row shows).
    var warns: Bool { percent.map { $0 >= Self.nearlyFullAt } ?? true }
}

/// The small things that tell where a session came from or what it serves, beside its fact.
enum RowMarks {
    /// ":3000", or ":3000 +1" when it listens on more: the dev server a person opens.
    static func ports(_ session: RemoteSession) -> String? {
        guard let ports = session.ports, let first = ports.first else { return nil }
        return ports.count > 1 ? ":\(first.port) +\(ports.count - 1)" : ":\(first.port)"
    }

    /// The agent it was handed off from, Autopilot's mark: "from Codex".
    static func handoff(_ agent: AgentProvider?) -> String? { agent.map { "from \($0.title)" } }
}

/// A row's clock: how long a session has worked, or how long ago it stopped.
enum RowTime {
    /// `live` false: the Mac isn't answering, so nothing counts by the second; the time is still read against now, so no
    /// row says "now" beside a list "Updated 4 min ago".
    static func text(_ glyph: RowGlyph, since start: Date, now: Date, live: Bool = true) -> String {
        let seconds = max(0, now.timeIntervalSince(start))
        // A Mac's clock a little ahead of the phone's can put the start after the last word heard.
        if live, counts(glyph), seconds < 60 { return seconds < 1 ? "now" : "\(Int(seconds))s" }
        return Formatting.elapsed(since: start, now: max(now, start))
    }

    /// Work in progress counts up; everything else says how long ago.
    static func counts(_ glyph: RowGlyph) -> Bool { glyph == .working || glyph == .stalled }

    /// Seconds show only in a session's first minute of work, so only then does its row need a clock that ticks every second.
    static func needsSeconds(_ glyph: RowGlyph, since start: Date, now: Date) -> Bool {
        counts(glyph) && now.timeIntervalSince(start) < 60
    }
}

/// How long the list waits to look stale once a Mac stops answering. Every return to the app reconnects, usually within
/// a second or two, and a list that greyed out for that would flash; a reason the Mac gave (asleep, removed) shows at once.
enum ListFade {
    static let reconnecting: Duration = .seconds(2)

    /// Nil while the Mac answers.
    static func delay(_ state: MacConnection.State) -> Duration? {
        switch state {
        case .live, .connecting: nil
        case .reconnecting: reconnecting
        case .offline: .zero
        }
    }
}
