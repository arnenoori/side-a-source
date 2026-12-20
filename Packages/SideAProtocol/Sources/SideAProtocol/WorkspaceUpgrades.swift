import Foundation

public extension Capability {
    /// `GET /v1/sessions/{id}/changes?scope=turn|uncommitted|branch|commit` and synced review notes / viewed files.
    static let sessionChanges = Self(rawValue: "sessions.changes")
    /// `GET /v1/sessions/{id}/pr` returns individual check runs, review comments and a structured fix prompt.
    static let pullRequestDetails = Self(rawValue: "sessions.pullRequestDetails")
    /// `GET` / `PUT /v1/quick-commands` and project actions synced across Mac and iPhone.
    static let quickCommands = Self(rawValue: "quickCommands")
    /// `GET /v1/sessions/{id}/tree?dir=...` browses directories inside a session's project folder.
    static let sessionTree = Self(rawValue: "sessions.tree")
    /// `RemoteSession.cache` reports warm prompt-cache expiry so users can reply before uncached tokens resend.
    static let sessionCache = Self(rawValue: "sessions.cache")
    /// `RemoteSession.parentSessionID` and `RemoteSession.subagents` report parent-child worker lineage.
    static let sessionLineage = Self(rawValue: "sessions.lineage")
    /// `POST /v1/sessions/{id}/checkpoint` stores an agent-authored status line shown on the session card.
    static let sessionCheckpoints = Self(rawValue: "sessions.checkpoints")
    /// `POST /v1/sessions/{id}/read` and `RemoteSession.unread` sync presence-aware read state across devices.
    static let attentionSync = Self(rawValue: "attention.sync")
    /// `GET /v1/doctor` runs toolchain, hook, auth and hosting health checks.
    static let doctor = Self(rawValue: "doctor")
    /// `StartHosted.baseBranch` selects a base branch when starting a hosted worktree.
    static let hostedBaseBranch = Self(rawValue: "hosted.baseBranch")
}

// MARK: - #5 Prompt-Cache TTL

/// Warm prompt-cache window for a session's last reply.
public struct PromptCacheInfo: Codable, Hashable, Sendable {
    public let expiresAt: Timestamp
    public let ttlSeconds: Int
    public let poolExtended: Bool

    public init(expiresAt: Timestamp, ttlSeconds: Int, poolExtended: Bool = false) {
        self.expiresAt = expiresAt
        self.ttlSeconds = ttlSeconds
        self.poolExtended = poolExtended
    }
}

// MARK: - #7 Lineage & Subagents

public struct SubagentSummary: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let status: SessionStatus
    public let failed: Bool

    public init(id: String, name: String, status: SessionStatus, failed: Bool = false) {
        self.id = id
        self.name = name
        self.status = status
        self.failed = failed
    }
}

// MARK: - #1 Full Git Diffs, Line-Range Annotations & Viewed Sync

public struct DiffScope: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let turn = Self(rawValue: "turn")
    public static let uncommitted = Self(rawValue: "uncommitted")
    public static let branch = Self(rawValue: "branch")
    public static let commit = Self(rawValue: "commit")
}

public struct GitCommitSummary: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let subject: String
    public let at: Timestamp

    public init(id: String, subject: String, at: Timestamp) {
        self.id = id
        self.subject = subject
        self.at = at
    }
}

public struct WireDiffComment: Codable, Hashable, Sendable, Identifiable {
    public struct Side: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let new = Self(rawValue: "new")
        public static let old = Self(rawValue: "old")
    }

    public let id: String
    public let path: String
    public let scope: DiffScope
    public let startLine: Int
    public let endLine: Int
    public let side: Side
    public let body: String
    public let quote: String?
    public let at: Timestamp

    public init(id: String, path: String, scope: DiffScope, startLine: Int, endLine: Int? = nil,
                side: Side = .new, body: String, quote: String? = nil, at: Timestamp) {
        self.id = id
        self.path = path
        self.scope = scope
        self.startLine = startLine
        self.endLine = max(startLine, endLine ?? startLine)
        self.side = side
        self.body = body
        self.quote = quote
        self.at = at
    }
}

public struct DiffReviewState: Codable, Hashable, Sendable {
    public var viewed: [String]
    public var comments: [WireDiffComment]
    public var updatedAt: Timestamp

    public init(viewed: [String] = [], comments: [WireDiffComment] = [], updatedAt: Timestamp = 0) {
        self.viewed = viewed
        self.comments = comments
        self.updatedAt = updatedAt
    }
}

public struct SessionChanges: Codable, Hashable, Sendable {
    public let scope: DiffScope
    public let files: [FileDiff]
    public let commits: [GitCommitSummary]?
    public let commitID: String?
    public let running: Bool
    public let note: String?
    public let review: DiffReviewState?

    public init(scope: DiffScope, files: [FileDiff], commits: [GitCommitSummary]? = nil,
                commitID: String? = nil, running: Bool = false, note: String? = nil,
                review: DiffReviewState? = nil) {
        self.scope = scope
        self.files = files
        self.commits = commits
        self.commitID = commitID
        self.running = running
        self.note = note
        self.review = review
    }
}

// MARK: - #2 Actionable PR & CI Hub

public struct PullRequestCheck: Codable, Hashable, Sendable, Identifiable {
    public var id: String { name + "|" + (detailsURL ?? "") }
    public let name: String
    public let state: PullRequest.Checks
    public let conclusion: String?
    public let detailsURL: String?

    public init(name: String, state: PullRequest.Checks, conclusion: String? = nil, detailsURL: String? = nil) {
        self.name = name
        self.state = state
        self.conclusion = conclusion
        self.detailsURL = detailsURL
    }
}

public struct PullRequestReviewComment: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let author: String
    public let path: String?
    public let line: Int?
    public let body: String
    public let url: String?
    public let at: Timestamp?

    public init(id: String, author: String, path: String? = nil, line: Int? = nil,
                body: String, url: String? = nil, at: Timestamp? = nil) {
        self.id = id
        self.author = author
        self.path = path
        self.line = line
        self.body = body
        self.url = url
        self.at = at
    }
}

public struct PullRequestDetails: Codable, Hashable, Sendable {
    public let pull: PullRequest
    public let checks: [PullRequestCheck]
    public let comments: [PullRequestReviewComment]
    public let fixChecksPrompt: String?

    public init(pull: PullRequest, checks: [PullRequestCheck] = [],
                comments: [PullRequestReviewComment] = [], fixChecksPrompt: String? = nil) {
        self.pull = pull
        self.checks = checks
        self.comments = comments
        self.fixChecksPrompt = fixChecksPrompt
    }
}

// MARK: - #6 Synced Quick Commands & Project Actions

public struct QuickCommand: Codable, Hashable, Sendable, Identifiable {
    public struct Kind: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let prompt = Self(rawValue: "prompt")
        public static let shell = Self(rawValue: "shell")
    }

    public struct Scope: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let global = Self(rawValue: "global")
        public static let project = Self(rawValue: "project")
    }

    public let id: String
    public let label: String
    public let text: String
    public let kind: Kind
    public let scope: Scope
    public let project: String?
    public let agent: AgentProvider?
    public let submitImmediately: Bool

    public init(id: String, label: String, text: String, kind: Kind = .prompt,
                scope: Scope = .global, project: String? = nil,
                agent: AgentProvider? = nil, submitImmediately: Bool = false) {
        self.id = id
        self.label = label
        self.text = text
        self.kind = kind
        self.scope = scope
        self.project = project
        self.agent = agent
        self.submitImmediately = submitImmediately
    }
}

public struct QuickCommandsList: Codable, Hashable, Sendable {
    public let commands: [QuickCommand]
    public let projectActions: [QuickCommand]?

    public init(commands: [QuickCommand], projectActions: [QuickCommand]? = nil) {
        self.commands = commands
        self.projectActions = projectActions
    }
}

// MARK: - #9 Mobile File Explorer

public struct DirectoryEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let bytes: Int?

    public init(name: String, path: String, isDirectory: Bool, bytes: Int? = nil) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.bytes = bytes
    }
}

public struct DirectoryListing: Codable, Hashable, Sendable {
    public let dir: String
    public let entries: [DirectoryEntry]
    public let truncated: Bool

    public init(dir: String, entries: [DirectoryEntry], truncated: Bool = false) {
        self.dir = dir
        self.entries = entries
        self.truncated = truncated
    }
}

// MARK: - #3 Checkpoints & #8 Attention Sync

public struct CheckpointRequest: Codable, Hashable, Sendable {
    /// Nil or empty clears the checkpoint line.
    public let text: String?
    public init(text: String?) { self.text = text }
}

public struct ReadAckRequest: Codable, Hashable, Sendable {
    public let viewedAt: Timestamp
    public init(viewedAt: Timestamp) { self.viewedAt = viewedAt }
}

public struct MuteRequest: Codable, Hashable, Sendable {
    public let muted: Bool
    public init(muted: Bool) { self.muted = muted }
}

// MARK: - #10 Environment Doctor

public struct DoctorCheck: Codable, Hashable, Sendable, Identifiable {
    public struct Status: OpenEnum {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let ok = Self(rawValue: "ok")
        public static let warning = Self(rawValue: "warning")
        public static let error = Self(rawValue: "error")
    }

    public let id: String
    public let title: String
    public let status: Status
    public let detail: String
    public let fixHint: String?

    public init(id: String, title: String, status: Status, detail: String, fixHint: String? = nil) {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
        self.fixHint = fixHint
    }
}

public struct DoctorReport: Codable, Hashable, Sendable {
    public let checkedAt: Timestamp
    public let checks: [DoctorCheck]

    public init(checkedAt: Timestamp, checks: [DoctorCheck]) {
        self.checkedAt = checkedAt
        self.checks = checks
    }
}
