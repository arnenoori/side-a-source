import Foundation
@testable import SideACore
import Testing

@Sendable private func known(_ email: String) -> Bool { email == "you@example.com" }

private func screen(_ rows: String...) -> String { rows.joined(separator: "\n") }

/// As Claude Code 2.1.339 draws it, from brandeddaniel's fork: no numbers, the pointer before the highlighted option.
private let dialog = screen("● Stopped at a safe point.", "", String(repeating: "▔", count: 60), "  This session belongs to another account", "",
                            "  Started as    alex@example.com", "  Logged in as  you@example.com", "", "  ❯ Exit Claude Code", "    Change login",
                            "    Copy to you@example.com and continue", "", "  Enter to confirm · Esc to exit", "", "")

@Test func theAccountDialogIsReadHoweverItIsDrawn() {
    #expect(Hosting.accountPrompt(screen: dialog) == .otherAccount(email: "you@example.com", selected: 0, copyIndex: 2))
    let later = screen("  This session belongs to another account", "  ❯ Exit Claude Code", "    Change login", "    Continue this session as you@example.com",
                       "      Its organization's admins may be able to read it.", "    Continue, and don't ask again for you@example.com",
                       "  Enter to confirm · Esc to exit")
    #expect(Hosting.accountPrompt(screen: later) == .otherAccount(email: "you@example.com", selected: 0, copyIndex: 2))
    let numbered = screen(" This session belongs to another account", "", " Started as alex@example.com", " Logged in as you@example.com", "",
                          " ❯ 1. Exit Claude Code", "   2. Change login", "   3. Copy to your current account and continue",
                          "   4. Continue, and don't ask again for you@example.com", "      You won't be asked again", "", " Enter to confirm")
    #expect(Hosting.accountPrompt(screen: numbered) == .otherAccount(email: "you@example.com", selected: 0, copyIndex: 2))
}

@Test func theAccountDialogIsReadInAPaneAPhoneMadeNarrow() {
    let first = screen("  This session belongs to", "  another account", "", "  Started as", "  alex@example.com", "", "    Exit Claude Code", "    Change login",
                       "  ❯ Copy to you@example.com", "    and continue", "    Continue, and don't ask", "    again for you@example.com", "",
                       "  Enter to confirm · Esc to", "  exit")
    #expect(Hosting.accountPrompt(screen: first) == .otherAccount(email: "you@example.com", selected: 2, copyIndex: 2))
    let confirm = screen("  Copy this session to", "  you@example.com?", "", "  Continuing shares its", "  history with that account.", "", "  ❯ Go Back", "    Copy and continue", "",
                         "  Enter to confirm · Esc to", "  go back")
    #expect(Hosting.accountPrompt(screen: confirm) == .copyConfirm(email: "you@example.com", selected: 0, continueIndex: 1))
}

@Test func theConfirmationIsReadWithoutAHint() {
    let confirm = screen(" Copy this session to you@example.com?", " Continuing this conversation in a new account shares its history", "   1. Go Back", " ❯ 2. Copy and continue")
    #expect(Hosting.accountPrompt(screen: confirm) == .copyConfirm(email: "you@example.com", selected: 1, continueIndex: 1))
}

@Test func onlyALiveDialogIsRead() {
    let rule = String(repeating: "─", count: 40)
    let refused = screen("∷ This session belongs to another account, so nothing was sent.", "  Send a message to choose which account to use.", "",
                         " ❯ Firstly I like this design style… ─", "❯ Please continue where you left off, and", "  start the background jobs again.", rule, "  ⏵⏵ auto mode on")
    for text in [
        // Quoted above the prompt box, a message wrapped in it, another menu, and the options alone.
        screen("● 1. Exit Claude Code", "  2. Change login", "  3. Copy to you@example.com and continue", rule, "❯ ", rule),
        refused,
        screen(rule, "❯ Continue the plan", "  Go Back", rule),
        screen(" This session belongs to another account (quoted earlier)", " Do you want to proceed?", " ❯ 1. Yes", "   2. No"),
        screen(" Copy this session to Claude Desktop?", " ❯ Yes, copy and exit", "   Go Back", " Enter to confirm"),
        screen("  ❯ Exit Claude Code", "    Copy to you@example.com and continue"),
        // An address broken in two names nobody, and must not be taken for "your current account".
        screen("  Copy this session to somebody", "  @example.com?", "", "  ❯ Go Back", "    Copy and continue"),
    ] {
        #expect(Hosting.accountPrompt(screen: text) == nil, "\(text)")
    }
    #expect(Hosting.refusedAccountNotice(screen: refused))
    #expect(Hosting.refusedAccountNotice(screen: screen("∷ This session belongs to another", "  account, so nothing was sent.", "", rule, "❯ go on", rule)))
}

@Test func theOneTimeCopyIsChosenAndOnlyForAKnownAccount() throws {
    let prompt = try #require(Hosting.accountPrompt(screen: dialog))
    #expect(Hosting.accountPromptStep(prompt, known: known) == .press("Down"))
    #expect(Hosting.accountPromptStep(prompt, known: { _ in false }, allowUnnamed: true) == .leave)
    #expect(Hosting.accountPromptStep(.otherAccount(email: "you@example.com", selected: 2, copyIndex: 2), known: known) == .press("Enter"))
    let unnamed = Hosting.AccountPrompt.copyConfirm(email: nil, selected: 1, continueIndex: 1)
    #expect(Hosting.accountPromptStep(unnamed, known: known) == .leave)
    #expect(Hosting.accountPromptStep(unnamed, known: known, allowUnnamed: true) == .press("Enter"))
}

@Test func theLimitMenuNeverTakesUsageCredits() throws {
    let rows = [" What do you want to do?", "", " ❯ 1. Stop and wait for limit to reset", "   2. Wait here, then continue automatically at 3pm",
                "   3. Switch to usage credits", "", " Enter to confirm · Esc to cancel"]
    let menu = rows.joined(separator: "\n")
    let stop = try #require(Hosting.limitPrompt(screen: menu))
    #expect(Hosting.limitPromptStep(stop) == .press("Enter"))
    let onCredits = menu.replacingOccurrences(of: " ❯ 1.", with: "   1.").replacingOccurrences(of: "   3.", with: " ❯ 3.")
    #expect(Hosting.limitPromptStep(try #require(Hosting.limitPrompt(screen: onCredits))) == .press("Up"))
    #expect(Hosting.accountPrompt(screen: menu) == nil)
}
