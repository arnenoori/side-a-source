import Observation
import SideARemoteShared
import UserNotifications

/// The app icon's badge while the app is in front: its open requests, questions and plans, which are what the computers
/// say, set whenever they change. They're also kept for the extensions to count from once it isn't (`AppBadge`). Every
/// return to the front counts again, so a count left from the background (an "Answered" push lost on the way) goes.
@MainActor
final class BadgeKeeper {
    nonisolated deinit {}

    static let shared = BadgeKeeper()

    private let defaults: UserDefaults
    private let show: (Int) -> Void
    private weak var root: AppRoot?
    private var watching: Task<Void, Never>?
    private(set) var inFront = false

    init(defaults: UserDefaults = SharedStorage.defaults, show: ((Int) -> Void)? = nil) {
        self.defaults = defaults
        self.show = show ?? { AppBadge.show($0, in: defaults) }
    }

    /// From the scene's phase: follows `root`'s open requests, and counts again each time the app comes to the front.
    func follow(_ root: AppRoot, inFront: Bool) {
        if self.root !== root {
            self.root = root
            watching?.cancel()
            watching = Task { [weak self, weak root] in
                for await asks in Observations({ root.map(Self.asks) ?? [] }) {
                    guard let self, !Task.isCancelled else { return }
                    self.changed(asks)
                }
            }
        }
        self.inFront = inFront
        if self === Self.shared { AppBadge.appInFront = inFront }
        guard inFront else { return }
        count()
        if self === Self.shared, !askedForBadges {
            askedForBadges = true
            Task { await Self.askForBadges() }
        }
    }

    private var askedForBadges = false

    /// Notifications allowed before the badge was asked for: iOS adds it to what was allowed without asking again.
    private static func askForBadges() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized, settings.badgeSetting == .notSupported else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: NotificationsCard.options)
    }

    /// Sets the badge from the open requests now, as the switch says.
    func count() {
        guard let root else { return }
        changed(Self.asks(root))
    }

    /// Away from the front the open requests are what was last heard, perhaps long ago: the extensions count from them
    /// as they were when the app left.
    private func changed(_ asks: Set<AppBadge.Ask>) {
        guard inFront else { return }
        AppBadge.remember(asks, in: defaults)
        show(asks.count)
    }

    static func asks(_ root: AppRoot) -> Set<AppBadge.Ask> {
        Set(root.macs.flatMap { mac in mac.requests.open.map { AppBadge.Ask(mac: mac.macID, request: $0.id) } })
    }
}
