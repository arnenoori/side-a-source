import Foundation
import SideACore
import SideAProtocol

extension AccountStore {
    var providers: ProvidersController { settingsState.providers(root: root, demo: isDemo) }

    func providerDependency(_ agent: AgentProvider) -> Dependency {
        if isDemo, testBridge == nil, let version = Self.demoVersions[agent] {
            return Dependency(name: agent.cliName, version: version, state: .ready)
        }
        let dependency = dependencies.agent(agent)
        if let command = providers.instance(agent.rawValue)?.command {
            let path = ProvidersController.executable(command, environment: ProvidersController.environment)?.path
            if path == nil || path != dependency.path { return Dependency(name: agent.cliName, state: .missing) }
        }
        return dependency
    }

    var providerCommands: [AgentProvider: String] {
        Dictionary(uniqueKeysWithValues: AgentProvider.allCases.compactMap { agent in
            providers.instance(agent.rawValue)?.command.map { (agent, $0) }
        })
    }

    var providerDescriptors: [ProviderDescriptor] {
        providers.instances.map { instance in
            let agent = ProvidersController.agent(for: instance.id)
            let dependency = agent.map(providerDependency)
            let acp = [.acp, .acpRegistry, .antigravity].contains(instance.driver)
            var version = dependency?.version
            if case .success(let tested, _) = providers.probes[instance.id] { version = tested ?? version }
            let installed = dependency.map { $0.state == .ready } ?? providers.isExecutable(instance)
            return ProviderDescriptor(id: instance.id, driver: instance.driver.rawValue, name: instance.displayName,
                                      accentHex: instance.accentHex, installed: instance.enabled && installed,
                                      signedIn: agent.map { SessionCommands.signedIn(self, $0) }, version: version,
                                      supportsACP: acp, supportsUsage: agent != nil || instance.usageProbe != nil)
        }
    }

    static let demoVersions: [AgentProvider: String] = [.claude: "2.1.302", .codex: "0.163.0", .antigravity: "1.5.24"]

    func seedDemoAntigravity(now: Double) {
        let account = Account(id: "demo-antigravity", name: "Personal", email: "gemini@example.com", ready: true, provider: .antigravity)
        config.accounts.append(account)
        activeIDs[.antigravity] = account.id
        let samples: [(String, String, Double, Double)] = [
            ("gemini-5h", "Gemini 5h", 36, 9_600), ("gemini-weekly", "Gemini Weekly", 24, 380_000),
            ("claude-gpt-5h", "Claude/GPT 5h", 52, 11_400), ("claude-gpt-weekly", "Claude/GPT Weekly", 41, 410_000),
            ("five_hour", "5-hour", 52, 11_400), ("seven_day", "Weekly", 41, 410_000),
        ]
        usage[account.id] = AccountUsage(windows: samples.map { UsageWindow(id: $0.0, label: $0.1, percent: $0.2, resetsAt: now + $0.3) })
        readAt[account.id] = Date(timeIntervalSince1970: now)
    }

    func providerForBridgeAccount(_ args: [String]) -> AgentProvider? {
        guard args.count > 1, ["usage", "status", "adopt", "login", "logout", "activate", "renew", "prime", "forget"].contains(args[0]) else { return nil }
        return config.accounts.first { $0.id == args[1] }?.provider
    }
}

extension ProvidersController {
    func isExecutable(_ provider: ProviderInstance) -> Bool {
        if isDemo { return true }
        guard let command = provider.command else { return false }
        return Self.executable(command, environment: Self.environment) != nil
    }
}

extension AccountStore {
    /// The account `agy` is signed in to on this Mac, or its email while the library doesn't have it.
    var antigravityMacLogin: (account: String?, email: String?) {
        if isDemo && testBridge == nil { return (activeIDs[.antigravity], nil) }
        guard !antigravityEmail.isEmpty, isInstalled(.antigravity) else { return (nil, nil) }
        let known = config.accounts.first { $0.provider == .antigravity && $0.ready && $0.email.caseInsensitiveCompare(antigravityEmail) == .orderedSame }
        return (known?.id, known == nil ? antigravityEmail : nil)
    }

    /// Asks the bridge who `agy` is signed in as. On its own, not with the other logins: `agy` takes seconds to say, and
    /// Autopilot waits for those.
    func refreshAntigravityLogin() async {
        // Kicks can run a tick every few seconds.
        guard isInstalled(.antigravity), Date().timeIntervalSince(antigravityAskedAt) > 45 else { return }
        antigravityAskedAt = Date()
        struct Login: Decodable { let email: String }
        // A failed look says nothing about who is signed in: the last answer stays.
        guard let data = try? await bridgeOutput(["antigravity-login"]), let login = try? JSONDecoder().decode(Login.self, from: data) else { return }
        let before = activeIDs[.antigravity]
        antigravityEmail = login.email
        noteAntigravityLogin()
        // Signed back in to an account whose reads had failed: they work again now.
        if let id = activeIDs[.antigravity], id != before, perAccount[id]?.failing == true { await readAgain(id) }
        takeMacLogins()
    }

    func noteAntigravityLogin() {
        let login = antigravityMacLogin
        activeIDs[.antigravity] = login.account
        unknownLogins[.antigravity] = login.email
    }
}

extension AccountStore {
    nonisolated static func supportsLoginSwitching(_ provider: AgentProvider) -> Bool { provider == .claude || provider == .codex }

    func shouldActivate(_ account: Account) throws -> Bool {
        guard Self.supportsLoginSwitching(account.provider) else { throw ProviderIssue("Choose this account when starting a session.") }
        return !isActive(account)
    }

    func isClaudeAccount(_ id: String) -> Bool { config.accounts.contains { $0.id == id && $0.provider == .claude } }

    func shouldReadUsage(_ id: String) -> Bool {
        guard let provider = config.accounts.first(where: { $0.id == id })?.provider else { return true }
        if provider == .antigravity { return !isDemo || testBridge != nil }
        return Self.supportsLoginSwitching(provider)
    }

    func lockAccountActions(_ account: Account) -> Bool { account.provider != .antigravity && isActive(account) }

    func clearAntigravityLogin(_ id: String) {
        if activeIDs[.antigravity] == id { activeIDs[.antigravity] = nil }
    }
}

extension AccountUsage {
    func displayWindows(for provider: AgentProvider) -> [UsageWindow] {
        let groups = windows.filter { $0.id != "five_hour" && $0.id != "seven_day" }
        if provider == .antigravity, !groups.isEmpty { return groups }
        return [fiveHour, weekly].compactMap { $0 } + modelLimits
    }
}
