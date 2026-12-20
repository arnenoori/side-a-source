import Foundation

/// Pure update status surfaced in the menu bar — never strands the user on a manual browser download link.
public enum UpdateNotice: Equatable, Sendable {
    case ready(version: String)
    case refreshing(version: String)
    case needsRelocation
    case needsWritableFolder
    case rolledBack(kept: String, skipped: String)
    case updated(version: String)

    public init?(
        readyVersion: String?,
        refreshingVersion: String?,
        needsRelocation: Bool,
        needsWritableFolder: Bool,
        rolledBack: (kept: String, skipped: String)?,
        updatedVersion: String?
    ) {
        if let refreshingVersion {
            self = .refreshing(version: refreshingVersion)
        } else if needsWritableFolder {
            self = .needsWritableFolder
        } else if needsRelocation {
            self = .needsRelocation
        } else if let readyVersion {
            self = .ready(version: readyVersion)
        } else if let rolledBack {
            self = .rolledBack(kept: rolledBack.kept, skipped: rolledBack.skipped)
        } else if let updatedVersion {
            self = .updated(version: updatedVersion)
        } else {
            return nil
        }
    }
}

/// Pure quiescence snapshot and hold predicate for `QuietInstall`.
public struct QuietPresence: Equatable, Sendable {
    public var idleSeconds: TimeInterval
    public var screenLocked: Bool

    public init(idleSeconds: TimeInterval, screenLocked: Bool) {
        self.idleSeconds = idleSeconds
        self.screenLocked = screenLocked
    }

    public func isAway(for window: TimeInterval = UpdatePolicy.quietIdleSeconds) -> Bool {
        screenLocked || idleSeconds >= window
    }
}

public enum QuietInstallCore: Sendable {
    public struct Activity: Equatable, Sendable {
        public var pending = 0
        public var poolInFlight = 0
        /// Anything else a relaunch would disrupt: sign-in, renewal, bridge write, call, screen share, unsaved attachment.
        public var busy: [String] = []

        public init(pending: Int = 0, poolInFlight: Int = 0, busy: [String] = []) {
            self.pending = pending
            self.poolInFlight = poolInFlight
            self.busy = busy
        }
    }

    public enum Hold: Equatable, Sendable {
        case off, nothingStaged, someoneHere, waiting(Int), pool(Int), busy(String)
    }

    public static func hold(
        automatic: Bool,
        staged: Bool,
        presence: QuietPresence,
        activity: Activity
    ) -> Hold? {
        guard automatic else { return .off }
        guard staged else { return .nothingStaged }
        guard presence.isAway(for: UpdatePolicy.quietIdleSeconds) else { return .someoneHere }
        if activity.pending > 0 { return .waiting(activity.pending) }
        if activity.poolInFlight > 0 { return .pool(activity.poolInFlight) }
        if let first = activity.busy.first { return .busy(first) }
        return nil
    }
}
