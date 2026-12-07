import AppKit
import SideACore
import SwiftUI

extension SessionStore {
    static func command(_ session: SessionInfo, fork: Bool) -> String {
        guard let agent = Hosting.Agent(provider: session.provider), !fork || Hosting.supportsFork(agent) else { return "" }
        let resume = HostedSessions.resumeCommand(agent, id: session.id, fork: fork)
        return session.cwd.map { "cd \(Shell.quote($0)) && \(resume)" } ?? resume
    }

    func resume(_ session: SessionInfo, fork: Bool, in app: TerminalApp) {
        guard let agent = Hosting.Agent(provider: session.provider), !fork || Hosting.supportsFork(agent) else {
            error = "Resume this session from its agent’s CLI."; return
        }
        guard store.providers.instance(agent.rawValue)?.enabled == true else {
            error = "Enable \(agent.provider.title) in Settings › Providers."; return
        }
        if let cwd = session.cwd, !FileManager.default.fileExists(atPath: cwd) {
            error = "Its folder no longer exists (\(cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~"))), so it can't be resumed there."
            return
        }
        guard store.hostingWanted, store.hosted.available else { return legacyResume(session, fork: fork, in: app) }
        Sounds.play(.spinUp)
        Task {
            do {
                let name = try await store.hosted.start(.init(agent: agent, cwd: session.cwd ?? NSHomeDirectory(),
                                                              mode: fork ? .fork(session.id) : .resume(session.id)))
                attach(name, cwd: session.cwd, in: app)
                await refreshLive()
            } catch HostedError.alreadyLive(let running) {
                // Never two processes on one transcript: join it, or say where it runs.
                if let name = running.hosted { attach(name, cwd: running.cwd, in: app) }
                else { error = "It's still running in \(hostName(running) ?? "a terminal"), so it wasn't opened twice." }
            } catch HostedError.unavailable {
                legacyResume(session, fork: fork, in: app)
            } catch { self.error = error.localizedDescription }
        }
    }

    static let resumeTerminalKey = "resumeTerminal"
    var resumeTerminal: TerminalApp { TerminalApp(rawValue: desk.prefs.defaults.string(forKey: Self.resumeTerminalKey) ?? "") ?? usualTerminal }

    func fork(_ session: LiveSession) {
        guard let id = session.sessionID, let cwd = session.cwd else { return }
        guard let agent = Hosting.Agent(provider: session.provider), Hosting.supportsFork(agent) else {
            error = "This session can’t be forked. Start a new session or resume it from the CLI."; return
        }
        let app = resumeTerminal
        guard store.hostingWanted, store.hosted.available else {
            Sounds.play(.spinUp)
            let bare = HostedSessions.resumeCommand(agent, id: id, fork: true)
            return open("cd \(Shell.quote(cwd)) && \(bare)", bare: bare, cwd: cwd, in: app, file: "fork-\(id.prefix(8))")
        }
        Sounds.play(.spinUp)
        command { commands throws(SessionCommands.Failure) in
            let name = try await commands.fork(WireBuilders.key(session), origin: "mac")
            self.attach(name, cwd: cwd, in: app)
            await self.refreshLive()
        }
    }

    func start(_ start: StartHosted, then done: @escaping @MainActor (String?) -> Void) {
        let app = resumeTerminal
        guard store.hostingWanted, store.hosted.available else {
            guard let agent = Hosting.Agent(provider: start.agent) else { return done("Custom providers use ACP.") }
            guard let provider = store.providers.instance(agent.rawValue), provider.enabled else {
                return done("Enable \(start.agent.title) in Settings › Providers.")
            }
            if start.fork && !Hosting.supportsFork(agent) { return done("Antigravity sessions can’t be forked.") }
            if start.accountID != nil, agent == .antigravity { return done("Turn on hosted sessions to start on an Antigravity account.") }
            guard provider.environment.allSatisfy({ $0.secretRef == nil }) else {
                return done("Use Test Connection in Settings › Providers to run with Keychain variables.")
            }
            let executable = provider.command.map { ($0 as NSString).expandingTildeInPath } ?? agent.executableName
            let profile = provider.profileDirectory.map { ["\(provider.profileEnvVarName)=\(($0 as NSString).expandingTildeInPath)"] } ?? []
            let variables = profile + provider.environment.map { "\($0.name)=\($0.value)" }
            var args = (variables.isEmpty ? [] : ["/usr/bin/env"] + variables) + [executable] + provider.args
            if agent == .codex, let effort = start.effort { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
            let mode: Hosting.Mode = start.resume.map { start.fork ? .fork($0) : .resume($0, model: start.model) } ?? .new(model: start.model)
            args += Hosting.arguments(agent, mode)
            if agent != .codex, let effort = start.effort { args += ["--effort", effort] }
            if let prompt = start.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty { args += Hosting.promptFlags(agent, prompt: prompt) }
            let bare = args.map(Shell.quote).joined(separator: " ")
            Sounds.play(.spinUp)
            open("cd \(Shell.quote(start.cwd)) && \(bare)", bare: bare, cwd: start.cwd, in: app, file: "new-\(UUID().uuidString.prefix(8))")
            return done(nil)
        }
        let commands = SessionCommands(store: store)
        Task {
            do throws(SessionCommands.Failure) {
                let name = try await commands.start(start, origin: "mac")
                Sounds.play(.spinUp)
                self.attach(name, cwd: start.cwd, in: app)
                done(nil)
                await self.refreshLive()
            } catch { done(error.macMessage) }
        }
    }

    func attachOnce(_ name: String, cwd: String?, in app: TerminalApp) {
        let now = Date.now
        opening = opening.filter { now.timeIntervalSince($0.value) < 15 }
        guard opening[name] == nil else { return }
        opening[name] = now
        attach(name, cwd: cwd, in: app)
    }

    /// Opens a tab running `sidea-tmux attach <name>`. The tab's own shell stays behind it, so
    /// detaching or the session ending leaves a prompt.
    func attach(_ name: String, cwd: String?, in app: TerminalApp) {
        let attach = store.hosted.attachCommand(name)
        let folder = cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        open(folder.map { "cd \(Shell.quote($0)) && \(attach)" } ?? attach, bare: attach, cwd: folder, in: app, file: "attach-\(name)")
    }

    private func legacyResume(_ session: SessionInfo, fork: Bool, in app: TerminalApp) {
        Sounds.play(.spinUp)
        guard let agent = Hosting.Agent(provider: session.provider), !fork || Hosting.supportsFork(agent) else { return }
        let resume = HostedSessions.resumeCommand(agent, id: session.id, fork: fork)
        open(Self.command(session, fork: fork), bare: resume, cwd: session.cwd, in: app, file: "resume-\(session.id.prefix(8))")
    }

    func open(_ command: String, bare: String, cwd: String?, in app: TerminalApp, file: String) {
        switch app {
        case .ghostty:
            osascript("""
            on run argv
                tell application "Ghostty"
                    activate
                    set cfg to new surface configuration
                    set initial working directory of cfg to (item 2 of argv)
                    set initial input of cfg to (item 1 of argv) & linefeed
                    if (count of windows) > 0 then
                        new tab in front window with configuration cfg
                    else
                        new window with configuration cfg
                    end if
                end tell
            end run
            """, command, cwd ?? NSHomeDirectory())
        case .iterm:
            osascript("""
            on run argv
                tell application "iTerm"
                    activate
                    set w to (create window with default profile)
                    tell current session of w to write text (item 1 of argv)
                end tell
            end run
            """, command)
        case .warp:
            // Warp runs a startup command only from a Tab Config; one file is reused for every resume.
            let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".warp/tab_configs")
            let toml = { (value: String) in "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
            let config = "name = \"Resume with Side A\"\n\n[[panes]]\nid = \"main\"\ntype = \"terminal\"\ndirectory = \(toml(cwd ?? NSHomeDirectory()))\ncommands = [\(toml(bare))]\n"
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try config.write(to: folder.appendingPathComponent("side_a_resume.toml"), atomically: true, encoding: .utf8)
                NSWorkspace.shared.open(URL(string: "warp://tab_config/side_a_resume")!)
            } catch { self.error = "Warp could not be opened: \(error.localizedDescription)" }
        case .terminal:
            let url = store.root.appendingPathComponent("runtime/\(file).command")
            let script = "#!/bin/zsh\nexec zsh -lic \(Shell.quote(command + "; exec zsh -l"))\n"
            do {
                try script.write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                NSWorkspace.shared.open(url)
            } catch { self.error = "Terminal could not be opened: \(error.localizedDescription)" }
        }
    }

    func show(_ session: LiveSession) {
        if let name = session.hosted { return showHosted(name, session) }
        Task {
            if let message = await reveal(pid: session.pid, cwd: session.cwd, title: session.title ?? session.name) { error = message }
        }
    }

    func reveal(pid: Int, cwd: String?, title: String?) async -> String? {
        await reveal(pid, cwd: cwd, title: title, depth: 0)
    }

    private func reveal(_ pid: Int, cwd: String?, title: String?, depth: Int) async -> String? {
        if let host = TerminalFocus.host(of: pid) { return await TerminalFocus.show(host, cwd: cwd, title: title) }
        guard depth < 4, let pane = await TerminalFocus.tmuxPane(of: pid) else { return TerminalFocus.whereabouts(of: pid) }
        await pane.select()
        for client in pane.clients {
            // tmux titles the client's tab, so the client's own folder finds it.
            if await reveal(Int(client), cwd: TerminalFocus.cwd(of: client), title: nil, depth: depth + 1) == nil { return nil }
        }
        open(pane.attach, bare: pane.attach, cwd: cwd, in: usualTerminal, file: "tmux-attach-\(UUID().uuidString.prefix(8))")
        return nil
    }

    /// tmux daemonizes, so a hosted session's own parents end at launchd: its Mac tab is found
    /// through the tab's tmux client instead. With no tab open, Show opens one.
    private func showHosted(_ name: String, _ session: LiveSession) {
        Task { await showHosted(name, cwd: session.cwd, title: session.title ?? session.name) }
    }

    func showOnMac(_ name: String) async {
        let live = self.live.first { $0.hosted == name }
        let cwd = live?.cwd ?? store.hosted.sessions.first { $0.name == name }?.cwd
        await showHosted(name, cwd: cwd, title: live.flatMap { $0.title ?? $0.name })
    }

    private func showHosted(_ name: String, cwd: String?, title: String?) async {
        let tab = await store.hosted.clients(name).first { !$0.phone }
        guard let tab, let host = TerminalFocus.host(of: Int(tab.pid)) else { return attachOnce(name, cwd: cwd, in: usualTerminal) }
        if let message = await TerminalFocus.show(host, cwd: cwd, title: title) { error = message }
    }

    func hostName(_ session: LiveSession) -> String? {
        guard let name = session.hosted else { return TerminalFocus.cachedHost(pid: session.pid, started: session.started)?.app }
        return store.hosted.macClients[name].flatMap { TerminalFocus.cachedHost(pid: Int($0.pid), started: session.started)?.app } ?? usualTerminal.title
    }

    private func osascript(_ source: String, _ arguments: String...) {
        Task { [weak self] in
            let run = await ProcessRunner.run("/usr/bin/osascript", ["-e", source] + arguments, timeout: nil)
            guard run.launchError != nil || run.status != 0 else { return }
            let message = String(data: run.errors, encoding: .utf8) ?? ""
            self?.error = message.contains("-1743") ? TerminalFocus.automationDenied : "The terminal could not be opened. Copy the command instead."
        }
    }

    static func copy(_ text: String) {
        Sounds.play(.tick)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }}
