import SideAProtocol

struct RemoteProvider: Hashable {
    let agent: AgentProvider
    let id: String

    init(_ agent: AgentProvider, _ providerID: String? = nil) {
        self.agent = agent
        id = providerID ?? agent.rawValue
    }

    var instanceID: String? { agent == .custom || id != agent.rawValue ? id : nil }
    var preferenceKey: String { instanceID.map { "\(agent.rawValue):\($0)" } ?? agent.rawValue }

    init?(preferenceKey: String) {
        let parts = preferenceKey.split(separator: ":", maxSplits: 1)
        guard let raw = parts.first, let agent = AgentProvider(rawValue: String(raw)) else { return nil }
        self.init(agent, parts.dropFirst().first.map(String.init))
    }

    func accounts(in accounts: [RemoteAccount]) -> [RemoteAccount] {
        accounts.filter { Self($0.provider, $0.providerID) == self }
    }
}

extension AgentProvider {
    /// Operations backed by Claude Code and Codex's terminal and account integrations.
    var supportsLegacyActions: Bool {
        switch self {
        case .claude, .codex: true
        case .antigravity, .custom, .unknown: false
        }
    }

    var photosUnavailable: String { "Photos aren't supported in \(title) sessions." }
}

extension MacTools {
    struct LaunchProvider: Identifiable {
        let id: RemoteProvider
        let name: String
        let installed: Bool
    }

    var launchProviders: [LaunchProvider] {
        let builtIn = AgentProvider.allCases.filter { agent in
            agent.supportsLegacyActions || self.agent(agent)?.installed == true
        }.map { agent in
            LaunchProvider(id: RemoteProvider(agent), name: agent.title, installed: self.agent(agent)?.installed ?? (options == nil))
        }
        guard can(.providers), let descriptors = options?.providers else { return builtIn }
        let configured = descriptors.compactMap { descriptor -> LaunchProvider? in
            let agent: AgentProvider
            switch descriptor.driver {
            case "claude": agent = .claude
            case "codex": agent = .codex
            case "antigravity": agent = .antigravity
            case "acp", "acp-registry", "custom": agent = .custom
            default: return nil
            }
            return LaunchProvider(id: RemoteProvider(agent, descriptor.id), name: descriptor.name, installed: descriptor.installed)
        }
        return configured + builtIn.filter { item in
            !configured.contains { $0.id == item.id }
        }
    }

    func providerName(_ provider: RemoteProvider) -> String {
        launchProviders.first { $0.id == provider }?.name ?? provider.agent.title
    }

    func canAttach(to agent: AgentProvider) -> Bool { can(.uploads) && agent.supportsLegacyActions }

    func launchRequest(_ start: StartHosted) throws -> StartHosted {
        guard start.agent != .unknown else { throw ToolError.unknownAgent }
        if start.fork, !start.agent.supportsLegacyActions {
            throw ToolError.unsupported("\(start.agent.title) doesn't support forking.")
        }
        if !start.attachments.isEmpty, !start.agent.supportsLegacyActions {
            throw ToolError.unsupported(start.agent.photosUnavailable)
        }
        let provider = RemoteProvider(start.agent, start.providerID)
        if !can(.providers), provider.instanceID != nil || start.agent == .custom {
            throw ToolError.unsupported("This computer doesn't support selecting a provider instance.")
        }
        if start.agent == .custom, start.providerID == nil {
            throw ToolError.unsupported("Choose a custom provider before starting the session.")
        }
        return StartHosted(cwd: start.cwd, agent: start.agent, model: start.model, effort: start.effort, worktree: start.worktree,
                           accountID: start.accountID, prompt: start.prompt, attachments: start.attachments, resume: start.resume, fork: start.fork,
                           providerID: can(.providers) ? provider.id : nil, permissionMode: start.permissionMode, openOnMac: start.openOnMac,
                           baseBranch: can(.hostedBaseBranch) ? start.baseBranch : nil)
    }
}
