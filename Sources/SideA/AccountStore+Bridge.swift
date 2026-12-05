import AppKit
import Foundation
import ServiceManagement
import SideACore

struct BridgeFailure: LocalizedError, BridgeError, Sendable {
    let message: String
    var kind: BridgeErrorKind = .other
    var replacedBy: String?
    var errorDescription: String? { message }
    init(message: String, kind: BridgeErrorKind = .other) { self.message = message; self.kind = kind }
    init(stderr: String) { (kind, message, replacedBy) = BridgeErrorKind.details(stderr) }
}

extension AccountStore {
    static func changes(_ args: [String]) -> Bool {
        guard let command = args.first else { return false }
        if command == "cleanup" { return args.count > 1 && ["archive", "remove-worktree", "restore"].contains(args[1]) }
        return ["login", "logout", "adopt", "renew", "activate", "swap", "forget", "prime", "codex-pool-home"].contains(command)
    }
    func bridgeOutput(_ args: [String], timeout: TimeInterval = 60, priority: QualityOfService = .default) async throws -> Data {
        let changes = Self.changes(args)
        if changes { bridgeChanges += 1 }
        defer { if changes { bridgeChanges -= 1 } }
        if let testBridge { return try await testBridge(args) }
        let provider = providerForBridgeAccount(args)
        if provider == .antigravity, AppResources.bridge("antigravity_bridge.py") == nil {
            throw BridgeFailure(message: "Update Side A to connect Antigravity accounts.")
        }
        if provider == .custom || provider == .unknown {
            throw BridgeFailure(message: "Manage this provider in Settings › Providers.")
        }
        if isDemo, provider == .antigravity || args.contains("antigravity") {
            throw BridgeFailure(message: "Demo mode uses sample Antigravity accounts.")
        }
        guard let python, let bridgeURL else { throw BridgeFailure(message: "Install Python 3 to connect your accounts.") }
        let deadline = BridgeDeadline.current(timeout)
        // The bridge leads its own process group; stopping the group also stops a hung claude or codex child.
        let run = await Perf.bridge(args.first ?? "") {
            await ProcessRunner.run(python, [bridgeURL.path, "--root", root.path] + args, timeout: deadline, priority: priority, group: true)
        }
        if let failure = run.launchError { throw failure }
        if run.status != 0 {
            // The helper returns sanitized diagnostics; raw CLI stderr is never logged.
            let message = (String(data: run.errors, encoding: .utf8) ?? "Account verification failed.").trimmingCharacters(in: .whitespacesAndNewlines)
            // The watchdog's signal leaves nothing on stderr.
            throw BridgeFailure(stderr: message.isEmpty ? "the helper didn't finish within \(Int(deadline))s" : message)
        }
        return run.output
    }

    /// Whether one of Side A's setups outside its folder (`hook`, `shell`, `live`, `host-terminal`) is installed,
    /// once the bridge has set it to `state`.
    func integration(_ command: String, _ state: String) async throws -> Bool {
        struct State: Decodable { let installed: Bool }
        return try JSONDecoder().decode(State.self, from: try await bridgeOutput([command, state])).installed
    }
    func setShellSwitching(_ enabled: Bool) async {
        do { shellSwitching = try await integration("shell", enabled ? "on" : "off") } catch { self.error = error.localizedDescription }
    }
    func setHostTerminal(_ enabled: Bool) async {
        do { hostTerminal = try await integration("host-terminal", enabled ? "on" : "off") } catch { self.error = error.localizedDescription }
        await syncHosting()
    }

    var hostingWanted: Bool { hostTerminal || remote.on }

    /// Installs and watches Side A's tmux when it's wanted, and stops watching when it no longer is. Sessions already
    /// running there keep running; `sidea attach` still reaches them.
    func syncHosting() async {
        if hostingWanted { await hosted.install() } else { hosted.stop() }
    }
    func setLiveLimits(_ enabled: Bool) async {
        config.liveLimits = enabled; persist()
        do { liveLimits = try await integration("live", enabled ? "on" : "off") } catch { self.error = error.localizedDescription }
    }
    func setLimitHook(_ enabled: Bool) async {
        do { limitHook = try await integration("hook", enabled ? "on" : "off") } catch { self.error = error.localizedDescription }
    }

    func confirmUninstall() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove Side A?"
        alert.informativeText = "Side A takes its line out of ~/.zshrc, restores your Claude Code statusline and hooks, stops opening at login, deletes its caches and search index, and moves itself to the Trash. Your conversations aren't touched, and your accounts and their logins stay unless you choose otherwise."
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Also sign out of and forget my accounts"
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let forget = alert.suppressionButton?.state == .on
        Task { await uninstall(forgetAccounts: forget) }
    }

    /// Undoes what Side A set up outside its folder, then moves the app to the Trash. Logins stay in the Keychain
    /// unless the accounts are forgotten, which signs each out through its own CLI first.
    func uninstall(forgetAccounts: Bool) async {
        guard !isDemo else { return }
        do { try providers.secrets.removeAll() }
        catch { self.error = error.localizedDescription; return }
        preferences?.deleteFiles()
        await setHostTerminal(false)
        await setShellSwitching(false)
        await setLiveLimits(false)
        await setLimitHook(false)
        await setIsland(nil, "off")
        if AppResources.bridge("antigravity_bridge.py") != nil { await setIsland(.antigravity, "off") }
        await remote.uninstall()
        await keepAwake.uninstall()
        if SMAppService.mainApp.status == .enabled { try? await SMAppService.mainApp.unregister() }
        DockPin().unpin(bundleURL: Bundle.main.bundleURL)
        await sessions.deleteIndex()
        await setPool(false)
        // The login backups are Side A's own copies; they go even when the logins stay.
        for account in config.accounts where account.provider == .claude { _ = try? await bridgeOutput(["forget", account.id]) }
        let files = FileManager.default
        if forgetAccounts {
            for account in config.accounts where account.ready && !isActive(account) {
                _ = try? await bridgeOutput(["logout", account.id])
            }
            try? files.removeItem(at: root)
            if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
        } else {
            for name in ["runtime/report.json", "runtime/report-cache.json", "runtime/usage-cache.json", "runtime/queued-followups.json",
                         "runtime/queued-followups.unread.json", "runtime/dropped-followups.json"] {
                try? files.removeItem(at: root.appendingPathComponent(name))
            }
        }
        if let id = Bundle.main.bundleIdentifier {
            try? files.removeItem(at: files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/\(id)"))
        }
        if Bundle.main.bundleURL.pathExtension == "app" { try? files.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil) }
        NSApp.terminate(nil)
    }
}
