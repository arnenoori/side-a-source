import Foundation

public struct SessionStatus: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// "busy" in Claude Code's registry, while its turn runs.
    public static let working = Self(rawValue: "working")
    public static let waiting = Self(rawValue: "waiting")
    public static let idle = Self(rawValue: "idle")
    public static let finished = Self(rawValue: "finished")
    public static let starting = Self(rawValue: "starting")
    public static let exited = Self(rawValue: "exited")
    /// The Mac couldn't establish the state (a Codex rollout tail with no turn marker), or the agent was stopped from its
    /// terminal. It authorizes nothing: no Continue on phone, no interrupt, no `auto` typing.
    public static let unknown = Self(rawValue: "unknown")
}

public struct SessionFlag: Codable, Hashable, Sendable {
    public struct Kind: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let stuck = Self(rawValue: "stuck")
        public static let loop = Self(rawValue: "loop")
        public static let failing = Self(rawValue: "failing")
        public static let bloated = Self(rawValue: "bloated")
        /// A reply that didn't arrive. `replyTerminal`: a steer Codex dropped, still pending when the turn was interrupted
        /// or unseen 30 s after the thread went idle, «Didn't reach Codex: "…"». `replyInbox`: no hook took it from the
        /// inbox within 5 s, so the Mac took it back, «Didn't reach Claude: "…"». The quote is the first 80 characters;
        /// the next message that goes through clears it.
        public static let unsent = Self(rawValue: "unsent")
    }
    public let kind: Kind
    public let text: String
    public init(kind: Kind, text: String) { self.kind = kind; self.text = text }
}

public struct SessionAbility: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let transcript = Self(rawValue: "transcript")
    public static let followUp = Self(rawValue: "followUp")
    public static let note = Self(rawValue: "note")
    public static let interrupt = Self(rawValue: "interrupt")
    /// Hosted: free text at any time.
    public static let type = Self(rawValue: "type")
    public static let terminal = Self(rawValue: "terminal")
    public static let continueOnPhone = Self(rawValue: "continueOnPhone")
    public static let end = Self(rawValue: "end")
    /// A Codex session outside Side A's panes, reached through Codex's shared app server: a reply shows in its terminal
    /// as the user's message. Idle starts a turn; mid-turn `.auto` steers, while `.followUp` or `submit: .queue` waits
    /// for the turn's end. `.note` is 409 `cannot_deliver`, `.keys` 409 `not_hosted`.
    public static let replyTerminal = Self(rawValue: "replyTerminal")
    /// A Claude session outside Side A's panes, idle or finished, whose inbox hook is waiting: a reply wakes it and
    /// Claude Code shows the model the text as a note, not as user input. Delivery `.inbox`.
    public static let replyInbox = Self(rawValue: "replyInbox")
    /// A session idle in a terminal the Mac can type into (its own tmux pane, a Ghostty tab), with no hook waiting and
    /// no app server: a reply is typed there as the user's own message and submitted. Delivery `.typed`. Idle only.
    public static let replyTyped = Self(rawValue: "replyTyped")
    /// `POST /v1/sessions/{id}/settings` takes `model`.
    public static let settingsModel = Self(rawValue: "settings.model")
    /// … takes `effort`.
    public static let settingsEffort = Self(rawValue: "settings.effort")
    /// … takes `mode`.
    public static let settingsMode = Self(rawValue: "settings.mode")
    /// … takes `fast`.
    public static let settingsFast = Self(rawValue: "settings.fast")
    /// `GET /v1/sessions/{id}/turns/{turnID}/diff` for `turnID`.
    public static let turnDiff = Self(rawValue: "turnDiff")
    /// `POST /v1/sessions/{id}/compact`, idle only (Codex `thread/compact/start`).
    public static let compact = Self(rawValue: "compact")
    /// `POST /v1/sessions/{id}/review`, idle only (Codex `review/start`).
    public static let review = Self(rawValue: "review")
}

public struct MailState: Codable, Hashable, Sendable {
    public struct Kind: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let note = Self(rawValue: "note")
        public static let stop = Self(rawValue: "stop")
    }
    public let kind: Kind
    public let at: Timestamp
    public init(kind: Kind, at: Timestamp) { self.kind = kind; self.at = at }
}

/// A reply the Mac holds for a session until its turn ends (`ReplyResult.delivery == .queued`, Claude's Stop waiter).
/// `id` names it for `RemoteReply.replaces` and `DELETE /v1/sessions/{id}/queue/{qid}`; it changes when the text does.
public struct QueuedReply: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let text: String
    public init(id: String, text: String) { self.id = id; self.text = text }
}

/// `GET /v1/sessions/{id}/files?q=`: paths under the session's folder, relative to it, best match first.
public struct FileMatches: Codable, Hashable, Sendable {
    public let files: [String]
    public init(files: [String]) { self.files = files }
}

/// One row per live agent process, plus hosted tmux sessions that have no agent process yet.
public struct RemoteSession: Codable, Hashable, Sendable, Identifiable {
    /// Capability `replies.queue`: the replies waiting for this session's turn to end, in the order they go. Left out
    /// when there are none.
    public var queued: [QueuedReply]?
    /// Capability `replies.receipts`: the replies typed into it lately and where each stands. Left out when there are none.
    public var receipts: [ReplyReceipt]?
    public var pullRequest: PullRequest?
    public var snooze: SessionSnooze?
    public var failure: SessionFailure?
    /// The conversation id when known; otherwise `pid-<pid>-<started>`, or `tmux-<name>` for a hosted session still starting.
    public let id: SessionKey
    /// Claude session id or Codex thread id; transcripts are keyed by it.
    public var conversationID: String?
    public var agent: AgentProvider
    public var providerID: String?
    public var title: String
    public var cwd: String?
    /// A worktree names its main repo.
    public var project: String
    public var branch: String?
    public var worktree: Bool
    public var accountID: String?
    public var accountName: String?
    /// The same as `settings.model`, for phones that predate `settings`.
    public var model: String?
    /// The same as `settings.effort`, for phones that predate `settings`.
    public var effort: String?
    public var status: SessionStatus
    public var waitingFor: String?
    public var statusAt: Timestamp?
    public var lastReplyAt: Timestamp?
    public var step: String?
    public var context: Int?
    /// How full the context window is, 0–100: Claude's statusline `used_percentage`, Codex's last tokens over the window.
    public var contextPercent: Double?
    public var flag: SessionFlag?
    /// USD so far: Claude's statusline or transcript, Codex's `threadUsage.estimatedUsageUsdMicros`.
    public var cost: Double?
    /// In arrival order.
    public var openRequests: [RequestID]
    public var mail: MailState?
    public var hosted: String?
    @Sorted public var abilities: Set<SessionAbility>
    /// Why an ability the phone shows is missing, keyed by its raw value: "Claude is working. Try when it's idle."
    public var abilityReasons: [String: String]?
    public var settings: SessionSettings?
    /// The running turn, else the last one: what `turnDiff` reads.
    public var turnID: String?
    public var plan: TurnPlan?
    /// Subagents and background shells still running (Claude's `background_tasks`, Codex subagents).
    public var backgroundTasks: Int?
    /// Stopped on its account's limit, by its own last reply. Nil from a Mac without `rotation`.
    public var limit: SessionLimit?
    /// `claude -p` and SDK runs: listed, never offered Reply.
    public var headless: Bool
    public var ports: [ListeningPort]?
    public var memoryBytes: Int?
    /// Capability `restart.agent`: the conversation this one was handed off from by the other agent.
    public var handoffFrom: HandoffLink?
    /// Capability `sessions.cache`: warm prompt-cache expiry for the last turn.
    public var cache: PromptCacheInfo?
    /// Capability `sessions.lineage`: parent session when launched as a child worktree or orchestrated worker.
    public var parentSessionID: SessionKey?
    /// Capability `sessions.lineage`: active or recently settled subagents.
    public var subagents: [SubagentSummary]?
    /// Capability `sessions.checkpoints`: concise agent-authored status line shown on the session card.
    public var checkpoint: String?
    /// Capability `attention.sync`: whether the session has unseen output not yet acknowledged on Mac or iPhone.
    public var unread: Bool?
    /// Capability `attention.sync`: true when notifications for this session are muted.
    public var muted: Bool?

    public init(id: SessionKey, conversationID: String? = nil, agent: AgentProvider, title: String, cwd: String? = nil, project: String,
                branch: String? = nil, worktree: Bool = false, accountID: String? = nil, accountName: String? = nil, model: String? = nil,
                effort: String? = nil, status: SessionStatus, waitingFor: String? = nil, statusAt: Timestamp? = nil,
                lastReplyAt: Timestamp? = nil, step: String? = nil, context: Int? = nil, flag: SessionFlag? = nil, cost: Double? = nil,
                openRequests: [RequestID] = [], mail: MailState? = nil, hosted: String? = nil, abilities: Set<SessionAbility> = [],
                headless: Bool = false, ports: [ListeningPort]? = nil, memoryBytes: Int? = nil, contextPercent: Double? = nil,
                abilityReasons: [String: String]? = nil, settings: SessionSettings? = nil, turnID: String? = nil, plan: TurnPlan? = nil,
                backgroundTasks: Int? = nil, limit: SessionLimit? = nil, providerID: String? = nil) {
        self.limit = limit; self.providerID = providerID
        self.id = id; self.conversationID = conversationID; self.agent = agent; self.title = title; self.cwd = cwd
        self.project = project; self.branch = branch; self.worktree = worktree; self.accountID = accountID
        self.accountName = accountName; self.model = model; self.effort = effort; self.status = status
        self.waitingFor = waitingFor; self.statusAt = statusAt; self.lastReplyAt = lastReplyAt; self.step = step
        self.context = context; self.flag = flag; self.cost = cost; self.openRequests = openRequests; self.mail = mail
        self.hosted = hosted; self.abilities = abilities; self.headless = headless; self.ports = ports; self.memoryBytes = memoryBytes
        self.contextPercent = contextPercent; self.abilityReasons = abilityReasons; self.settings = settings; self.turnID = turnID
        self.plan = plan; self.backgroundTasks = backgroundTasks
    }

    public func reason(_ ability: SessionAbility) -> String? { abilityReasons?[ability.rawValue] }

    public var takesModelSettings: Bool { abilities.contains(.settingsModel) || abilities.contains(.settingsEffort) }
}

public struct FinishedSession: Codable, Hashable, Sendable, Identifiable {
    public var id: SessionKey { sessionID }
    public let sessionID: SessionKey
    /// Names this finished turn and no other; a follow-up carries it so it can't land on a later turn.
    public let turnID: String
    public let title: String
    /// First line of prose, at most 160 characters.
    public let summary: String
    public let at: Timestamp
    /// A Stop hook is waiting, or the session is hosted.
    public let canFollowUp: Bool
    public init(sessionID: SessionKey, turnID: String, title: String, summary: String, at: Timestamp, canFollowUp: Bool) {
        self.sessionID = sessionID; self.turnID = turnID; self.title = title; self.summary = summary; self.at = at
        self.canFollowUp = canFollowUp
    }
}
public struct Worktree: Codable, Hashable, Sendable {
    public let path: String
    public let branch: String
    public init(path: String, branch: String) { self.path = path; self.branch = branch }
}
public struct HostedSession: Codable, Hashable, Sendable, Identifiable {
    public var id: String { name }
    /// `sa-<project>-<4hex>`.
    public let name: String
    public let agent: AgentProvider
    public let providerID: String?
    public let cwd: String
    public let project: String
    public let worktree: Worktree?
    public let sessionID: SessionKey?
    public let createdAt: Timestamp
    public let macAttached: Bool
    public let viewers: Int
    /// The pane is still running (remain-on-exit keeps dead panes).
    public let alive: Bool
    public let exitStatus: Int?
    /// Capability `restart.agent`: set on the session a handoff started, before its row carries the link.
    public var handoffFrom: HandoffLink?
    public init(name: String, agent: AgentProvider, cwd: String, project: String, worktree: Worktree? = nil, sessionID: SessionKey? = nil,
                createdAt: Timestamp, macAttached: Bool = false, viewers: Int = 0, alive: Bool = true, exitStatus: Int? = nil,
                handoffFrom: HandoffLink? = nil, providerID: String? = nil) {
        self.name = name; self.agent = agent; self.providerID = providerID; self.cwd = cwd; self.project = project; self.worktree = worktree
        self.sessionID = sessionID; self.createdAt = createdAt; self.macAttached = macAttached; self.viewers = viewers
        self.alive = alive; self.exitStatus = exitStatus; self.handoffFrom = handoffFrom
    }
}
/// Event `hosted.attention`: a hosted session needs someone at its screen.
public struct HostedAttention: Codable, Hashable, Sendable {
    public struct Kind: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        /// A folder-trust dialog. With capability `hosted.trust`, Trust and Start is `POST /v1/hosted/{name}/trust`.
        public static let trust = Self(rawValue: "trust")
        public static let screen = Self(rawValue: "screen")
        public static let unsent = Self(rawValue: "unsent")
    }
    public let name: String
    public let kind: Kind
    public let text: String
    public init(name: String, kind: Kind, text: String) { self.name = name; self.kind = kind; self.text = text }
}
public struct StartHosted: Codable, Hashable, Sendable {
    public let cwd: String
    public let agent: AgentProvider
    public let providerID: String?
    public let model: String?
    public let effort: String?
    /// `--permission-mode` (Claude) or `-a`/`-s` (Codex). A mode that `raises` needs the confirm key after Face ID.
    public let permissionMode: PermissionMode?
    public let worktree: Bool
    /// Nil: whatever the shell line picks.
    public let accountID: String?
    public let prompt: String?
    public let attachments: [String]
    public let resume: String?
    public let fork: Bool
    /// Also open a terminal tab on the Mac attached to it, as a start from the Mac does. Sent only to a Mac that lists
    /// `Capability.hostedShow`: the start's signature covers the body as the Mac decodes it.
    public let openOnMac: Bool?
    /// Optional Git ref/branch to create a new worktree from (defaults to `HEAD` when absent).
    public let baseBranch: String?
    public init(cwd: String, agent: AgentProvider, model: String? = nil, effort: String? = nil, worktree: Bool = false,
                accountID: String? = nil, prompt: String? = nil, attachments: [String] = [], resume: String? = nil, fork: Bool = false,
                providerID: String? = nil,
                permissionMode: PermissionMode? = nil, openOnMac: Bool? = nil, baseBranch: String? = nil) {
        self.cwd = cwd; self.agent = agent; self.providerID = providerID; self.model = model; self.effort = effort; self.worktree = worktree
        self.permissionMode = permissionMode; self.openOnMac = openOnMac; self.baseBranch = baseBranch
        self.accountID = accountID; self.prompt = prompt; self.attachments = attachments; self.resume = resume; self.fork = fork
    }
}

public struct RemoteProject: Codable, Hashable, Sendable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let gitRoot: String?
    public let branch: String?
    /// Up to 20, most recently committed first.
    public let branches: [String]
    public let lastUsedAt: Timestamp?
    public let liveSessions: Int
    public init(path: String, name: String, gitRoot: String? = nil, branch: String? = nil, branches: [String] = [],
                lastUsedAt: Timestamp? = nil, liveSessions: Int = 0) {
        self.path = path; self.name = name; self.gitRoot = gitRoot; self.branch = branch; self.branches = branches
        self.lastUsedAt = lastUsedAt; self.liveSessions = liveSessions
    }
}

public struct PastSession: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let agent: AgentProvider
    public let title: String
    public let project: String
    public let cwd: String?
    public let branch: String?
    public let firstAt: Timestamp?
    public let lastAt: Timestamp?
    public let snippet: String?
    public let snippetUUID: String?
    public let parentID: String?
    public let pinned: Bool?
    public let archived: Bool?
    /// A title given in Side A; `title` already shows it.
    public let customTitle: String?
    public init(id: String, agent: AgentProvider, title: String, project: String, cwd: String? = nil, branch: String? = nil,
                firstAt: Timestamp? = nil, lastAt: Timestamp? = nil, snippet: String? = nil, snippetUUID: String? = nil,
                parentID: String? = nil, pinned: Bool? = nil, archived: Bool? = nil, customTitle: String? = nil) {
        self.id = id; self.agent = agent; self.title = title; self.project = project; self.cwd = cwd; self.branch = branch
        self.firstAt = firstAt; self.lastAt = lastAt; self.snippet = snippet; self.snippetUUID = snippetUUID
        self.parentID = parentID; self.pinned = pinned; self.archived = archived; self.customTitle = customTitle
    }
}
