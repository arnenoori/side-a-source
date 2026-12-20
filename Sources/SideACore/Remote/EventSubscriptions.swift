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
        for (session, cursor) in sessions {
            if !cursors.keys.contains(session) { order.append(session) }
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
