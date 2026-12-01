import Foundation
import SideAProtocol

extension DemoData {
    /// Conversations the demo has archived, for History's Archived page.
    static func archived(now: Date) -> [PastSession] {
        let t = now.timeIntervalSince1970
        return [
            PastSession(id: "h6", agent: .claude, title: "Try a glass tab bar", project: "side-a", cwd: "~/Coding/side-a", branch: "glass",
                        lastAt: t - 3600 * 24 * 9, snippet: "The bar keeps its own tint over the list", archived: true),
            PastSession(id: "h7", agent: .codex, title: "Spike: sync over iCloud", project: "storefront", cwd: "~/Coding/storefront",
                        branch: "icloud", lastAt: t - 3600 * 24 * 16, snippet: "CloudKit wants a container per app", archived: true),
        ]
    }
}

#if DEBUG
/// `--demo-no-sessions`: the first demo Mac with nothing running, for the empty list and the sessions it offers to continue.
enum DemoNoSessions {
    static func apply(to model: AppModel, arguments: [String]) {
        guard arguments.contains("--demo-no-sessions") else { return }
        model.sessions.replace([], finished: [:])
        model.requests.replace([:])
    }
}
#endif
