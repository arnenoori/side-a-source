import SideAProtocol
import SwiftTerm
import UIKit

/// Text on screen that can't be read, because a program picked its colours for the other kind of background.
struct LostText: Equatable {
    /// Whether a command can be typed for the reader without touching a draft.
    let promptIsFree: Bool
}

/// What the page around the terminal asks of it.
final class TerminalCommands {
    nonisolated deinit {}

    weak var view: PhoneTerminalView?
    var send: (([UInt8]) -> Void)?
    private var wasTyping = false

    /// Puts the keyboard away while something else has the lower half, and back if it was up.
    func pauseTyping(_ paused: Bool) {
        if paused {
            wasTyping = view?.isFirstResponder ?? false
            view?.resignFirstResponder()
        } else if wasTyping {
            view?.becomeFirstResponder()
        }
    }

    /// Only at an empty prompt, looked at again now: someone may have typed since the button came up. The Return goes on its own,
    /// once the prompt shows the command and nothing else: a question that came up meanwhile would take it for a yes.
    func run(_ command: String) {
        view?.becomeFirstResponder()
        guard view?.promptIsFree == true else { return }
        send?(Array(command.utf8))
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(100))
                guard view?.promptHolds(command) == true else { continue }
                send?([0x0D])
                return
            }
        }
    }
}

extension TerminalCursor {
    var style: CursorStyle {
        let still = UIAccessibility.isReduceMotionEnabled
        return switch self {
        case .block: still ? .steadyBlock : .blinkBlock
        case .bar: still ? .steadyBar : .blinkBar
        case .underline: still ? .steadyUnderline : .blinkUnderline
        }
    }
}

extension TerminalView {
    func paint(_ theme: TerminalTheme) {
        installColors(theme.ansi.map { Color(red8: UInt16($0.red), green8: UInt16($0.green), blue8: UInt16($0.blue)) })
        nativeForegroundColor = UIColor(theme.text)
        // Not `backgroundColor` too: that clears the layer SwiftTerm paints this on.
        nativeBackgroundColor = UIColor(theme.background)
        caretColor = UIColor(theme.cursor)
        caretTextColor = UIColor(theme.background)
        selectedTextBackgroundColor = UIColor(theme.selection)
        // Black unless told, which no dark selection carries.
        selectedTextForegroundColor = UIColor(theme.text)
        // Text a program coloured for the other brightness stays legible, and so do a theme's faintest colours.
        minimumContrastRatio = 3
    }

    /// What is typed at Claude's own prompt, or nil without one: the last row that starts with `❯` and a no-break space, which
    /// neither a question nor a shell draws, with either a rule or more of the draft below it. Claude's suggestion is dim, and isn't typed.
    private var draft: (text: String, ends: Bool)? {
        guard let screen = terminalContentSnapshot(region: .viewport),
              let index = screen.rows.lastIndex(where: { $0.cells.prefix(2).map(\.text) == ["❯", "\u{A0}"] }),
              !screen.rows[(index + 1)...].contains(where: { $0.cells.contains { $0.text == "❯" } }) else { return nil }
        func isDim(_ cell: TerminalCellSnapshot) -> Bool { cell.attribute.style.contains(.dim) }
        var typed = screen.rows[index].cells.dropFirst(2)
        // The suggestion's first letter can be the cursor Claude draws itself.
        if typed.first?.attribute.style.contains(.inverse) == true, typed.dropFirst().first.map(isDim) == true { typed.removeFirst() }
        let text = typed.filter { !isDim($0) }.map { $0.isBlank ? " " : $0.text }.joined().trimmingCharacters(in: .whitespaces)
        let below = index + 1 < screen.rows.count ? screen.rows[index + 1].cells : []
        return (text, below.first?.text == "─")
    }

    /// A command sent at any other time would join someone's draft, or answer a question.
    var promptIsFree: Bool { promptHolds("") }

    func promptHolds(_ text: String) -> Bool { draft.map { $0.ends && $0.text == text } ?? false }

    /// The colours of the text on screen that no theme can change: a program picked them for its own idea of the background.
    var fixedTextColours: [TerminalTheme.RGB] {
        let cells = terminalContentSnapshot(region: .viewport)?.rows.flatMap(\.cells) ?? []
        return cells.compactMap { cell in
            // Rules and boxes are faint on purpose.
            guard !cell.isBlank, cell.text != " ", !cell.text.unicodeScalars.allSatisfy({ (0x2500...0x259F).contains($0.value) }), !cell.attribute.style.contains(.inverse), cell.attribute.bg == .defaultColor else { return nil }
            return TerminalTheme.RGB(fixed: cell.attribute.fg)
        }
    }
}

extension TerminalTheme.RGB {
    /// Nil for a colour the theme decides: the default one and the sixteen.
    init?(fixed colour: Attribute.Color) {
        switch colour {
        case .trueColor(let red, let green, let blue): self.init(UInt32(red) << 16 | UInt32(green) << 8 | UInt32(blue))
        // xterm's 256: a 6 × 6 × 6 cube from 16, then 24 greys.
        case .ansi256(let code) where code >= 232: self.init(UInt32(8 + 10 * (Int(code) - 232)) * 0x010101)
        case .ansi256(let code) where code >= 16:
            let level = { (step: Int) in UInt32(step == 0 ? 0 : 55 + 40 * step) }
            let index = Int(code) - 16
            self.init(level(index / 36) << 16 | level(index / 6 % 6) << 8 | level(index % 6))
        default: return nil
        }
    }
}

extension TerminalTheme {
    /// Whether a program's own text colours are lost on this background: they were picked for the other brightness.
    func hides(_ colours: [RGB]) -> Bool {
        guard colours.count >= 40 else { return false }
        return colours.filter { $0.contrast(with: background) < 1.8 }.count * 3 > colours.count
    }
}
