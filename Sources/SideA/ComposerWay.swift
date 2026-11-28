import Foundation
import SideACore

/// Getting a message past what an agent's composer holds, the same in Side A's own panes and in the user's tmux: a
/// leftover of the same message only needs its Enter, and a Claude draft goes into Claude Code's own stash and comes
/// back once the message is in. Each caller turns a refusal into its own words.
@MainActor enum ComposerWay {
    /// What the composer held once `way` is cleared; nil when Claude's stash didn't take the draft. `shown` is the screen
    /// `way` was read from; `press` sends one key to the pane.
    static func clear(_ way: Hosting.Way, shown: String, press: (String) async -> Bool, screen: () async -> String) async -> Hosting.Before? {
        var before = Hosting.Before(stashed: Hosting.stashed(screen: shown))
        guard case .draft(let draft) = way else { return before }
        switch await setAside(draft, press: press, screen: screen) {
        case .stashed: before.aside = draft
        case .placeholder: before.undimmed = true
        case .refused: return nil
        }
        return before
    }

    enum SetAside: Equatable { case stashed, placeholder, refused }

    /// Ctrl+S, Claude Code's stash (checked on 2.1.332): a draft goes aside and Claude puts it back once the message is
    /// in. `.placeholder` when the key changed nothing, so what shows is a placeholder drawn like text, as with colours off.
    static func setAside(_ draft: String, press: (String) async -> Bool, screen: () async -> String) async -> SetAside {
        func settled() async -> Hosting.Composer {
            var shown = Hosting.Composer.text(draft)
            for _ in 0..<10 where shown == .text(draft) {
                try? await Task.sleep(for: .milliseconds(60))
                shown = Hosting.composer(.claude, screen: await screen())
            }
            return shown
        }
        guard await press("C-s") else { return .refused }
        switch await settled() {
        case .empty: return .stashed
        case .text(draft): return .placeholder
        case .none: return .refused
        case .text:
            // Nothing was typed and the key brought back a draft stashed earlier: it goes back where it was.
            guard await press("C-s") else { return .refused }
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(60))
                if Hosting.composer(.claude, screen: await screen()) == .text(draft) { return .placeholder }
            }
            return .refused
        }
    }

    /// What the composer shows of `text` once it is in, for the verdict to compare against; nil when it never shows as
    /// Side A's own within about 1.5 s. `pasted`: it went in just now, so the first look waits for the redraw.
    static func owned(_ text: String, agent: Hosting.Agent, pasted: Bool, screen: () async -> String) async -> String? {
        for attempt in 0..<25 {
            if attempt > 0 || pasted { try? await Task.sleep(for: .milliseconds(60)) }
            if let owned = Hosting.owned(sent: text, agent: agent, screen: await screen()) { return owned }
        }
        return nil
    }
}
