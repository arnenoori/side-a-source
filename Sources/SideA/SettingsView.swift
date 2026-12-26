import SideACore
import SideAProtocol
import SwiftUI

/// Settings: the panes in groups down a sidebar, and the one picked. A pane once shown stays alive while the window is
/// open, so what it loaded and where it was scrolled are as they were when you come back to it.
struct SettingsView: View {
    @Bindable var store: AccountStore
    let updates: Updates
    @State private var query = ""
    @State private var picked = 0
    @State private var focus = 0
    @State private var shown: Set<SettingsTab> = []
    @State private var history = SettingsHistory()
    @State private var preview: SettingsTab?

    private var selected: SettingsTab { preview ?? store.settingsTab }

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(store: store, query: $query, picked: $picked, selected: selected, pick: pick, focus: focus, show: show, open: open)
                .navigationSplitViewColumnWidth(SettingsWindow.sidebar)
        } detail: {
            ZStack {
                let mounted = shown.union([selected])
                ForEach(SettingsTab.allCases.filter { mounted.contains($0) }, id: \.self) { tab in
                    let current = tab == selected
                    SettingsPane(tab: tab, store: store, updates: updates)
                        .opacity(current ? 1 : 0)
                        .allowsHitTesting(current)
                        .accessibilityHidden(!current)
                        .environment(\.settingsPaneActive, current)
                }
            }
            // The panes take the width the sidebar leaves; asking for more would squeeze the sidebar instead.
            .frame(minWidth: 0, maxWidth: .infinity)
            // Picking a pane shows it at once, whatever else is animating.
            .animation(nil, value: selected)
            .navigationTitle(selected.title)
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
        .background(DockWindow(dock: store.dock))
        .environment(store.settingsRoute)
        .onChange(of: query) { if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { preview = nil } }
        .onChange(of: selected, initial: true) { _, new in shown.insert(new) }
        .onChange(of: store.settingsRoute.requests) {
            if !store.settingsRoute.previewing { preview = nil; query = "" }
        }
        .onChange(of: store.settingsTab, initial: true) { old, new in
            if old != new { preview = nil; query = "" }
            shown.insert(new)
            history.moved(from: old, to: new)
        }
    }

    private func pick(_ tab: SettingsTab) {
        query = ""
        preview = nil
        store.settingsTab = tab
    }

    private func show(_ result: SettingsHit) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        preview = result.tab
        if case .entry(let entry) = result { store.settingsRoute.request(entry.row, preview: true) }
    }

    private func open(_ result: SettingsHit) {
        store.settingsTab = result.tab
        if case .entry(let entry) = result { store.settingsRoute.request(entry.row) }
        preview = nil
        query = ""
    }

    private func step(_ tab: SettingsTab?) {
        if let tab { pick(tab) }
    }
}

/// ⌘1–⌘9 pick the first nine panes, ⌘F searches and ⌘⇧S opens Sessions. Invisible buttons, because they belong to this
/// window and not to a menu.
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
