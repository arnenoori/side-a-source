#if canImport(SwiftUI)
import SwiftUI
#endif

/// The colours that say how a session is doing, one table for the Mac and the phone. The system's own orange and green
/// are about 2:1 on white. `StatusColorTests` measures these on everything they are drawn on: words reach 4.5:1 and
/// marks 3:1, and more with Increase Contrast.
public struct StatusColor: Sendable {
    /// `0xRRGGBB`.
    public let light, dark, lightContrast, darkContrast: UInt32

    /// The mark of a session that waits for a person.
    public static let waiting = StatusColor(light: 0xC25E00, dark: 0xFFB23E, lightContrast: 0xA34E00, darkContrast: 0xFFC266)
    /// The same in words, which need to be darker.
    public static let waitingText = StatusColor(light: 0x8F5400, dark: 0xFFC266, lightContrast: 0x6B3E00, darkContrast: 0xFFD596)
    /// Behind a black label: Allow, and the count of what waits.
    public static let waitingFill = StatusColor(light: 0xF29D0B, dark: 0xFFB23E, lightContrast: 0xC27A00, darkContrast: 0xFFC266)
    /// Finished, or the account in use.
    public static let ready = StatusColor(light: 0x157030, dark: 0x30D158, lightContrast: 0x0A5722, darkContrast: 0x5BE584)
    /// Stopped by a usage limit, or making no progress. Gray: nothing asks for an answer.
    public static let limited = StatusColor(light: 0x636368, dark: 0xABABB1, lightContrast: 0x48484A, darkContrast: 0xD1D1D6)

    func value(isDark: Bool, strong: Bool) -> UInt32 {
        isDark ? (strong ? darkContrast : dark) : (strong ? lightContrast : light)
    }
}

#if canImport(SwiftUI)
extension StatusColor {
    public var color: Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            let part = Self.parts(value(isDark: match == .darkAqua || match == .accessibilityHighContrastDarkAqua,
                                        strong: match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua))
            return NSColor(srgbRed: part.red, green: part.green, blue: part.blue, alpha: 1)
        })
        #else
        Color(uiColor: UIColor { traits in
            let part = Self.parts(value(isDark: traits.userInterfaceStyle == .dark, strong: traits.accessibilityContrast == .high))
            return UIColor(red: part.red, green: part.green, blue: part.blue, alpha: 1)
        })
        #endif
    }

    private static func parts(_ value: UInt32) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        (CGFloat(value >> 16 & 255) / 255, CGFloat(value >> 8 & 255) / 255, CGFloat(value & 255) / 255)
    }
}
#endif
