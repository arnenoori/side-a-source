import ServiceManagement
import SideACore
import SideAProtocol
import SwiftUI

struct PoolSettings: View {
    @Bindable var store: AccountStore
    /// Turning Pool on asks first, saying what it does; turning it off doesn't.
    @State private var confirming: Bool
    @Environment(\.settingsPaneActive) private var paneActive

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
                if store.config.pool == true, store.poolHelperBlocked {
                    // A session keeps the address it started with, so without the helper nothing answers it.
                    HStack {
                        Label("When Side A quits, the sessions that are running stop working. Allow it in Login Items to keep them going.",
                              systemImage: "exclamationmark.triangle.fill")
                        Spacer()
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    .font(.callout)
                }
                if store.config.pool == true || store.remotePool != nil {
                    PoolHealthRows(store: store)
                }
                if store.config.pool == true {
                    Toggle(isOn: Binding(get: { store.config.poolShare == true }, set: { value in Task { await store.setPoolShare(value) } })) {
                        Text("Share with my other Macs")
                        if let problem = store.poolShareProblem { Text(problem) }
                    }
                    .settingsRow(.poolShare)
                    if let command = store.poolShareCommand {
                        Text("Run in Terminal on another Mac:").font(.callout).foregroundStyle(.secondary)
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
        .settingsAnimation(value: store.config.pool == true)
        .settingsAnimation(value: store.config.poolShare == true)
        .settingsAnimation(value: store.poolHelperBlocked)
        .task(id: "\(paneActive)-\(store.config.pool == true)") {
            guard paneActive, store.config.pool == true, !store.isDemo else { return }
            while !Task.isCancelled {
                store.checkPoolHelper()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .alert("Turn on Pool mode?", isPresented: $confirming) {
            Button("Turn On") { Task { await store.setPool(true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Routes Terminal sessions through Side A to move conversations when an account fills. Logins stay on this Mac.\(store.shellSwitching ? "" : " Adds a line to ~/.zshrc.")")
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
                if let result = results[account.id] {
                    LabeledContent("\(account.name) · \(account.provider.title)") {
                        Text(result.label).foregroundStyle(result.isReady ? Ink.ready : .red)
                    }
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
