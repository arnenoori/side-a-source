import Foundation
import SideAProtocol

/// The New Session sheet's last start on one computer, with the model and effort last started with each agent. No
/// account: a pin brought back into a new sheet would override the account in use, which may have been swapped since.
struct NewSessionPrefs: Codable, Equatable {
    struct PerAgent: Codable, Equatable {
        var modelID: String?
        var effort: Effort?

        init(modelID: String? = nil, effort: Effort? = nil) { self.modelID = modelID; self.effort = effort }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            modelID = try? values.decode(String.self, forKey: .modelID)
            effort = try? values.decode(Effort.self, forKey: .effort)
        }
    }

    var agent: AgentProvider?
    var providerID: String?
    var worktree = false
    /// Keyed by provider, with the legacy agent key for built-in defaults.
    var agents: [String: PerAgent] = [:]

    init(agent: AgentProvider? = nil, worktree: Bool = false, agents: [String: PerAgent] = [:]) {
        self.agent = agent; self.worktree = worktree; self.agents = agents
    }

    /// A start just made: its agent and worktree choice lead, and its model and effort become that agent's. The other
    /// agent's stay as they were.
    mutating func record(agent: AgentProvider, modelID: String?, effort: Effort?, worktree: Bool, providerID: String? = nil) {
        self.agent = agent
        let provider = RemoteProvider(agent, providerID)
        self.providerID = provider.instanceID
        self.worktree = worktree
        agents[provider.preferenceKey] = PerAgent(modelID: modelID, effort: effort)
    }

    private enum CodingKeys: String, CodingKey { case agent, providerID, worktree, agents, modelID, effort }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        agent = try? values.decode(AgentProvider.self, forKey: .agent)
        providerID = try? values.decode(String.self, forKey: .providerID)
        worktree = (try? values.decode(Bool.self, forKey: .worktree)) ?? false
        agents = (try? values.decode([String: PerAgent].self, forKey: .agents)) ?? [:]
        // A record from before choices were kept per agent holds one model and effort, the ones of the agent it names.
        if !values.contains(.agents), let agent {
            agents[agent.rawValue] = PerAgent(modelID: try? values.decode(String.self, forKey: .modelID),
                                              effort: try? values.decode(Effort.self, forKey: .effort))
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(agent, forKey: .agent)
        try values.encodeIfPresent(providerID, forKey: .providerID)
        try values.encode(worktree, forKey: .worktree)
        try values.encode(agents, forKey: .agents)
    }
}

struct ListPrefs: Codable, Equatable {
    var groupBy = GroupBy.project
    var sortBy = SortBy.newest
    var idleExpanded = false

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        groupBy = (try? values.decode(GroupBy.self, forKey: .groupBy)) ?? .project
        sortBy = (try? values.decode(SortBy.self, forKey: .sortBy)) ?? .newest
        idleExpanded = (try? values.decode(Bool.self, forKey: .idleExpanded)) ?? false
    }
}

enum SortBy: String, CaseIterable, Identifiable, Codable {
    case newest, name, project
    var id: String { rawValue }
    var title: String {
        switch self {
        case .newest: "Newest First"
        case .name: "Name"
        case .project: "Project"
        }
    }
}

enum ListPrefsStore {
    static let shownKey = "sessions.shownMac"
    static let legacyGroupBy = "sessions.groupBy", legacyIdle = "sessions.showIdle"

    static func key(mac: String) -> String { "sessions.list.\(mac)" }

    static func load(mac: String, in defaults: UserDefaults = .standard) -> ListPrefs {
        if let data = defaults.data(forKey: key(mac: mac)), let prefs = try? JSONDecoder().decode(ListPrefs.self, from: data) { return prefs }
        var prefs = ListPrefs()
        prefs.groupBy = defaults.string(forKey: legacyGroupBy).flatMap(GroupBy.init) ?? .project
        prefs.idleExpanded = defaults.bool(forKey: legacyIdle)
        return prefs
    }

    static func save(_ prefs: ListPrefs, mac: String, in defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        defaults.set(data, forKey: key(mac: mac))
    }

    static func shown(in defaults: UserDefaults = .standard) -> String? { defaults.string(forKey: shownKey) }

    static func setShown(_ macID: String?, in defaults: UserDefaults = .standard) { defaults.set(macID, forKey: shownKey) }

    static let openKey = "sessions.splitOpen"

    static func open(in defaults: UserDefaults = .standard) -> (mac: String, session: String)? {
        guard let pair = defaults.stringArray(forKey: openKey), pair.count == 2 else { return nil }
        return (pair[0], pair[1])
    }

    static func setOpen(_ open: (mac: String, session: String)?, in defaults: UserDefaults = .standard) {
        if let open { defaults.set([open.mac, open.session], forKey: openKey) } else { defaults.removeObject(forKey: openKey) }
    }

    static func newSessionKey(mac: String) -> String { "newSession.choices.\(mac)" }

    static func newSession(mac: String, in defaults: UserDefaults = .standard) -> NewSessionPrefs? {
        defaults.data(forKey: newSessionKey(mac: mac)).flatMap { try? JSONDecoder().decode(NewSessionPrefs.self, from: $0) }
    }

    static func setNewSession(_ prefs: NewSessionPrefs, mac: String, in defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        defaults.set(data, forKey: newSessionKey(mac: mac))
    }

    static func recordNewSession(agent: AgentProvider, modelID: String?, effort: Effort?, worktree: Bool, mac: String, providerID: String? = nil,
                                 in defaults: UserDefaults = .standard) {
        var prefs = newSession(mac: mac, in: defaults) ?? NewSessionPrefs()
        prefs.record(agent: agent, modelID: modelID, effort: effort, worktree: worktree, providerID: providerID)
        setNewSession(prefs, mac: mac, in: defaults)
    }

    static let lastHostKey = "newSession.lastHost"

    static func lastHost(in defaults: UserDefaults = .standard) -> String? { defaults.string(forKey: lastHostKey) }

    static func setLastHost(_ macID: String, in defaults: UserDefaults = .standard) { defaults.set(macID, forKey: lastHostKey) }

    static func forget(mac: String, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(mac: mac))
        defaults.removeObject(forKey: newSessionKey(mac: mac))
        if shown(in: defaults) == mac { setShown(nil, in: defaults) }
        if lastHost(in: defaults) == mac { defaults.removeObject(forKey: lastHostKey) }
        if open(in: defaults)?.mac == mac { setOpen(nil, in: defaults) }
    }
}
