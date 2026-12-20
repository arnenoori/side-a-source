import Foundation
import SideAProtocol

/// Pure prompt-cache TTL calculator. Claude sessions keep a 5-minute prompt cache by default, or 1 hour when routed
/// through Side A's Pool proxy (`Pool.hourLongCache`); Codex uses a 5-minute warm window.
public enum PromptCache {
    public static let standardTTLSeconds = 300
    public static let poolExtendedTTLSeconds = 3600
    public static let warningThresholdSeconds = 60

    public enum Warmth: Equatable, Sendable {
        case warm(remainingSeconds: Int)
        case expiringSoon(remainingSeconds: Int)
        case cold
    }

    public static func ttlSeconds(for agent: AgentProvider, poolMode: Bool, subscriber: Bool = false) -> Int? {
        switch agent {
        case .claude:
            (poolMode || subscriber) ? poolExtendedTTLSeconds : standardTTLSeconds
        case .codex:
            standardTTLSeconds
        case .antigravity, .custom, .unknown:
            nil
        }
    }

    /// Computes active `PromptCacheInfo` if the session has a known reply timestamp and has not yet expired.
    /// Returns `nil` for working sessions (the cache is being refreshed now) or expired caches.
    public static func info(agent: AgentProvider, status: SessionStatus, lastReplyAt: Timestamp?,
                            poolMode: Bool, subscriber: Bool = false, now: Timestamp = Date().timeIntervalSince1970) -> PromptCacheInfo? {
        guard status != .working, status != .starting, status != .exited,
              let lastReplyAt, lastReplyAt > 0,
              let ttl = ttlSeconds(for: agent, poolMode: poolMode, subscriber: subscriber) else { return nil }
        let expiresAt = lastReplyAt + Double(ttl)
        guard expiresAt > now else { return nil }
        return PromptCacheInfo(expiresAt: expiresAt, ttlSeconds: ttl, poolExtended: agent == .claude && (poolMode || subscriber))
    }

    public static func warmth(of cache: PromptCacheInfo, now: Timestamp = Date().timeIntervalSince1970) -> Warmth {
        let remaining = Int(ceil(cache.expiresAt - now))
        if remaining <= 0 { return .cold }
        if remaining <= warningThresholdSeconds { return .expiringSoon(remainingSeconds: remaining) }
        return .warm(remainingSeconds: remaining)
    }

    public static func countdownText(remainingSeconds: Int) -> String {
        let clamped = max(0, remainingSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
