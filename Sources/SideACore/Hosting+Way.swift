import Foundation

extension Hosting {
    /// What a message meets in the composer before it is pasted.
    public enum Way: Equatable, Sendable {
        case clear
        /// A selection is open: Enter would pick an option.
        case asking
        /// No composer yet.
        case notReady
        /// This very message, pasted once and never sent: only its Enter is missing.
        case leftover
        /// Text Claude Code's stash (Ctrl+S) can set aside: someone's draft, or a placeholder drawn like text.
        case draft(String)
        /// A draft nothing can set aside: Codex has no stash, and Claude's holds one draft and has one already.
        case held
    }

    public static func way(_ agent: Agent, sending text: String, screen: String) -> Way {
        if dialog(agent, screen: screen) { return .asking }
        switch composer(agent, screen: screen) {
        case .none: return .notReady
        case .empty: return .clear
        case .text(let shown):
            if owned(sent: text, agent: agent, screen: screen) != nil { return .leftover }
            return agent == .claude && !stashed(screen: screen) ? .draft(shown) : .held
        }
    }

    /// The composer once photos alone went in: their quoted paths, or the chips Claude turns them into, and nothing typed.
    /// Nil while it shows anything else. Not part of `owned`, which `way` also asks: an empty reply owns no leftover.
    public static func onlyAttachments(_ agent: Agent, screen: String) -> String? {
        guard case .text(let shown) = composer(agent, screen: screen), withoutAttachments(shown).trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return shown
    }

    /// Claude Code's stash holds one draft, and a second Ctrl+S would put a new one in its place. While it holds one, the
    /// row just above the composer's box ends with "draft stashed", after any other status text (2.1.332). The notice
    /// stays until the draft comes back.
    public static func stashed(screen: String) -> Bool {
        let rows = plainLines(screen)
        guard let glyph = rows.lastIndex(where: { $0.hasPrefix("❯\u{00A0}") }),
              let rule = rows[..<glyph].lastIndex(where: { row in
                  let text = row.trimmingCharacters(in: .whitespaces)
                  return !text.isEmpty && text.allSatisfy { $0 == "─" }
              }), rule > 0 else { return false }
        return rows[rule - 1].trimmingCharacters(in: .whitespaces).hasSuffix("draft stashed")
    }

    /// Text a colours-off Claude draws in its empty composer: its `Try "…"` example (2.1.333), on a screen with no
    /// attributes at all. With colours on a placeholder is dim, so undimmed text there is someone's draft.
    public static func undimmedPlaceholder(_ text: String, screen: String) -> Bool {
        !screen.contains("\u{1B}[") && text.hasPrefix("Try \"") && text.hasSuffix("\"") && text.dropFirst(5).dropLast().allSatisfy { $0 != "\"" }
    }

    /// What was in the composer's way before a message went in, which says what it may show once the message is taken.
    public struct Before: Equatable, Sendable {
        /// A draft Claude Code stashed for the message; Claude puts it back the moment the message is taken.
        public var aside: String?
        /// The placeholder is drawn like text, as with colours off, so text that isn't the message is no sign it stayed unsent.
        public var undimmed: Bool
        /// A draft stashed before: Claude puts it back once the message is taken, and its notice goes.
        public var stashed: Bool

        public init(aside: String? = nil, undimmed: Bool = false, stashed: Bool = false) {
            self.aside = aside
            self.undimmed = undimmed
            self.stashed = stashed
        }
    }
}
