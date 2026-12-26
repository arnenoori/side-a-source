import CoreText
import UIKit

/// The terminal's typefaces.
enum TerminalFont: String, CaseIterable, Identifiable {
    case sfMono = "sf-mono", menlo, jetBrainsMono = "jetbrains-mono"

    struct Faces {
        let normal: UIFont, bold: UIFont, italic: UIFont, boldItalic: UIFont
    }

    var id: Self { self }

    var name: String {
        switch self {
        case .sfMono: "SF Mono"
        case .menlo: "Menlo"
        case .jetBrainsMono: "JetBrains Mono"
        }
    }

    func faces(size: Double) -> Faces {
        Faces(normal: face(size), bold: face(size, bold: true), italic: face(size, italic: true), boldItalic: face(size, bold: true, italic: true))
    }

    func face(_ size: Double, bold: Bool = false, italic: Bool = false) -> UIFont {
        let base = named(bold: bold, italic: italic).flatMap { UIFont(name: $0, size: size) }?.fontDescriptor ?? Self.system(size, bold: bold, italic: italic)
        return UIFont(descriptor: base.addingAttributes([.cascadeList: Self.fallbacks]), size: size)
    }

    /// Nil for SF Mono, which only the system's own call hands out.
    private func named(bold: Bool, italic: Bool) -> String? {
        let style = bold ? (italic ? "BoldItalic" : "Bold") : (italic ? "Italic" : "Regular")
        switch self {
        case .sfMono: return nil
        case .menlo: return "Menlo-\(style)"
        case .jetBrainsMono:
            Self.registerBundled()
            // The cut without ligatures: a terminal shows the characters that were typed.
            return "JetBrainsMonoNL-\(style)"
        }
    }

    private static func system(_ size: Double, bold: Bool, italic: Bool) -> UIFontDescriptor {
        let plain = UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular).fontDescriptor
        guard italic else { return plain }
        return plain.withSymbolicTraits(bold ? [.traitBold, .traitItalic] : .traitItalic) ?? plain
    }

    /// No typeface here has every mark agents print. Left to itself iOS takes `⎿` from a Japanese font, half again as wide as a cell.
    private static let fallbacks = ["Menlo-Regular", "AppleSymbols", "STIXTwoMath-Regular"].map { UIFontDescriptor(name: $0, size: 0) }

    /// On first use rather than in Info.plist, so launching the app doesn't load fonts for a terminal nobody opened.
    private static func registerBundled() { _ = bundled }

    private static let bundled: Void = {
        for name in ["JetBrainsMonoNL-Regular", "JetBrainsMonoNL-Bold", "JetBrainsMonoNL-Italic", "JetBrainsMonoNL-BoldItalic"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "ttf") else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }()
}
