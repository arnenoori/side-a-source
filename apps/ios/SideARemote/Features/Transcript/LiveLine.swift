import Foundation
import SideAProtocol
import SideASessionKit
import SideARemoteShared

/// The one line a running turn keeps at the end of the transcript, under the prompt and the agent's latest words: what it
/// does now or waits on, the plan step it is on, its step count. Its clock is the view's.
struct LiveLine: Equatable {
    /// `held`: the slot over the composer shows what the turn asks, so the line keeps to its step and stops moving.
    enum Tone: Equatable { case working, held, failed, waiting }

    /// What a running turn can be held up by, said on the line only when the slot over the composer doesn't show it.
    enum Hold: Equatable {
        case approval, question, you

        static func of(_ session: RemoteSession?, requests: [RemoteRequest], docked: Bool = false) -> Hold? {
            if docked { return nil }
            if requests.contains(where: { !$0.isQuestion }) { return .approval }
            if requests.contains(where: \.isQuestion) { return .question }
            return session?.status == .waiting ? .you : nil
        }

        var words: String {
            switch self {
            case .approval: "Waiting for approval"
            case .question: "Waiting for your answer"
            case .you: "Waiting for you"
            }
        }

        var symbol: String { self == .question ? "questionmark.bubble.fill" : "hand.raised.fill" }
    }

    /// What leads the line: a step's symbol, or the agent's own mark while it writes.
    enum Icon: Hashable { case symbol(String), agent(AgentProvider) }

    /// The plan's step in progress: where it is in the plan, and its words.
    struct Plan: Equatable {
        let step: Int
        let total: Int
        let title: String?
    }

    /// What it does now: "Running" `swift build`.
    var verb: String
    var target: String?
    var mono = false
    var icon: Icon
    var tone: Tone
    /// Names the step, so a new one swaps in rather than the words changing in place.
    var key: String
    var steps: Int
    var plan: Plan?
    var hold: Hold?

    /// What leads the line when it isn't the step: what holds the turn, else the plan step it is on.
    var headline: String? { hold?.words ?? plan?.title }

    /// Open, the steps show under the line, ending with the one it is on, so it says only that the turn runs.
    init(fold: TurnFold, hold: Hold?, asked: Bool = false, plan: TurnPlan?, step: String?, agent: AgentProvider, expanded: Bool = false) {
        steps = fold.stepCount
        self.hold = hold
        self.plan = plan.flatMap { plan in
            guard !plan.steps.isEmpty else { return nil }
            let index = plan.current.flatMap { plan.steps.firstIndex(of: $0) } ?? plan.steps.count - 1
            return Plan(step: index + 1, total: plan.steps.count, title: plan.current?.text)
        }
        var failed = false
        switch expanded ? .writing : fold.now {
        case .step(let tool):
            let label = ToolLabel(tool)
            failed = tool.status == .failed
            verb = failed ? "Failed" : label.verb
            target = label.target
            mono = label.mono
            icon = .symbol(failed ? "xmark.circle.fill" : ToolGlyph.symbol(for: tool.name))
            key = "\(tool.id)-\(tool.status.rawValue)"
        case .unknown where step?.isEmpty == false:
            // The page that opened it left its steps out; the session's own step line still says what it does, read as
            // the step rows read it where it names a known kind.
            let said = Self.phrase(step ?? "")
            verb = said.verb
            target = said.target
            mono = said.tool != nil
            icon = said.tool.map { .symbol(ToolGlyph.symbol(for: $0)) } ?? .agent(agent)
            key = "step-\(step ?? "")"
        case .writing, .unknown:
            verb = "Working"
            icon = .agent(agent)
            key = "working"
        }
        if failed {
            tone = .failed
        } else if let hold {
            tone = .waiting
            icon = .symbol(hold.symbol)
        } else {
            tone = asked ? .held : .working
            // The plan step leads the line, so its mark does; the step it is on follows under it with its words.
            if self.plan?.title != nil { icon = .symbol("checklist") }
        }
    }

    /// "Running pnpm test": the verb a step row uses, its object set apart.
    static func phrase(_ step: String) -> (verb: String, target: String?, tool: String?) {
        let parts = step.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let tool = tools[String(parts[0])] else { return (step, nil, nil) }
        return (String(parts[0]), String(parts[1]), tool)
    }

    private static let tools = ["Running": "Bash", "Editing": "Edit", "Reading": "Read", "Writing": "Write", "Searching": "Grep",
                                "Fetching": "WebFetch"]

    /// "22 steps · 2m 27s", or what of it is known.
    static func meta(elapsed: TimeInterval?, steps: Int) -> String {
        [steps > 0 ? Self.steps(steps) : nil, elapsed.map(clock)].compactMap { $0 }.joined(separator: " · ")
    }

    static func clock(_ elapsed: TimeInterval) -> String { Formatting.duration(max(elapsed, 1).rounded(.down)) ?? "1s" }

    /// The widest the clock gets before its next unit, so what sits beside it doesn't shift as it gains a digit.
    static func clockRoom(_ elapsed: TimeInterval) -> String { elapsed < 3600 ? "00m 00s" : "00h 00m" }

    static func steps(_ count: Int) -> String { count == 1 ? "1 step" : "\(count) steps" }
}

extension TurnFold {
    enum Now: Equatable { case step(TranscriptTool), writing, unknown }

    /// The newest thing the turn did: a step, or words written since its last one.
    var now: Now {
        for item in items.reversed() {
            switch item {
            case .assistant: return .writing
            case .group(let group): if let last = group.tools.last { return .step(last) }
            case .tool(let tool), .thinking(let tool), .subagent(let tool), .images(let tool), .file(let tool, _, _), .diff(let tool, _):
                return .step(tool)
            case .unloaded: return .unknown
            default: continue
            }
        }
        return .unknown
    }

    /// Every step, a group's one by one, and the rows an opening page left out as the steps they were.
    var stepCount: Int {
        var counted = Set<String>()
        var count = 0
        for item in items {
            switch item {
            case .group(let group): count += group.tools.count
            case .unloaded(let seqs): count += seqs.count
            // A tool shows as several rows when it changed several files or brought images.
            case .tool(let tool), .thinking(let tool), .subagent(let tool), .images(let tool), .file(let tool, _, _), .diff(let tool, _):
                if counted.insert(tool.id).inserted { count += 1 }
            default: continue
            }
        }
        return count
    }

    /// What the agent last said in this turn.
    var latestWords: TranscriptMessage? {
        for case .assistant(let message) in items.reversed() { return message }
        return nil
    }

    /// How long it worked. The transcript ends a turn at its last message, but its live line's clock runs on this phone
    /// until the phone hears the turn has ended: after the agent's last words, past the hooks that run as it stops, plus
    /// the trip here and any difference between the two clocks. For a turn that ran here, `ranUntil`, when this phone saw
    /// it end, is that same end: counted to it when it is later, what the turn says it took is never less than its line
    /// last showed.
    func worked(ranUntil: Date? = nil) -> TimeInterval? {
        let watched = started.flatMap { start in ranUntil.map { $0.timeIntervalSince(start) } }
        return [duration, watched].compactMap { $0 }.max()
    }

    /// "Worked for 4m · 22 steps".
    func summary(ranUntil: Date? = nil) -> String {
        let worked = worked(ranUntil: ranUntil).flatMap { Formatting.duration($0) }.map { "Worked for \($0)" } ?? "Worked"
        let steps = stepCount
        return steps > 0 ? "\(worked) · \(LiveLine.steps(steps))" : worked
    }
}

/// The running turn, gathered for the phone: its answer so far stays inside it, under its steps, so the line that says what
/// it does now comes last.
enum LiveTurn {
    static func gathered(_ items: [TranscriptItem]) -> [TranscriptItem] {
        var result: [TranscriptItem] = []
        result.reserveCapacity(items.count)
        var index = items.startIndex
        while index < items.endIndex {
            let item = items[index]
            index += 1
            guard case .turn(let fold) = item, fold.live, index < items.endIndex, case .assistant = items[index] else {
                result.append(item)
                continue
            }
            result.append(.turn(TurnFold(id: fold.id, items: fold.items + [items[index]], started: fold.started, duration: fold.duration, live: true)))
            index += 1
        }
        return result
    }

    static func liveID(_ items: [TranscriptItem]) -> String? {
        for case .turn(let fold) in items.reversed() where fold.live { return fold.id }
        return nil
    }

    /// The turn that was running has ended in view: its fold is still there, finished.
    static func finished(was id: String?, in items: [TranscriptItem]) -> Bool {
        guard let id, liveID(items) == nil else { return false }
        return items.contains { if case .turn(let fold) = $0 { fold.id == id && !fold.live } else { false } }
    }
}

/// What the one slot over the composer shows, most urgent first.
enum DockItem: Equatable, Identifiable {
    case approval(RemoteRequest), question(RemoteRequest), attention(HostedAttention)

    static func pick(_ requests: [RemoteRequest], attention: HostedAttention?) -> DockItem? {
        if let approval = requests.first(where: { !$0.isQuestion }) { return .approval(approval) }
        if let question = requests.first(where: \.isQuestion) { return .question(question) }
        return attention.map(DockItem.attention)
    }

    /// It shows what the turn waits on, so the line doesn't say it again.
    var asks: Bool { if case .attention = self { false } else { true } }

    var id: String {
        switch self {
        case .approval(let request), .question(let request): request.id
        case .attention(let attention): "attention-\(attention.name)-\(attention.kind.rawValue)"
        }
    }
}
