import SideACore
import SwiftUI

extension Configuration {
    func readyAccounts(_ provider: AgentProvider) -> [Account] { accounts.filter { $0.provider == provider && $0.ready } }

    /// The first agent with a second account to go on with when one is full.
    var agentWithSpare: AgentProvider? {
        AgentProvider.allCases.first { AccountStore.supportsLoginSwitching($0) && readyAccounts($0).count > 1 }
    }

    /// A library that already had a second account isn't asked about it, nor when one of the two signs in again.
    mutating func settleCarryOn() {
        if pool == nil, asksToCarryOn == nil, agentWithSpare != nil { asksToCarryOn = false }
    }

    /// A second account of one agent arrived. Loading a library that already had one is no arrival.
    func gainedSpare(since old: Configuration) -> Bool {
        !old.accounts.isEmpty && AgentProvider.allCases.contains {
            AccountStore.supportsLoginSwitching($0) && readyAccounts($0).count > 1 && old.readyAccounts($0).count < 2
        }
    }
}

/// What a second account brings up: whether sessions go on with it when the first is full. Until it's answered nothing
/// moves, and nothing Side A does reaches a terminal.
extension AccountStore {
    struct CarryOnQuestion: Equatable {
        let asksClaude: Bool
        let current: String
        /// Nil with more than one to go on with.
        let other: String?
        /// `claude`, `codex` or both: what would go through Side A.
        let commands: String
        let editsZshrc: Bool

        var title: String { "Carry on with \(other ?? "your other accounts") when \(current) is full?" }
        var yes: String { "Carry On with \(other ?? "the Others")" }
        static let no = "Just Show Me the Limits"
        var detail: String {
            "New \(commands) commands then go through Side A on this Mac\(editsZshrc ? ", by a line it adds to ~/.zshrc" : "")."
                + (asksClaude ? " Anthropic doesn't support this setup." : "")
        }
    }

    var carryOnQuestion: CarryOnQuestion? {
        guard config.asksToCarryOn == true, let provider = config.agentWithSpare else { return nil }
        let ready = config.readyAccounts(provider)
        let current = ready.first { isActive($0) } ?? ready[0]
        let others = ready.filter { $0.id != current.id }
        let agents = [AgentProvider.claude, .codex].filter { !config.readyAccounts($0).isEmpty }
        return CarryOnQuestion(asksClaude: agents.contains(.claude), current: current.name, other: others.count == 1 ? others[0].name : nil,
                               commands: agents.map(\.rawValue).joined(separator: " and "), editsZshrc: !shellSwitching)
    }

    /// Autopilot waits for the answer too: it would trade running sessions' logins with the new account.
    func askToCarryOn() {
        guard config.pool == nil, config.asksToCarryOn == nil, config.agentWithSpare != nil else { return }
        config.asksToCarryOn = true
        config.smartMode = false
        persist()
    }

    func carryOn(_ yes: Bool) async {
        config.asksToCarryOn = false
        config.smartMode = yes
        if yes { return await setPool(true) }
        config.pool = false
        persist()
    }
}

struct CarryOnView: View {
    @Bindable var store: AccountStore
    let question: AccountStore.CarryOnQuestion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(question.title).font(.system(size: 12, weight: .semibold))
                Text(question.detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            // Neither is the default: this is the person's to pick.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }.fixedSize()
                VStack(spacing: 6) { buttons }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var buttons: some View {
        Button { Task { await store.carryOn(true) } } label: { Text(question.yes).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity) }
        Button { Task { await store.carryOn(false) } } label: { Text(AccountStore.CarryOnQuestion.no).lineLimit(1).frame(maxWidth: .infinity) }
    }
}
