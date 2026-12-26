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
        /// Empty when the options end the screen.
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
        let (hint, hintIndex) = menuHint(bottom)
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

    /// The hint under a menu and the row it starts on, past the last row without one. A narrow pane wraps it once.
    private static func menuHint(_ rows: [String]) -> (String, Int) {
        let isHint = { (text: String) in text == "Esc to cancel" || text.hasPrefix("Enter to confirm") }
        let last = rows.suffix(2).map { $0.trimmingCharacters(in: .whitespaces) }
        if let hint = last.last, isHint(hint) { return (hint, rows.count - 1) }
        if last.count == 2, last[0].hasPrefix("Enter to confirm") { return (last.joined(separator: " "), rows.count - 2) }
        return ("", rows.count)
    }

    /// The account dialog's options with the rows a narrow pane wrapped them over joined again, and which one is selected.
    /// Only these choices start a row in it, so any other row carries on the one above.
    private static func accountOptions(_ menu: BottomMenu) -> (labels: [String], selected: Int) {
        let starts = ["Exit Claude Code", "Change login", "Go Back", "Copy ", "Continue"]
        var labels: [String] = [], selected = 0
        for (row, text) in menu.options.enumerated() {
            if labels.isEmpty || row == menu.selected || starts.contains(where: text.hasPrefix) { labels.append(text) } else {
                labels[labels.count - 1] += " " + text
            }
            if row == menu.selected { selected = labels.count - 1 }
        }
        return (labels, selected)
    }

    /// Bottom rows only: a transcript that quotes the prompt sits above the composer, the live one ends the screen.
    public static func accountPrompt(screen: String) -> AccountPrompt? {
        guard let menu = bottomMenu(screen: screen) else { return nil }
        if menu.hint == "Esc to cancel" {
            return menu.header.contains("Select login method:") ? .loginPicker : nil
        }
        let (options, selected) = accountOptions(menu)
        let header = menu.header.joined(separator: " ")
        if !menu.hint.isEmpty, header.contains("This session belongs to another account") || menu.header.contains(where: { $0.hasPrefix("Started as") }),
           options.contains(where: { $0 == "Exit Claude Code" || $0 == "Change login" }),
           let copyIndex = options.firstIndex(where: isOneTimeCopy) {
            let copy = options[copyIndex]
            let email = email(in: copy, after: "Copy to ")
                ?? email(in: copy, after: "Continue this session as ")
                ?? email(in: header, after: "Logged in as ")
            return .otherAccount(email: email, selected: selected, copyIndex: copyIndex)
        }
        // The confirmation, which has just these two choices.
        if options.count == 2, options.contains("Go Back"), let heading = header.range(of: "Copy this session to ", options: .backwards),
           header[heading.upperBound...].contains("?"),
           let continueIndex = options.firstIndex(where: { $0 == "Continue" || $0 == "Copy and continue" }) {
            let email = email(in: String(header[heading.lowerBound...]), after: "Copy this session to ")
            // An address a narrow pane broke in two reads as none, and it may be an account Side A doesn't know.
            guard email != nil || header[heading.upperBound...].hasPrefix("your current account") else { return nil }
            return .copyConfirm(email: email, selected: selected, continueIndex: continueIndex)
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
        // Joined, since a narrow pane wraps the notice.
        let tail = plainLines(screen).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(20).joined(separator: " ")
        return tail.contains("This session belongs to another account, so nothing was sent")
            || tail.contains("Send a message to choose which account to use")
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

    /// The address that follows `head`, or nil when the words there aren't one ("your current account").
    private static func email(in text: String, after head: String) -> String? {
        guard let found = text.range(of: head, options: .backwards),
              let word = text[found.upperBound...].split(separator: " ").first?.trimmingCharacters(in: CharacterSet(charactersIn: "?")) else { return nil }
        return word.contains("@") ? word : nil
    }
}
