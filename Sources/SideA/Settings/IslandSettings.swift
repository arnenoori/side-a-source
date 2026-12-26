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

    /// The pane's sections. The agents' switches are at home in Providers and work without the notch; they are here while
    /// the notch or Remote is on, and the notch's own rows only while it is on.
    var body: some View {
        Group {
            Section {
                Toggle(isOn: Binding(get: { on }, set: { value in
                    on = value
                    // Off takes only the notch: the Sessions window and Remote go on answering.
                    if value { Task { await store.setIsland(.claude, "on") } }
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
            // Without a hook no request reaches Side A; one left on stays in reach, to be turned off.
            if store.island.installed.values.contains(true) || store.island.madMax.settings.on { MadMaxSettings(store: store) }
            if !on, store.island.installed[.claude] == true {
                Section("Sessions") { Toggle("Sessions that finish", isOn: $finished).settingsRow(.sessionsFinish) }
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

/// The agents' switches where a pane needs them at hand; their home is each agent's Configure… sheet in Providers.
struct RequestToggles: View {
    let store: AccountStore
    var agents: [IslandAgent] = [.claude, .codex, .antigravity]

    var body: some View {
        ForEach(agents.filter(store.offersAnswers), id: \.self) { agent in
            AnswerToggle(store: store, agent: agent).settingsMirror(.answers(agent))
        }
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
