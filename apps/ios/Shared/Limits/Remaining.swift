import Foundation

/// The phone shows every limit as what is left. The wire mixes the two: `UsageWindow.percent`, `NextMove.atPercent`,
/// `SwapAtChange.percent` and the widget snapshot's percentages are used, while `UsageOutlook.Room` reports left. Each
/// used figure goes through here once, so nothing on screen is silently inverted.
public enum Remaining {
    /// Percent left of a window `used` percent full. It starts from `used` rounded the Mac's way, so the Mac's "82% used"
    /// and the phone's "18% left" always add up to 100.
    public static func left(used: Double) -> Int {
        guard used.isFinite else { return 100 }
        return 100 - Int(min(max(used, 0), 100).rounded())
    }

    /// A threshold the Mac sets in used percent (move at 95%) as the room it leaves (5% left).
    public static func left(usedThreshold: Int) -> Int { 100 - min(max(usedThreshold, 0), 100) }

    /// "18% left".
    public static func text(_ left: Int) -> String { "\(left)% left" }
}

/// How close a limit is to running out, which picks its colour and is always said in words too.
public enum LimitLevel: Hashable, Sendable {
    case normal, near, out, unknown

    /// At or under this much left, a limit is close.
    public static let nearAt = 25
    /// At or under this much left, a limit is out: the Mac's own cut-off, 97% used.
    public static let outAt = 3

    public init(left: Int?) {
        guard let left else { self = .unknown; return }
        self = left <= Self.outAt ? .out : left <= Self.nearAt ? .near : .normal
    }
}
