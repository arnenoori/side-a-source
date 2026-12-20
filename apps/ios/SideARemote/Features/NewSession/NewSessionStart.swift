import Foundation
import UIKit
import SideAProtocol
import SideARemoteShared

/// What New Session's Start sends, worked out from what the sheet shows, apart from the view so it can be checked.
enum NewSessionStart {
    /// What the chips show is what starts: a model or an account the computer doesn't list goes as its default, a worktree
    /// only where there is a repository, and the Mac's tab only when it can open one.
    static func request(project: RemoteProject, choices: NewSessionChoices, models: [ModelOption], accounts: [String], prompt: String,
                        photos: [String], opensTab: Bool, canOpenTab: Bool) -> StartHosted {
        let choice = choices.offered(models: models, accounts: accounts).current
        let parallelEligible = choices.launchBoth && choices.providerID == nil && (choices.agent == .claude || choices.agent == .codex)
        let useWorktree = (choices.worktree || parallelEligible) && project.gitRoot != nil
        return StartHosted(cwd: project.path, agent: choices.agent, model: choice.modelID, effort: choice.effort?.rawValue,
                           worktree: useWorktree, accountID: choice.accountID,
                           prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines), attachments: photos,
                           providerID: choices.providerID, permissionMode: choice.permissionMode,
                           openOnMac: canOpenTab && opensTab ? true : nil,
                           baseBranch: useWorktree ? choices.baseBranch : nil)
    }

    /// The model chip a started session's composer shows until the computer lists the session and says its own.
    struct Chip: Equatable {
        let title: String
        let effort: Effort?
    }

    /// By hosted session, set as New Session hands its page over, so the starting page's chip is the one Start was tapped
    /// under.
    @MainActor static var chips: [String: Chip] = [:]

    /// The title a started session's page has from the first frame: the Mac names a hosted session after its prompt's first
    /// line (`SessionLaunches.title`), so the page doesn't change its title again when the session arrives.
    static func title(prompt: String, folder: String) -> String {
        let line = prompt.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !line.isEmpty else { return URL(fileURLWithPath: folder).lastPathComponent }
        return line.count > 80 ? String(line.prefix(80)).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// The account a start goes to and how it stands: its name, then what is left once it runs low, or that it is out. When
    /// one that is out has room again is the notice's to say, not this line's too.
    struct Login: Equatable {
        var name: String
        /// Percent left of its tightest limit, when known.
        var left: Int?
        var out = false

        static let low = 30

        var said: String {
            if out { return "\(name) out" }
            guard let left, left <= Self.low else { return name }
            return "\(name) \(Remaining.text(left))"
        }
    }

    /// The account a start goes to, when it has no room: when it has room again, and the other one with the most room now,
    /// which the notice offers and Start asks about.
    struct Out: Equatable {
        let account: RemoteAccount
        let back: Date?
        let spare: RemoteAccount?

        /// Nil while `starting` has room. `others`: the agent's accounts that can take a start, `starting` among them or not.
        init?(_ starting: AccountGauge, others: [AccountGauge]) {
            guard starting.out else { return nil }
            account = starting.account
            back = starting.back
            spare = others.filter { $0.account.id != starting.account.id && !$0.out }
                .max { ($0.tightest?.left ?? 0) < ($1.tightest?.left ?? 0) }?.account
        }
    }

    /// The line under New Session's title: what the start goes to that isn't in the title. The computer once there are
    /// several, the account, and whatever in ⋯ isn't the default.
    static func subtitle(computer: String?, login: Login?, worktree: Bool, noTab: String?, fits: (String) -> Bool) -> String {
        whole([computer, login?.said, worktree ? "New worktree" : nil, noTab].compactMap(\.self), fits: fits)
    }

    /// As many of the items as fit, whole, and a count of the rest: the bar would cut the last one mid-word. The first
    /// always shows, cut by the bar if it must be.
    static func whole(_ items: [String], fits: (String) -> Bool) -> String {
        for kept in stride(from: items.count, to: 1, by: -1) {
            let rest = items.count - kept
            let line = (items.prefix(kept) + (rest > 0 ? ["+\(rest)"] : [])).joined(separator: " · ")
            if fits(line) { return line }
        }
        guard let first = items.first else { return "" }
        let line = items.count > 1 ? "\(first) · +\(items.count - 1)" : first
        return fits(line) || items.count == 1 ? line : first
    }

    /// New Session's title, the folder and the agent. A folder too long for the bar loses its middle, so the agent is always
    /// there to see.
    static func context(folder: String, agent: String, fits: (String) -> Bool) -> String {
        let line = "\(folder) · \(agent)"
        guard !fits(line) else { return line }
        let letters = Array(folder)
        for kept in stride(from: letters.count - 1, through: 2, by: -1) {
            let shortened = String(letters.prefix((kept + 1) / 2)) + "…" + String(letters.suffix(kept / 2)) + " · \(agent)"
            if fits(shortened) { return shortened }
        }
        return "… · \(agent)"
    }

    /// Whether a line fits a width set in a text style, as the bar's title and subtitle are: the bar stops growing its
    /// text at the largest standard size.
    static func fits(_ width: CGFloat, _ style: UIFont.TextStyle, size: UIContentSizeCategory) -> (String) -> Bool {
        let capped = min(size, .extraExtraExtraLarge)
        let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: capped))
        return { ($0 as NSString).size(withAttributes: [.font: font]).width <= width }
    }
}
