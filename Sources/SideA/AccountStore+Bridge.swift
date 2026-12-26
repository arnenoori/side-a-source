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
        // A sign-in waits for a person in a browser, whom a loaded Mac doesn't slow down, and is the one run its button cancels.
        let signsIn = args.first == "login"
        let deadline = signsIn ? timeout : BridgeDeadline.current(timeout)
        // The bridge leads its own process group; stopping the group also stops a hung claude or codex child.
        let run = await Perf.bridge(args.first ?? "") {
            await ProcessRunner.run(python, [bridgeURL.path, "--root", root.path] + args, timeout: deadline, priority: priority, group: true, cancels: signsIn)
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
    /// True once the line is there. It's only ever added by the person's own answer; `purpose` says what it's for.
    func addShellLine(to purpose: String) async -> Bool {
        if shellSwitching { return true }
        let question = "To \(purpose), Side A adds a line to ~/.zshrc. Turning off Switch in Terminal in Settings takes it out again."
        let agreed: Bool
        if let testShellLineAnswer { agreed = testShellLineAnswer(question) } else { agreed = await Self.confirmShellLine(question) }
        guard agreed else { return false }
        await setShellSwitching(true)
        return shellSwitching
    }

    /// Run from the run loop, not from this task: a modal alert inside a main-actor job holds up every other one until it
    /// is answered, the requests of running sessions included.
    private static func confirmShellLine(_ question: String) async -> Bool {
        await withCheckedContinuation { answer in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    let alert = NSAlert()
                    alert.messageText = "Add a line to ~/.zshrc?"
                    alert.informativeText = question
                    alert.addButton(withTitle: "Add the Line")
                    alert.addButton(withTitle: "Cancel")
                    NSApp.activate(ignoringOtherApps: true)
                    answer.resume(returning: alert.runModal() == .alertFirstButtonReturn)
                }
            }
        }
    }

    func setHostTerminal(_ enabled: Bool) async {
        do { hostTerminal = try await integration("host-terminal", enabled ? "on" : "off") } catch { self.error = error.localizedDescription }
        if hostTerminal { await syncHosting() }
    }

    /// Installs and watches Side A's own tmux, which runs every session Side A starts. Running it again finds a tmux
    /// that has been added since.
    func syncHosting() async {
        // The demo starts nothing in the person's own server.
        guard !isDemo || hosted.privateServer else { return }
        await hosted.install()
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
        await hosted.quitIdleServer()
        await setShellSwitching(false)
        await setLiveLimits(false)
        await setLimitHook(false)
        island.madMax.update { $0.on = false }
        await setIsland(nil, "off")
        if AppResources.bridge("antigravity_bridge.py") != nil { await setIsland(.antigravity, "off") }
        await remote.uninstall()
        await keepAwake.uninstall()
        if SMAppService.mainApp.status == .enabled { try? await SMAppService.mainApp.unregister() }
        DockPin().remove(bundleURL: Bundle.main.bundleURL)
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
                         "runtime/queued-followups.unread.json", "runtime/dropped-followups.json", "runtime/compiled"] {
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
