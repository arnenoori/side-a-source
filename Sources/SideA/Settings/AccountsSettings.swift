import SideACore
import SideAProtocol
import SwiftUI

struct AccountsSettings: View {
    @Bindable var store: AccountStore
    @State private var adding = false
    @State private var details: AccountDetails?

    var body: some View {
        Form {
            if let question = store.carryOnQuestion { Section { CarryOnView(store: store, question: question) } }
            ForEach(AgentProvider.allCases) { provider in
                if let login = store.loginsToAdd[provider] {
                    Section {
                        LabeledContent {
                            Button("Add to Side A") { Task { await store.adoptMacLogin(provider) } }
                        } label: {
                            Text("\(provider.title) on this Mac: \(login)")
                        }
                    }
                }
            }
            let groups = AgentProvider.allCases.map { provider in (provider, store.config.accounts.filter { $0.provider == provider }) }
                .filter { !$0.1.isEmpty }
            if groups.isEmpty {
                Section { Text("No accounts yet.").foregroundStyle(.secondary) } footer: { addButton }
            }
            ForEach(groups, id: \.0) { provider, accounts in
                Section {
                    ForEach(accounts) { account in
                        AccountSettingsRow(store: store, account: account, extraMeters: extraMeters(provider)) { details = AccountDetails(id: account.id) }
                    }
                } header: {
                    Text(provider.title)
                } footer: {
                    // Under the last list, as every add action in Settings is.
                    if provider == groups.last?.0 { addButton }
                }
            }
            if let elsewhere = store.report?.elsewhere, !elsewhere.isEmpty {
                Section {
                    ForEach(elsewhere, id: \.self) { remote in
                        LabeledContent {
                            Button("Sign In Here") {
                                if let id = store.addAccount(name: remote.name, email: remote.email, provider: remote.provider) { Task { await store.signIn(id) } }
                            }.disabled(!store.isInstalled(remote.provider) || store.python == nil)
                        } label: {
                            Text(remote.name)
                            Text("\(remote.provider.title) · \(remote.email) · on \(remote.machine)")
                        }
                    }
                } header: { Text("On Your Other Macs").settingsRow(.otherMacs) }
            }
            if let error = store.error {
                Section { Text(error).foregroundStyle(.red).onTapGesture { store.error = nil } }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: focusAdd)
        .onChange(of: store.addingAccount) { focusAdd() }
        .sheet(isPresented: $adding) { AddAccountSheet(store: store) }
        .sheet(item: $details) { AccountSheet(store: store, id: $0.id) }
    }

    private func extraMeters(_ provider: AgentProvider) -> Int {
        store.config.accounts.filter { $0.ready && $0.provider == provider }.compactMap { store.usage[$0.id]?.modelLimits.count }.max() ?? 0
    }

    private var addButton: some View {
        HStack {
            Spacer()
            Button("Add Account…") { adding = true }.settingsRow(.addAccount)
        }
    }

    private func focusAdd() {
        guard store.addingAccount else { return }
        store.addingAccount = false
        details = nil
        adding = true
    }
}

/// The account whose sheet is open.
struct AccountDetails: Identifiable, Equatable {
    let id: String
}

struct AddAccountSheet: View {
    @Bindable var store: AccountStore
    @Environment(\.dismiss) private var dismiss
    @State private var provider: AgentProvider = .claude
    @State private var name = ""
    @State private var email = ""
    @FocusState private var naming: Bool

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Agent", selection: $provider) {
                        ForEach(AgentProvider.allCases.filter { store.providers.instance($0.rawValue)?.enabled == true }) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    TextField("Name", text: $name, prompt: Text("Optional"))
                        .focused($naming)
                    TextField("Email", text: $email, prompt: Text("Optional"))
                        .autocorrectionDisabled()
                    DependencyStatusView(store: store, provider: provider, compact: true)
                } header: {
                    Text("Add an account")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            if let error = store.error {
                Text(error).font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Account") { add() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!store.isInstalled(provider) || store.python == nil)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 420)
        .onAppear {
            provider = AgentProvider.allCases.first { store.providers.instance($0.rawValue)?.enabled == true } ?? .claude
            naming = true
        }
    }

    private func add() {
        guard let id = store.addAccount(name: name, email: email, provider: provider) else { return }
        dismiss()
        Task { await store.signIn(id) }
    }
}

/// One account: its name, state and limits at a glance, the one action it needs now, and its details.
struct AccountSettingsRow: View {
    @Bindable var store: AccountStore
    let account: Account
    /// Room for model limits (Opus, say) after the 5-hour and weekly meters, as many as the account with the most has,
    /// so every row's meters stand in the same columns.
    var extraMeters = 0
    let details: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let action = store.waking.contains(account.id) ? .busy : store.rowAction(for: account)
        HStack(spacing: 10) {
            AccountMark(provider: account.provider)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.name).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 4) {
                    if action == .inUse {
                        Circle().fill(Ink.ready).frame(width: 6, height: 6).accessibilityHidden(true)
                    }
                    Text(subtitle(inUse: action == .inUse)).lineLimit(1).truncationMode(.middle)
                }
                .font(.caption).foregroundStyle(.secondary)
                .help(action == .inUse ? "\(account.provider.title) on this Mac is signed in to this account" : "")
            }
            Spacer()
            if account.ready, let usage = store.usage[account.id] {
                // Each meter in a column of one width, whatever its text ("Mon 10 AM" is wider than its bar).
                meter("5h", usage.fiveHour)
                meter("wk", usage.weekly)
                if extraMeters > 0 {
                    HStack(spacing: 10) {
                        ForEach(usage.modelLimits, id: \.id) { meter(LimitText.name($0), $0) }
                    }
                    .frame(width: CGFloat(extraMeters) * (Self.meterWidth + 10) - 10, alignment: .leading)
                }
            }
            // A slot of one width whether or not it holds a button, so the meters beside it never move.
            ZStack(alignment: .trailing) {
                switch action {
                case .busy where store.logins[account.id] != nil:
                    Button("Cancel") { store.cancelSignIn(account.id) }.help("Stop waiting for this sign-in")
                        .accessibilityLabel("Cancel sign-in to \(account.name)")
                case .busy:
                    ProgressView().controlSize(.small)
                case .signIn:
                    Button("Sign In") { Task { await store.signIn(account.id) } }
                case .renew:
                    Button("Renew") { Task { await store.wake(account.id) } }
                        .help("Has Claude Code renew this login; no model runs and no quota is used")
                case .use:
                    Button("Use") { Task { await store.pick(account.id) } }
                case .inUse, .none:
                    Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                }
            }
            .frame(width: 64, alignment: .trailing)
            // Use turning to Sign In, say, crossfades in its slot; nothing beside it moves.
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: action)
            Button(action: details) { Image(systemName: "info.circle").imageScale(.large) }
                .buttonStyle(.borderless)
                .help("Details")
                .accessibilityLabel("Details for \(account.name)")
        }
        .settingsRow(.account(account.id))
    }

    private static let meterWidth: CGFloat = 56

    private func meter(_ label: String, _ window: UsageWindow?) -> some View {
        MiniBar(label: label, window: window, showsReset: true).frame(width: Self.meterWidth, alignment: .trailing)
    }

    private func subtitle(inUse: Bool) -> String {
        guard account.ready else { return store.signingIn.contains(account.id) ? account.email : (store.remote.moves.away(account.id) ?? "Not signed in") }
        let identity = [inUse ? "In use" : nil, account.email.isEmpty ? (inUse ? nil : "Connected") : account.email].compactMap { $0 }.joined(separator: " · ")
        if let issue = store.issueText(account.id) { return "\(identity) · \(issue)" }
        guard account.provider == .claude || account.provider == .codex else { return identity }
        guard account.allowAuto else { return "\(identity) · Skipped" }
        return account.priority.flatMap { $0 == .normal ? nil : "\(identity) · \($0.title)" } ?? identity
    }
}

/// Which agent an account is for, beside its name in the list and atop its sheet, and the one place Settings draws an
/// agent: its mark in its publisher's colours, with no tile behind it, in a `size` square so the names beside it keep their
/// column whichever agent it is.
private struct AccountMark: View {
    let provider: AgentProvider
    var size: CGFloat = 22

    var body: some View {
        AgentMark(provider)
            .font(.system(size: size * 0.75, weight: .bold))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Everything about one account: its limits, name, place in Autopilot, and signing in, out and removing it.
struct AccountSheet: View {
    @Bindable var store: AccountStore
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var removing = false
    /// The sheet itself takes focus when it opens, so the name isn't selected for the first key typed to replace.
    @FocusState private var focus: Focus?
    private enum Focus: Hashable { case sheet, name }

    var body: some View {
        if let account = store.config.accounts.first(where: { $0.id == id }) {
            content(account)
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
        }
    }

    private func content(_ account: Account) -> some View {
        let isActive = store.isActive(account)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                AccountMark(provider: account.provider, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name).font(.title3.weight(.semibold)).lineLimit(1)
                    HStack(spacing: 5) {
                        if isActive { Circle().fill(Ink.ready).frame(width: 7, height: 7).accessibilityHidden(true) }
                        Text(([isActive ? "In use" : nil, account.provider.title, account.email.isEmpty ? nil : account.email] as [String?])
                            .compactMap { $0 }.joined(separator: " · "))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding([.horizontal, .top], 20)
            .accessibilityElement(children: .combine)
            Form {
                if store.rowAction(for: account) == .signIn {
                    Section {
                        LabeledContent {
                            Button("Sign In") { Task { await store.signIn(account.id) } }.buttonStyle(.borderedProminent)
                        } label: {
                            Label(account.ready ? store.issueText(account.id) ?? "Sign in again" : "Not signed in", systemImage: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                    }
                } else if account.ready, let usage = store.usage[account.id] {
                    Section("Limits") {
                        ForEach(usage.displayWindows(for: account.provider), id: \.id) { LimitRow(window: $0) }
                    }
                }
                Section {
                    TextField("Name", text: $draft)
                        .focused($focus, equals: .name)
                        .onSubmit { commit(account) }
                        .onChange(of: focus) { old, _ in if old == .name { commit(account) } }
                    if account.provider == .claude || account.provider == .codex {
                        Toggle("Include in Autopilot", isOn: Binding(get: { account.allowAuto }, set: { store.setAuto(account.id, $0) }))
                    Picker("Autopilot order", selection: Binding(get: { account.priority ?? .normal }, set: { store.setPriority(account.id, $0) })) {
                        Text("Use first").tag(AccountPriority.first)
                        Text("In turn").tag(AccountPriority.normal)
                        Text("Use last").tag(AccountPriority.last)
                    }
                        .disabled(!account.allowAuto)
                    }
                    if account.provider == .claude && account.ready {
                        LabeledContent("Terminal") {
                            Button("Open Terminal on \(account.name)") { Task { await store.openTerminal(account.id) } }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            // What this account can do: one that needs signing in offers it above, and the one in use can't be signed in
            // again, signed out or removed (AccountStore refuses), so those wait, with why, until another is in use.
            if store.lockAccountActions(account) {
                Text("Switch accounts to sign out or remove.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 8)
            }
            HStack {
                if account.ready && store.rowAction(for: account) != .signIn {
                    Button("Sign In Again") { Task { await store.signIn(account.id) }; dismiss() }.disabled(isActive)
                }
                if account.ready {
                    Button("Sign Out") { Task { await store.signOut(account.id) } }.disabled(store.lockAccountActions(account))
                }
                Button("Remove…", role: .destructive) { removing = true }
                    .foregroundStyle(store.lockAccountActions(account) ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.red))
                    .disabled(store.lockAccountActions(account))
                Spacer()
                Button("Done") { commit(account); dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 460)
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: .sheet)
        .defaultFocus($focus, .sheet)
        .onAppear { draft = account.name }
        .onExitCommand { dismiss() }
        .alert("Remove \(account.name)?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { store.remove(account.id); dismiss() }
        } message: { Text("Conversations stay.") }
    }

    private func commit(_ account: Account) {
        if draft != account.name, !store.rename(account.id, draft) { draft = account.name }
    }
}

/// One limit of an account: how much is used and when it resets.
private struct LimitRow: View {
    let window: UsageWindow

    var body: some View {
        let now = Date().timeIntervalSince1970
        let used = window.used(at: now)
        LabeledContent {
            HStack(spacing: 8) {
                ProgressView(value: min(used, 100), total: 100)
                    .progressViewStyle(.linear)
                    .tint(used >= Planner.limited ? .red : used >= 75 ? .orange : .accentColor)
                    .frame(width: 110)
                Text(window.text(at: now)).monospacedDigit().frame(width: 40, alignment: .trailing)
            }
        } label: {
            Text(window.label)
            if let reset = window.resetsAt, reset > now { Text("Resets \(UsageBar.format(reset))") }
        }
        .accessibilityElement(children: .combine)
    }
}

enum LimitText {
    static func name(_ window: UsageWindow) -> String {
        window.label.hasPrefix("Weekly ") ? String(window.label.dropFirst("Weekly ".count)) : window.label
    }
    static func resets(_ usage: AccountUsage) -> String {
        let now = Date().timeIntervalSince1970
        let live = { (window: UsageWindow?) in window.flatMap { ($0.resetsAt ?? 0) > now ? $0 : nil } }
        var parts: [String] = []
        if let five = live(usage.fiveHour), let reset = five.resetsAt { parts.append("5-hour \(five.text(at: now)), resets \(UsageBar.format(reset))") }
        else if usage.fiveHour != nil { parts.append("5-hour idle") }
        let weekly = live(usage.weekly)?.resetsAt.map { "week resets \(UsageBar.format($0))" }
        if let weekly { parts.append(weekly) }
        for limit in usage.modelLimits {
            parts.append("\(name(limit)) \(limit.text(at: now))\(live(limit)?.resetsAt.map { ", resets \(UsageBar.format($0))" } ?? "")")
        }
        return parts.joined(separator: " · ")
    }
}
