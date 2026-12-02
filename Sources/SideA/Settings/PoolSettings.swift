import SwiftUI

struct PoolSettings: View {
    @Bindable var store: AccountStore
    /// Turning Pool on asks first, saying what it does; turning it off doesn't.
    @State private var confirming: Bool

    /// `confirming` opens with the question up, for a picture of it.
    init(store: AccountStore, confirming: Bool = false) {
        self.store = store
        _confirming = State(initialValue: confirming)
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { store.config.pool == true }, set: { value in
                    if value { confirming = true } else { Task { await store.setPool(false) } }
                })) {
                    Text("Pool mode")
                    Text(poolStatus)
                }
                .settingsRow(.poolMode)
                if store.config.pool == true || store.remotePool != nil {
                    PoolHealthRows(store: store)
                }
                if store.config.pool == true {
                    Toggle(isOn: Binding(get: { store.config.poolShare == true }, set: { value in Task { await store.setPoolShare(value) } })) {
                        Text("Share with my other Macs")
                        Text(store.poolShareProblem ?? "Over Tailscale, only to devices signed in as you.")
                    }
                    .settingsRow(.poolShare)
                    if let command = store.poolShareCommand {
                        Text("On each other Mac, run in Terminal:").font(.callout).foregroundStyle(.secondary)
                        HStack {
                            Text(command).font(.caption.monospaced()).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                            Spacer()
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                            }
                            Button("New Key") { Task { await store.newPoolShareKey() } }
                                .help("Macs that joined stop using this one until they run the new command.")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Turn on Pool mode?", isPresented: $confirming) {
            Button("Turn On") { Task { await store.setPool(true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Claude Code and Codex in Terminal send their requests through Side A, which keeps each conversation on one account "
                 + "and moves it when that one is full; logins stay on this Mac.\(store.shellSwitching ? "" : " Switch in Terminal turns on too.")")
        }
    }

    private var poolStatus: String {
        guard store.config.pool == true else {
            return "Anthropic doesn't support this setup."
        }
        switch store.poolRun {
        case .off, .starting: return "Starting…"
        case .failed(let why): return "Couldn't start: \(why) Trying again."
        case .running: break
        }
        let conversations = store.poolConversations.values.reduce(0, +)
        return "\(conversations) conversation\(conversations == 1 ? "" : "s") in the last hour, on \(store.poolConversations.count) account\(store.poolConversations.count == 1 ? "" : "s")."
    }
}
