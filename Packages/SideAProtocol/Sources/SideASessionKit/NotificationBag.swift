import Foundation

public final class NotificationBag {
    private var entries: [(NotificationCenter, NSObjectProtocol)] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    public func observe(_ name: Notification.Name, center: NotificationCenter = .default, object: Any? = nil,
                        queue: OperationQueue? = nil, using block: @escaping @Sendable (Notification) -> Void) {
        append(center.addObserver(forName: name, object: object, queue: queue, using: block), center: center)
    }

    public func append(_ observer: NSObjectProtocol, center: NotificationCenter = .default) { entries.append((center, observer)) }

    public func clear() {
        for (center, observer) in entries { center.removeObserver(observer) }
        entries.removeAll()
    }

    deinit { clear() }
}
