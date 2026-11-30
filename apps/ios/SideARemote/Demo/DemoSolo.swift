import Foundation
import SideAProtocol

#if DEBUG
/// `--demo-solo`: one account, one model, many projects, a handful of sessions that have worked for most of a day or
/// stalled for days, contexts past the Mac's warning size and long titles. The shape of a list after a week of real use.
enum DemoSolo {
    static func apply(to model: AppModel, now: Date = .now) {
        let t = now.timeIntervalSince1970
        func ago(hours: Double) -> Timestamp { t - hours * 3600 }
        let fable = "claude-fable-5"
        func row(_ id: String, _ title: String, project: String, status: SessionStatus, hoursAgo: Double, step: String? = nil,
                 context: Int? = nil, model: String? = fable) -> RemoteSession {
            let bloated = context.flatMap { $0 >= 150_000 ? SessionFlag(kind: .bloated, text: "Context is \($0 / 1000)k tokens") : nil }
            return RemoteSession(id: id, conversationID: id, agent: .claude, title: title, cwd: "~/Coding/\(project)", project: project,
                                 accountID: "alex", accountName: "alex", model: model, status: status, statusAt: ago(hours: hoursAgo),
                                 lastReplyAt: status == .working ? nil : ago(hours: hoursAgo), step: step, context: context, flag: bloated,
                                 abilities: [.transcript, .note, .interrupt, .followUp, .continueOnPhone])
        }
        var sessions = [
            row("solo-deploy", "Pull latest from main or rebase onto it before Friday's deploy", project: "shop-site", status: .working,
                hoursAgo: 17.85, step: "Running npm run build", context: 192_000),
            row("solo-seo", "Image SEO improvements for every station page and the city index", project: "shop-site", status: .working,
                hoursAgo: 18.17, step: "Editing src/pages/[city].astro", context: 262_000),
            row("solo-machines", "Windows and Linux machines in the Macs menu", project: "side-a", status: .working, hoursAgo: 17.85,
                step: "Running swift test --filter MacsMenuTests", context: 270_000),
            row("solo-cleanup", "Alpha main cleanup and release notes for the 0.5 train", project: "side-a", status: .working,
                hoursAgo: 24 * 11, step: "Reading CHANGELOG.md", model: nil),
            row("solo-things", "Things 3 clone repository setup with SwiftData and CloudKit", project: "Coding", status: .working,
                hoursAgo: 18.22, step: "Reading Package.swift", context: 155_000),
            row("solo-rank", "Rank-check script for the west region", project: "seo-tools", status: .working, hoursAgo: 0.4,
                step: "Running python rank.py --region west", context: 61_000),
            row("solo-approve", "Rotate the staging database password and update the secrets", project: "ops", status: .waiting,
                hoursAgo: 0.05, step: "Running op item edit"),
            row("solo-onboarding", "Write the onboarding copy for the pairing screen", project: "side-a", status: .finished, hoursAgo: 0.42,
                step: "Edited 3 files"),
            row("solo-pinned", "Weekly fleet report", project: "ops", status: .finished, hoursAgo: 26, step: "Wrote reports/week-48.md"),
            row("solo-snoozed", "Migrate the blog to the new theme", project: "portfolio-site", status: .finished, hoursAgo: 30,
                step: "Waiting for the design review"),
            row("solo-idle-1", "Fix the uptime prober", project: "uptime", status: .idle, hoursAgo: 72),
            row("solo-idle-2", "Draft the October update", project: "portfolio-site", status: .idle, hoursAgo: 120),
            row("solo-idle-3", "Bump Sparkle to 2.9.6", project: "side-a", status: .idle, hoursAgo: 49),
            row("solo-idle-4", "Audit the fleet backups", project: "backups", status: .idle, hoursAgo: 150, context: 171_000),
            row("solo-idle-5", "Clean up old Docker images", project: "home", status: .idle, hoursAgo: 220),
            row("solo-idle-6", "Reproduce the Warp focus bug", project: "side-a", status: .idle, hoursAgo: 26),
            row("solo-idle-7", "Summarize the outage notes", project: "uptime", status: .unknown, hoursAgo: 98),
        ]
        for index in sessions.indices {
            switch sessions[index].id {
            case "solo-machines":
                sessions[index].pullRequest = PullRequest(url: "https://github.com/alex/side-a/pull/330", number: 330, state: .open, checks: .pending)
            case "solo-cleanup":
                sessions[index].pullRequest = PullRequest(url: "https://github.com/alex/side-a/pull/250", number: 250, state: .merged)
                sessions[index].flag = SessionFlag(kind: .stuck, text: "No progress for 14633 min")
            case "solo-approve":
                sessions[index].openRequests = ["solo-request"]
            case "solo-snoozed":
                sessions[index].snooze = SessionSnooze(choice: .morning, until: t + 11 * 3600, at: t - 3600)
            default: break
            }
        }
        let request = RemoteRequest(id: "solo-request", sessionID: "solo-approve", agent: .claude, tool: "Bash",
                                    action: .command("op item edit staging-db password=$(openssl rand -base64 24)"),
                                    headline: "Allow Bash", reason: "Rotate the staging password", risk: .normal,
                                    answers: [.allow, .always, .deny, .terminal], title: sessions[6].title, project: "ops",
                                    accountName: "alex", arrivedAt: ago(hours: 0.05), gate: .unlock)
        model.sessions.replace(sessions, finished: [:], now: now)
        model.requests.replace([request.id: request])
        model.accounts.replace(model.accounts.accounts.filter { $0.id == "work" })
        model.tools.past.set(PastSession(id: "solo-pinned", agent: .claude, title: "Weekly fleet report", project: "ops", pinned: true), renamed: false)
    }
}
#endif
