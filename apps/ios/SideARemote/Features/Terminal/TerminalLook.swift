import SideAProtocol
import SwiftUI
import UIKit

/// How this device draws a terminal. Kept here and not on the computer: an iPad wants another size than an iPhone.
struct TerminalLook: DynamicProperty {
    static let sizes = 8.0...24.0

    @AppStorage(PrefKey.terminalTheme) private var themeID = TerminalTheme.sideA.id
    @AppStorage(PrefKey.terminalFont) var font = TerminalFont.sfMono
    @AppStorage(PrefKey.terminalFontSize) var size = 13.0
    @AppStorage(PrefKey.terminalCursor) var cursor = TerminalCursor.block

    var theme: TerminalTheme {
        get { .named(themeID) }
        nonmutating set { themeID = newValue.id }
    }

    var background: Color { Color(theme.background) }
    var text: Color { Color(theme.text) }
    var scheme: ColorScheme { theme.isDark ? .dark : .light }
}

/// The cursor a program gets when it doesn't ask for one of its own.
enum TerminalCursor: String, CaseIterable, Identifiable {
    case block, bar, underline

    var id: Self { self }

    var name: String {
        switch self {
        case .block: "Block"
        case .bar: "Bar"
        case .underline: "Underline"
        }
    }
}

extension UIColor {
    convenience init(_ rgb: TerminalTheme.RGB) {
        self.init(red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255, alpha: 1)
    }
}

extension Color {
    init(_ rgb: TerminalTheme.RGB) { self.init(uiColor: UIColor(rgb)) }
}
