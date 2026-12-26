import Foundation
import SideAProtocol
import SideARemoteShared
import UserNotifications

/// Opens the sealed payload (relay-and-release, "Notification Service Extension"): words, thread and
/// relevance from the Mac, and `REQUEST` loosened to `REQUEST_SAFE` only when the authenticated payload
/// says the Lock Screen may allow it. Everything shown is in the payload; the only request is a test push's receipt.
/// It also counts what needs you for the app icon (`AppBadge`).
final class NotificationService: UNNotificationServiceExtension {
    nonisolated deinit {}

    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        Diagnostics.start()
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        // Until the sealed payload opens, nothing on this notification may act: if time runs out, it shows Open only.
        if let fallback = content.mutableCopy() as? UNMutableNotificationContent {
            PushOpener.generic(fallback, body: nil)
            fallback.userInfo.removeValue(forKey: "p")
            bestAttempt = fallback
        }
        // Nothing sealed: the demo's payload in the clear (Debug), or a push someone other than the Mac wrote. Only the
        // first keeps its words and actions. A push without `mutable-content` never reaches this extension, so its words
        // and category show as sent; `PushOpener.verified` is what keeps them from being acted on.
        guard let sealed = content.userInfo["e"] as? String else {
            #if DEBUG
            if let clear = content.userInfo["p"] as? [String: Any], clear["mac"] as? String == PushOpener.demoMac {
                Self.word(content, demo: clear)
                return contentHandler(content)
            }
            #endif
            RemoteLog.error(.push, "unsealed \(content.categoryIdentifier) \(request.identifier): Open only")
            PushOpener.generic(content, body: nil)
            content.userInfo.removeValue(forKey: "p")
            contentHandler(content)
            return
        }
        let category = PushCategory(rawValue: content.categoryIdentifier)
        switch PushOpener.open(sealed, category: category, collapseID: request.identifier) {
        case .opened(let payload, let data):
            RemoteLog.log(.push, "opened \(content.categoryIdentifier) \(request.identifier)")
            PushOpener.fill(content, with: payload, data: data, category: category, identifier: request.identifier)
            ActivityFocusNotes.note(payload)
            nonisolated(unsafe) let handler = contentHandler
            nonisolated(unsafe) let shown = content
            let (id, mac, acknowledges) = (request.identifier, payload.mac, payload.kind == .test && payload.mac != PushOpener.demoMac)
            Task {
                if acknowledges { await Self.acknowledge(id, mac: mac) }
                // What needs you on the app icon, this one too: the app may not run until it's opened.
                if let badge = await AppBadge.arriving(payload) { shown.badge = NSNumber(value: badge) }
                handler(shown)
            }
            return
        case .noKey:
            RemoteLog.error(.push, "no push key for \(content.categoryIdentifier) \(request.identifier)")
            PushOpener.generic(content, body: "Open Side A Remote to reconnect.")
        case .unreadable:
            RemoteLog.error(.push, "unreadable \(content.categoryIdentifier) \(request.identifier)")
            PushOpener.generic(content, body: nil)
        }
        contentHandler(content)
    }

    #if DEBUG
    /// The demo's payload in the clear gets the words a sealed one would.
    private static func word(_ content: UNMutableNotificationContent, demo clear: [String: Any]) {
        do {
            let payload = try JSONDecoder().decode(PushPayload.self, from: JSONSerialization.data(withJSONObject: clear))
            let shown = PushOpener.words(payload, computer: PushOpener.computer(on: content))
            content.title = shown.title
            content.subtitle = shown.subtitle
            content.body = shown.body
        } catch {
            RemoteLog.error(.push, "demo payload unreadable: \(error)")
        }
    }
    #endif

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttempt { contentHandler(bestAttempt) }
    }
}
