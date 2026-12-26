import Foundation

/// When a request goes back to the terminal unanswered.
public enum IslandHold {
    /// Codex shows its own prompt only after the hook returns, so a terminal session gets it back after two minutes.
    public static let terminal: TimeInterval = 120
    /// Under the hook's own 24 h timeout, so Side A answers first. Nobody sits at a hosted session's terminal.
    public static let hosted: TimeInterval = 86_400 - 120

    /// A Claude subagent's request goes back too: one running in the background has no prompt, and Claude Code
    /// denies it when the hook doesn't answer.
    public static func handBack(agent: IslandAgent, headless: Bool, hosted: Bool, subagent: Bool = false) -> TimeInterval? {
        if headless { return terminal }
        if hosted { return agent == .codex ? Self.hosted : nil }
        return agent == .codex || subagent ? terminal : nil
    }

    /// Counts seconds only for the last ten minutes: a hosted Codex request waits almost a day.
    public static func countdown(_ left: TimeInterval) -> String {
        let seconds = secondsLeft(left), minutes = (seconds + 59) / 60
        if seconds <= 600 { return "\(seconds / 60):" + String(format: "%02d", seconds % 60) }
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// When `countdown` next reads differently, so nothing is drawn in between. Nil once the time is up.
    public static func nextTick(after now: Date, until end: Date) -> Date? {
        let left = end.timeIntervalSince(now)
        guard left > slack else { return nil }
        let step: Double = left > 600 + slack ? 60 : 1
        return end.addingTimeInterval(-((left - slack) / step).rounded(.down) * step)
    }

    /// A date this far from 2001 holds about a ten-millionth of a second, so "exactly 42 left" can come out a hair over.
    private static let slack = 0.01
    private static func secondsLeft(_ left: TimeInterval) -> Int { max(0, Int((left - slack).rounded(.up))) }
}
