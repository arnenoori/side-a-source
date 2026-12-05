import SwiftUI

/// The panes, in sidebar order. The raw value is what `AccountStore.settingsTab` saves, so a pane that was a tab before
/// the sidebar keeps its old value ("remote" is iPhone's).
enum SettingsTab: String, CaseIterable {
    case accounts, providers, autopilot, pool, usage
    case sessions, terminal, notch, notifications
    case iphone = "remote", computers
    case general

    /// Reads a saved pane, including Setup, a tab before the sidebar: its first rows, the tools and Terminal, are in Terminal.
    init?(rawValue: String) {
        if rawValue == "setup" { self = .terminal; return }
        guard let tab = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = tab
    }

    static let groups: [[SettingsTab]] = [[.accounts, .providers, .autopilot, .pool, .usage], [.sessions, .terminal, .notch, .notifications],
                                          [.iphone, .computers], [.general]]

    var title: String {
        switch self {
        case .accounts: "Accounts"
        case .providers: "Providers"
        case .autopilot: "Autopilot"
        case .pool: "Pool"
        case .usage: "Usage"
        case .sessions: "Sessions"
        case .terminal: "Terminal"
        case .notch: "Notch"
        case .notifications: "Notifications"
        case .iphone: "iPhone"
        case .computers: "Computers"
        case .general: "General"
        }
    }

    /// Outline symbols, one weight, in their tiles as System Settings draws its own.
    var symbol: String {
        switch self {
        case .accounts: "person.2"
        case .providers: "cpu"
        case .autopilot: "arrow.triangle.2.circlepath"
        case .pool: "square.stack.3d.up"
        case .usage: "chart.bar"
        case .sessions: "rectangle.on.rectangle"
        case .terminal: "terminal"
        case .notch: "menubar.rectangle"
        case .notifications: "bell"
        case .iphone: "iphone"
        case .computers: "desktopcomputer"
        case .general: "gearshape"
        }
    }

    /// The symbol's font size against its tile, so its longer side is 55% of the tile whatever its shape: the longer
    /// side of each symbol's ink at 100 pt, medium weight, is person.2 138, the arrows 120, the stack 109, chart.bar 129,
    /// the rectangles 124, terminal and the menu bar 117, bell 101, iphone 106, desktopcomputer 119, gearshape 105.
    var glyphScale: CGFloat {
        switch self {
        case .accounts: 0.40
        case .providers: 0.47
        case .autopilot: 0.46
        case .pool: 0.50
        case .usage: 0.43
        case .sessions: 0.44
        case .terminal, .notch: 0.47
        case .notifications: 0.54
        case .iphone: 0.52
        case .computers: 0.46
        case .general: 0.52
        }
    }

    /// A device's screen is a second, translucent layer of its symbol; left out, the device is an outline like the rest.
    var dropsScreen: Bool { self == .iphone || self == .computers }

    var tint: Color {
        switch self {
        case .accounts: .blue
        case .providers: .mint
        case .autopilot: .purple
        case .pool: .teal
        case .usage: .green
        case .sessions: .orange
        case .terminal: Color(white: 0.3)
        case .notch: Color(white: 0.1)
        case .notifications: .red
        case .iphone: .indigo
        case .computers: .cyan
        case .general: .gray
        }
    }

    /// ⌘1–⌘9 in sidebar order. The sidebar’s
    /// arrow keys and search reach them.
    var shortcut: KeyEquivalent? {
        guard let index = Self.allCases.firstIndex(of: self), index < 9 else { return nil }
        return KeyEquivalent(Character(String(index + 1)))
    }
}

/// The square, coloured icon a pane has in the sidebar, as System Settings draws its own.
struct SettingsTile: View {
    let tab: SettingsTab
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: tab.symbol)
            .font(.system(size: size * tab.glyphScale, weight: .medium))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, tab.dropsScreen ? Color.clear : .white)
            .frame(width: size, height: size)
            .background(tab.tint.gradient, in: .rect(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}
