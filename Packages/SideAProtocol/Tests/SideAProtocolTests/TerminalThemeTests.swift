import SideAProtocol
import Testing

private let black = TerminalTheme.RGB(0x000000), white = TerminalTheme.RGB(0xFFFFFF)

@Test func contrastIsMeasuredAsWCAGDoes() {
    #expect(abs(black.contrast(with: white) - 21) < 0.001 && white.contrast(with: white) == 1)
    // The grey WebAIM names as the lightest that passes AA on white.
    #expect(abs(white.contrast(with: .init(0x767676)) - 4.54) < 0.01)
}

@Test(arguments: TerminalTheme.all) func everyThemeIsWholeAndReadable(theme: TerminalTheme) {
    #expect(theme.ansi.count == 16)
    #expect(theme.isDark == (theme.background.contrast(with: white) > theme.background.contrast(with: black)))
    #expect(theme.text.contrast(with: theme.background) >= 4)
    #expect(theme.text.contrast(with: theme.selection) >= 4)
    #expect(theme.cursor.contrast(with: theme.background) >= 3)
    // Red to cyan carry meaning (errors, changes, links), so each can be told from the background.
    for colour in theme.ansi[1...6] { #expect(colour.contrast(with: theme.background) >= 2.5, "\(theme.name) \(colour.hex)") }
}

@Test func aThemeCanAlwaysBeFoundAgain() {
    let themes = TerminalTheme.all
    #expect(Set(themes.map(\.id)).count == themes.count && Set(themes.map(\.name)).count == themes.count)
    #expect(themes.allSatisfy { TerminalTheme.named($0.id) == $0 })
    #expect(TerminalTheme.named(nil) == .sideA && TerminalTheme.named("from-a-newer-version") == .sideA)
}

@Test func aColourIsWrittenTheWayTheComputerReadsIt() {
    #expect(TerminalTheme.RGB(0x0A0B0C).hex == "#0a0b0c")
    #expect(TerminalTheme.dracula.reported == TermTheme(appearance: .dark, fg: "#f8f8f2", bg: "#282a36"))
    #expect(TerminalTheme.alucard.reported.appearance == .light)
}

@Test func eachProjectIsCreditedOnce() {
    #expect(TerminalTheme.credits.map(\.project) == ["Atom One Dark", "Catppuccin", "Dracula", "GitHub VS Code theme", "Gruvbox", "Nord", "Solarized", "Tokyo Night"])
}
