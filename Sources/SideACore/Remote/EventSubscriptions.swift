import Foundation
import SideAProtocol

/// Bounded FIFO session-transcript subscription table shared by the Mac and Linux/WSL `EventHub`.
public struct EventSubscriptions: Sendable, Equatable {
    public static let defaultLimit = 8

    public private(set) var cursors: [SessionKey: Cursor?] = [:]
    private var order: [SessionKey] = []

    public init() {}

    public var isEmpty: Bool { cursors.isEmpty }
    public var keys: Dictionary<SessionKey, Cursor?>.Keys { cursors.keys }

    public mutating func subscribe(_ sessions: [SessionKey: Cursor?], limit: Int = Self.defaultLimit) {
        // Asked for again is asked for last, and a dictionary's own order would let chance pick what falls off.
        order.removeAll { sessions.keys.contains($0) }
        for (session, cursor) in sessions.sorted(by: { $0.key < $1.key }) {
            order.append(session)
            cursors[session] = .some(cursor)
        }
        while order.count > limit {
            cursors.removeValue(forKey: order.removeFirst())
        }
    }

    public mutating func unsubscribe(_ sessions: [SessionKey]) {
        for session in sessions { cursors.removeValue(forKey: session) }
        order.removeAll { sessions.contains($0) }
    }

    public func cursor(for session: SessionKey) -> Cursor?? {
        cursors[session]
    }

    public mutating func advance(session: SessionKey, from: Cursor?, to: Cursor) {
        if cursors[session] == .some(from) {
            cursors[session] = .some(to)
        }
    }
}
