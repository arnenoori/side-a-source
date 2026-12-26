import SwiftUI
import UIKit

@MainActor
protocol KeyBarKeys: AnyObject {
    /// SwiftTerm's own: the next key from the keyboard is a control key.
    var control: Bool { get set }
    func key(_ bytes: [UInt8])
    func hideKeyboard()
}

/// The keys a phone's keyboard lacks, most used first. `main` fits a 375 pt phone; the rest scroll.
nonisolated enum BarKey: CaseIterable {
    case escape, shiftTab, controlC, up, down, newline
    case tab, controlO, controlR, left, right

    static let main: [Self] = [.escape, .shiftTab, .controlC, .up, .down, .newline]
    static let more: [Self] = [.tab, .controlO, .controlR, .left, .right]

    /// tmux reads the plain arrow whichever cursor mode it asked for, and gives the program the one it wants.
    func bytes(control: Bool) -> [UInt8] {
        switch self {
        case .escape: [0x1b]
        case .shiftTab: Array("\u{1B}[Z".utf8)
        case .controlC: [0x03]
        case .newline: [0x0a]
        case .tab: [0x09]
        case .controlO: [0x0f]
        case .controlR: [0x12]
        case .up: arrow("A", control)
        case .down: arrow("B", control)
        case .right: arrow("C", control)
        case .left: arrow("D", control)
        }
    }

    private func arrow(_ letter: String, _ control: Bool) -> [UInt8] {
        Array("\u{1B}[\(control ? "1;5" : "")\(letter)".utf8)
    }

    var repeats: Bool {
        switch self {
        case .up, .down, .left, .right: true
        default: false
        }
    }

    var text: String? {
        switch self {
        case .escape: "esc"
        case .shiftTab: "⇧tab"
        case .controlC: "⌃C"
        case .tab: "tab"
        case .controlO: "⌃O"
        case .controlR: "⌃R"
        default: nil
        }
    }

    var symbol: String? {
        switch self {
        case .up: "arrow.up"
        case .down: "arrow.down"
        case .left: "arrow.left"
        case .right: "arrow.right"
        case .newline: "arrow.turn.down.left"
        default: nil
        }
    }

    var label: String {
        switch self {
        case .escape: "Escape"
        case .shiftTab: "Shift Tab"
        case .controlC: "Control C"
        case .up: "Up"
        case .down: "Down"
        case .newline: "New Line"
        case .tab: "Tab"
        case .controlO: "Control O"
        case .controlR: "Control R"
        case .left: "Left"
        case .right: "Right"
        }
    }
}

/// `ctrl` holds for one key. A second tap at once locks it, as with the keyboard's own shift.
nonisolated struct ControlLatch {
    enum State { case off, once, locked }

    private(set) var state = State.off
    private var tapped = Date.distantPast

    var on: Bool { state != .off }

    mutating func tap(now: Date = .now) {
        switch state {
        case .off: state = .once
        case .once: state = now.timeIntervalSince(tapped) < 0.4 ? .locked : .off
        case .locked: state = .off
        }
        tapped = now
    }

    mutating func used() {
        if state == .once { state = .off }
    }
}

struct KeyBar: View {
    let keys: any KeyBarKeys
    private let look = TerminalLook()
    @State private var control = ControlLatch()
    @State private var taps = 0
    @State private var more = true

    private static let controlReset = Notification.Name("SwiftTerm.TerminalView.controlModifierReset")

    var body: some View {
        HStack(spacing: Self.gap) {
            ScrollView(.horizontal) {
                // Round the scrolling keys alone: glass is drawn by its container, which the scroll view's edge doesn't cut.
                GlassEffectContainer(spacing: Self.gap) {
                    HStack(spacing: Self.gap) {
                        ForEach(BarKey.main, id: \.self, content: key)
                        controlKey
                        ForEach(BarKey.more, id: \.self, content: key)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.x + $0.containerSize.width < $0.contentSize.width - 1 } action: { more = $1 }
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(more ? 0 : 1)], startPoint: .leading, endPoint: .trailing).frame(width: 14)
                }
            }
            Button { keys.hideKeyboard() } label: { KeyCap(symbol: "keyboard.chevron.compact.down") }
                .accessibilityLabel("Hide Keyboard")
        }
        .padding(.horizontal, Space.xs)
        .frame(maxHeight: .infinity)
        .buttonStyle(.plain)
        .foregroundStyle(look.text)
        .environment(\.colorScheme, look.scheme)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .sensoryFeedback(.selection, trigger: taps)
        .onReceive(NotificationCenter.default.publisher(for: Self.controlReset)) { _ in
            control.used()
            if control.on { keys.control = true }
        }
    }

    static let gap: CGFloat = 5

    private func key(_ key: BarKey) -> some View {
        Button {
            keys.key(key.bytes(control: control.on))
            control.used()
            keys.control = control.on
            taps += 1
        } label: {
            KeyCap(text: key.text, symbol: key.symbol)
        }
        .buttonRepeatBehavior(key.repeats ? .enabled : .disabled)
        .accessibilityLabel(key.label)
    }

    private var controlKey: some View {
        Button {
            control.tap()
            keys.control = control.on
            taps += 1
        } label: {
            KeyCap(text: "ctrl", lit: control.on, locked: control.state == .locked)
        }
        .accessibilityLabel("Control")
        .accessibilityValue(control.state == .locked ? "Locked" : control.on ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

private struct KeyCap: View {
    var text: String?
    var symbol: String?
    var lit = false
    var locked = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let look = TerminalLook()

    var body: some View {
        Group {
            if let symbol {
                Image(systemName: symbol).font(.callout.weight(.medium))
            } else {
                Text(text ?? "").font(.system(.footnote, design: .monospaced).weight(.medium)).underline(locked)
            }
        }
        .lineLimit(1)
        .fixedSize()
        .frame(width: 40, height: 40)
        .foregroundStyle(lit ? look.background : look.text)
        .background { if lit { Capsule().fill(look.text).transition(.opacity) } }
        .animation(Motion.snappy(reduceMotion), value: lit)
        .glassEffect(.regular.interactive(), in: .capsule)
        // The gap and the bar's edge answer too: 45 by 48 points.
        .padding(.vertical, 4)
        .padding(.horizontal, KeyBar.gap / 2)
        .contentShape(.rect)
        .padding(.horizontal, -KeyBar.gap / 2)
    }
}
