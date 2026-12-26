import AppKit
import SideACore
import SideAProtocol
import SwiftUI

/// Whether Side A may answer an agent's requests is its hook in the agent's own settings, put there and taken out by one
/// switch. Where a request shows is a separate matter: the Sessions window, the notch, a phone, a banner. So turning the
/// notch off or removing a phone leaves the hook, and the Sessions window goes on answering.
extension Island {
    var connected: Bool { installed.values.contains(true) }

    /// The app the terminal of a request, or of a session that finished, is in, when Side A can tell.
    func hostName(pid: Int?) -> String? {
        guard let pid, let sessions = store?.sessions else { return nil }
        if let live = sessions.live.first(where: { $0.pid == pid }) { return sessions.hostName(live) }
        return TerminalFocus.cachedHost(pid: pid, started: nil)?.app
    }

    /// Where a person could see a request now, banners aside: macOS is asked about those each time.
    private var shown: Bool { isOn() || store?.sessionsOpen == true && !SessionsWindow.minimized || store?.remote.active == true }

    /// Codex, Antigravity, an automated run and a Claude subagent ask nowhere else until the hook returns, so a request nobody can see
    /// here goes back to them at once. Called as one arrives, and when the notch, the window, the last phone or the banners go.
    func handBackUnseen() {
        guard !shown, pending.contains(where: holdsItsAgent) else { return }
        Task {
            guard await !bannersShow(), !shown else { return }
            for item in pending where holdsItsAgent(item) { answer(.terminal, item.id, quietly: true, by: .handedBack) }
        }
    }

    /// A hosted session with no tab open would ask where nobody looks either; it waits for the window to open.
    private func holdsItsAgent(_ item: Pending) -> Bool {
        // Its hook holds every tool call for half a minute, hosted or not.
        if item.request.agent == .antigravity { return true }
        guard item.handBackAt != nil else { return false }
        guard !item.request.headless, let store else { return true }
        let hosted = item.request.hosted ?? store.sessions.live.first { $0.sessionID != nil && $0.sessionID == item.request.sessionID }?.hosted
        return hosted.map { store.hosted.macClients[$0] != nil } ?? true
    }
}

/// Why an agent's settings file couldn't be changed, and the file when a person has to unlock it.
struct ConnectionProblem: Equatable {
    let message: String
    var file: URL?

    init(_ agent: IslandAgent, _ error: any Error, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let file = Self.settings(agent, home: home)
        let real = file.resolvingSymlinksInPath()
        let files = FileManager.default
        let writable = files.isWritableFile(atPath: real.deletingLastPathComponent().path)
            && (!files.fileExists(atPath: real.path) || files.isWritableFile(atPath: real.path))
        guard !writable, files.fileExists(atPath: real.deletingLastPathComponent().path) else {
            message = error.localizedDescription
            return
        }
        message = "Side A couldn't change \((file.path as NSString).abbreviatingWithTildeInPath). Check that the file isn't locked."
        self.file = files.fileExists(atPath: file.path) ? file : file.deletingLastPathComponent()
    }

    static func settings(_ agent: IslandAgent, home: URL) -> URL {
        switch agent {
        case .claude: home.appendingPathComponent(".claude/settings.json")
        case .codex:
            (ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex"))
                .appendingPathComponent("hooks.json")
        case .antigravity: home.appendingPathComponent(".gemini/config/hooks.json")
        }
    }

    @MainActor func show() {
        if let file { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }
}

extension AccountStore {
    /// An agent that isn't on this Mac has no switch, unless its hook is still there to be taken out.
    func offersAnswers(_ agent: IslandAgent) -> Bool { island.installed[agent] == true || isInstalled(agent.provider) }

    /// Puts Side A's hook in the agent's settings or takes it out. Only a switch or button someone pressed gets here.
    func connect(_ agent: IslandAgent, _ on: Bool = true) async -> ConnectionProblem? {
        do {
            try await changeIsland(agent, on ? "on" : "off")
            return nil
        } catch {
            return ConnectionProblem(agent, error)
        }
    }

    /// Save in a provider's Configure… sheet. `answers` is its switch, nil when nobody pressed it. The agent's settings file
    /// goes first: when it can't be changed, nothing else is saved either.
    func save(_ draft: ProviderEditorDraft, answers: Bool?) async throws -> ConnectionProblem? {
        let fields = try draft.configured()
        if let answers, let agent = IslandAgent(rawValue: fields.provider.id), answers != (island.installed[agent] == true) {
            if let problem = await connect(agent, answers) { return problem }
            Task { await readCodexMailTrust() }
        }
        if try providers.save(fields.provider, secretValues: fields.secrets) == .runtime { Task { await refreshDependencies() } }
        return nil
    }

    func changeIsland(_ agent: IslandAgent?, _ state: String) async throws {
        // The demo's hooks would point Claude Code and Codex at its temporary folder.
        guard !isDemo || testBridge != nil else {
            if state != "sync" { throw BridgeFailure(message: "The demo doesn't install hooks.") }
            return
        }
        let connecting = state == "on" ? agent.flatMap { island.installed[$0] == false ? $0 : nil } : nil
        let data = try await bridgeOutput(["island", state] + (agent.map { ["--agent", $0.rawValue] } ?? []))
        let states = try JSONDecoder().decode([String: Bool].self, from: data)
        island.installed.merge(Dictionary(uniqueKeysWithValues: states.compactMap { key, value in IslandAgent(rawValue: key).map { ($0, value) } })) { _, current in current }
        // What was asked before the hook was there stays in its terminal; the session says so.
        if let connecting { island.connectedAt[connecting] = Date().timeIntervalSince1970 }
        // It reads Claude Code's own list of sessions, so a request answered in the terminal leaves Side A.
        waitingNotifier.update()
    }
}

/// An agent's switch in Notch and iPhone, where it turns at once.
struct AnswerToggle: View {
    let store: AccountStore
    let agent: IslandAgent
    @State private var problem: ConnectionProblem?

    var body: some View {
        AnswerSwitch(store: store, agent: agent, on: Binding(
            get: { store.island.installed[agent] == true },
            set: { value in Task { problem = await store.connect(agent, value); await store.readCodexMailTrust() } }
        ), problem: problem)
    }
}

/// The switch itself. Its home is the agent's Configure… sheet in Providers, which turns it on Save.
struct AnswerSwitch: View {
    let store: AccountStore
    let agent: IslandAgent
    @Binding var on: Bool
    let problem: ConnectionProblem?

    var body: some View {
        Toggle(isOn: $on) {
            Text("Answer \(agent.title) in Side A")
            if let problem {
                Text(problem.message).foregroundStyle(.red)
            } else if agent == .codex, on, store.island.codexMail != "trusted" {
                Text(store.island.installed[.codex] == true ? "In Codex, type /hooks and approve Side A. Once is enough."
                                                            : "After you save, type /hooks in Codex and approve Side A. Once is enough.")
            }
        }
    }
}

extension SessionStore {
    enum Connection: Equatable {
        /// Side A isn't connected to the agent, so it can't take the answer.
        case missing(IslandAgent)
        /// Connected while this was already being asked: the next request is the first to come here.
        case next(IslandAgent)
    }

    /// What stands in for the answer buttons of a session that asks something Side A doesn't hold.
    func connection(_ live: LiveSession) -> Connection? {
        // The hooks bring permission requests, plans and Claude's questions. A Codex session is only ever listed as waiting
        // for a question of its own, and a dialog such as Claude's sign-in is no request.
        guard live.status.isWaiting, live.waitingFor != "dialog open",
              let agent = IslandAgent(rawValue: live.provider.rawValue), agent != .codex else { return nil }
        // Nil until the hooks have been read, so nothing flashes at launch.
        if store.island.installed[agent] == false { return .missing(agent) }
        guard let connected = store.island.connectedAt[agent] else { return nil }
        let asked = live.since.map { $0 > 1e11 ? $0 / 1000 : $0 } ?? 0
        return asked < connected ? .next(agent) : nil
    }

    func connect(_ agent: IslandAgent) async -> ConnectionProblem? {
        let problem = await store.connect(agent)
        if problem == nil { await store.readCodexMailTrust() }
        return problem
    }

    /// The app a session's terminal is in, for a sentence and for its button.
    func terminalName(_ live: LiveSession) -> String { hostName(live) ?? "the terminal" }
    func showTerminalTitle(_ live: LiveSession) -> String { "Show in \(hostName(live) ?? "Terminal")" }
}

struct ConnectPanel: View {
    let model: SessionStore
    let live: LiveSession
    let connection: SessionStore.Connection
    @State private var connecting = false
    @State private var problem: ConnectionProblem?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Beacon(tint: Ink.amber)
                Text(message).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
            if let problem { Text(problem.message).font(.system(size: 12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                if let problem, problem.file != nil { Button("Show in Finder") { problem.show() } }
                Button(model.showTerminalTitle(live)) { model.show(live) }
                if case .missing(let agent) = connection {
                    Button("Connect") { connect(agent) }.buttonStyle(.borderedProminent).disabled(connecting)
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.amber.opacity(0.05))
        .accessibilityElement(children: .contain)
    }

    private var message: String {
        switch connection {
        case .missing(let agent):
            "\(agent.provider.title) is asking something. Side A can answer here once it's connected to \(agent.title)."
        case .next:
            "Answer this one in \(model.terminalName(live)). The next ones show up here."
        }
    }

    private func connect(_ agent: IslandAgent) {
        connecting = true
        Task {
            problem = await model.connect(agent)
            connecting = false
        }
    }
}
