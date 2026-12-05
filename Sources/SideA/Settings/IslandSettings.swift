import SideACore
import SwiftUI

struct NotchSettings: View {
    @Bindable var store: AccountStore

    var body: some View {
        Form { IslandSettings(store: store) }.formStyle(.grouped)
    }
}

struct IslandSettings: View {
    @Bindable var store: AccountStore
    @AppStorage(Island.onKey) private var on: Bool = PreferencesMirror.fallback(Island.onKey)
    @AppStorage(Island.eventsKey) private var events: Bool = PreferencesMirror.fallback(Island.eventsKey)
    @AppStorage(Island.waitingKey) private var waiting: Bool = PreferencesMirror.fallback(Island.waitingKey)
    @AppStorage(Island.finishedKey) private var finished: Bool = PreferencesMirror.fallback(Island.finishedKey)
    @AppStorage(Island.finishedClearKey) private var clearFinished: Int = PreferencesMirror.fallback(Island.finishedClearKey)
    @AppStorage(Island.finishedAutomatedKey) private var finishedAutomated: Bool = PreferencesMirror.fallback(Island.finishedAutomatedKey)
    @AppStorage(Island.screenKey) private var screen: String = PreferencesMirror.fallback(Island.screenKey)
    @State private var showingKeys = false

    /// The pane's sections. Claude Code and Codex requests are the hooks both the notch and Remote answer through, so
    /// they show while either is on; the notch's own rows only while it is on.
    var body: some View {
        Group {
            Section {
                Toggle(isOn: Binding(get: { on }, set: { value in
                    on = value
                    // Remote keeps the hooks; only the notch goes.
                    if value || !store.remote.active { Task { await store.setIsland(value ? .claude : nil, value ? "on" : "off") } }
                    store.island.settingChanged(); store.startNotifications()
                })) {
                    Text("Notch")
                }
                .settingsRow(.island)
                if on {
                    Picker("Show on", selection: $screen) {
                        Text("The display with the notch").tag("notch")
                        Text("The display with the pointer").tag("active")
                    }
                    .settingsRow(.showOn)
                }
            }
            if on || store.remote.on {
                Section("Requests") { RequestToggles(store: store) }
            }
            if on {
                Section("Sessions") {
                    Toggle("Sessions that finish", isOn: $finished).settingsRow(.sessionsFinish)
                    Group {
                        Toggle("Include automated runs", isOn: $finishedAutomated).settingsRow(.automatedRuns)
                        Picker("Clear finished sessions", selection: $clearFinished) {
                            Text("Never").tag(0)
                            Text("After 30 seconds").tag(30)
                            Text("After 1 minute").tag(60)
                            Text("After 5 minutes").tag(300)
                        }
                        .settingsRow(.clearFinished)
                    }
                    .padding(.leading, 18)
                    .disabled(!finished)
                    // A disabled switch's label stays dark in a form; dimmed, it reads as off with its parent.
                    .foregroundStyle(finished ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    Toggle("Sessions waiting for you", isOn: $waiting)
                        .onChange(of: waiting) { store.startNotifications() }
                        .settingsRow(.islandWaiting)
                }
                Section("Accounts") {
                    Toggle("Account changes and limits", isOn: $events).settingsRow(.islandEvents)
                }
                Section("Shortcuts and Preview") {
                    LabeledContent("Keyboard shortcuts") {
                        Button("Show Shortcuts") { showingKeys = true }
                            .popover(isPresented: $showingKeys, arrowEdge: .trailing) { IslandShortcuts() }
                    }
                    .settingsRow(.islandShortcuts)
                    LabeledContent("Sample request") { Button("Show Sample Request") { store.island.preview() } }.settingsRow(.islandSample)
                }
            }
        }
        .settingsAnimation(value: on)
        .settingsAnimation(value: store.remote.on)
    }
}

/// The hooks the notch and Remote answer through, at home in Notch; iPhone shows them too (`mirror`).
struct RequestToggles: View {
    @Bindable var store: AccountStore
    var mirror = false

    var body: some View {
        Toggle("Claude Code requests", isOn: hook(.claude)).settingsRow(.claudeRequests, mirror: mirror)
        Toggle(isOn: hook(.codex)) {
            Text("Codex requests")
            Text("Approve the hook once with /hooks in Codex.")
        }
        .settingsRow(.codexRequests, mirror: mirror)
        if !mirror { Toggle("Antigravity CLI requests", isOn: hook(.antigravity)).settingsRow(.antigravityRequests) }
    }

    private func hook(_ agent: IslandAgent) -> Binding<Bool> {
        Binding(get: { store.island.installed[agent] == true },
                set: { value in Task { await store.setIsland(agent, value ? "on" : "off") } })
    }
}

private struct IslandShortcuts: View {
    private static let keys = [("⌃⌥Y", "Allow"), ("⌃⌥N", "Deny"), ("⌃⌥A", "Always allow"), ("⌃⌥1–4", "Answer a question"),
                               ("⌃⌥G", "Go to the session that's done"), ("⌃⌥R", "Reply with its next task"), ("⌃⌥I", "Focus the notch"),
                               ("⌃⌥T", "Show the terminal"), ("⌃⌥← →", "Switch requests")]
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            ForEach(Self.keys, id: \.0) { key, action in
                GridRow {
                    Text(key).font(.system(size: 12).monospaced()).foregroundStyle(.secondary)
                    Text(action)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(16)
    }
}
