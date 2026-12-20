import Foundation

extension Hosting {
    public enum AccountPrompt: Equatable, Sendable {
        case loginPicker
        /// `email` is nil when Claude only says "your current account" with no email in the header.
        case otherAccount(email: String?, selected: Int, copyIndex: Int)
        /// Continuing shares the transcript with that account.
        case copyConfirm(email: String?, selected: Int, continueIndex: Int)
    }

    public struct LimitPrompt: Equatable, Sendable {
        public let selected: Int
        public let stopIndex: Int
        public init(selected: Int, stopIndex: Int) { self.selected = selected; self.stopIndex = stopIndex }
    }

    public enum AccountPromptStep: Equatable, Sendable {
        case press(String)
        case leave
    }

    private struct BottomMenu {
        let hint: String
        let header: [String]
        let options: [String]
        let selected: Int
    }

    /// Parses a live Claude Code menu ending the screen: a hint line (`Enter to confirm...` or `Esc to cancel`),
    /// a `❯` pointer, and column-aligned options around it (numbered or unnumbered), skipping indented descriptions.
    /// A transcript quoting the prompt sits above the composer and footer, so its last row is never a menu hint.
    private static func bottomMenu(screen: String) -> BottomMenu? {
        var rows = plainLines(screen).map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
        while rows.last?.isEmpty == true { rows.removeLast() }
        let bottom = Array(rows.suffix(30))
        guard let hintIndex = bottom.indices.last else { return nil }
        let hint = bottom[hintIndex].trimmingCharacters(in: .whitespaces)
        guard hint == "Esc to cancel" || hint.hasPrefix("Enter to confirm") else { return nil }
        let aboveHint = Array(bottom[..<hintIndex])
        guard let pointerIndex = aboveHint.lastIndex(where: { pointerMatch($0) != nil && !isRule($0) }),
              !(pointerIndex > 0 && isRule(aboveHint[pointerIndex - 1])),
              let matched = pointerMatch(aboveHint[pointerIndex]) else { return nil }
        let column = matched.column
        func optionText(_ line: String) -> String? {
            let leading = line.prefix { $0 == " " }.count
            guard leading == column, line.count > column else { return nil }
            return stripOptionNumber(String(line.dropFirst(column)))
        }
        var above: [String] = []
        var headerEnd = pointerIndex
        for idx in stride(from: pointerIndex - 1, through: 0, by: -1) {
            let line = aboveHint[idx]
            if isRule(line) { return nil }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || line.prefix(while: { $0 == " " }).count < column { headerEnd = idx + 1; break }
            if let text = optionText(line) { above.append(text) }
            headerEnd = idx
        }
        var below: [String] = []
        for idx in (pointerIndex + 1)..<aboveHint.count {
            let line = aboveHint[idx]
            if isRule(line) { return nil }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || line.prefix(while: { $0 == " " }).count < column { break }
            if let text = optionText(line) { below.append(text) }
        }
        let options = above.reversed() + [stripOptionNumber(matched.label)] + below
        guard options.count >= 2 else { return nil }
        let header = aboveHint[..<headerEnd].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return BottomMenu(hint: hint, header: header, options: options, selected: above.count)
    }

    /// Bottom rows only: a transcript that quotes the prompt sits above the composer, the live one ends the screen.
    public static func accountPrompt(screen: String) -> AccountPrompt? {
        guard let menu = bottomMenu(screen: screen) else { return nil }
        if menu.hint == "Esc to cancel" {
            return menu.header.contains("Select login method:") ? .loginPicker : nil
        }
        if menu.header.contains(where: { $0.contains("This session belongs to another account") || $0.hasPrefix("Started as") }),
           menu.options.contains(where: { $0 == "Exit Claude Code" || $0 == "Change login" }),
           let copyIndex = menu.options.firstIndex(where: isOneTimeCopy) {
            let copy = menu.options[copyIndex]
            let email = between(copy, "Copy to ", " and continue")
                ?? afterEmail(copy, "Continue this session as ")
                ?? loggedInEmail(in: menu.header)
            return .otherAccount(email: email, selected: menu.selected, copyIndex: copyIndex)
        }
        if let heading = menu.header.first(where: { $0.hasPrefix("Copy this session to ") && $0.hasSuffix("?") }),
           menu.options.contains("Go Back"),
           let continueIndex = menu.options.firstIndex(where: { $0 == "Continue" || $0 == "Copy and continue" }) {
            let email = between(heading, "Copy this session to ", "?")
            return .copyConfirm(email: email, selected: menu.selected, continueIndex: continueIndex)
        }
        return nil
    }

    /// Claude Code's menu after hitting a usage limit ("Stop and wait for limit to reset" vs usage credits).
    /// Only answered after Side A has moved the session to an account with room; never selects usage credits.
    public static func limitPrompt(screen: String) -> LimitPrompt? {
        guard let menu = bottomMenu(screen: screen), menu.hint.hasPrefix("Enter to confirm") else { return nil }
        guard menu.options.contains(where: { $0.lowercased().contains("usage credits") || $0.hasPrefix("Wait here") }),
              let stopIndex = menu.options.firstIndex(where: { $0.hasPrefix("Stop") && !$0.lowercased().contains("credits") }) else {
            return nil
        }
        return LimitPrompt(selected: menu.selected, stopIndex: stopIndex)
    }

    public static func limitPromptStep(_ prompt: LimitPrompt) -> AccountPromptStep {
        step(selected: prompt.selected, target: prompt.stopIndex)
    }

    /// `allowUnnamed` lets a swap-driven resume answer "Copy to your current account and continue" when Claude omits the email.
    public static func accountPromptStep(_ prompt: AccountPrompt, known: (String) -> Bool, allowUnnamed: Bool = false) -> AccountPromptStep {
        switch prompt {
        case .loginPicker: return .leave
        case .otherAccount(let email, let selected, let copyIndex):
            guard email.map(known) ?? allowUnnamed else { return .leave }
            return step(selected: selected, target: copyIndex)
        case .copyConfirm(let email, let selected, let continueIndex):
            guard email.map(known) ?? allowUnnamed else { return .leave }
            return step(selected: selected, target: continueIndex)
        }
    }

    /// True when Claude Code just refused to send on this screen because the login moved to another account,
    /// leaving the refused message back in the prompt box.
    public static func refusedAccountNotice(screen: String) -> Bool {
        guard accountPrompt(screen: screen) == nil else { return false }
        let tail = plainLines(screen).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(20)
        return tail.contains {
            $0.contains("This session belongs to another account, so nothing was sent")
                || $0.contains("Send a message to choose which account to use")
        }
    }

    /// True when Claude Code's status bar shows an active turn that can be interrupted.
    public static func claudeWorking(screen: String) -> Bool {
        plainLines(screen).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }.suffix(12)
            .contains { $0.contains("esc to interrupt") || $0.contains("ctrl+c to interrupt") }
    }

    private static func step(selected: Int, target: Int) -> AccountPromptStep {
        if selected == target { return .press("Enter") }
        return .press(selected < target ? "Down" : "Up")
    }

    /// The one-time copy/continue choice; never "don't ask again".
    private static func isOneTimeCopy(_ label: String) -> Bool {
        (label.hasPrefix("Copy") || label.hasPrefix("Continue")) && !label.lowercased().contains("ask again")
    }

    private static func pointerMatch(_ line: String) -> (column: Int, label: String)? {
        var index = line.startIndex
        while index < line.endIndex, line[index] == " " { index = line.index(after: index) }
        guard index < line.endIndex, line[index] == "❯" || line[index] == "›" else { return nil }
        index = line.index(after: index)
        let afterGlyph = index
        while index < line.endIndex, line[index] == " " { index = line.index(after: index) }
        guard index > afterGlyph, index < line.endIndex else { return nil }
        let label = String(line[index...])
        return (line.distance(from: line.startIndex, to: index), label)
    }

    private static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("───") || trimmed.hasPrefix("━━━") || trimmed.hasPrefix("▔▔▔") || line.hasSuffix(" ─")
    }

    private static func stripOptionNumber(_ text: String) -> String {
        let digits = text.prefix { $0.isNumber }
        guard !digits.isEmpty, text.dropFirst(digits.count).hasPrefix(". ") else { return text }
        return String(text.dropFirst(digits.count + 2))
    }

    private static func loggedInEmail(in header: [String]) -> String? {
        for line in header where line.hasPrefix("Logged in as") {
            let rest = line.dropFirst("Logged in as".count).trimmingCharacters(in: .whitespaces)
            if rest.contains("@"), !rest.contains(" ") { return rest }
        }
        return nil
    }

    private static func afterEmail(_ text: String, _ head: String) -> String? {
        guard text.hasPrefix(head) else { return nil }
        let rest = String(text.dropFirst(head.count)).trimmingCharacters(in: .whitespaces)
        return rest.contains("@") && !rest.contains(" ") ? rest : nil
    }

    private static func between(_ text: String, _ head: String, _ tail: String) -> String? {
        guard text.hasPrefix(head), text.hasSuffix(tail), text.count > head.count + tail.count else { return nil }
        let inner = text.dropFirst(head.count).dropLast(tail.count)
        return inner.contains("@") && !inner.contains(" ") ? String(inner) : nil
    }
}
