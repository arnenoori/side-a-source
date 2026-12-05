import Foundation
import SideACore
import SideAProtocol

extension Hosting.Agent {
    init?(provider: AgentProvider) {
        switch provider {
        case .claude: self = .claude
        case .codex: self = .codex
        case .antigravity: self = .antigravity
        case .custom, .unknown: return nil
        }
    }

    var provider: AgentProvider {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }
}

extension HostedSessions {
    nonisolated static func validateProviderStart(_ request: Start) throws {
        guard request.agent == .antigravity else { return }
        if case .fork = request.mode, !Hosting.supportsFork(request.agent) {
            throw HostedError.refused("Antigravity sessions can’t be forked. Choose Resume.")
        }
        if !request.images.isEmpty { throw HostedError.refused("Start Antigravity without image attachments.") }
    }

    nonisolated static func launchSeat(_ request: Start) -> (command: String, account: String)? {
        switch request.agent {
        case .claude: nil
        case .codex: request.codexAccount.map { ("codex-env", $0) }
        case .antigravity: request.antigravityAccount.map { ("antigravity-env", $0) }
        }
    }

    nonisolated static func launchPrompt(_ text: String, agent: Hosting.Agent) -> String {
        // The bridge adds the flag after reading this file, keeping the prompt out of the launcher's argv.
        Hosting.promptFlags(agent, prompt: text).last ?? text
    }

    static func resumeCommand(_ agent: Hosting.Agent, id: String, fork: Bool = false) -> String {
        let mode: Hosting.Mode = fork ? .fork(id) : .resume(id)
        let arguments = Hosting.arguments(agent, mode).map { $0 == id && !IDs.safe(id) ? Shell.quote($0) : $0 }
        return ([agent.executableName] + arguments).joined(separator: " ")
    }
}

extension AccountStore {
    func antigravityAccountID(_ session: LiveSession) -> String? {
        guard session.provider == .antigravity, let environment = ProcessEnvironment.read(pid: pid_t(session.pid)) else { return nil }
        return antigravityAccountID(home: environment["GEMINI_HOME"])
    }

    func antigravityAccountID(home: String?) -> String? {
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
        guard let home, home != defaultHome else { return activeIDs[.antigravity] }
        guard let account = config.accounts.first(where: {
            $0.provider == .antigravity && antigravityHome(for: $0.id).path == home
        }) else { return nil }
        return account.id
    }

    func antigravityHome(for account: String) -> URL {
        root.appendingPathComponent("profiles", isDirectory: true).appendingPathComponent(account, isDirectory: true)
    }
}

extension Moves {
    nonisolated static func supportsMove(_ provider: AgentProvider) -> Bool {
        switch provider {
        case .claude, .codex: true
        case .antigravity, .custom, .unknown: false
        }
    }
}
