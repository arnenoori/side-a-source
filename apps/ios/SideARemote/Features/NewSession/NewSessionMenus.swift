import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

/// What the title at the top opens: the recent folders and the agents, each one tap away, and every other folder a search
/// away. The title says the two ("side-a · Claude"), as a session's page says its own and opens its menu the same way.
struct NewSessionContext: View {
    @Bindable var form: NewSessionForm
    /// The recent folders, the chosen one first when it isn't among them.
    let folders: [RemoteProject]
    let tools: MacTools
    let computer: String
    let chooseFolder: () -> Void
    @Environment(\.colorScheme) private var scheme

    static func title(_ form: NewSessionForm, providerName: String, loading: Bool, fits: (String) -> Bool) -> String {
        NewSessionStart.context(folder: form.project?.name ?? (loading ? "New Session" : "Choose a Folder"), agent: providerName, fits: fits)
    }

    var body: some View {
        Section("Folder") {
            ForEach(folders) { folder in
                Toggle(isOn: Binding { form.project?.id == folder.id } set: { if $0 { form.project = folder } }) {
                    Label {
                        Text(folder.name)
                        Text(folder.path.abbreviatingHome)
                    } icon: {
                        Image(systemName: ProjectRow.symbol(folder))
                    }
                }
            }
            Button(folders.isEmpty ? "Choose Folder…" : "All Folders…", systemImage: "magnifyingglass", action: chooseFolder)
        }
        Section("Agent") {
            ForEach(tools.launchProviders) { provider in
                if provider.installed {
                    Toggle(isOn: Binding { form.provider == provider.id } set: { if $0 { form.provider = provider.id } }) {
                        Label { Text(provider.name) } icon: { Image(uiImage: AgentMark.image(provider.id.agent, scheme: scheme)) }
                    }
                } else {
                    // A menu's toggle shows one line; a button shows the reason under its name.
                    Button {} label: {
                        Label { Text(provider.name) } icon: { Image(uiImage: AgentMark.image(provider.id.agent, scheme: scheme)) }
                        Text("Not installed on \(computer)")
                    }
                    .disabled(true)
                }
            }
        }
    }
}

/// The ⋯ menu: the computer, the worktree, the computer's tab and the account. The line under the title names the choices
/// that aren't what a session gets by default.
struct NewSessionOptions: View {
    @Bindable var form: NewSessionForm
    let hosts: [AppModel]
    let current: AppModel
    let accounts: [RemoteAccount]
    let canWorktree: Bool
    let canOpenTab: Bool
    @Binding var opensTab: Bool

    var offersAnything: Bool { hosts.count > 1 || canWorktree || accounts.count > 1 || canOpenTab }
    private var noun: String { hosts.map(\.mac.kind).shared.titleNoun }

    var body: some View {
        Menu {
            if hosts.count > 1 {
                let anyOnline = hosts.contains { !$0.mac.shown.isOffline }
                Section(noun) {
                    ForEach(MacPanel.ordered(hosts), id: \.macID) { mac in
                        let title = Self.hostTitle(mac.mac)
                        if mac.mac.shown.isOffline, current.macID != mac.macID {
                            // A menu's toggle shows one line; a button shows the offline reason underneath.
                            // Disable offline choices while another host is reachable; allow switching when all are offline.
                            Button { form.macID = mac.macID } label: {
                                Label(title, systemImage: mac.mac.symbol)
                                Text(mac.mac.shown.title)
                            }
                            .disabled(anyOnline)
                        } else {
                            let label = mac.mac.shown.isOffline ? "\(title) (\(mac.mac.shown.title))" : title
                            Toggle(label, systemImage: mac.mac.symbol,
                                   isOn: Binding { current.macID == mac.macID } set: { if $0 { form.macID = mac.macID } })
                        }
                    }
                }
            }
            if canWorktree || canOpenTab {
                Section {
                    if canWorktree {
                        Toggle("New Worktree", systemImage: "arrow.triangle.branch", isOn: $form.worktree)
                        let supportsParallel = (form.provider.agent == .claude || form.provider.agent == .codex)
                            && form.provider.instanceID == nil
                            && current.tools.launchProviders.contains { $0.id == RemoteProvider(.claude) && $0.installed }
                            && current.tools.launchProviders.contains { $0.id == RemoteProvider(.codex) && $0.installed }
                        if current.tools.can(.hostedBaseBranch), let branches = form.project?.branches, !branches.isEmpty,
                           form.worktree || (supportsParallel && form.choices.launchBoth) {
                            Menu("Base Branch: \(form.choices.baseBranch ?? form.project?.branch ?? "HEAD")", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                                Toggle("Current (HEAD)", isOn: Binding { form.choices.baseBranch == nil } set: { if $0 { form.choices.baseBranch = nil } })
                                ForEach(branches, id: \.self) { branch in
                                    Toggle(branch, isOn: Binding { form.choices.baseBranch == branch } set: { if $0 { form.choices.baseBranch = branch } })
                                }
                            }
                        }
                        if supportsParallel {
                            Toggle("Claude + Codex (2 Worktrees)", systemImage: "square.split.2x1", isOn: $form.choices.launchBoth)
                        }
                    }
                    if canOpenTab {
                        Toggle("Tab on \(current.mac.kind.titleNoun)", systemImage: "macwindow", isOn: $opensTab)
                    }
                }
            }
            if accounts.count > 1 {
                Section("Account") {
                    Toggle("Automatic", systemImage: "arrow.triangle.2.circlepath",
                           isOn: Binding { form.accountID == nil } set: { if $0 { form.accountID = nil } })
                    ForEach(accounts) { account in
                        let gauge = AccountGauge(account, now: .now, fableMode: current.tools.autopilot?.fableMode == true)
                        if gauge.out, form.accountID != account.id {
                            // A start there would only wait for its limit. A button, as a menu's toggle shows one line and
                            // the row would be dimmed with no reason.
                            Button {} label: {
                                Label(account.name, systemImage: "person.crop.circle")
                                Text(Self.out(gauge))
                            }
                            .disabled(true)
                        } else {
                            Toggle(account.name, systemImage: "person.crop.circle",
                                   isOn: Binding { form.accountID == account.id } set: { if $0 { form.accountID = account.id } })
                        }
                    }
                }
            }
        } label: {
            Label("Options", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Options")
        .accessibilityValue(spoken)
    }

    /// When an account that is out has room again.
    static func out(_ gauge: AccountGauge) -> String {
        gauge.back.map { "Out, back \(Formatting.until($0, now: .now))" } ?? "Out"
    }

    static func hostTitle(_ mac: MacConnection) -> String {
        if let label = mac.tagLabel { return "\(mac.name) · \(label)" }
        return mac.name
    }

    /// The choices that aren't the default, for VoiceOver on ⋯.
    private var spoken: String {
        var said: [String] = []
        if hosts.count > 1 { said.append("on \(current.mac.name)") }
        if canWorktree, form.worktree { said.append("new worktree") }
        if let pinned = accounts.first(where: { $0.id == form.accountID }) { said.append("account \(pinned.name)") }
        if canOpenTab, !opensTab { said.append("no tab on \(current.mac.name)") }
        return said.joined(separator: ", ")
    }
}

/// A notice over the composer in the glass of its card, with the one thing worth doing about it.
struct ComposerNotice: View {
    let symbol: String
    let title: String
    var detail: String?
    var tone = AnyShapeStyle(.secondary)
    var action: (title: String, perform: () -> Void)?

    var body: some View {
        HStack(spacing: Space.xs) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).fontWeight(.semibold)
                    if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                }
            } icon: {
                Image(systemName: symbol).foregroundStyle(tone)
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if let action {
                // Tinted, not filled: the composer's round button is the page's one filled control.
                Button(action.title, action: action.perform)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .hitArea(vertical: 6)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
        .frame(minHeight: 52)
        .glassEffect(.regular, in: .rect(cornerRadius: 26, style: .continuous))
    }
}

/// The computer's connection over New Session's composer, in the words the list uses (`ConnectionNotice`), with what the
/// round button will do: wait for a computer that comes back, or nothing for one that won't until it is fixed.
struct NewSessionConnection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var pairingAgain = false
    @State private var now = Date.now

    private var tried: Date? { model.mac.lastTriedAt }

    var body: some View {
        if !ConnectionNotice.takesAnswers(model.mac.shown, now: now, tried: tried),
           let notice = ConnectionNotice(model.mac.shown, mac: model.mac.name, host: model.mac.kind, now: now, tried: tried) {
            let comesBack: Bool = switch model.mac.shown {
            case .offline(let reason): reason.comesBack
            case .reconnecting: true
            default: false
            }
            ComposerNotice(symbol: notice.symbol, title: notice.title, detail: detail(notice, comesBack: comesBack),
                           action: notice.action.map { action in (title: action.title, perform: { perform(action) }) })
                .pairAgain($pairingAgain, mac: model.mac.name)
                .modifier(ConnectionClock(state: model.mac.shown, tried: tried, now: $now))
        }
    }

    /// Explains that the draft stays safe while the computer is offline instead of promising an offline start.
    private func detail(_ notice: ConnectionNotice, comesBack: Bool) -> String? {
        if comesBack { return "Draft kept — reconnect to start" }
        if case .hint(let hint) = notice.detail { return hint }
        return nil
    }

    private func perform(_ action: ConnectionNotice.Action) {
        MacFixEffect(action).run(on: model, open: { openURL($0) }) { pairingAgain = true }
    }
}
