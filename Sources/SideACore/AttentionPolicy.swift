import Foundation
import SideAProtocol

/// Pure, presence-aware attention decision engine shared across Mac notifications, the notch island,
/// unread indicators, and Side A Remote push delivery.
public enum AttentionPolicy {
    public struct Input: Equatable, Sendable {
        public var status: SessionStatus
        public var hasOpenRequest: Bool
        public var hasFailure: Bool
        public var settlesTurn: Bool
        public var muted: Bool
        public var snoozed: Bool
        public var coordinatorOwned: Bool
        public var viewedOnMac: Bool
        public var macForeground: Bool
        public var viewedOnPhone: Bool

        public init(status: SessionStatus, hasOpenRequest: Bool = false, hasFailure: Bool = false,
                    settlesTurn: Bool = false, muted: Bool = false, snoozed: Bool = false,
                    coordinatorOwned: Bool = false, viewedOnMac: Bool = false,
                    macForeground: Bool = false, viewedOnPhone: Bool = false) {
            self.status = status
            self.hasOpenRequest = hasOpenRequest
            self.hasFailure = hasFailure
            self.settlesTurn = settlesTurn
            self.muted = muted
            self.snoozed = snoozed
            self.coordinatorOwned = coordinatorOwned
            self.viewedOnMac = viewedOnMac
            self.macForeground = macForeground
            self.viewedOnPhone = viewedOnPhone
        }
    }

    public enum Reason: String, Equatable, Sendable {
        case muted
        case snoozed
        case coordinatorOwned
        case viewedOnActiveSurface
        case noActionableEvent
        case admitted
    }

    public struct Decision: Equatable, Sendable {
        public let markUnread: Bool
        public let deliverMacBanner: Bool
        public let deliverNotch: Bool
        public let deliverPush: Bool
        public let reason: Reason

        public static func quiet(_ reason: Reason) -> Decision {
            Decision(markUnread: false, deliverMacBanner: false, deliverNotch: false, deliverPush: false, reason: reason)
        }
    }

    public static func evaluate(_ input: Input) -> Decision {
        let urgent = input.hasOpenRequest || input.status == .waiting || input.hasFailure
        // Muting quiets routine turn-finished alerts while still surfacing blocking approval requests and failures.
        if input.muted && !urgent { return .quiet(.muted) }

        let actionable = urgent || input.settlesTurn
        guard actionable else { return .quiet(.noActionableEvent) }

        if input.snoozed && !urgent { return .quiet(.snoozed) }

        // Child workers managed by a coordinator stay quiet on routine turn endings; only escalate on urgent asks/failures.
        if input.coordinatorOwned && !urgent { return .quiet(.coordinatorOwned) }

        if input.viewedOnMac && input.macForeground {
            return .quiet(.viewedOnActiveSurface)
        }

        if input.viewedOnPhone {
            return Decision(
                markUnread: false,
                deliverMacBanner: false,
                deliverNotch: urgent,
                deliverPush: false,
                reason: .viewedOnActiveSurface
            )
        }

        return Decision(
            markUnread: true,
            deliverMacBanner: true,
            deliverNotch: true,
            deliverPush: true,
            reason: .admitted
        )
    }
}
