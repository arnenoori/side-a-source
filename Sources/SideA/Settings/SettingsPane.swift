import SwiftUI

enum SettingsWindow {
    static let sidebar: CGFloat = 215
    /// The panes were laid out 520 wide when they were tabs; the detail keeps that width beside the sidebar.
    static let width: CGFloat = sidebar + 520
    static let height: CGFloat = 600
    @MainActor fileprivate(set) static weak var window: NSWindow?
    /// Open, and not wholly behind other windows, on another desktop or on a screen that's asleep.
    @MainActor static var inSight: Bool { window?.occlusionState.contains(.visible) ?? true }
}

/// One pane, which scrolls to the row a search or a link asked for and marks it.
struct SettingsPane: View {
    let tab: SettingsTab
    @Bindable var store: AccountStore
    let updates: Updates
    @Environment(\.settingsPaneActive) private var paneActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            content
                .task(id: Landing(request: store.settingsRoute.requests, active: paneActive)) {
                    await land(proxy)
                }
        }
        .environment(\.settingsPane, tab)
    }

    @ViewBuilder private var content: some View {
        switch tab {
        case .accounts: AccountsSettings(store: store)
        case .providers: ProvidersSettings(store: store)
        case .autopilot: AutopilotSettings(store: store)
        case .pool: PoolSettings(store: store)
        case .usage: UsageSettings(store: store)
        case .sessions: SessionsSettings(store: store)
        case .terminal: TerminalSettings(store: store)
        case .notch: NotchSettings(store: store)
        case .notifications: NotificationSettings(store: store)
        case .iphone: RemoteSettings(store: store)
        case .computers: ComputersPane(store: store)
        case .general: GeneralSettings(store: store, updates: updates)
        }
    }

    private struct Landing: Equatable { let request: Int; let active: Bool }

    private func land(_ proxy: ScrollViewProxy) async {
        guard paneActive, let asked = store.settingsRoute.take(for: tab) else { return }
        let row = store.landing(for: asked)
        // A pane shown for the first time lays out its rows after this; scroll once it has.
        for _ in 0..<3 {
            await Task.yield()
            guard !Task.isCancelled else { return }
            if reduceMotion {
                proxy.scrollTo(row, anchor: .center)
            } else {
                withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(row, anchor: .center) }
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        }
        store.settingsRoute.mark(row, fades: !reduceMotion)
    }
}

extension AccountStore {
    /// The row a search or link lands on: "Sign in again" is the first account that needs it, else the first account. An
    /// agent's switch is behind Configure… on the agent's row.
    func landing(for row: SettingsRow) -> SettingsRow {
        switch row {
        case .accountList:
            let account = config.accounts.first { rowAction(for: $0) == .signIn } ?? config.accounts.first
            return account.map { .account($0.id) } ?? .addAccount
        case .claudeRequests: return .builtInProviders(.claude)
        case .codexRequests: return .builtInProviders(.codex)
        case .antigravityRequests: return .antigravityProvider
        default: return row
        }
    }
}

/// Back and Forward through the panes visited, as in System Settings. A step itself is not a visit.
struct SettingsHistory {
    private(set) var backward: [SettingsTab] = []
    private(set) var onward: [SettingsTab] = []
    private var stepping: SettingsTab?

    var canGoBack: Bool { !backward.isEmpty }
    var canGoForward: Bool { !onward.isEmpty }

    mutating func moved(from old: SettingsTab, to new: SettingsTab) {
        guard old != new else { return }
        if stepping == new {
            stepping = nil
            return
        }
        stepping = nil
        backward.append(old)
        onward.removeAll()
    }

    mutating func back(from current: SettingsTab) -> SettingsTab? {
        guard let tab = backward.popLast() else { return nil }
        onward.append(current)
        stepping = tab
        return tab
    }

    mutating func forward(from current: SettingsTab) -> SettingsTab? {
        guard let tab = onward.popLast() else { return nil }
        backward.append(current)
        stepping = tab
        return tab
    }
}

/// The Settings scene gives its window the preference toolbar, made for a row of tabs, which centres the title. A sidebar
/// wants the unified one System Settings has, the title beside Back and Forward.
struct SettingsWindowStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Watcher() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class Watcher: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.toolbarStyle = .unified
            if let window { SettingsWindow.window = window }
        }
    }
}

private struct SettingsRowAnimation<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: value)
    }
}

extension View {
    func settingsAnimation(value: some Equatable) -> some View { modifier(SettingsRowAnimation(value: value)) }
}
