import SideAProtocol

/// One agent's model, effort and account in the New Session sheet.
struct AgentChoice: Equatable {
    var modelID: String?
    var effort: Effort?
    var accountID: String?
}

/// What the New Session sheet has chosen apart from the folder and the prompt. Model, effort and account are held per
/// agent, since one agent's models and logins mean nothing to the other: switching agents and back finds them as they were.
struct NewSessionChoices: Equatable {
    var agent: AgentProvider = .claude
    var worktree = false
    var perAgent: [AgentProvider: AgentChoice] = [:]

    var current: AgentChoice {
        get { perAgent[agent] ?? AgentChoice() }
        set { perAgent[agent] = newValue }
    }

    /// What the sheet holds once it is on a computer, before that computer has said what it offers, so nothing chosen
    /// while it answers is overwritten. On opening, the agent is the one last started there; after switching computers
    /// it stays as chosen. Models, efforts and the worktree choice follow the computer, whose models they are. An
    /// account never comes back from a saved start: a pin made then would override the account swapped to since.
    /// `agents` is what the computer last said about its agents, empty when it hasn't yet.
    static func seeded(_ saved: NewSessionPrefs?, opening: Bool, agent: AgentProvider, agents: [AgentOptions]) -> Self {
        var choices = Self(agent: agent, worktree: saved?.worktree ?? false)
        if opening, let remembered = saved?.agent, !lacks(remembered, agents) { choices.agent = remembered }
        choices.agent = available(choices.agent, among: agents)
        for (key, kept) in saved?.agents ?? [:] {
            guard let agent = AgentProvider(rawValue: key) else { continue }
            choices.perAgent[agent] = AgentChoice(modelID: kept.modelID, effort: kept.effort)
        }
        return choices
    }

    /// The agent to show: the one chosen, unless the computer is known to lack it and has another.
    static func available(_ agent: AgentProvider, among agents: [AgentOptions]) -> AgentProvider {
        guard lacks(agent, agents) else { return agent }
        return AgentProvider.allCases.first { provider in agents.contains { $0.agent == provider && $0.installed } } ?? agent
    }

    private static func lacks(_ agent: AgentProvider, _ agents: [AgentOptions]) -> Bool {
        agents.contains { $0.agent == agent && !$0.installed }
    }

    /// The current agent's choice as the computer can take it: a model it doesn't offer, an effort that model doesn't
    /// take or an account that isn't signed in goes back to the default. With `models` nil, before the computer has
    /// answered, no model or effort is dropped. The other agent's choice is left for when it is picked again.
    func offered(models: [ModelOption]?, accounts: [String]) -> Self {
        var choices = self
        let choice = current
        if let models {
            let model = models.first { $0.id == choice.modelID }
            if choice.modelID != nil, model == nil { choices.current.modelID = nil }
            if let effort = choice.effort, model?.efforts.contains(effort) != true { choices.current.effort = nil }
        }
        if let id = choice.accountID, !accounts.contains(id) { choices.current.accountID = nil }
        return choices
    }
}
