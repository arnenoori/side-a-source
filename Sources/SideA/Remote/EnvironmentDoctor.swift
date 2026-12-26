import Foundation
import SideACore
import SideAProtocol

/// One-click Environment Doctor (#10) checking Side A's local toolchain, hooks, hosting, Pool, and Remote health.
@MainActor
enum EnvironmentDoctor {
    static func run(store: AccountStore) -> DoctorReport {
        var checks: [DoctorCheck] = []

        // 1. Accounts
        let totalAccounts = store.config.accounts.count
        let needsSignIn = store.health.values.filter { health in
            switch health {
            case .signIn, .verify: true
            case .idle, .offline: false
            }
        }.count
        if totalAccounts == 0 {
            checks.append(DoctorCheck(id: "accounts", title: "Accounts", status: .warning,
                                      detail: "No accounts added yet.", fixHint: "Open Settings › Accounts to adopt or sign in."))
        } else if needsSignIn > 0 {
            checks.append(DoctorCheck(id: "accounts", title: "Accounts", status: .warning,
                                      detail: "\(needsSignIn) of \(totalAccounts) account(s) need sign-in.",
                                      fixHint: "Open Settings › Accounts and click Renew."))
        } else {
            checks.append(DoctorCheck(id: "accounts", title: "Accounts", status: .ok,
                                      detail: "\(totalAccounts) account(s) signed in."))
        }

        // 2. tmux Hosting
        if store.hosted.available {
            checks.append(DoctorCheck(id: "tmux", title: "Session Hosting (tmux)", status: .ok,
                                      detail: "Hosted tmux server ready for Side A & Remote."))
        } else {
            checks.append(DoctorCheck(id: "tmux", title: "Session Hosting (tmux)", status: .warning,
                                      detail: "tmux not available for hosted sessions.",
                                      fixHint: "Install tmux (`brew install tmux`) so sessions can run hosted."))
        }

        // 3. Notch / Island Hooks
        let claudeHook = store.island.installed[.claude] == true
        let codexHook = store.island.installed[.codex] == true
        if claudeHook || codexHook {
            let names = [claudeHook ? "Claude" : nil, codexHook ? "Codex" : nil].compactMap { $0 }.joined(separator: ", ")
            checks.append(DoctorCheck(id: "hooks", title: "Agent Hooks", status: .ok,
                                      detail: "Hooks active for \(names)."))
        } else {
            checks.append(DoctorCheck(id: "hooks", title: "Agent Hooks", status: .warning,
                                      detail: "Permission & Stop hooks are off.",
                                      fixHint: "Turn on “Answer Claude Code in Side A” in Settings > Providers > Claude Code."))
        }

        // 4. GitHub CLI (`gh`) for PR & CI Hub
        if store.remote.pulls.gh() != nil {
            checks.append(DoctorCheck(id: "gh", title: "GitHub CLI (gh)", status: .ok,
                                      detail: "`gh` installed for PR status and CI check inspection."))
        } else {
            checks.append(DoctorCheck(id: "gh", title: "GitHub CLI (gh)", status: .warning,
                                      detail: "`gh` not found in /opt/homebrew/bin or /usr/local/bin.",
                                      fixHint: "Install with `brew install gh` and run `gh auth login`."))
        }

        // 5. Pool Mode
        if store.pool != nil {
            checks.append(DoctorCheck(id: "pool", title: "Pool Proxy", status: .ok,
                                      detail: "Pool mode enabled (1h prompt-cache breakpoints & failover)."))
        } else {
            checks.append(DoctorCheck(id: "pool", title: "Pool Proxy", status: .ok,
                                      detail: "Off."))
        }

        // 6. Remote Server
        if store.remote.on {
            let pairedCount = store.remote.devices.devices.count
            checks.append(DoctorCheck(id: "remote", title: "Side A Remote", status: pairedCount > 0 ? .ok : .warning,
                                      detail: pairedCount > 0 ? "Listening with \(pairedCount) paired device(s)." : "On, but no iPhone paired yet.",
                                      fixHint: pairedCount > 0 ? nil : "Open Settings › iPhone to scan the pairing QR code."))
        } else {
            checks.append(DoctorCheck(id: "remote", title: "Side A Remote", status: .ok,
                                      detail: "Off."))
        }

        return DoctorReport(checkedAt: Date().timeIntervalSince1970, checks: checks)
    }
}
