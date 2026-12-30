import AppKit
import SideACore
import UserNotifications

@MainActor
final class WaitingNotifier {
    static let enabledKey = "notifyWaiting"
    static var enabled: Bool { PreferencesMirror.value(enabledKey) }

    private let store: AccountStore
    private var watcher: FolderWatcher?
    private var waiting: Set<String> = []
    private var liveWaiting: Set<String> = []
    private var pending: Task<Void, Never>?
    private var sweep: Task<Void, Never>?
    private let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")

    init(store: AccountStore) { self.store = store }

    func update() {
        // Every place that holds a request needs `sync`, or one answered in the terminal would stay open there.
        guard Self.enabled || Island.on || store.remote.active || store.island.connected, Bundle.main.bundleURL.pathExtension == "app" else {
            watcher = nil
            sweep?.cancel(); sweep = nil
            return
        }
        guard watcher == nil else { return }
        waiting = Set(scan(read()).map(\.id))
        watcher = FolderWatcher(folders: [folder]) { [weak self] _ in self?.changed() }
        // A session that crashed leaves its registry file behind, so what the island holds is checked now and then too.
        sweep = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                if self.store.island.holdsSessions { self.changed(after: .zero) }
            }
        }
    }

    private func changed(after delay: Duration = .milliseconds(200)) {
        pending?.cancel()
        // A status flip rewrites the file more than once; read it after the writes settle.
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            let entries = self.read()
            let now = self.scan(entries)
            let sessions = entries.map { entry in
                IslandSession(pid: entry.pid, sessionID: entry.sessionId, status: entry.status ?? .idle,
                              since: Date(timeIntervalSince1970: (entry.statusUpdatedAt ?? 0) / 1000))
            }
            if self.store.island.sync(sessions) {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(IslandSession.settle))
                    self?.changed(after: .zero)
                }
            }
            for session in now where !self.waiting.contains(session.id) { self.post(session) }
            let moved = self.waiting.subtracting(now.map(\.id))
            if Self.enabled, !moved.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: moved.map { "waiting-" + $0 })
            }
            self.waiting = Set(now.map(\.id))
        }
    }

    private struct Entry: Decodable {
        let pid: Int
        let sessionId: String?
        let cwd: String?
        let status: LiveStatus?
        let statusUpdatedAt: Double?
        let waitingFor: String?
        let name: String?
        let nameSource: String?
    }

    private struct Waiting {
        let id: String
        let pid: Int
        let cwd: String?
        let reason: String?
        let name: String?
    }

    private func read() -> [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
        }
    }

    private func scan(_ entries: [Entry]) -> [Waiting] {
        entries.compactMap { entry in
            guard entry.status?.isWaiting == true, let id = entry.sessionId, kill(pid_t(entry.pid), 0) == 0,
                  entry.cwd != store.root.path else { return nil }
            return Waiting(id: id, pid: entry.pid, cwd: entry.cwd, reason: entry.waitingFor, name: entry.nameSource == "user" ? entry.name : nil)
        }
    }

    /// Extends Mac waiting notifications beyond `~/.claude/sessions` to Codex, Antigravity, and ACP live sessions,
    /// routed through `AttentionPolicy` so muted, active-window, and coordinator-owned workers stay quiet.
    func syncLiveSessions(_ live: [LiveSession]) {
        guard Self.enabled || Island.on, Bundle.main.bundleURL.pathExtension == "app" else {
            liveWaiting = []
            return
        }
        let nonClaudeWaiting = live.filter { $0.provider != .claude && $0.status.isWaiting }
        let nowIDs = Set(nonClaudeWaiting.map { WireBuilders.key($0) })
        for session in nonClaudeWaiting {
            let id = WireBuilders.key(session)
            guard !liveWaiting.contains(id) else { continue }
            post(Waiting(id: id, pid: session.pid, cwd: session.cwd, reason: session.waitingFor,
                         name: session.sessionID.flatMap { store.sessions.names[$0] } ?? session.title ?? session.name))
        }
        let cleared = liveWaiting.subtracting(nowIDs)
        if Self.enabled, !cleared.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: cleared.map { "waiting-" + $0 })
        }
        liveWaiting = nowIDs
    }

    private func post(_ session: Waiting) {
        let meta = store.remote.upgrades.sessionMeta.entry(for: session.id)
        let snoozed = store.sessions.live.first { $0.sessionID == session.id || WireBuilders.key($0) == session.id }
            .flatMap { store.sessions.snooze(of: $0) } != nil
        let decision = AttentionPolicy.evaluate(.init(
            status: .waiting,
            muted: meta?.muted == true,
            snoozed: snoozed,
            coordinatorOwned: meta?.parentSessionID != nil,
            viewedOnMac: store.sessions.selectedID == session.id && store.sessions.desk.viewMode == .sessions,
            macForeground: NSApp.isActive && store.sessionsOpen
        ))
        guard decision.deliverNotch || decision.deliverMacBanner else { return }
        let folder = session.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        let title = store.sessions.title(of: session.id) ?? session.name ?? folder ?? "Claude Code"
        let body = session.reason.map { "Waiting for \($0)" } ?? "Waiting for you"
        // A permission request already open in the island needs no second alert.
        if store.island.pending.contains(where: { $0.request.sessionID == session.id }) { return }
        if decision.deliverNotch {
            store.island.show(.waiting, title, body, pid: session.pid, cwd: session.cwd)
        }
        guard Self.enabled, decision.deliverMacBanner else { return }
        deliver(id: session.id, title: title, subtitle: title == folder ? nil : folder, body: body)
    }

    private func deliver(id: String, title: String, subtitle: String?, body: String) {
        Self.whenAllowed(ifStill: { [weak self] in self.map { $0.waiting.contains(id) || $0.liveWaiting.contains(id) } ?? false }, post: {
            let content = UNMutableNotificationContent()
            content.title = title
            if let subtitle { content.subtitle = subtitle }
            content.body = body
            content.userInfo = ["session": id]
            content.threadIdentifier = "waiting"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "waiting-" + id, content: content, trigger: nil))
        })
    }

    nonisolated static let requestPrefix = "request-"

    /// What a request's notification says, and whether it may be answered there: only when all of it shows. Changes to
    /// files, questions and plans don't, and destructive ones need a click where they are, so those only open Sessions.
    nonisolated static func said(_ request: IslandRequest) -> (body: String, answerable: Bool) {
        let detail = request.detail, whole = detail.count <= bodyLimit
        let simple = switch request.action {
        case .question, .plan, .edit, .write, .patch: false
        default: request.risk != .destructive && !request.hidesText
        }
        return (whole ? detail : "\(detail.prefix(bodyLimit))…", simple && whole)
    }

    private nonisolated static let bodyLimit = 240

    static func deliver(_ item: Island.Pending, ifStill asked: @escaping @MainActor @Sendable () -> Bool) {
        let request = item.request
        let (body, answerable) = said(request)
        let id = item.id.uuidString
        let title = item.title
        let subtitle = "\(request.agent.title) asks to \(request.headline.prefix(1).lowercased() + request.headline.dropFirst())"
        let session = request.sessionID
        whenAllowed(ifStill: asked, post: {
            let content = UNMutableNotificationContent()
            content.title = title
            content.subtitle = subtitle
            content.body = body
            content.categoryIdentifier = answerable ? NotificationRouter.answerable : NotificationRouter.openOnly
            content.userInfo = ["request": id, "session": session ?? ""]
            content.threadIdentifier = "requests"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: requestPrefix + id, content: content, trigger: nil))
        })
    }

    /// Whether a banner would come up now: Side A's switch, and what the person chose in System Settings.
    static func bannersShow() async -> Bool {
        guard enabled, Bundle.main.bundleURL.pathExtension == "app" else { return false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return [.authorized, .provisional].contains(settings.authorizationStatus) && settings.alertStyle != .none
    }

    /// Only from a click that turns notifications on. Never at launch: the first one there is to show asks by itself
    /// (`whenAllowed`).
    nonisolated static func requestPermission() { whenAllowed {} }

    /// Every notification Side A posts asks with the same options, so whichever asks first doesn't leave the rest
    /// without sound. `post` runs on a background queue once allowed.
    nonisolated static func whenAllowed(_ post: @escaping @Sendable () -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in if granted { post() } }
    }

    /// macOS's question can stay open until long after the request was answered elsewhere, and a banner for one that is
    /// gone would stay up with buttons that do nothing.
    private nonisolated static func whenAllowed(ifStill due: @escaping @MainActor @Sendable () -> Bool, post: @escaping @Sendable () -> Void) {
        whenAllowed { Task { @MainActor in if due() { post() } } }
    }
}

final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private weak var store: AccountStore?

    static let answerable = "answerable-request"
    static let openOnly = "open-request"
    static let signInCategory = "sign-in"
    static let signInKey = "signIn"
    static let signInAction = "signIn"
    static let deviceChanged = "remote-device-changed"
    private static let removeDevice = "remove-device"

    @MainActor init(store: AccountStore) {
        self.store = store
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let allow = UNNotificationAction(identifier: "allow", title: "Allow")
        let deny = UNNotificationAction(identifier: "deny", title: "Deny")
        let remove = UNNotificationAction(identifier: Self.removeDevice, title: "Unpair", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.answerable, actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.openOnly, actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.signInCategory, actions: [UNNotificationAction(identifier: Self.signInAction, title: "Sign In", options: .foreground)], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.deviceChanged, actions: [remove], intentIdentifiers: []),
        ])
    }

    static func signInTarget(info: [AnyHashable: Any], action: String) -> String? {
        guard action == signInAction || action == UNNotificationDefaultActionIdentifier,
              let account = info[signInKey] as? String, !account.isEmpty else { return nil }
        return account
    }

    /// A paired phone's notification address moved, with Unpair on it. One per device: a later one replaces it.
    nonisolated static func deviceMoved(_ device: String, name: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        WaitingNotifier.whenAllowed {
            let content = UNMutableNotificationContent()
            content.title = "\(name) has a new notification address"
            content.body = "If you didn't restore or reinstall it, unpair it."
            content.categoryIdentifier = deviceChanged
            content.userInfo = ["device": device]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: deviceChanged + "-" + device, content: content, trigger: nil))
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        if action == Self.removeDevice, let device = info["device"] as? String {
            await MainActor.run { store?.remote.revoke(device) }
            return
        }
        if let request = (info["request"] as? String).flatMap(UUID.init(uuidString:)), action == "allow" || action == "deny" {
            await MainActor.run {
                // Answered elsewhere meanwhile: the island ignores ids it no longer holds.
                store?.island.answer(action == "allow" ? .allow : .deny(nil), request, by: .notification)
            }
            return
        }
        if let account = Self.signInTarget(info: info, action: action) {
            _ = await store?.signIn(account)
            return
        }
        guard let id = info["session"] as? String, !id.isEmpty else { return }
        await MainActor.run {
            guard let store else { return }
            store.openSessions(id)
        }
    }
}
