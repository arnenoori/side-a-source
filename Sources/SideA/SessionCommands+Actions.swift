import Foundation
import SideACore
import SideAProtocol

extension SessionCommands {
    nonisolated static func internalFailure(_ message: String) -> Failure { Failure(status: 500, code: .internalError, message: message) }


    /// Any interactive session: hosted ones end with their tmux session, others get SIGTERM (Claude Code saves on it).
    func quit(_ id: String) async throws(Failure) {
        guard let live = Target(id, store: store)?.live else { throw .noSession }
        if let kind = live.kind, kind != "interactive" {
            throw Failure(status: 409, code: .cannotDeliver, message: "That's an automated run, so Side A doesn't quit it.")
        }
        guard let fresh = await store.sessions.freshLive() else {
            throw Failure(status: 503, code: .notReady, message: "Side A couldn't check whether that session is still running.", retryAfter: 2)
        }
        guard let now = SessionStore.current([live], in: fresh, still: { $0.kind.map { $0 == "interactive" } ?? true }).first else { throw .noSession }
        if let name = now.hosted, store.hosted.sessions.contains(where: { $0.name == name }) {
            do { try await store.hosted.end(name) } catch { throw .hosted(error as? HostedError ?? .failed("Side A couldn't end that session.")) }
            return
        }
        guard !store.sessions.signal([now]).isEmpty else { throw .noSession }
        refreshSoon()
    }

    /// What Quit Idle quits, on the Mac and from the phone: an interactive session idle since `cutoff`. One whose turn
    /// left a background job running ("shell") isn't idle, so the job isn't ended unasked.
    nonisolated static func quitsAsIdle(_ session: LiveSession, since cutoff: Double) -> Bool {
        session.status.isIdle && (session.since ?? .infinity) <= cutoff && (session.kind.map { $0 == "interactive" } ?? true)
    }

    /// Idle sessions untouched for at least the given minutes, checked again against a fresh list before each goes.
    func quitIdle(olderThanMinutes minutes: Int) async throws(Failure) -> [SessionKey] {
        let cutoff = Date().timeIntervalSince1970 - Double(minutes) * 60
        let quiet = { (session: LiveSession) in Self.quitsAsIdle(session, since: cutoff) }
        guard let fresh = await store.sessions.freshLive() else {
            throw Failure(status: 503, code: .notReady, message: "Side A couldn't check which sessions are still running.", retryAfter: 2)
        }
        let candidates = SessionStore.current(store.sessions.live.filter(quiet), in: fresh, still: quiet)
        var quit: [SessionKey] = []
        for session in candidates {
            guard let name = session.hosted, store.hosted.sessions.contains(where: { $0.name == name }) else { continue }
            if (try? await store.hosted.end(name)) != nil { quit.append(WireBuilders.key(session)) }
        }
        quit += store.sessions.signal(candidates.filter { $0.hosted == nil }).map(WireBuilders.key)
        if !quit.isEmpty { refreshSoon() }
        return quit
    }

    /// A server the session started, when a fresh list still shows that same process listening there.
    func stopServer(_ id: String, port number: Int?) async throws(Failure) {
        guard let live = Target(id, store: store)?.live else { throw .noSession }
        guard let port = live.ports?.first(where: { $0.port == number }), await store.sessions.endServer(port) else {
            throw Failure(status: 404, code: .portNotFound, message: "That server isn't running any more.")
        }
        refreshSoon()
    }

    private func refreshSoon() {
        let sessions = store.sessions
        Task { try? await Task.sleep(for: .seconds(1)); await sessions.refreshLive() }
    }


    /// A new, resumed or forked session in Side A's tmux. `origin` names who asked, for the session's record.
    func start(_ start: StartHosted, images: [String] = [], key: String? = nil, origin: String, base: String? = nil) async throws(Failure) -> String {
        guard let agent = Hosting.Agent(provider: start.agent) else {
            throw Self.cannot("Custom providers use ACP. Choose a built-in provider for a terminal session.")
        }
        if start.fork, !Hosting.supportsFork(agent) { throw Self.cannot("Antigravity can resume a session. Choose Resume instead of Fork.") }
        if agent == .antigravity, !images.isEmpty { throw Self.cannot("Start Antigravity without image attachments.") }
        if let id = start.providerID, id != start.agent.rawValue { throw Self.cannot("Choose a matching built-in provider.") }
        guard let provider = store.providers.instance(start.agent.rawValue), provider.enabled else {
            throw Self.cannot("Enable \(start.agent.title) in Settings › Providers to start a session.")
        }
        let mode: Hosting.Mode = start.resume.map { start.fork ? .fork($0) : .resume($0, model: start.model) } ?? .new(model: start.model)
        let account = start.accountID.flatMap { id in store.config.accounts.first { $0.id == id && $0.provider == start.agent } }
        if start.accountID != nil, account == nil { throw Failure(status: 404, code: .notFound, message: "That account isn't on the Mac.") }
        let chosenBase = base ?? start.baseBranch
        guard Self.safeBranch(chosenBase) else { throw .invalid("That branch isn't one Side A can start a worktree from.", "invalid_option") }
        guard Hosting.safeOption(start.model), Hosting.safeOption(start.effort) else { throw .invalid("That model or effort isn't one Side A can start.", "invalid_option") }
        var request = HostedSessions.Start(agent: agent, cwd: start.cwd, mode: mode)
        // A conversation from before is where the plain CLI left it, which another profile wouldn't find.
        request.provider = start.resume == nil ? provider : nil
        request.origin = origin
        request.prompt = start.prompt
        request.images = images
        request.key = key
        request.worktree = start.worktree ? chosenBase ?? "HEAD" : nil
        request.effort = start.effort == Effort.auto.rawValue ? nil : start.effort
        request.permissionMode = start.permissionMode?.rawValue
        if let account {
            switch agent {
            case .claude: request.pin = RemoteProjects.pin(account.name)
            case .codex: request.codexAccount = account.id
            case .antigravity: request.antigravityAccount = account.id
            }
        }
        do {
            return try await store.hosted.start(request)
        } catch HostedError.alreadyLive(let running) {
            var details = ["hint": "alreadyLive", "sessionID": WireBuilders.key(running)]
            if let hosted = running.hosted { details["hosted"] = hosted }
            throw Failure(status: 409, code: .cannotDeliver, message: "That session is already running.", details: details)
        } catch let error as HostedError {
            throw .hosted(error)
        } catch {
            throw Self.internalFailure("Side A couldn't start that session.")
        }
    }

    func fork(_ id: String, origin: String) async throws(Failure) -> String {
        guard let live = Target(id, store: store)?.live else { throw .noSession }
        guard let cli = Hosting.Agent(provider: live.provider), Hosting.supportsFork(cli) else {
            throw Self.cannot("\(live.provider.title) can’t fork this session. Start a new session or resume it from the CLI.")
        }
        guard let conversation = live.sessionID, let cwd = live.cwd else { throw .noSession }
        return try await start(StartHosted(cwd: cwd, agent: live.provider, accountID: store.startAccountID(of: live), resume: conversation, fork: true),
                               origin: origin)
    }


    /// A draft only: the conversation's first prompt as the goal, its health flag as what failed, its branch and its
    /// last few turns, to edit and hand to `restart`.
    func handoff(_ id: String) async throws(Failure) -> Handoff {
        guard let live = Target(id, store: store)?.live, let conversation = live.sessionID, IDs.safe(conversation), let cwd = live.cwd else {
            throw .noSession
        }
        let accountID = store.startAccountID(of: live)

        async let recentData = store.sessions.remoteSearch(["recent", "--only", conversation])
        async let pageData = store.sessions.remoteReply(["show", "--format", "remote", "--limit", "40", "--", conversation])
        async let branchValue = RemoteProjects.branch(cwd)
        async let changes = Self.changes(cwd)
        let info: SessionInfo?
        let page: TranscriptPage
        do {
            info = try SessionBridge.decode(await recentData, as: SessionsListing.self).sessions.first
            page = try RemoteTranscript.page(await pageData)
        } catch { throw Self.readFailure(error) }
        let branch = await branchValue ?? info?.branch
        let goal = String((info?.firstPrompt ?? info?.title ?? live.title ?? "").prefix(2000))
        async let path = transcriptPath(conversation, agent: live.provider, known: info?.path)
        var draft = Handoff(goal: goal, branch: branch, failed: live.flag?.text ?? "", next: "",
                            lastMessages: Self.lastMessages(page.messages, agent: live.provider), cwd: cwd,
                            project: URL(fileURLWithPath: cwd).lastPathComponent, accountID: accountID, model: info?.model)
        draft.plan = store.remote.codex.row(live)?.plan ?? live.plan
        draft.fromAgent = live.provider
        draft.changes = await changes
        draft.transcriptPath = await path
        return draft
    }

    /// Starts the new hosted session first and ends the old one only once it's up, so a failed start loses nothing.
    func restart(_ id: String, _ body: RestartRequest, key: String? = nil, origin: String) async throws(Failure) -> String {
        try await restarted(id, body, key: key, origin: origin).name
    }

    func restarted(_ id: String, _ body: RestartRequest, images: [String] = [], key: String? = nil,
                   origin: String) async throws(Failure) -> (name: String, link: HandoffLink?) {
        if let agent = body.agent, let live = Target(id, store: store)?.live, agent != live.provider {
            let (name, link) = try await handOff(id, body, to: agent, images: images, key: key, origin: origin)
            return (name, link)
        }
        let prompt = Self.restartPrompt(body)
        guard prompt.count <= Self.maxReply else { throw .invalid("That handoff is too long.", "too_long") }
        guard store.hosted.available else { throw .hosted(.unavailable) }
        guard let live = Target(id, store: store)?.live, let cwd = live.cwd else { throw .noSession }
        if let kind = live.kind, kind != "interactive" {
            throw Failure(status: 409, code: .cannotDeliver, message: "That's an automated run, so it can't be restarted.")
        }
        guard body.handoff.cwd == cwd else { throw Failure(status: 409, code: .cannotDeliver, message: "That handoff is for another folder.") }
        let name = try await start(StartHosted(cwd: cwd, agent: live.provider, model: body.model ?? body.handoff.model, effort: body.effort,
                                               accountID: body.accountID ?? body.handoff.accountID, prompt: prompt,
                                               permissionMode: body.permissionMode), images: images, key: key, origin: origin)
        // tmux made the pane; a CLI that refuses the model, account or effort exits a moment later, and then nothing would be left.
        guard await store.hosted.survivedStartup(name) else {
            let said = await store.hosted.lastWords(name).map { " It said: \($0)" } ?? ""
            throw Failure(status: 409, code: .cannotDeliver, message: "\(live.provider.title) stopped as it started, so the session is still running.\(said)",
                          details: ["agent": live.provider.rawValue])
        }
        if let old = live.hosted, store.hosted.sessions.contains(where: { $0.name == old }) {
            do { try await store.hosted.end(old) } catch {
                RemoteLog.shared("couldn't end \(old) after handing it off: \(error.localizedDescription)")
            }
        } else {
            _ = await store.sessions.terminate([live], still: { _ in true })
        }
        return (name, nil)
    }

    private nonisolated static let handoffTurns = 6
    private nonisolated static let handoffTurnCharacters = 1500

    nonisolated static func lastMessages(_ messages: [TranscriptMessage], agent: AgentProvider) -> String {
        let name = agent.title
        return messages.filter { ($0.role == .user || $0.role == .assistant) && !($0.text ?? "").isEmpty }.suffix(handoffTurns).map { message in
            let text = (message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "**\(message.role == .user ? "You" : name):** " + (text.count > handoffTurnCharacters ? text.prefix(handoffTurnCharacters) + "…" : text)
        }.joined(separator: "\n\n")
    }

    /// A branch name git could hold that can't be read as an option or split into words.
    nonisolated static func safeBranch(_ name: String?) -> Bool {
        guard let name else { return true }
        return !name.isEmpty && name.count <= 250 && !name.hasPrefix("-")
            && !name.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
    }

    /// The handoff, then what the person typed, last and whole.
    nonisolated static func restartPrompt(_ body: RestartRequest) -> String {
        guard let message = body.message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return prompt(body.handoff) }
        return prompt(body.handoff) + "\n\n" + message
    }

    nonisolated static func prompt(_ handoff: Handoff) -> String {
        let parts = [("Goal", handoff.goal), ("Branch", handoff.branch.map { "`\($0)`" } ?? ""), ("What failed", handoff.failed),
                     ("Next steps", handoff.next), ("Last messages", handoff.lastMessages)]
        return (["This continues an earlier session that was restarted fresh. Its handoff:"]
                + parts.compactMap { title, text in
                    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : "## \(title)\n\n\(text)"
                }).joined(separator: "\n\n")
    }

    nonisolated static func readFailure(_ error: Error) -> Failure {
        switch error {
        case let failure as RemoteTranscript.Failure where failure.missing: .noSession
        case let failure as RemoteTranscript.Failure where failure.badCursor:
            Failure(status: 400, code: .badRequest, message: "That cursor isn't one this Mac gave out.")
        case is BridgeFailure: Failure(status: 503, code: .notReady, message: "Side A is still starting its session reader.", retryAfter: 2)
        default: internalFailure("Side A couldn't read that session.")
        }
    }
}
