import Foundation
import SideACore
import SideAProtocol

extension RemoteRoutes {
    static let hostedRoutes: [Route] = [
        Route("GET", "v1/projects", projects),
        Route("GET", "v1/hosted", hostedList),
        Route("POST", "v1/hosted", startHosted),
        Route("DELETE", "v1/hosted/{name}", endHosted),
        Route("POST", "v1/hosted/{name}/trust", trustHosted),
        Route("POST", "v1/hosted/{name}/show", showHosted),
        Route("POST", "v1/sessions/{id}/continue", continueOnPhone),
    ]

    static let tmuxMissing = RemoteServer.error(503, .tmuxMissing, "Hosted sessions need tmux, which comes with Side A. Reinstall Side A on the Mac.", retryAfter: 60)

    @Sendable static func projects(_ context: Context) async -> HTTPResponse {
        json(200, ProjectList(projects: await RemoteProjects.list(context.controller)))
    }

    @Sendable static func hostedList(_ context: Context) async -> HTTPResponse {
        guard await MainActor.run(body: { context.controller.store?.hosted.available }) == true else { return tmuxMissing }
        guard let list = await listed(context, WireBuilders.hostedSessions) else { return notReady }
        return json(200, HostedList(hosted: list.value, seq: list.seq))
    }

    @Sendable static func startHosted(_ context: Context) async -> HTTPResponse {
        guard let body = context.body(StartHosted.self) else { return badJSON }
        guard let cli = Hosting.Agent(provider: body.agent) else {
            return response(SessionCommands.cannot("Custom providers use ACP. Choose a built-in provider for a terminal session."))
        }
        if body.fork, !Hosting.supportsFork(cli) { return response(SessionCommands.cannot("Antigravity sessions can’t be forked. Choose Resume.")) }
        if let refused = Hosting.promptRefusal(body.prompt) { return invalidReply(refused, "leading_dash") }
        guard await MainActor.run(body: { context.controller.store?.hosted.available }) == true else { return tmuxMissing }
        guard await RemoteProjects.known(context.controller, cwd: body.cwd) else {
            return RemoteServer.error(404, .notFound, "That folder isn't one of the Mac's projects.")
        }
        if let resume = body.resume, !IDs.safe(resume) { return RemoteServer.error(404, .sessionNotFound, "That conversation isn't on the Mac.") }
        guard (body.prompt ?? "").count <= SessionCommands.maxReply else { return invalidReply("That prompt is too long.", "too_long") }
        if body.effort != nil, let options = await RemoteOptions.agents(context.controller),
           let refusal = RemoteOptions.refusal(effort: body.effort, model: body.model, agent: body.agent, options: options) {
            return RemoteServer.error(422, .invalidOption, refusal)
        }
        if let mode = body.permissionMode {
            guard Hosting.permissionArguments(cli, mode: mode.rawValue) != nil else {
                return RemoteServer.error(422, .invalidOption, "\(body.agent.title) can't start in that mode.")
            }
        }
        guard let subject = try? ConfirmMessage.subject(start: body) else { return badJSON }
        if let refused = await refusal(context, .settings, subject: subject, needs: ConfirmProof(ConfirmPolicy.start(body))) { return refused }
        guard let root = await MainActor.run(body: { context.controller.store?.root }),
              let images = RemoteUploads.paths(body.attachments, root: root, device: context.device) else {
            return invalidReply("A photo for this session is no longer on the Mac. Attach it again.", "unknown_upload")
        }
        let key = context.request.headers["Idempotency-Key"].map { "phone-\(context.device)-\($0)" }
        return await onMainAsync(context) { store in await start(body, images: images, key: key, store: store) }
    }

    @MainActor static func start(_ start: StartHosted, images: [String], key: String?, store: AccountStore) async -> HTTPResponse {
        do throws(SessionCommands.Failure) {
            let name = try await SessionCommands(store: store).start(start, images: images, key: key, origin: "phone")
            // A repeated key answers with the session it already started, which already has its tab.
            if start.openOnMac == true, store.hosted.macClients[name] == nil {
                store.sessions.attachOnce(name, cwd: store.hosted.sessions.first { $0.name == name }?.cwd ?? start.cwd, in: store.sessions.resumeTerminal)
            }
            // Its row then shows on the phone at once, as a start from the Mac's own sheet does.
            Task { await store.sessions.refreshLive() }
            return hosted(name, store: store)
        } catch { return response(error) }
    }

    /// Show on Mac: the session's terminal tab comes forward, or a new one attaches. Only a tab on the Mac, so unsigned.
    @Sendable static func showHosted(_ context: Context) async -> HTTPResponse {
        let name = context.params["name"] ?? ""
        return await MainActor.run { () -> Task<HTTPResponse, Never>? in
            guard let store = context.controller.store else { return nil }
            return Task { @MainActor in
                guard store.hosted.sessions.contains(where: { $0.name == name && $0.agent != nil }) else {
                    return RemoteServer.error(404, .notFound, "That hosted session isn't running.")
                }
                await store.sessions.showOnMac(name)
                await store.hosted.refresh()
                return hosted(name, store: store, status: 200)
            }
        }?.value ?? notReady
    }

    @MainActor static func hosted(_ name: String, store: AccountStore, status: Int = 201, handoff: HandoffLink? = nil) -> HTTPResponse {
        guard let session = store.hosted.sessions.first(where: { $0.name == name }),
              var wire = WireBuilders.hosted(session, hosted: store.hosted, store: store, viewers: 0) else {
            return RemoteServer.error(500, .internalError, "The session started but Side A lost track of it.")
        }
        if let handoff { wire.handoffFrom = handoff }
        return json(status, wire)
    }

    @Sendable static func endHosted(_ context: Context) async -> HTTPResponse {
        let name = context.params["name"] ?? ""
        if let refused = await refusal(context, .endHosted, target: name) { return refused }
        return await onMainAsync(context) { store in
            do {
                try await store.hosted.end(name)
                return HTTPResponse(status: 204)
            } catch HostedError.notHosted {
                return RemoteServer.error(404, .notFound, "That hosted session isn't running.")
            } catch let error as HostedError {
                return hostedError(error)
            } catch {
                return RemoteServer.error(500, .internalError, "Side A couldn't end that session.")
            }
        }
    }

    @Sendable static func trustHosted(_ context: Context) async -> HTTPResponse {
        let name = context.params["name"] ?? ""
        let cwd = await MainActor.run { context.controller.store?.hosted.sessions.first(where: { $0.name == name && $0.agent != nil })?.cwd }
        guard let cwd, let subject = try? ConfirmMessage.subject(trust: name, cwd: cwd) else {
            return RemoteServer.error(404, .notFound, "That hosted session isn't running.")
        }
        if let refusal = await refusal(context, .trust, subject: subject, needs: .biometric) { return refusal }
        return await onMainAsync(context) { store in
            do {
                try await store.hosted.trust(name)
                await store.hosted.refresh()
                return hosted(name, store: store, status: 200)
            } catch HostedError.notHosted {
                return RemoteServer.error(404, .notFound, "That hosted session isn't running.")
            } catch let error as HostedError {
                return hostedError(error)
            } catch {
                return RemoteServer.error(500, .internalError, "Side A couldn't answer that session's question.")
            }
        }
    }

    @Sendable static func continueOnPhone(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? ""
        let needs: ConfirmProof
        switch await sessionProof(context, id) {
        case .success(let proof): needs = proof
        case .failure(let unproven): return unproven.response
        }
        if let refused = await refusal(context, .continue, target: id, needs: needs) { return refused }
        return await onMainAsync(context) { store in
            guard store.hosted.available else { return tmuxMissing }
            guard let target = Target(id, store: store), let live = target.live else {
                return RemoteServer.error(404, .sessionNotFound, "That session isn't running on the Mac.")
            }
            if let name = live.hosted, let session = store.hosted.sessions.first(where: { $0.name == name }),
               let wire = WireBuilders.hosted(session, hosted: store.hosted, store: store, viewers: 0) { return json(200, wire) }
            if let refusal = HostedSessions.continueRefusal(live) { return RemoteServer.error(409, .cannotDeliver, refusal) }
            do {
                let name = try await store.continueInSideA(live)
                guard let session = store.hosted.sessions.first(where: { $0.name == name }),
                      let wire = WireBuilders.hosted(session, hosted: store.hosted, store: store, viewers: 0) else {
                    return RemoteServer.error(500, .internalError, "The session moved but Side A lost track of it.")
                }
                return json(200, wire)
            } catch let error as HostedError {
                return hostedError(error)
            } catch {
                return RemoteServer.error(500, .internalError, "Side A couldn't continue that session.")
            }
        }
    }

    static func claudeTranscript(_ id: String, home: URL) -> URL? {
        guard IDs.safe(id) else { return nil }
        let projects = home.appendingPathComponent(".claude/projects")
        let folders = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        return folders.map { $0.appendingPathComponent("\(id).jsonl") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

enum RemoteProjects {
    static func list(_ controller: RemoteController) async -> [RemoteProject] {

        guard let store = await MainActor.run(body: { controller.store }) else { return [] }
        let generation = await MainActor.run { store.sessions.listGeneration }
        let args = ["recent", "--days", "60", "--limit", "500"]
        guard let data = try? await controller.cache.value("projects", ttl: 15, generation: generation, { try await store.sessions.remoteReply(args) }),
              let recent = try? SessionBridge.decode(data, as: SessionsListing.self) else { return [] }
        let (live, root) = await MainActor.run { (store.sessions.live, store.root.path) }
        var last: [String: Double] = [:]
        for session in recent.sessions {
            guard let cwd = session.cwd, cwd != root else { continue }
            last[cwd] = max(last[cwd] ?? 0, session.lastTs ?? 0)
        }
        let folders = Array(last.sorted { $0.value > $1.value }.map(\.key).filter { FileManager.default.fileExists(atPath: $0) }.prefix(50))
        let gits = await Self.gits(folders, cache: controller.cache)
        return zip(folders, gits).map { path, git in
            RemoteProject(path: path, name: URL(fileURLWithPath: path).lastPathComponent, gitRoot: git.root, branch: git.branch,
                          branches: git.branches, lastUsedAt: last[path].flatMap { $0 > 0 ? $0 : nil },
                          liveSessions: live.filter { $0.cwd == path }.count)
        }
    }

    /// What `sidea use <name>` takes for a Claude account: the bridge's `pin_name`.
    static func pin(_ name: String) -> String {
        AccountSlug.pinName(name)
    }

    typealias Git = (root: String?, branch: String?, branches: [String])

    static func gits(_ paths: [String], cache: RemoteCache) async -> [Git] {
        await withTaskGroup(of: (Int, Git).self) { group in
            var out = [Git](repeating: (nil, nil, []), count: paths.count)
            for (index, path) in paths.enumerated() {
                if index >= 8, let (done, git) = await group.next() { out[done] = git }
                group.addTask {
                    let git = try? await cache.value("git " + path, ttl: 120, staleTTL: 300) { () async -> Git in await git(path) }
                    return (index, git ?? (nil, nil, []))
                }
            }
            for await (done, git) in group { out[done] = git }
            return out
        }
    }

    static func known(_ controller: RemoteController, cwd: String) async -> Bool {

        guard let store = await MainActor.run(body: { controller.store }), cwd != store.root.path else { return false }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else { return false }
        if let data = await controller.cache.peek("projects", as: Data.self),
           let recent = try? SessionBridge.decode(data, as: SessionsListing.self), recent.sessions.contains(where: { $0.cwd == cwd }) { return true }
        guard let data = try? await store.sessions.remoteReply(["recent", "--days", "60", "--limit", "1", "--project", cwd]),
              let recent = try? SessionBridge.decode(data, as: SessionsListing.self) else { return false }
        return recent.sessions.contains { $0.cwd == cwd }
    }

    /// nil means no readable symbolic HEAD; detached HEAD is an empty string, so it needs no subprocess either.
    static func head(_ path: String) -> String? {
        var folder = URL(fileURLWithPath: path).standardizedFileURL
        while folder.path != "/" {
            let dot = folder.appendingPathComponent(".git")
            var git = dot
            if let link = try? String(contentsOf: dot, encoding: .utf8), link.hasPrefix("gitdir: ") {
                let target = String(link.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
                git = URL(fileURLWithPath: target, relativeTo: folder)
            }
            if let text = try? String(contentsOf: git.appendingPathComponent("HEAD"), encoding: .utf8) {
                let head = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return head.hasPrefix("ref: refs/heads/") ? String(head.dropFirst(16)) : ""
            }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    static func branch(_ path: String) async -> String? {
        if let head = await Task.detached(operation: { head(path) }).value { return head.isEmpty ? nil : head }
        return await run(["-C", path, "branch", "--show-current"]).flatMap { $0.isEmpty ? nil : $0 }
    }

    static func git(_ path: String) async -> Git {
        async let rootValue = run(["-C", path, "rev-parse", "--show-toplevel"])
        async let branch = branch(path)
        async let branches = run(["-C", path, "for-each-ref", "--sort=-committerdate", "--count=20", "--format=%(refname:short)", "refs/heads"])
        guard var root = await rootValue else { return (nil, nil, []) }
        let real = realpath(path, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) } ?? path
        if real.hasPrefix(root), path.hasSuffix(real.dropFirst(root.count)) { root = String(path.dropLast(real.count - root.count)) }
        return await (root, branch, branches?.split(separator: "\n").map(String.init) ?? [])
    }

    /// Two seconds at most, and nothing of the app's environment but a PATH. Through `ProcessRunner`, so no thread of
    /// the global pool waits on git: blocked there, they once left every timeout in the app unable to fire.
    private static func run(_ arguments: [String]) async -> String? {
        let result = await ProcessRunner.run("/usr/bin/git", arguments, environment: ["PATH": "/usr/bin:/bin", "GIT_OPTIONAL_LOCKS": "0"],
                                             removing: Array(ProcessInfo.processInfo.environment.keys), timeout: 2)
        guard result.launchError == nil, !result.timedOut, result.status == 0 else { return nil }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
