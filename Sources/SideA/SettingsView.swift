import SideACore
import SideAProtocol
import SwiftUI

/// Settings: the panes in groups down a sidebar, and the one picked. A pane once shown stays alive while the window is
/// open, so what it loaded and where it was scrolled are as they were when you come back to it.
struct SettingsView: View {
    @Bindable var store: AccountStore
    @ObservedObject var updates: Updates
    @State private var query = ""
    @State private var picked = 0
    @State private var focus = 0
    @State private var shown: Set<SettingsTab> = []
    @State private var history = SettingsHistory()

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(store: store, query: $query, picked: $picked, focus: focus, show: show, open: open)
                .navigationSplitViewColumnWidth(SettingsWindow.sidebar)
        } detail: {
            ZStack {
                ForEach(SettingsTab.allCases.filter { shown.contains($0) }, id: \.self) { tab in
                    let current = tab == store.settingsTab
                    SettingsPane(tab: tab, store: store, updates: updates)
                        .opacity(current ? 1 : 0)
                        .allowsHitTesting(current)
                        .accessibilityHidden(!current)
                        .disabled(!current)
                }
            }
            // The panes take the width the sidebar leaves; asking for more would squeeze the sidebar instead.
            .frame(minWidth: 0, maxWidth: .infinity)
            // Picking a pane shows it at once, whatever else is animating.
            .animation(nil, value: store.settingsTab)
            .navigationTitle(store.settingsTab.title)
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button { step(history.back(from: store.settingsTab)) } label: { Image(systemName: "chevron.left") }
                        .disabled(!history.canGoBack)
                        .keyboardShortcut("[", modifiers: .command)
                        .help("Back").accessibilityLabel("Back")
                    Button { step(history.forward(from: store.settingsTab)) } label: { Image(systemName: "chevron.right") }
                        .disabled(!history.canGoForward)
                        .keyboardShortcut("]", modifiers: .command)
                        .help("Forward").accessibilityLabel("Forward")
                }
            }
        }
        // On the split view: on the sidebar column, removing it shrinks the sidebar to its smallest.
        .toolbar(removing: .sidebarToggle)
        .frame(width: SettingsWindow.width, height: SettingsWindow.height)
        .background { SettingsShortcuts(store: store, pick: pick) { focus += 1 } }
        .background(SettingsWindowStyle())
        .environment(store.settingsRoute)
        .onChange(of: store.settingsTab, initial: true) { old, new in
            shown.insert(new)
            history.moved(from: old, to: new)
        }
    }

    private func pick(_ tab: SettingsTab) {
        query = ""
        store.settingsTab = tab
    }

    private func show(_ result: SettingsHit) {
        store.settingsTab = result.tab
        if case .entry(let entry) = result { store.settingsRoute.request(entry.row) }
    }

    private func open(_ result: SettingsHit) {
        show(result)
        query = ""
    }

    private func step(_ tab: SettingsTab?) {
        if let tab { store.settingsTab = tab }
    }
}

/// ⌘1–⌘9 pick the first nine panes, ⌘F searches and ⌘⇧S opens Sessions. Invisible buttons, because a menu-bar-only
/// Side A has no menu bar to hold them.
private struct SettingsShortcuts: View {
    let store: AccountStore
    let pick: (SettingsTab) -> Void
    let search: () -> Void
    var body: some View {
        ZStack {
            ForEach(SettingsTab.allCases, id: \.self) { tab in
                if let key = tab.shortcut {
                    Button("") { pick(tab) }.keyboardShortcut(key, modifiers: .command)
                }
            }
            Button("", action: search).keyboardShortcut("f", modifiers: .command)
            Button("") { store.openSessions() }.keyboardShortcut("s", modifiers: [.command, .shift])
        }
        .opacity(0).accessibilityHidden(true)
    }
}

// PaceRow (Usage), LimitText (Accounts, Usage) and PoolHealthRows (Pool) stay in this file: their force unwraps are in
// .swiftlint-baseline.json, which matches a violation only in the file it was recorded in.
struct PaceRow: View {
    let account: Account
    let usage: AccountUsage
    let rhythm: WeekRhythm?
    private var window: UsageWindow { usage.weekly! }
    var body: some View {
        let used = window.used(at: Date().timeIntervalSince1970)
        let forecast = WeekForecast(window, rhythm: rhythm, now: Date().timeIntervalSince1970)
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(account.name).font(.body.weight(.medium)).lineLimit(1)
                Text(account.provider.title).font(.caption).foregroundStyle(.secondary).fixedSize()
                Spacer()
                Text(verdict(used: used, forecast: forecast)).font(.caption).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(used >= Planner.limited ? Color.red : .accentColor).frame(width: proxy.size.width * used / 100)
                    Rectangle().fill(.primary.opacity(0.55)).frame(width: 1.5, height: 10).offset(x: proxy.size.width * (forecast?.expectedNow ?? 0) - 0.75)
                }
            }
            .frame(height: 6)
            .help(forecast.map { "The tick is where you'd usually be by now: \(Int(($0.expectedNow * 100).rounded()))%" } ?? "")
            .accessibilityElement()
            .accessibilityLabel(forecast.map { "Usually \(Int(($0.expectedNow * 100).rounded()))% by now" } ?? "")
            Text(LimitText.resets(usage)).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
    private func verdict(used: Double, forecast: WeekForecast?) -> String {
        guard let reset = window.resetsAt, reset > Date().timeIntervalSince1970 else { return "\(Int(used.rounded()))% used" }
        if used >= Planner.limited { return "Limited, back \(UsageBar.format(reset))" }
        guard let forecast, forecast.projected > used else { return "\(Int(used.rounded()))% used, resets \(UsageBar.format(reset))" }
        if let out = forecast.runsOut { return "Runs out \(UsageBar.format(out))" }
        return "On pace for \(Int(forecast.projected))% by \(UsageBar.format(reset))"
    }
}

enum LimitText {
    /// "Fable" for "Weekly Fable".
    static func name(_ window: UsageWindow) -> String {
        window.label.hasPrefix("Weekly ") ? String(window.label.dropFirst("Weekly ".count)) : window.label
    }
    /// Every window's reset, e.g. "5-hour 24%, resets in 2h 10m · Fable 0%, resets Sat 5 PM".
    static func resets(_ usage: AccountUsage) -> String {
        let now = Date().timeIntervalSince1970
        let live = { (window: UsageWindow?) in window.flatMap { ($0.resetsAt ?? 0) > now ? $0 : nil } }
        var parts: [String] = []
        if let five = live(usage.fiveHour) { parts.append("5-hour \(five.text(at: now)), resets \(UsageBar.format(five.resetsAt!))") }
        else if usage.fiveHour != nil { parts.append("5-hour idle") }
        let weekly = live(usage.weekly).map { "week resets \(UsageBar.format($0.resetsAt!))" }
        if let weekly { parts.append(weekly) }
        for limit in usage.modelLimits {
            parts.append("\(name(limit)) \(limit.text(at: now))\(live(limit).map { ", resets \(UsageBar.format($0.resetsAt!))" } ?? "")")
        }
        return parts.joined(separator: " · ")
    }
}

struct PoolHealthRows: View {
    @Bindable var store: AccountStore

    var body: some View {
        let now = Date().timeIntervalSince1970
        if store.config.pool == true {
            ForEach(AgentProvider.allCases) { provider in
                let members = store.poolMembers(provider)
                if let room = PoolRoom(members, usage: provider == .claude ? store.planning(store.usage) : store.usage, full: store.config.moveAt, now: now) {
                    LabeledContent(provider.title) {
                        Text(Self.summary(room)).multilineTextAlignment(.trailing)
                    }
                }
                if let activity = store.poolHealth[provider], let line = Self.line(activity, now: now) {
                    Text(line).font(.caption).foregroundStyle(activity.failing ? .red : .secondary)
                }
            }
        }
        if let remote = store.remotePool {
            LabeledContent("Another Mac's pool") {
                Text(remote.detail).multilineTextAlignment(.trailing).foregroundStyle(remote.answered == false ? .red : .secondary)
            }
        }
        LabeledContent("Check logins") {
            if store.poolTesting { ProgressView().controlSize(.small) } else {
                Button("Test Pool") { Task { await store.testPool() } }
                    .help("Checks each account's login the way a request would. No model runs and no quota is used.")
            }
        }
        .settingsRow(.testPool)
        if let results = store.poolTest {
            ForEach(store.config.accounts.filter { results[$0.id] != nil }) { account in
                LabeledContent("\(account.name) · \(account.provider.title)") {
                    Text(results[account.id]!).foregroundStyle(results[account.id] == "Ready" ? .green : .red)
                }
            }
        }
    }

    private static func summary(_ room: PoolRoom) -> String {
        var parts = room.fiveHourLeft.map { ["5-hour \(Int($0))% left"] } ?? []
        parts += ["week \(Int(room.weeklyLeft))% left", "\(room.accounts) account\(room.accounts == 1 ? "" : "s")"]
        if room.limited > 0 { parts.append("\(room.limited) full") }
        if let refill = room.refill { parts.append("\(refill.name) back \(UsageBar.format(refill.at))") }
        return parts.joined(separator: " · ")
    }

    private static func line(_ activity: PoolActivity, now: Double) -> String? {
        if activity.failing, let failure = activity.failure { return "Last request refused: \(failure)" }
        guard let at = activity.servedAt, let name = activity.servedBy else { return nil }
        let minutes = Int((now - at) / 60)
        return "Last answer \(minutes < 1 ? "just now" : "\(minutes) min ago") from \(name)."
    }
}
