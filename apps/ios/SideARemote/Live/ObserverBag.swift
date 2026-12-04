import Foundation

nonisolated final class ObserverBag {
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) { self.center = center }

    nonisolated deinit { removeAll() }

    func observe(_ name: Notification.Name, object: Any? = nil, queue: OperationQueue? = .main,
                 using handler: @escaping @Sendable (Notification) -> Void) {
        tokens.append(center.addObserver(forName: name, object: object, queue: queue, using: handler))
    }

    func removeAll() {
        for token in tokens { center.removeObserver(token) }
        tokens.removeAll()
    }
}
