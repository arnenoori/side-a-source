import Foundation
import Observation
import SideACore
import SideAProtocol

// How a running session's chips change it: one change at a time from this window, each through
// `SessionCommands.settings`, which takes one at a time from anywhere; and, for a session Side A doesn't host, the
// move into Side A's terminal that lets its settings change at all.

/// Settings changes on their way to running sessions, by session key. One at a time for each: Codex fills what a change
/// leaves out from the settings it last reported, so a mode sent before a model change is confirmed carries the old
/// model back and undoes it.
@MainActor @Observable
final class SettingsChanges {
    struct NextTurn: Equatable {
        let change: SettingsChange
        /// The turn it was made in: the change reaches the one after.
        let turn: String?
    }

    private(set) var pending: [SessionKey: SettingsChange] = [:]
    private(set) var nextTurn: [SessionKey: NextTurn] = [:]
    /// Sessions on their way into Side A's terminal, where their settings can change.
    var continuing: Set<SessionKey> = []

    func begin(_ key: SessionKey, _ change: SettingsChange) -> Bool {
        guard pending[key] == nil else { return false }
        pending[key] = change
        return true
    }

    func end(_ key: SessionKey, nextTurn applied: NextTurn?) {
        pending[key] = nil
        guard let applied else { return }
        let earlier = nextTurn[key].flatMap { $0.turn == applied.turn ? $0.change : nil }
        let change = applied.change
        nextTurn[key] = NextTurn(change: SettingsChange(model: change.model ?? earlier?.model, effort: change.effort ?? earlier?.effort,
                                                        mode: change.mode ?? earlier?.mode, fast: change.fast ?? earlier?.fast), turn: applied.turn)
    }

    /// What still waits for the session's next turn: nothing once a turn after the one it was made in has begun.
    func waiting(_ key: SessionKey, turn: String?) -> SettingsChange? {
        guard let note = nextTurn[key], note.turn == turn else { return nil }
        return note.change
    }
}

extension SessionStore {
    /// Sends a settings change to a running session. While one is on its way no other is sent, and false says so.
    @discardableResult
    func changeSettings(_ live: LiveSession, _ change: SettingsChange, turn: String?) -> Bool {
        let key = WireBuilders.key(live)
        let changes = desk.settings
        guard changes.begin(key, change) else { return false }
        let commands = SessionCommands(store: store)
        Task {
            do throws(SessionCommands.Failure) {
                let result = try await commands.settings(key, change)
                changes.end(key, nextTurn: result.nextTurn ? .init(change: change, turn: turn) : nil)
                Sounds.play(.tick)
            } catch {
                changes.end(key, nextTurn: nil)
                self.error = error.macMessage
            }
        }
        return true
    }

    /// Quits a session Side A doesn't host where it runs and resumes it in Side A's terminal, in a new tab, as
    /// Continue on Phone does: there its model, effort and mode can change.
    func continueInSideA(_ live: LiveSession) {
        let key = WireBuilders.key(live)
        guard desk.settings.continuing.insert(key).inserted else { return }
        let app = resumeTerminal
        Task {
            defer { desk.settings.continuing.remove(key) }
            do {
                let name = try await store.continueInSideA(live)
                Sounds.play(.spinUp)
                attach(name, cwd: live.cwd, in: app)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

extension AccountStore {
    /// The phone's Continue on Phone and the Mac's Continue in Side A: the session's transcript and registry entry are
    /// found where the session list reads them, and a Codex process's account from its environment.
    func continueInSideA(_ live: LiveSession) async throws -> String {
        let home = sessions.transcriptSource?.home ?? FileManager.default.homeDirectoryForCurrentUser
        let transcript = live.provider == .claude ? live.sessionID.flatMap { RemoteRoutes.claudeTranscript($0, home: home) } : nil
        return try await hosted.continueHere(live, transcript: transcript, registry: home.appendingPathComponent(".claude/sessions")) { environment in
            self.accountID(codexHome: ProcessEnvironment.codexHome(environment, root: self.root.path, home: home.path))
        }
    }
}

/// What a running session can be set to, as its chips offer it.
enum SessionOptions {
    /// Its models, with the one it runs on first where the list lacks it.
    static func models(_ listed: [ModelOption], current: String?, agent: AgentProvider) -> [ModelOption] {
        guard let current, !current.isEmpty, !listed.contains(where: { $0.id == current }) else { return listed }
        let efforts = agent == .claude ? RemoteOptions.claudeEfforts(current) : []
        return [ModelOption(id: current, title: ModelName.short(current), agent: agent, efforts: efforts)] + listed
    }

    /// The levels it can be set to on `model`. A running Claude takes only its `/effort` slider's: auto is for a start.
    static func efforts(_ agent: AgentProvider, models: [ModelOption], model: String?) -> [Effort] {
        let listed = models.first { $0.id == model }?.efforts ?? []
        let efforts = listed.isEmpty && agent == .claude ? RemoteOptions.claudeEfforts(model ?? "") : listed
        return agent == .claude ? efforts.filter { Hosting.claudeEfforts.contains($0.rawValue) } : efforts
    }

    /// The effort to send with a new model: none while the one it runs with still fits, or where the model's own
    /// default isn't a level the session can be set to (the agent then picks); otherwise that default.
    static func clamp(_ effort: Effort?, to option: ModelOption, agent: AgentProvider) -> Effort? {
        guard let effort else { return nil }
        let fits = efforts(agent, models: [option], model: option.id)
        guard !fits.isEmpty, !fits.contains(effort) else { return nil }
        return option.defaultEffort.flatMap { fits.contains($0) ? $0 : nil }
    }

    /// The modes it can be switched to, and the one it is in where that isn't one to pick (Codex's Approve for me).
    static func modes(_ agent: AgentProvider, current: PermissionMode?) -> [PermissionMode] {
        let modes: [PermissionMode] = agent == .codex ? CodexAppServer.modes.map(PermissionMode.init(rawValue:))
            : [.default, .acceptEdits, .plan, .auto, .bypassPermissions]
        guard let current, !modes.contains(current) else { return modes }
        return modes + [current]
    }
}

extension SessionCommands {
    /// Sessions with a settings change under way, and the changes waiting behind each.
    @MainActor private static var settling: [SessionKey: [CheckedContinuation<Void, Never>]] = [:]

    /// Waits for the session's settings change under way, if any. Codex fills what a change leaves out from the
    /// settings it last reported, so a phone's change and this Mac's at the same moment could each undo the other.
    @MainActor static func settle(_ key: SessionKey) async {
        if settling[key] == nil { settling[key] = []; return }
        await withCheckedContinuation { settling[key, default: []].append($0) }
    }

    @MainActor static func settled(_ key: SessionKey) {
        guard var waiting = settling[key], !waiting.isEmpty else { settling[key] = nil; return }
        let next = waiting.removeFirst()
        settling[key] = waiting
        next.resume()
    }

    /// How many changes wait behind the one under way; nil when none is.
    @MainActor static func waiting(_ key: SessionKey) -> Int? { settling[key]?.count }
}
