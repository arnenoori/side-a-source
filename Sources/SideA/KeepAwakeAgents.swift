import Foundation
import SideACore

/// The agents at work, for Keep Awake. Claude Code's registry can say "busy" long after a turn ended, and of a session
/// stopped with Control-Z, so a session it calls busy counts only while the bridge's latest live list agrees. Each
/// count with one busy asks the bridge again; its answer stands for the counts after it.
@MainActor
final class WorkingAgents {
    /// "shell": the turn ended with a background job still running, which writes no transcript but is work.
    static let atWork: Set<String> = ["busy", "shell"]
    /// About two counts, so one slow or missed answer doesn't fall back to the registry alone.
    static let answerStands: TimeInterval = 75

    private let home: URL
    private let root: String
    private let live: @MainActor () async -> [LiveSession]?
    private var working: Set<Int> = []
    private var answeredAt = Date.distantPast
    private var asking: Task<Void, Never>?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, root: String, live: @escaping @MainActor () async -> [LiveSession]?) {
        self.home = home; self.root = root; self.live = live
    }

    func count(now: Date = Date()) -> Int {
        let busy = AgentActivity.claudeAtWork(registry: home.appendingPathComponent(".claude/sessions"),
                                              projects: home.appendingPathComponent(".claude/projects"), excluding: root, now: now)
        if !busy.isEmpty { ask() }
        // With no recent answer (no Python, say), the registry alone decides.
        let claude = Date().timeIntervalSince(answeredAt) < Self.answerStands ? busy.filter(working.contains).count : busy.count
        return claude + AgentActivity.codexWorking(sessions: home.appendingPathComponent(".codex/sessions"), now: now)
    }

    private func ask() {
        guard asking == nil else { return }
        let live = live
        asking = Task { [weak self] in
            let sessions = await live()
            self?.answered(sessions)
        }
    }

    private func answered(_ sessions: [LiveSession]?) {
        asking = nil
        guard let sessions else { return }
        working = Set(sessions.filter { Self.atWork.contains($0.status) }.map(\.pid))
        answeredAt = Date()
    }
}

extension SessionStore {
    /// The live list as the bridge reconciles it: from the bridge the Sessions window or Remote keeps running, or from a
    /// run of its own when neither does.
    func reconciledLive() async -> [LiveSession]? {
        if let live = await freshLive() { return live }
        struct Live: Decodable { let sessions: [LiveSession] }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(Live.self, from: try await store.bridgeOutput(["sessions", "live"], timeout: 30, priority: .utility)).sessions
        } catch {
            return nil
        }
    }
}
