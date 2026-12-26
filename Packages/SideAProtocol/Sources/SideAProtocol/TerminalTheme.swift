import Foundation

/// A terminal's colours, one table for the phone and the Mac, so a theme's name means the same colours in both apps.
/// The values are the ones each project publishes for terminals; the comment on a theme says where, and what is ours.
public struct TerminalTheme: Identifiable, Hashable, Sendable {
    /// Kept in the reader's preferences: never rename one.
    public let id: String
    public let name: String
    public let isDark: Bool
    public let background: RGB
    public let text: RGB
    public let cursor: RGB
    public let selection: RGB
    /// Black, red, green, yellow, blue, magenta, cyan, white, then the bright eight.
    public let ansi: [RGB]
    /// Nil for Side A's own.
    public let credit: Credit?

    public struct RGB: Hashable, Sendable {
        public let red: UInt8, green: UInt8, blue: UInt8

        public init(_ value: UInt32) {
            red = UInt8(truncatingIfNeeded: value >> 16)
            green = UInt8(truncatingIfNeeded: value >> 8)
            blue = UInt8(truncatingIfNeeded: value)
        }

        /// "#rrggbb", as `TermTheme` carries it.
        public var hex: String { "#" + [red, green, blue].map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined() }

        /// From 1 (the same) to 21 (black on white), as WCAG measures it.
        public func contrast(with other: RGB) -> Double {
            (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
        }

        private var luminance: Double {
            func linear(_ value: UInt8) -> Double {
                let share = Double(value) / 255
                return share <= 0.04045 ? share / 12.92 : pow((share + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }
    }

    /// Whose palette it is, for the Acknowledgements page.
    public struct Credit: Hashable, Sendable {
        public let project: String
        public let license: String
    }

    /// What the phone tells the computer when it attaches, so a program that asks for the colours hears these.
    public var reported: TermTheme { TermTheme(appearance: isDark ? .dark : .light, fg: text.hex, bg: background.hex) }

    /// A theme that is gone, or that a newer version saved, reads as Side A.
    public static func named(_ id: String?) -> TerminalTheme { all.first { $0.id == id } ?? sideA }

    /// Dark ones first, then light. Side A leads each; the rest are by name.
    public static let all = [sideA, catppuccinMocha, dracula, gitHubDark, gruvboxDark, nord, oneDark, solarizedDark, tokyoNight,
                             sideALight, alucard, gitHubLight]

    /// Each project once, by name.
    public static let credits = Set(all.compactMap(\.credit)).sorted { $0.project < $1.project }

    private init(_ id: String, _ name: String, dark: Bool, background: UInt32, text: UInt32, cursor: UInt32, selection: UInt32,
                 normal: [UInt32], bright: [UInt32], credit: Credit?) {
        self.id = id; self.name = name; isDark = dark; self.credit = credit
        self.background = RGB(background); self.text = RGB(text); self.cursor = RGB(cursor); self.selection = RGB(selection)
        ansi = (normal + bright).map(RGB.init)
    }
}

extension TerminalTheme {
    private static let mit = "MIT License"
    private static let draculaCredit = Credit(project: "Dracula", license: mit)
    private static let gitHubCredit = Credit(project: "GitHub VS Code theme", license: mit)

    // github.com/primer/github-vscode-theme, "terminal.ansi*". It draws the selection at 40%; ours is that over the background.
    private static let gitHubDarkNormal: [UInt32] = [0x656C76, 0xFF7B72, 0x3FB950, 0xD29922, 0x58A6FF, 0xBE8FFF, 0x39C5CF, 0xD1D7E0]
    private static let gitHubDarkBright: [UInt32] = [0x9198A1, 0xFFA198, 0x56D364, 0xE3B341, 0x79C0FF, 0xD2A8FF, 0x56D4DD, 0xF0F6FC]
    private static let gitHubLightNormal: [UInt32] = [0x1F2328, 0xCF222E, 0x116329, 0x4D2D00, 0x0969DA, 0x8250DF, 0x1B7C83, 0x59636E]
    private static let gitHubLightBright: [UInt32] = [0x393F46, 0xA40E26, 0x1A7F37, 0x633C01, 0x218BFF, 0xA475F9, 0x3192AA, 0x818B98]

    /// Side A's own ground and text with GitHub's sixteen.
    public static let sideA = TerminalTheme(
        "side-a", "Side A", dark: true, background: 0x0F1312, text: 0xE6E8E6, cursor: 0xE6E8E6, selection: 0x2E4A43,
        normal: gitHubDarkNormal, bright: gitHubDarkBright, credit: nil)
    public static let sideALight = TerminalTheme(
        "side-a-light", "Side A Light", dark: false, background: 0xFBFCFB, text: 0x1B1F1D, cursor: 0x1B1F1D, selection: 0xCFE3DB,
        normal: gitHubLightNormal, bright: gitHubLightBright, credit: nil)

    public static let gitHubDark = TerminalTheme(
        "github-dark", "GitHub Dark", dark: true, background: 0x0D1117, text: 0xF0F6FC, cursor: 0x4493F8, selection: 0x1E4273,
        normal: gitHubDarkNormal, bright: gitHubDarkBright, credit: gitHubCredit)
    public static let gitHubLight = TerminalTheme(
        "github-light", "GitHub Light", dark: false, background: 0xFFFFFF, text: 0x1F2328, cursor: 0x0969DA, selection: 0xBBDFFF,
        normal: gitHubLightNormal, bright: gitHubLightBright, credit: gitHubCredit)

    // draculatheme.com/spec, "ANSI Color Palette". Alucard is Dracula's light one. The spec names no cursor; Dracula's own
    // terminal ports use the text colour, so both do here.
    public static let dracula = TerminalTheme(
        "dracula", "Dracula", dark: true, background: 0x282A36, text: 0xF8F8F2, cursor: 0xF8F8F2, selection: 0x44475A,
        normal: [0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2],
        bright: [0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF], credit: draculaCredit)
    public static let alucard = TerminalTheme(
        "alucard", "Alucard", dark: false, background: 0xFFFBEB, text: 0x1F1F1F, cursor: 0x1F1F1F, selection: 0xCFCFDE,
        normal: [0xFFFBEB, 0xCB3A2A, 0x14710A, 0x846E15, 0x644AC9, 0xA3144D, 0x036A96, 0x1F1F1F],
        bright: [0x6C664B, 0xD74C3D, 0x198D0C, 0x9E841A, 0x7862D0, 0xBF185A, 0x047FB4, 0x2C2B31], credit: draculaCredit)

    // github.com/catppuccin/ghostty, catppuccin-mocha.conf.
    public static let catppuccinMocha = TerminalTheme(
        "catppuccin-mocha", "Catppuccin Mocha", dark: true, background: 0x1E1E2E, text: 0xCDD6F4, cursor: 0xF5E0DC, selection: 0x353749,
        normal: [0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8],
        bright: [0x585B70, 0xF37799, 0x89D88B, 0xEBD391, 0x74A8FC, 0xF2AEDE, 0x6BD7CA, 0xBAC2DE], credit: Credit(project: "Catppuccin", license: mit))

    // github.com/folke/tokyonight.nvim, extras/ghostty/tokyonight_night.
    public static let tokyoNight = TerminalTheme(
        "tokyo-night", "Tokyo Night", dark: true, background: 0x1A1B26, text: 0xC0CAF5, cursor: 0xC0CAF5, selection: 0x283457,
        normal: [0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6],
        bright: [0x414868, 0xFF899D, 0x9FE044, 0xFABA4A, 0x8DB0FF, 0xC7A9FF, 0xA4DAFF, 0xC0CAF5],
        credit: Credit(project: "Tokyo Night", license: "Apache License 2.0"))

    // github.com/morhetz/gruvbox-contrib, gruvbox-dark.xresources; the selection is gruvbox.vim's own (Visual, bg3).
    public static let gruvboxDark = TerminalTheme(
        "gruvbox-dark", "Gruvbox Dark", dark: true, background: 0x282828, text: 0xEBDBB2, cursor: 0xEBDBB2, selection: 0x665C54,
        normal: [0x282828, 0xCC241D, 0x98971A, 0xD79921, 0x458588, 0xB16286, 0x689D6A, 0xA89984],
        bright: [0x928374, 0xFB4934, 0xB8BB26, 0xFABD2F, 0x83A598, 0xD3869B, 0x8EC07C, 0xEBDBB2], credit: Credit(project: "Gruvbox", license: mit))

    // github.com/nordtheme/alacritty, nord.yaml.
    public static let nord = TerminalTheme(
        "nord", "Nord", dark: true, background: 0x2E3440, text: 0xD8DEE9, cursor: 0xD8DEE9, selection: 0x4C566A,
        normal: [0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0],
        bright: [0x4C566A, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x8FBCBB, 0xECEFF4], credit: Credit(project: "Nord", license: mit))

    // github.com/altercation/solarized, xresources/solarized. Bright black is the background itself, as its author made it.
    public static let solarizedDark = TerminalTheme(
        "solarized-dark", "Solarized Dark", dark: true, background: 0x002B36, text: 0x839496, cursor: 0x93A1A1, selection: 0x073642,
        normal: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5],
        bright: [0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3], credit: Credit(project: "Solarized", license: mit))

    // github.com/atom/atom, one-dark-syntax (colors.less, syntax-variables.less). Atom had no terminal order; this is the usual one.
    public static let oneDark = TerminalTheme(
        "one-dark", "One Dark", dark: true, background: 0x282C34, text: 0xABB2BF, cursor: 0x528BFF, selection: 0x3E4451,
        normal: [0x282C34, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF],
        bright: [0x5C6370, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xFFFFFF], credit: Credit(project: "Atom One Dark", license: mit))
}
