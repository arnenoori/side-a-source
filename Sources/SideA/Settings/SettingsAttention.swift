import SideACore
import SideAProtocol
import SwiftUI

/// Something in Settings that needs the person. The sidebar's badges count these, and each pane shows its own from the
/// same list, so a badge and the row it stands for can't disagree.
enum SettingsIssue: Hashable {
    /// An account to sign in to again; its row offers Sign In.
    case signIn(String)
    /// Autopilot is on but can't move Terminal to another account.
    case switchInTerminal
    /// Pool mode is on and couldn't start, a request through it was refused, or its helper is switched off in Login Items.
    case pool
    /// Python, or the command line tool of an agent with accounts here, isn't installed.
    case tools
    /// Remote is on but an iPhone can't reach this Mac: its key, the network, the port, the paired devices or the firewall.
    case iPhoneOutOfReach
    /// Remote is on and this Mac can fall asleep, which takes it out of the iPhone's reach.
    case macCanSleep
    /// Keep awake has an error, or its helper waits for approval in Login Items.
    case keepAwake

    var tab: SettingsTab {
        switch self {
        case .signIn: .accounts
        case .switchInTerminal: .autopilot
        case .pool: .pool
        case .tools: .terminal
        case .iPhoneOutOfReach, .macCanSleep: .iphone
        case .keepAwake: .general
        }
    }
}

extension AccountStore {
    var settingsIssues: [SettingsIssue] {
        var issues = config.accounts.filter { rowAction(for: $0) == .signIn }.map { SettingsIssue.signIn($0.id) }
        if cantSwitchTerminal { issues.append(.switchInTerminal) }
        if poolNeedsYou { issues.append(.pool) }
        if toolsMissing { issues.append(.tools) }
        if remote.on {
            if remote.outOfReach { issues.append(.iPhoneOutOfReach) }
            if !keepAwake.settings.enabled { issues.append(.macCanSleep) }
        }
        if keepAwake.needsYou { issues.append(.keepAwake) }
        return issues
    }

    func settingsIssues(in tab: SettingsTab) -> Int { settingsIssues.filter { $0.tab == tab }.count }

    /// What Pool flags: a proxy that couldn't start, a refused request, another Mac's pool that didn't answer, or a helper
    /// macOS keeps from running.
    var poolNeedsYou: Bool {
        guard config.pool == true else { return false }
        if poolHelperBlocked { return true }
        if case .failed = poolRun { return true }
        return poolHealth.values.contains { $0.failing } || remotePool?.answered == false
    }

    /// Autopilot has an account to move Terminal to and no way to: one account needs no switch.
    var cantSwitchTerminal: Bool { config.smartMode && !shellSwitching && config.agentWithSpare != nil }

    var toolsMissing: Bool {
        guard !checkingDependencies, dependencies.claude.state != .checking else { return false }
        let used = Set(config.accounts.map(\.provider))
        return dependencies.python.state != .ready || used.contains { dependencies.agent($0).state != .ready }
    }
}

extension RemoteController {
    /// The states the iPhone pane shows with a warning in place of the pairing button, and the firewall's.
    var outOfReach: Bool {
        guard on else { return false }
        switch pairReadiness {
        case .keyBroken, .noNetwork, .cantListen, .devicesUnreadable: return true
        case .ready, .starting, .keyWaiting: return reach.firewall == .asks || reach.way == .unreachable
        }
    }
}

extension KeepAwakeController {
    /// General's footer shows the error; the helper's row asks for approval or offers Turn On.
    var needsYou: Bool { error != nil || (settings.lidClosed && (helper == .needsApproval || helper == .off)) }
}
