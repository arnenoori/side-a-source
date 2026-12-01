import Foundation
import SideAProtocol
import SideARemoteShared
import UserNotifications

/// The app icon's badge: how many requests, questions and plans wait on an answer, on every paired computer.
///
/// In front, the app counts its own open ones, which are what the computers say (`BadgeKeeper`). Everywhere else (the
/// Service Extension as a push arrives, an answer from a notification or the Live Activity) the count starts from the
/// ones the app last saw open, adds each delivered notification that asks and the push arriving, and leaves out each one
/// answered since: on this phone, or on the computer, whose "Answered" push takes the request's notification's place.
/// That push wakes nothing, so a request answered on the computer leaves the count at the next push, or when the app
/// is next in front, which counts again.
nonisolated enum AppBadge {
    /// The switch in Settings › Notifications. On unless turned off.
    static let key = "badge.appIcon"
    /// What the app last saw open, as "<mac>\n<request>".
    static let openKey = "badge.open"

    nonisolated struct Ask: Hashable, Sendable {
        let mac: String
        let request: RequestID
    }

    /// A delivered notification, as far as the count needs one.
    nonisolated struct Note: Sendable {
        let id: String
        let category: String
        let payload: PushPayload?
    }

    /// Set while the app is in front, where its own count stands (`BadgeKeeper`).
    nonisolated(unsafe) static var appInFront = false

    static func on(in defaults: UserDefaults = SharedStorage.defaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    /// What the icon shows for `count`: nothing while the switch is off.
    static func shown(_ count: Int, in defaults: UserDefaults = SharedStorage.defaults) -> Int {
        on(in: defaults) ? count : 0
    }

    static func remembered(in defaults: UserDefaults = SharedStorage.defaults) -> Set<Ask> {
        Set((defaults.stringArray(forKey: openKey) ?? []).compactMap { line in
            let parts = line.split(separator: "\n", maxSplits: 1).map(String.init)
            return parts.count == 2 ? Ask(mac: parts[0], request: parts[1]) : nil
        })
    }

    static func remember(_ asks: Set<Ask>, in defaults: UserDefaults = SharedStorage.defaults) {
        guard asks != remembered(in: defaults) else { return }
        defaults.set(asks.map { $0.mac + "\n" + $0.request }.sorted(), forKey: openKey)
    }

    /// `open`, with every delivered notification that asks and the one `arriving`, less those answered: by an "Answered"
    /// notice in a request's place, or in `answered`.
    static func count(open: Set<Ask>, delivered: [Note], arriving: Ask? = nil, answered: Set<RequestID> = []) -> Int {
        var asks = open
        var gone = answered
        for note in delivered {
            if note.category == PushCategory.answered.rawValue {
                gone.insert(note.id)
            } else if let payload = note.payload, payload.kind.asks, let request = payload.rid {
                asks.insert(Ask(mac: payload.mac, request: request))
            }
        }
        if let arriving {
            // It takes the place of whatever was delivered under its id.
            gone.remove(arriving.request)
            asks.insert(arriving)
        }
        return asks.filter { !gone.contains($0.request) }.count
    }

    static func delivered() async -> [Note] {
        await UNUserNotificationCenter.current().deliveredNotifications().map { note in
            Note(id: note.request.identifier, category: note.request.content.categoryIdentifier,
                 payload: PushPayload(userInfo: note.request.content.userInfo))
        }
    }

    /// The count a push shows as it arrives, or nil while the switch is off, which leaves the icon as it is.
    static func arriving(_ payload: PushPayload, defaults: UserDefaults = SharedStorage.defaults) async -> Int? {
        guard on(in: defaults) else { return nil }
        let ask = payload.kind.asks ? payload.rid.map { Ask(mac: payload.mac, request: $0) } : nil
        return count(open: remembered(in: defaults), delivered: await delivered(), arriving: ask)
    }

    /// Answered on this phone, or its notification cleared as no longer open: it leaves what the app last saw, and
    /// outside the app in front the icon is counted again.
    static func cleared(_ ids: [RequestID], defaults: UserDefaults = SharedStorage.defaults) {
        guard !ids.isEmpty else { return }
        let gone = Set(ids)
        remember(remembered(in: defaults).filter { !gone.contains($0.request) }, in: defaults)
        guard !appInFront else { return }
        // UserDefaults is safe from any thread.
        nonisolated(unsafe) let store = defaults
        Task {
            let notes = await delivered().filter { !gone.contains($0.id) }
            show(count(open: remembered(in: store), delivered: notes, answered: gone), in: store)
        }
    }

    /// The completion form, so counts set one after another land in that order.
    static func show(_ count: Int, in defaults: UserDefaults = SharedStorage.defaults) {
        UNUserNotificationCenter.current().setBadgeCount(shown(count, in: defaults)) { error in
            if let error { RemoteLog.error(.push, "couldn't set the badge: \(error.localizedDescription)") }
        }
    }
}
