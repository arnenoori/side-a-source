import SideAProtocol
import SideARemoteShared
import SwiftUI
import UIKit
import UserNotifications

/// Settings › Notifications: the phone's badge, then each computer's switches. One computer's are on the page; with
/// several, each has its own page under its name.
struct NotificationsPage: View {
    /// Nil: every paired computer, from Settings. A computer's id: its page, from that list.
    let macID: String?
    @State private var dirty = false
    @Environment(AppRoot.self) private var root
    @Environment(\.scenePhase) private var scenePhase

    private var mac: AppModel? {
        if let macID { return root.model(for: macID) }
        return root.macs.count == 1 ? root.macs.first : nil
    }

    var body: some View {
        Form {
            if macID == nil {
                NotificationAccess()
                Section { BadgeToggle() }
            }
            if let mac {
                NotificationGroups(macID: mac.macID, host: mac.mac.kind) { dirty = true }
            } else {
                Section(root.macs.map(\.mac.kind).shared.titlePlural) {
                    ForEach(root.macs, id: \.macID) { mac in
                        NavigationLink(value: SettingsPage.macNotifications(mac.macID)) {
                            NotificationsSummaryRow(title: mac.mac.name, macs: [mac], symbol: mac.mac.symbol)
                        }
                    }
                }
            }
        }
        .navigationTitle(macID == nil ? "Notifications" : mac?.mac.name ?? "Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear(perform: report)
        .onChange(of: scenePhase) { if $1 != .active { report() } }
    }

    /// The Mac sends only what its switches say, so it hears them once they're set; `macQuiet` also syncs directly to
    /// the relay so turning it off takes effect even while the computer is offline.
    private func report() {
        guard dirty else { return }
        dirty = false
        mac?.link?.reportNotificationPrefs()
    }
}

/// A computer's switches where its own page shows them: how to turn notifications on when they're off, then the groups.
struct MacNotificationSections: View {
    let macID: String, host: HostOS
    var changed: () -> Void = {}

    var body: some View {
        NotificationAccess()
        NotificationGroups(macID: macID, host: host, changed: changed)
    }
}

/// What notifications ask of iOS, where it isn't given: the prompt, or Settings once it's been refused.
struct NotificationAccess: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = UNAuthorizationStatus.authorized

    var body: some View {
        Group {
            if NotificationsCard.offersSettings(status) {
                Section { OpenNotificationSettings() }
            } else if status == .notDetermined {
                Section {
                    Button("Turn On Notifications", systemImage: "bell.badge") {
                        Task {
                            await NotificationsCard.requestAccess()
                            status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                        }
                    }
                }
            }
        }
        .task(id: scenePhase) { status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
    }
}

/// The phone's own switch: what needs you, counted on the app's icon. Where iOS has badges off for the app, the way to
/// turn them on.
struct BadgeToggle: View {
    @AppStorage(AppBadge.key, store: SharedStorage.defaults) private var on = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var refused = false

    var body: some View {
        Toggle("Badge App Icon", isOn: $on)
            .onChange(of: on) { BadgeKeeper.shared.count() }
            .task(id: scenePhase) {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                refused = settings.authorizationStatus == .authorized && settings.badgeSetting == .disabled
            }
        if on && refused {
            OpenNotificationSettings()
        }
    }
}

/// A computer's switches in three groups: what waits on an answer, how the work goes (the Live Activity shows it as it
/// goes), and the computer itself.
struct NotificationGroups: View {
    let macID: String, host: HostOS
    let changed: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage private var requests: Bool

    init(macID: String, host: HostOS, changed: @escaping () -> Void = {}) {
        self.macID = macID
        self.host = host
        self.changed = changed
        _requests = AppStorage(wrappedValue: NotificationPrefs.Key.requests.value(mac: macID), NotificationPrefs.Key.requests.key(mac: macID))
    }

    var body: some View {
        Section("Asks") {
            PrefToggle(.requests, host: host, mac: macID, changed: changed)
            // Only requests can be Time Sensitive: it goes with them, and its name says so.
            if requests { PrefToggle(.timeSensitive, host: host, mac: macID, changed: changed) }
            PrefToggle(.questions, host: host, mac: macID, changed: changed)
            PrefToggle(.plans, host: host, mac: macID, changed: changed)
        }
        .animation(Motion.smooth(reduceMotion), value: requests)
        Section("Progress") {
            ForEach(NotificationSummary.progress, id: \.self) { PrefToggle($0, host: host, mac: macID, changed: changed) }
            PrefToggle(.liveActivity, host: host, mac: macID) { changed(); PushRegistrar.shared.endActivitiesIfOff() }
        }
        Section(host.titleNoun) {
            PrefToggle(.macQuiet, host: host, mac: macID) {
                changed()
                PushRegistrar.shared.noteQuietChanged(macID: macID)
            }
        }
    }
}

/// A row that opens notification switches, with how many are on in a line under it, as iOS lists a mail account's.
struct NotificationsSummaryRow: View {
    let title: String
    let macs: [AppModel]
    /// The computer's own, as Settings lists it.
    var symbol: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var storedSummary: NotificationSummary?

    private var summary: NotificationSummary {
        storedSummary ?? NotificationSummary(macs: macs.map(\.macID), host: macs.map(\.mac.kind).shared, status: NotificationAuthorization.shared.status)
    }

    var body: some View {
        HStack(spacing: Space.s) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 28)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                // The count where "All but Autopilot Moves" won't fit, so the line never ends in "…".
                ViewThatFits(in: .horizontal) {
                    Text(summary.line)
                    Text(summary.count)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await NotificationAuthorization.shared.refresh()
            refreshSummary()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in refreshSummary() }
    }

    private func refreshSummary() {
        let latest = NotificationSummary(macs: macs.map(\.macID), host: macs.map(\.mac.kind).shared, status: NotificationAuthorization.shared.status)
        if storedSummary != latest { storedSummary = latest }
    }
}

/// How much of what the computers can send is on, short enough for a line: "All", "All but Plans", "5 of 8", "Off".
/// Time Sensitive and the Live Activity are how it comes, not what, so they don't count.
struct NotificationSummary: Equatable {
    static let asks: [NotificationPrefs.Key] = [.requests, .questions, .plans]
    static let progress: [NotificationPrefs.Key] = [.finished, .health, .limits, .rotation]
    static let kinds = asks + progress + [.macQuiet]

    /// Each kind on each computer.
    let on: Int, total: Int
    let allowed: Bool
    /// The one kind off, where it's off on every computer and everything else is on.
    let onlyOff: String?

    var line: String {
        guard allowed, on > 0, on < total else { return count }
        return onlyOff.map { String(localized: "All but \($0)") } ?? count
    }

    var count: String {
        if !allowed || on == 0 { return String(localized: "Off") }
        return on == total ? String(localized: "All") : String(localized: "\(on) of \(total)")
    }
}

extension NotificationSummary {
    /// "Off" while iOS won't show any.
    init(macs: [String], host: HostOS, status: UNAuthorizationStatus, defaults: UserDefaults = .standard) {
        let off = Self.kinds.map { key in macs.filter { !key.value(mac: $0, in: defaults) }.count }
        let offEverywhere = Self.kinds.indices.filter { off[$0] == macs.count }
        let total = Self.kinds.count * macs.count
        let on = total - off.reduce(0, +)
        self.init(on: on, total: total, allowed: [.authorized, .provisional, .ephemeral].contains(status),
                  onlyOff: offEverywhere.count == 1 && on + macs.count == total ? Self.kinds[offEverywhere[0]].title(host) : nil)
    }
}

extension NotificationPrefs.Key {
    func title(_ host: HostOS) -> String {
        switch self {
        case .requests: String(localized: "Requests")
        case .timeSensitive: String(localized: "Time Sensitive Requests")
        case .questions: String(localized: "Questions")
        case .plans: String(localized: "Plans")
        case .finished: String(localized: "Finished")
        case .health: String(localized: "Stuck Sessions")
        case .limits: String(localized: "Limit Warnings")
        case .rotation: String(localized: "Autopilot Moves")
        case .macQuiet: String(localized: "\(host.titleNoun) Goes Quiet")
        case .liveActivity: String(localized: "Live Activity")
        case .quietWhileWatching: String(localized: "Quiet While Watching")
        }
    }
}

private struct PrefToggle: View {
    let title: String
    let changed: (() -> Void)?
    @AppStorage private var isOn: Bool

    init(_ key: NotificationPrefs.Key, host: HostOS, mac: String, changed: (() -> Void)? = nil) {
        title = key.title(host)
        self.changed = changed
        _isOn = AppStorage(wrappedValue: key.value(mac: mac), key.key(mac: mac))
    }

    var body: some View {
        Toggle(title, isOn: $isOn)
            .onChange(of: isOn) { changed?() }
    }
}
