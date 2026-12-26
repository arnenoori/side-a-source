import SideAProtocol
import SwiftUI

/// The Aa button's sheet. The terminal above it is the preview: every choice shows there at once.
struct TerminalLookSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section { TerminalTextRows() }
                TerminalThemeSections()
            }
            .contentMargins(.top, Space.xs, for: .scrollContent)
            .navigationTitle("Theme and Font")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .presentationContentInteraction(.scrolls)
    }
}

/// Font and size, the same two rows in the sheet and in Settings.
struct TerminalTextRows: View {
    private let look = TerminalLook()

    var body: some View {
        Picker("Font", selection: look.$font) {
            ForEach(TerminalFont.allCases) { Text($0.name).tag($0) }
        }
        Stepper(value: look.$size, in: TerminalLook.sizes) {
            LabeledContent("Size") { Text("\(Int(look.size)) pt").monospacedDigit() }
        }
    }
}

/// Dark themes, then light ones. A row is the theme: its name in its own text colour on its own background.
struct TerminalThemeSections: View {
    private let look = TerminalLook()

    var body: some View {
        ForEach([true, false], id: \.self) { dark in
            Section {
                ForEach(TerminalTheme.all.filter { $0.isDark == dark }) { theme in
                    Button { look.theme = theme } label: {
                        TerminalThemeRow(theme: theme, font: look.font, chosen: theme == look.theme)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color(theme.background))
                    .listRowSeparator(.hidden)
                }
            }
        }
        .sensoryFeedback(.selection, trigger: look.theme.id)
    }
}

private struct TerminalThemeRow: View {
    let theme: TerminalTheme
    let font: TerminalFont
    let chosen: Bool
    @ScaledMetric(relativeTo: .body) private var nameSize = 15.0
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: Space.s) {
            Text(theme.name)
                .font(Font(font.face(nameSize)))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Spacer(minLength: Space.xs)
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 3) {
                    // Red, green, yellow, blue, magenta, cyan.
                    ForEach(1..<7) { Capsule().fill(Color(theme.ansi[$0])).frame(width: 5, height: 16) }
                }
            }
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .opacity(chosen ? 1 : 0)
        }
        .foregroundStyle(Color(theme.text))
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(theme.name), \(theme.isDark ? "dark" : "light")")
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
    }
}

/// Settings › Terminal: the same choices with a still terminal to see them in, and the cursor.
struct TerminalSettingsSection: View {
    private let look = TerminalLook()

    var body: some View {
        Section("Terminal") {
            TerminalStill().listRowInsets(EdgeInsets())
            NavigationLink(value: SettingsPage.terminalTheme) { LabeledContent("Theme", value: look.theme.name) }
            TerminalTextRows()
            Picker("Cursor", selection: look.$cursor) {
                ForEach(TerminalCursor.allCases) { Text($0.name).tag($0) }
            }
        }
    }
}

struct TerminalThemePage: View {
    var body: some View {
        List {
            Section { TerminalStill().listRowInsets(EdgeInsets()) }
            TerminalThemeSections()
        }
        .navigationTitle("Theme")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A few lines of a made-up session in the chosen look, for where there is no live terminal behind the choice.
private struct TerminalStill: View {
    private let look = TerminalLook()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            line(plain("❯ make the relay test reliable"))
            line(paint("⏺", 2) + plain(" Update(LinkTests.swift)"))
            line(plain("  ⎿  ") + paint("41 -  sleep(0.2)", 1))
            line(plain("     ") + paint("41 +  await link.isUp", 2))
            line(paint("⏺", 2) + plain(" Bash(swift test)"))
            line(plain("  ⎿  ") + paint("warning:", 3) + plain(" ") + paint("Link.swift:88", 6))
            line(plain("❯ ") + cursor)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.background)
        .accessibilityHidden(true)
    }

    private func line(_ text: AttributedString) -> some View {
        Text(text).font(Font(look.font.face(look.size))).lineLimit(1).fixedSize().frame(maxWidth: .infinity, alignment: .leading).clipped()
    }

    private func plain(_ text: String) -> AttributedString {
        var piece = AttributedString(text)
        piece.foregroundColor = look.text
        return piece
    }

    private func paint(_ text: String, _ colour: Int) -> AttributedString {
        var piece = AttributedString(text)
        piece.foregroundColor = Color(look.theme.ansi[colour])
        return piece
    }

    private var cursor: AttributedString {
        let shape = switch look.cursor {
        case .block: "█"
        case .bar: "▏"
        case .underline: "▁"
        }
        var piece = AttributedString(shape)
        piece.foregroundColor = Color(look.theme.cursor)
        return piece
    }
}
