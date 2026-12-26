import Foundation

/// What the sample data's terminal shows: a made-up Claude Code session, drawn the way tmux draws one (alternate screen,
/// mouse on).
enum DemoTerminal {
    static func screen(cols: Int) -> [UInt8] {
        let esc = "\u{1B}["
        func paint(_ code: String, _ text: String) -> String { "\(esc)\(code)m\(text)\(esc)0m" }
        let clay = "38;2;215;119;87", quiet = "90"
        let rule = paint(quiet, String(repeating: "─", count: max(1, cols)))
        let lines = [
            paint(clay, " ▐▛███▜▌ ") + "  " + paint("1", "Claude Code"),
            paint(clay, "▝▜█████▛▘") + "  Opus 5.5",
            paint(clay, "  ▘▘ ▝▝  ") + "  " + paint(quiet, "~/Coding/side-a"),
            "",
            paint(quiet, "❯") + " make the relay test reliable",
            "",
            "⏺ It sleeps 200 ms and hopes. I'll wait for",
            "  the socket instead.",
            "",
            paint("32", "⏺") + " " + paint("1", "Bash") + "(git status --short)",
            "  ⎿  " + paint("32", "M ") + " Sources/Relay/Link.swift",
            "     " + paint("31", " M") + " Tests/LinkTests.swift",
            "     " + paint("34", "Tests/Fixtures/"),
            "",
            paint("32", "⏺") + " " + paint("1", "Update") + "(Tests/LinkTests.swift)",
            "  ⎿  " + paint("31", "41 -  sleep(0.2)"),
            "     " + paint("32", "41 +  await eventually { link.isUp }"),
            "",
            paint("32", "⏺") + " " + paint("1", "Bash") + "(swift test --filter Link)",
            "  ⎿  " + paint("33", "warning:") + " " + paint("36", "Link.swift:88") + " unused result",
            "     " + paint("35", "14 tests") + " passed in 3.2 s",
            "",
            paint(clay, "✳ Checking the other tests…") + paint(quiet, " (42s)"),
            "",
            rule,
            "❯ ",
            rule,
            "  " + paint("35", "⏵⏵ accept edits on") + paint(quiet, " (shift+tab to cycle)")
        ]
        // The cursor goes back to the prompt.
        let text = "\(esc)?1049h\(esc)?1002h\(esc)?1006h\(esc)H\(esc)2J" + lines.joined(separator: "\r\n") + "\(esc)2A\r\(esc)2C"
        return Array(text.utf8)
    }
}
