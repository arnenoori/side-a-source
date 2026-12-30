import Foundation
import SideACore
import SideAProtocol

/// Holds the lightweight local stores backing Side A's Orca-inspired workspace upgrades so `RemoteController`
/// keeps a single lazy property and stays well under SwiftLint's type-body limits.
@MainActor
final class RemoteUpgrades {
    static let capabilities: Set<Capability> = [
        .sessionChanges, .pullRequestDetails, .quickCommands, .sessionTree, .sessionCache,
        .sessionLineage, .sessionCheckpoints, .attentionSync, .doctor, .hostedBaseBranch,
    ]
    private static var byRoot: [URL: RemoteUpgrades] = [:]

    static func forRoot(_ root: URL) -> RemoteUpgrades {
        if let existing = byRoot[root] { return existing }
        let created = RemoteUpgrades(root: root)
        byRoot[root] = created
        return created
    }

    let quickCommands: QuickCommandsStore
    let diffReviews: DiffReviewStore
    let sessionMeta: SessionMetaStore

    init(root: URL) {
        quickCommands = QuickCommandsStore(url: root.appendingPathComponent("quick-commands.json"))
        diffReviews = DiffReviewStore(url: root.appendingPathComponent("remote/diff-reviews.json"))
        sessionMeta = SessionMetaStore(url: root.appendingPathComponent("remote/session-meta.json"))
    }
}

extension RemoteController {
    var upgrades: RemoteUpgrades {
        RemoteUpgrades.forRoot(store?.root ?? URL(fileURLWithPath: NSTemporaryDirectory()))
    }
}

extension RemoteRoutes {
    static let workspaceUpgradeRoutes: [Route] = [
        Route("GET", "v1/sessions/{id}/changes", sessionChanges),
        Route("POST", "v1/sessions/{id}/review-state", saveReviewState),
        Route("GET", "v1/sessions/{id}/pr", sessionPullRequestDetails),
        Route("GET", "v1/quick-commands", listQuickCommands),
        Route("POST", "v1/quick-commands", saveQuickCommands),
        Route("GET", "v1/sessions/{id}/tree", directoryTree),
        Route("POST", "v1/sessions/{id}/checkpoint", setCheckpoint),
        Route("POST", "v1/sessions/{id}/read", acknowledgeRead),
        Route("POST", "v1/sessions/{id}/mute", setMuted),
        Route("GET", "v1/doctor", runDoctor),
    ]

    // MARK: - #1 Full Git Diffs + Line-Range Review State

    @Sendable static func sessionChanges(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? ""
        let rawScope = context.request.query["scope"] ?? DiffScope.uncommitted.rawValue
        let scope = DiffScope(rawValue: rawScope)
        let commitParam = context.request.query["commit"]

        let target: (cwd: String?, turnID: String?, key: SessionKey, running: Bool)? = await MainActor.run {
            guard let store = context.controller.store,
                  let found = SessionCommands.Target(id, store: store),
                  let live = found.live else { return nil }
            let key = WireBuilders.key(live)
            return (live.cwd, live.turnID, key, live.status.isAtWork)
        }
        guard let target else { return noSession }

        let review = await MainActor.run { context.controller.upgrades.diffReviews.state(for: target.key) }

        if scope == .turn {
            guard let turnID = target.turnID else {
                return json(200, SessionChanges(scope: .turn, files: [], running: target.running,
                                                note: "No turn diff is available for this session.", review: review))
            }
            return await onMainAsync(context) { store in
                do throws(SessionCommands.Failure) {
                    let diff = try await SessionCommands(store: store).turnDiff(id, turn: turnID)
                    return json(200, SessionChanges(scope: .turn, files: diff.files, running: diff.running,
                                                    note: diff.note, review: review))
                } catch { return response(error) }
            }
        }

        guard let cwd = target.cwd else {
            return RemoteServer.error(404, .notFound, "This session has no working folder.")
        }

        do throws(GitChanges.Failure) {
            switch scope {
            case .uncommitted:
                let files = await GitChanges.forPhone(try await GitChanges.uncommitted(in: cwd, forPhone: true), in: cwd)
                return json(200, SessionChanges(scope: .uncommitted, files: files, running: target.running, review: review))
            case .branch:
                let files = await GitChanges.forPhone(try await GitChanges.sinceBase(in: cwd), in: cwd)
                return json(200, SessionChanges(scope: .branch, files: files, running: target.running, review: review))
            case .commit:
                let commits = try await GitChanges.commits(in: cwd)
                let summaries = commits.map { GitCommitSummary(id: $0.id, subject: $0.subject, at: $0.at) }
                let chosen = (commitParam?.isEmpty == false ? commitParam : nil) ?? commits.first?.id
                let files: [FileDiff]
                if let chosen, IDs.safe(chosen) {
                    files = await GitChanges.forPhone(try await GitChanges.commit(chosen, in: cwd), in: cwd)
                } else {
                    files = []
                }
                return json(200, SessionChanges(scope: .commit, files: files, commits: summaries,
                                                commitID: chosen, running: target.running, review: review))
            default:
                return RemoteServer.error(400, .badRequest, "scope must be turn, uncommitted, branch or commit.")
            }
        } catch {
            return RemoteServer.error(422, .badRequest, error.message)
        }
    }

    @Sendable static func saveReviewState(_ context: Context) async -> HTTPResponse {
        guard let body = context.body(DiffReviewState.self) else { return badJSON }
        let id = context.params["id"] ?? ""
        return await onMain(context) { store in
            guard let live = SessionCommands.Target(id, store: store)?.live else { return noSession }
            let key = WireBuilders.key(live)
            do {
                let saved = try context.controller.upgrades.diffReviews.save(body, for: key)
                return json(200, saved)
            } catch {
                return RemoteServer.error(500, .internalError, "Couldn't save review notes.")
            }
        }
    }

    // MARK: - #2 Actionable PR & CI Hub

    @Sendable static func sessionPullRequestDetails(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? ""
        let prURL: String? = await MainActor.run {
            guard let store = context.controller.store else { return nil }
            return SessionCommands.Target(id, store: store)?.live?.prUrl
        }
        guard let prURL, PullRequests.accepted(prURL) else {
            return RemoteServer.error(404, .notFound, "This session has no linked GitHub pull request.")
        }
        guard let details = await context.controller.pulls.details(prURL) else {
            return RemoteServer.error(503, .notReady, "Couldn't fetch pull request details from gh.", retryAfter: 5)
        }
        return json(200, details)
    }

    // MARK: - #6 Synced Quick Commands & Project Actions

    @Sendable static func listQuickCommands(_ context: Context) async -> HTTPResponse {
        let sessionID = context.request.query["session"]
        let cwd: String? = await MainActor.run {
            guard let sessionID, let store = context.controller.store else { return nil }
            return SessionCommands.Target(sessionID, store: store)?.live?.cwd
        }
        let commands = await MainActor.run { context.controller.upgrades.quickCommands.list() }
        let projectActions: [QuickCommand]?
        if let cwd {
            let found = await Task.detached { ProjectActions.read(cwd) }.value
            let projectName = URL(fileURLWithPath: found.folder).lastPathComponent
            projectActions = found.actions.map { action in
                QuickCommand(id: "action:\(action.name)", label: action.name, text: action.command,
                             kind: .shell, scope: .project, project: projectName, submitImmediately: false)
            }
        } else {
            projectActions = nil
        }
        return json(200, QuickCommandsList(commands: commands, projectActions: projectActions))
    }

    @Sendable static func saveQuickCommands(_ context: Context) async -> HTTPResponse {
        guard let body = context.body(QuickCommandsList.self) else { return badJSON }
        // `sidea quick-commands list` hands them to agents as the user's own prompts.
        if let refused = await refusal(context, .quickCommands, body: body, unsigned: "Update Side A Remote to change Quick Commands.") { return refused }
        return await onMain(context) { _ in
            do {
                let saved = try context.controller.upgrades.quickCommands.replace(body.commands)
                return json(200, QuickCommandsList(commands: saved))
            } catch {
                return RemoteServer.error(500, .internalError, "Couldn't save quick commands.")
            }
        }
    }

    // MARK: - #9 Mobile File Explorer

    @Sendable static func directoryTree(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? ""
        let dir = context.request.query["dir"] ?? ""
        let folder = await MainActor.run { context.controller.store.flatMap { SessionCommands.Target(id, store: $0)?.live?.cwd } }
        guard let folder else { return noSession }
        let result = await Task.detached { FileExplorer.list(dir, in: folder) }.value
        switch result {
        case .success(let listing): return json(200, listing)
        case .failure(.outside): return RemoteServer.error(403, .fileRefused, "That path is outside this session's folder.")
        case .failure(.missing): return RemoteServer.error(404, .fileNotFound, "That folder isn't in this session's project.")
        case .failure(.notDirectory): return RemoteServer.error(400, .badRequest, "That path is a file, not a folder.")
        }
    }

    // MARK: - #3 Checkpoints & #8 Attention Read Sync

    @Sendable static func setCheckpoint(_ context: Context) async -> HTTPResponse {
        guard let body = context.body(CheckpointRequest.self) else { return badJSON }
        let id = context.params["id"] ?? ""
        // `sidea sessions` shows it to agents. Clearing it says nothing.
        if body.text != nil, let refused = await refusal(context, .checkpoint, target: id, body: body, unsigned: "Update Side A Remote to set a checkpoint.") { return refused }
        return await onMain(context) { _ in
            guard let events = context.controller.events, let row = events.session(id) else { return noSession }
            context.controller.upgrades.sessionMeta.setCheckpoint(body.text, for: row.id)
            events.liveChanged()
            return json(200, events.session(id) ?? row)
        }
    }

    @Sendable static func acknowledgeRead(_ context: Context) async -> HTTPResponse {
        guard let body = context.body(ReadAckRequest.self) else { return badJSON }
        let id = context.params["id"] ?? ""
        return await onMain(context) { _ in
            guard let events = context.controller.events, let row = events.session(id) else { return noSession }
            let clamped = min(body.viewedAt, Date().timeIntervalSince1970)
            context.controller.upgrades.sessionMeta.acknowledgeRead(for: row.id, at: clamped)
            events.liveChanged()
            return HTTPResponse(status: 204)
        }
    }

    @Sendable static func setMuted(_ context: Context) async -> HTTPResponse {
        guard let body = context.body(MuteRequest.self) else { return badJSON }
        let id = context.params["id"] ?? ""
        return await onMain(context) { _ in
            guard let events = context.controller.events, let row = events.session(id) else { return noSession }
            context.controller.upgrades.sessionMeta.setMuted(body.muted, for: row.id)
            events.liveChanged()
            return HTTPResponse(status: 204)
        }
    }

    // MARK: - #10 Environment Doctor

    @Sendable static func runDoctor(_ context: Context) async -> HTTPResponse {
        await onMain(context) { store in
            json(200, EnvironmentDoctor.run(store: store))
        }
    }
}
