import Foundation
import SideACore
import SideAProtocol

/// What ⌘K offers besides sessions: the open one's actions, a new session in a folder used before, the accounts and
/// the settings.
extension SessionStore {
    func switcherCommands(folders: [String]) -> [SessionAction] {
        actions + folders.map { startCommand(in: $0) } + store.config.accounts.map { accountCommand($0) } + Self.settingCommands(store)
    }

    /// The folders sessions ran in, the ones running now first, that are still there. Asked off the main thread: a
    /// folder on a disk that has gone to sleep takes its time to answer.
    func switcherFolders() async -> [String] {
        let known = Self.unique((live.compactMap(\.cwd) + groups.map(\.path)).filter { !$0.isEmpty })
        // The demo's folders are made up.
        guard !store.isDemo else { return known }
        return await Task.detached { known.filter { FileManager.default.fileExists(atPath: $0) } }.value
    }

    private func startCommand(in folder: String) -> SessionAction {
        SessionAction(id: "folder-\(folder)", title: "New Session in \(URL(fileURLWithPath: folder).lastPathComponent)", kind: .folder,
                      detail: (folder as NSString).abbreviatingWithTildeInPath) { [self] in
            desk.startFolder = folder
            creating = true
        }
    }

    /// Using an account is one step from here. Anything else about it, signing in too, happens in its row in Settings,
    /// which shows how that goes.
    private func accountCommand(_ account: Account) -> SessionAction {
        let action = store.rowAction(for: account)
        let id = account.id
        let title = switch action {
        case .use: "Use \(account.name)"
        case .signIn: "Sign In to \(account.name)"
        case .busy, .renew, .inUse, .none: account.name
        }
        return SessionAction(id: "account-\(id)", title: title, kind: .account, detail: accountDetail(account, action),
                             fields: [account.email, account.provider.title, "account use switch"]) { [self] in
            guard action != .use else { return useAccount(account) }
            store.openSettings(at: .account(id))
            if action == .signIn { Task { await store.signIn(id) } }
        }
    }

    private func accountDetail(_ account: Account, _ action: AccountStore.RowAction) -> String {
        let now = Date().timeIntervalSince1970
        let limits = store.usage[account.id].flatMap { $0.stale || action == .signIn ? nil : $0 }.map { usage in
            [usage.fiveHour, usage.weekly].compactMap { $0.map { "\($0.label) \($0.text(at: now))" } }
        }
        let state: String? = action == .inUse ? "In use" : action == .busy ? "Signing in…" : nil
        return ([account.provider.title, state].compactMap { $0 } + (limits ?? [])).joined(separator: "  ·  ")
    }

    private func useAccount(_ account: Account) {
        Task {
            guard await store.agreesToUse(account) else { return }
            do {
                try await store.use(account.id)
                store.resolve(.account(account.id))
                desk.offer("Now using \(account.name)")
            } catch {
                self.error = error.localizedDescription
                // Board has no place for the error.
                if desk.viewMode == .board { desk.offer("Couldn’t switch to \(account.name)") }
            }
        }
    }

    /// Every pane, then every setting. One named like its pane is left to the pane.
    private static func settingCommands(_ store: AccountStore) -> [SessionAction] {
        let panes = SettingsTab.allCases.map { tab in
            SessionAction(id: "pane-\(tab.rawValue)", title: tab.title, kind: .setting, detail: "Settings", fields: ["settings"]) {
                store.openSettings(on: tab)
            }
        }
        let names = Set(panes.map(\.title))
        return panes + SettingsEntry.all.enumerated().filter { !names.contains($0.element.title) }.map { index, entry in
            SessionAction(id: "setting-\(index)", title: entry.title, kind: .setting, detail: "Settings › \(entry.tab.title)",
                          fields: [entry.tab.title, entry.words, "settings"]) { store.openSettings(at: entry.row) }
        }
    }
}
