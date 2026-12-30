import Foundation

/// What the bar over System Settings does next, from what is on the screen now.
struct PermissionWatch {
    enum Move: Equatable {
        case show(CGRect)
        case hide
        /// Granted: the bar says so where it is, for a moment.
        case allowed
        case end
    }

    static let patience: TimeInterval = 30
    static let farewell: TimeInterval = 1.4
    static let barSize = CGSize(width: 424, height: 88)

    private var lastSeen: Date
    private var allowedAt: Date?

    init(now: Date) { lastSeen = now }

    /// `window` is System Settings' window in screen coordinates, nil while it has none; `inFront` is whether its app is active.
    mutating func next(granted: Bool, window: CGRect?, inFront: Bool, screen: CGRect?, now: Date) -> Move {
        if granted {
            let since = allowedAt ?? now
            allowedAt = since
            return now.timeIntervalSince(since) < Self.farewell ? .allowed : .end
        }
        guard let window else { return now.timeIntervalSince(lastSeen) < Self.patience ? .hide : .end }
        lastSeen = now
        return inFront ? .show(Self.place(in: window, screen: screen)) : .hide
    }

    /// Along the bottom of the pane beside the sidebar, below the list.
    static func place(in window: CGRect, screen: CGRect?) -> CGRect {
        let left = window.minX + min(215, window.width * 0.35)
        var origin = CGPoint(x: (left + window.maxX - barSize.width) / 2, y: window.minY + 18)
        if let screen {
            origin.x = max(screen.minX + 8, min(origin.x, screen.maxX - barSize.width - 8))
            origin.y = max(screen.minY + 8, min(origin.y, screen.maxY - barSize.height - 8))
        }
        return CGRect(origin: CGPoint(x: origin.x.rounded(), y: origin.y.rounded()), size: barSize)
    }

    /// Core Graphics measures down from the top of the first screen, AppKit up from its bottom.
    static func flipped(_ rect: CGRect, firstScreenHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: firstScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
