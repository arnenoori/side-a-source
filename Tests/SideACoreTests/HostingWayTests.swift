import Foundation
@testable import SideACore
import Testing

// Claude Code 2.1.332 with a draft stashed: the row above the composer's box ends with the notice, in grey, after any
// status text it shares the row with.
private let rule = String(repeating: "─", count: 40)
private let footer = "  \u{1B}[2m⏵⏵ auto mode on (shift+tab to cycle)\u{1B}[0m"
private let notice = String(repeating: " ", count: 30) + "\u{1B}[38;5;246m◐ medium · /effort · draft stashed\u{1B}[0m  "

private func claude(_ composer: String, above: [String] = []) -> String {
    (["❯ earlier prompt"] + above + [rule, composer, rule, footer]).joined(separator: "\n")
}

private let placeholder = "❯\u{00A0}\u{1B}[2mTry \"refactor <filepath>\"\u{1B}[0m"

@Test func claudesStashNoticeIsReadOnlyFromTheRowAboveTheComposersBox() {
    #expect(Hosting.stashed(screen: claude("❯\u{00A0}newer draft", above: [notice])))
    #expect(Hosting.stashed(screen: claude(placeholder, above: ["… · draft stashed"])))
    #expect(!Hosting.stashed(screen: claude("❯\u{00A0}newer draft")))
    #expect(!Hosting.stashed(screen: claude("❯\u{00A0}newer draft", above: ["draft stashed", "  ◐ medium · /effort"])))
    #expect(!Hosting.stashed(screen: claude("❯\u{00A0}draft stashed")))
    #expect(!Hosting.stashed(screen: "› hello\n" + notice))
}

@Test func whatAMessageMeetsInTheComposer() {
    #expect(Hosting.way(.claude, sending: "Please continue", screen: claude(placeholder)) == .clear)
    #expect(Hosting.way(.claude, sending: "Please continue", screen: claude(placeholder, above: [notice])) == .clear)
    #expect(Hosting.way(.claude, sending: "Please continue", screen: claude("❯\u{00A0}Please continue")) == .leftover)
    #expect(Hosting.way(.claude, sending: "Please continue", screen: claude("❯\u{00A0}half a thought")) == .draft("half a thought"))
    #expect(Hosting.way(.claude, sending: "Please continue", screen: claude("❯\u{00A0}half a thought", above: [notice])) == .held)
    #expect(Hosting.way(.codex, sending: "Please continue", screen: "\n› half a thought\n\n  GPT-6-Astra high · ~/code/app") == .held)
    #expect(Hosting.way(.codex, sending: "Please continue", screen: "\n› Please continue\n\n  GPT-6-Astra high · ~/code/app") == .leftover)
    #expect(Hosting.way(.claude, sending: "Please continue", screen: "Loading…") == .notReady)
    let asking = claude(placeholder, above: ["  ❯ 1. Yes", "    2. No"])
    #expect(Hosting.way(.claude, sending: "Please continue", screen: asking) == .asking)
}

@Test func whatAStashGivesBackCountsAsTaken() {
    let sent = "Please continue"
    // Stashed for the message: the draft back in the composer means the message went in.
    #expect(Hosting.verdict(.claude, expected: sent, before: .init(aside: "half a thought"), screen: claude("❯\u{00A0}half a thought")) == .taken)
    #expect(Hosting.verdict(.claude, expected: sent, before: .init(aside: "half a thought"), screen: claude("❯\u{00A0}something else")) == .unsent)
    // Stashed before: Claude gives it back once the message is in, and the notice goes with it.
    #expect(Hosting.verdict(.claude, expected: sent, before: .init(stashed: true), screen: claude("❯\u{00A0}older draft")) == .taken)
    #expect(Hosting.verdict(.claude, expected: sent, before: .init(stashed: true), screen: claude("❯\u{00A0}typed since", above: [notice])) == .unsent)
    #expect(Hosting.verdict(.claude, expected: sent, screen: claude("❯\u{00A0}older draft")) == .unsent)
    // Colours off: the placeholder reads as text.
    #expect(Hosting.verdict(.claude, expected: sent, before: .init(undimmed: true), screen: claude("❯\u{00A0}Try \"refactor <filepath>\"")) == .taken)
    #expect(Hosting.verdict(.claude, expected: sent, before: .init(stashed: true), screen: claude("❯\u{00A0}" + sent)) == .pressEnter)
}

@Test func onlyAColoursOffPlaceholderPassesForEmpty() {
    let hint = "Try \"refactor <filepath>\""
    let plain = (["❯ earlier prompt", rule, "❯\u{00A0}" + hint, rule, "  ⏵⏵ auto mode on (shift+tab to cycle)"]).joined(separator: "\n")
    #expect(Hosting.undimmedPlaceholder(hint, screen: plain))
    // With colours on a placeholder is dim, so undimmed text that reads like one is someone's words.
    #expect(!Hosting.undimmedPlaceholder(hint, screen: claude("❯\u{00A0}" + hint)))
    #expect(!Hosting.undimmedPlaceholder("half a thought", screen: plain))
    #expect(!Hosting.undimmedPlaceholder("Try \"this\" first", screen: plain))
}
