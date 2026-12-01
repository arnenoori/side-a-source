import Foundation
import SideAProtocol

/// A session's status as Claude Code's registry (`~/.claude/sessions/<pid>.json`) and the bridge's live list say it:
/// the registry's words, the bridge's "stopped" and Codex's "unknown". Open, so a word a newer agent writes still
/// decodes. Each question asked of a status is answered here once, so a new status is placed by reading this file.
public struct LiveStatus: OpenEnum {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// A turn runs. The registry can still say it after the turn ended; the bridge's live list puts that right.
    public static let busy = Self(rawValue: "busy")
    /// It asks the user something: a permission, a question, a plan.
    public static let waiting = Self(rawValue: "waiting")
    public static let idle = Self(rawValue: "idle")
    /// The turn ended with a background Bash job still running, which writes no transcript.
    public static let shell = Self(rawValue: "shell")
    /// Stopped from its terminal (Control-Z): it does nothing until resumed, and what's typed would reach the shell.
    public static let stopped = Self(rawValue: "stopped")
    /// A Codex rollout with no turn in it yet, so it may be working or not.
    public static let unknown = Self(rawValue: "unknown")

    /// A turn runs: it can be stopped, and a finished turn on the island is behind it.
    public var isWorking: Bool { self == .busy }
    public var isWaiting: Bool { self == .waiting }
    /// Nothing runs and nothing asks: what moves, goes stale and quits as idle.
    public var isIdle: Bool { self == .idle }
    /// What keeps the Mac awake, in the registry and the live list alike: a turn, or a background job after one.
    public var isAtWork: Bool { self == .busy || self == .shell }

    /// What the phone is told. "shell" is idle with its background jobs listed beside it, as the Sessions window
    /// shows it; "stopped" takes nothing typed, so it authorizes nothing.
    public var wire: SessionStatus {
        switch self {
        case .busy: .working
        case .waiting: .waiting
        case .idle, .shell: .idle
        case .stopped: .unknown
        default: SessionStatus(rawValue: rawValue)
        }
    }
}
