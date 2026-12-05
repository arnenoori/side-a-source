import Foundation

public extension Hosting.Agent {
    var executableName: String { self == .antigravity ? "agy" : rawValue }
}

public extension Hosting {
    static func supportsFork(_ agent: Agent) -> Bool { agent != .antigravity }

    static func promptFlags(_ agent: Agent, prompt: String) -> [String] {
        agent == .antigravity ? ["-i", prompt] : ["--", promptArgument(prompt)]
    }
}

extension Hosting {
    static func antigravityPermissionArguments(_ mode: String) -> [String]? {
        switch mode {
        case "default": []
        case "plan", "auto": ["--mode", mode]
        case "acceptEdits": ["--mode", "accept-edits"]
        case "bypassPermissions": ["--dangerously-skip-permissions"]
        default: nil
        }
    }

    static func antigravityComposer(_ rows: [Line]) -> Composer {
        let glyph = ">"
        guard let row = rows.last(where: { line in
            let text = line.plain.trimmingCharacters(in: .whitespaces)
            return text == glyph || text.hasPrefix(glyph + " ") && !antigravityDialog(text)
        }) else { return .none }
        if dimAfterGlyph(row.raw, glyph: glyph) { return .empty }
        let text = row.plain.trimmingCharacters(in: .whitespaces).dropFirst().trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? .empty : .text(text)
    }

    static func antigravityDialog(_ text: String) -> Bool {
        let words = text.lowercased()
        return ["do you trust", "trust this workspace", "trust this folder", "allow this", "permission required"].contains {
            words.hasPrefix($0)
        } || ["> ", "❯ ", "› "].contains { text.hasPrefix($0) && isOption(String(text.dropFirst(2))) }
    }

    static func antigravityTrust(_ rows: [String]) -> Trust? {
        guard let heading = rows.lastIndex(where: { row in
            let text = row.lowercased()
            return text.hasPrefix("do you trust") || text.hasPrefix("trust this workspace?") || text.hasPrefix("trust this folder?")
        }) else { return nil }
        // Only an explicit affirmative selection can authorize Enter.
        let choices = rows.dropFirst(heading + 1).prefix(10)
        let affirmative = ["trust and continue", "yes, i trust this folder", "yes, i trust this workspace"]
        let selected = choices.first { row in ["> ", "❯ ", "› "].contains { row.hasPrefix($0) } }
        guard let selected else { return .otherSelected }
        let label = selected.dropFirst(2).drop(while: { $0.isNumber || $0 == "." || $0 == " " }).lowercased()
        return affirmative.contains(label) ? .trustSelected : .otherSelected
    }
}
