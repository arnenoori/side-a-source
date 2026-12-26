import Foundation
import SideACore

/// A project's account: chosen in the New Session sheet or a session's menu, kept by Autopilot and `HostedSessions.start`.
extension AccountStore {
    func projectAccount(_ folder: String?) -> Account? {
        ProjectAccounts.account(for: folder, choices: config.projectAccounts, accounts: config.accounts)
    }

    /// The account a copy of `live` runs on: its project's, which a start finds by itself (nil), or else the one it's on.
    /// One pinned to an account, picked for it or its project's at the time, stays there.
    func startAccountID(of live: LiveSession) -> String? {
        guard live.provider == .claude, projectAccount(live.cwd) != nil else { return sessions.accountID(of: live) }
        let pin = ProcessEnvironment.read(pid: pid_t(live.pid))?["SIDE_A_PIN"] ?? ""
        return pin.isEmpty ? nil : sessions.accountID(of: live)
    }

    /// Runs the project's sessions on account `id` from their next start, or leaves them to Autopilot again for nil.
    func setProjectAccount(_ id: String?, for repository: String) async {
        let before = config.projectAccounts
        config.projectAccounts = ProjectAccounts.choosing(id, for: repository, in: before)
        guard config.projectAccounts != before else { return }
        guard persist() else { config.projectAccounts = before; return }
        guard !isDemo || testBridge != nil else { return }
        // Only the shell line has a plain `claude` follow the choice. Without it, what Side A starts there still does.
        if let account = config.accounts.first(where: { $0.id == id }) {
            _ = await addShellLine(to: "also run claude typed in \(ProjectAccounts.name(of: repository)) as \(account.name)")
        }
        await refreshActive()  // writes what the shell line reads, and notes the logins to leave alone
    }

    /// The `--pin` a Claude session starting in `folder` gets from its project; nil outside one that chose an account.
    /// Refuses rather than start on another account.
    func projectPin(_ folder: String) async throws -> String? {
        guard let account = projectAccount(folder) else { return nil }
        let pin = Self.pinName(account.name)
        if config.accounts.contains(where: { $0.id != account.id && $0.provider == .claude && Self.pinName($0.name) == pin }) {
            throw HostedError.refused("Two accounts are called \(account.name). Rename one to start sessions here.")
        }
        let file = root.appendingPathComponent("runtime/accounts/\(pin)").path
        // Renamed, or signed in, since the names were last written: another account may have had this one.
        await refreshActive()
        guard account.ready, health[account.id]?.takesWork != false, FileManager.default.fileExists(atPath: file) else {
            throw HostedError.refused("Sign in to \(account.name), or choose another account for this project.")
        }
        return pin
    }

    /// The logins projects keep, from the reading of the logins in use just taken.
    func noteKeptLogins(folders: [String: [String]]) {
        slotFolders = folders
        // A session can outlive its worktree. Its project is still the one that folder was in.
        var seen: [String: String] = [:], known = folders
        if config.projectAccounts != nil {
            for folder in Set(folders.values.joined()) {
                let there = FileManager.default.fileExists(atPath: folder)
                seen[folder] = there ? ProjectAccounts.repository(of: folder) : folderRepositories[folder]
            }
            known = folders.mapValues { $0.map { FileManager.default.fileExists(atPath: $0) ? $0 : seen[$0] ?? $0 } }
        }
        folderRepositories = seen
        keptLogins = ProjectAccounts.kept(slots: busyLogins ?? [:], folders: known, choices: config.projectAccounts, accounts: config.accounts)
    }

    var keptAccountIDs: Set<String> { Set(keptLogins.keys.compactMap { busyLogins?[$0] }) }

    /// The bridge's check that no session started elsewhere on the logins about to trade; needless while no project has chosen.
    func swapFolders(_ slot: String, _ to: String) -> [String] {
        guard config.projectAccounts != nil else { return [] }
        let folders = slotFolders.filter { $0.key == slot || busyLogins?[$0.key] == to }.values.joined()
        return Set(folders).sorted().flatMap { ["--folder", $0] }
    }

    /// Says once that a login `projects` keep is out, since nothing moves it.
    func noteKept(_ account: Account, slot: String, by projects: [String], usage: AccountUsage?, now: Double) {
        let names = projects.formatted(.list(type: .and))
        let out = usage.map { !Planner.hasHeadroom($0, full: Planner.limited, now: now) } ?? false
        autopilotLog.note("slot \(slot)", "\(account.name): \(out ? "full, but " : "")\(names) always \(projects.count == 1 ? "uses" : "use") it, so it isn't moved.")
        guard out else { stuckNotified.remove(slot); return }
        guard stuckNotified.insert(slot).inserted else { return }
        let reset = usage.flatMap { value in [value.fiveHour, value.weekly].compactMap { $0 }.filter { $0.percent >= Planner.limited }.compactMap(\.resetsAt).max() }
        pushStuck(account, reset: reset)
        notify("\(account.name) is full", "Its sessions wait, because \(names) always \(projects.count == 1 ? "uses" : "use") it.\(reset.map { " It is back \(UsageBar.format($0))." } ?? "")")
    }
}
