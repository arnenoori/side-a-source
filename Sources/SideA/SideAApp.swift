import SwiftUI

@main
struct SideAApp: App {
    @State private var store: AccountStore
    @StateObject private var updates: Updates
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    init() {
        AppCopies.claimLaunch()
        let store = AccountStore()
        let hasConfig = FileManager.default.fileExists(atPath: store.configURL.path)
        _store = State(initialValue: store)
        let updates = Updates()
        updates.willRelaunch = { store.keepAwake.handOff(); store.remote.handOff() }
        updates.cancelRelaunchHandoff = { store.keepAwake.cancelHandOff(); store.remote.cancelHandOff() }
        updates.drainPool = { timeout in
            guard let pool = store.pool else { return true }
            pool.beginDrain()
            return await pool.waitForDrain(timeout: timeout)
        }
        updates.cancelPoolDrain = { store.pool?.cancelDrain() }
        // swiftlint:disable:next unowned_variable_capture -- the store lives as long as the app.
        updates.activity = { [unowned store] in store.relaunchActivity }
        store.remote.checkForUpdates = { [weak updates] in updates?.checkQuietly() ?? false }
        _updates = StateObject(wrappedValue: updates)
        DispatchQueue.main.async {
            store.setMenuBarOnly(store.config.menuBarOnly)
            AppIconChoice.apply()
            store.startNotifications()
            store.island.start()
            store.remote.start()
            ShellControl.begin(store)
            store.keepAwake.start()
            StallWatchdog.shared.start(sampler: store.isDemo ? nil : HangSampler(folder: RemoteLog.folder))
            OnboardingWindowController.shared.presentIfNeeded(store: store, hasConfig: hasConfig)
        }
    }
    var body: some Scene {
        // The menu sets these too, but only once it has been opened: before that, the end of the first run or a click on a
        // notification had no window to open. Theirs stay: this runs again with every new percentage in the menu bar.
        if store.showSessions == nil { store.showSessions = { openWindow(id: "sessions") } }
        if store.showSettings == nil { store.showSettings = { openSettings() } }
        return windows
    }
    @SceneBuilder private var windows: some Scene {
        Window("Side A", id: "player") {
            PlayerView(store: store)
        }
        .defaultSize(width: 620, height: 620)
        .hiddenAtLaunch()
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) { UpdateButton(updates: updates) }
            CommandGroup(after: .help) {
                Button("Welcome to Side A…") { OnboardingWindowController.shared.present(store: store, firstRun: false) }
                Button("Save Diagnostics…") { store.saveDiagnostics(updateError: updates.failure) }
            }
            CommandGroup(before: .windowList) {
                Button("Sessions") { store.openSessions() }.keyboardShortcut("s", modifiers: [.command, .shift])
                Divider()
            }
            CommandMenu("Player") { PlayerMenu(store: store) }
            CommandMenu("Session") { SessionMenu(store: store) }
        }
        Window("Sessions", id: "sessions") {
            SessionsWindow(store: store)
        }
        .defaultSize(width: 1080, height: 720)
        .hiddenAtLaunch()
        .commandsRemoved()
        MenuBarExtra {
            MenuPlayer(store: store, updates: updates)
        } label: {
            let percent = menuPercent, waiting = MenuWaiting(store.island.pending).count
            if waiting > 0 {
                let icon = Image(nsImage: MenuBarIcon.image(Self.gauge(percent ?? 0), waiting: waiting))
                if let percent {
                    Label { Text("\(percent)%") } icon: { icon }.labelStyle(.titleAndIcon)
                        .accessibilityLabel("\(MenuBarIcon.label(waiting: waiting)), \(percent)% used")
                } else {
                    icon.accessibilityLabel(MenuBarIcon.label(waiting: waiting))
                }
            } else if let percent {
                Label("\(percent)%", systemImage: Self.gauge(percent)).labelStyle(.titleAndIcon)
            } else {
                Label("Side A", systemImage: Self.gauge(0)).labelStyle(.iconOnly)
            }
        }
        .menuBarExtraStyle(.window)
        Settings { SettingsView(store: store, updates: updates) }
    }
    private var menuPercent: Int? {
        guard let account = store.active, let usage = store.usage[account.id] else { return nil }
        let now = Date().timeIntervalSince1970
        let percents = [usage.fiveHour, usage.weekly].compactMap { $0?.used(at: now) }
        return percents.max().map { Int($0.rounded()) }
    }
    static func gauge(_ percent: Int) -> String {
        "gauge.with.dots.needle." + (percent >= 90 ? "100" : percent >= 60 ? "67" : percent >= 30 ? "33" : "0") + "percent"
    }
}

extension Scene {
    func hiddenAtLaunch() -> some Scene {
        if #available(macOS 15, *) { return self.defaultLaunchBehavior(.suppressed) }
        return self
    }
}
