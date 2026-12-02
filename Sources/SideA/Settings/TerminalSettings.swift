import SwiftUI

struct TerminalSettings: View {
    @Bindable var store: AccountStore

    var body: some View {
        Form {
            Section {
                SwitchInTerminalToggle(store: store).settingsRow(.switchInTerminal)
                Toggle(isOn: Binding(get: { store.liveLimits }, set: { value in Task { await store.setLiveLimits(value) } })) {
                    Text("Live limits from Claude Code")
                    Text("Wraps the statusline in ~/.claude/settings.json.")
                }
                .settingsRow(.liveLimits)
                Toggle(isOn: Binding(get: { store.limitHook }, set: { value in Task { await store.setLimitHook(value) } })) {
                    Text("React the moment a limit hits")
                    Text("Adds a hook to ~/.claude/settings.json.")
                }
                .settingsRow(.limitHook)
                TerminalMessagesToggle(store: store).settingsRow(.terminalMessages)
            }
            ClaudeSetupSections(store: store)
        }
        .formStyle(.grouped)
    }
}

/// Terminal's switch, also shown in Autopilot, which needs it to move Terminal between accounts.
struct SwitchInTerminalToggle: View {
    @Bindable var store: AccountStore

    var body: some View {
        Toggle(isOn: Binding(get: { store.shellSwitching }, set: { value in Task { await store.setShellSwitching(value) } })) {
            Text("Switch in Terminal")
            Text("Adds a line to ~/.zshrc.")
        }
    }
}

/// Terminal's switch, also shown in Autopilot (continuing a stopped session types into its terminal) and iPhone.
struct TerminalMessagesToggle: View {
    @Bindable var store: AccountStore

    var body: some View {
        Toggle("Messages to Claude in a terminal", isOn: Binding(get: { store.remote.inbox.installed }, set: { value in Task { await store.remote.inbox.set(value) } }))
            .disabled(store.island.installed[.claude] != true)
            .task { await store.remote.inbox.refresh() }
    }
}
