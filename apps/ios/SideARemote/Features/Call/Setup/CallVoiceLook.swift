import Foundation
import SideAProtocol
import UIKit

/// How a voice looks in the picker: its light, its name, and its accent where that tells the user something.
enum CallVoiceLook {
    /// Hue in degrees, saturation and brightness. Spread around the wheel so each voice is its own colour and the next
    /// page is always a clear step away, and chosen for the name where it has one: coral warm, cedar amber wood, shimmer
    /// gold, sage green, marin sea blue, cinder ember, pearl and stone pale. OpenAI says nothing of how any voice sounds,
    /// so the colours say nothing of that either. The warm ones lean to amber and are kept saturated: a yellow dimmed
    /// into the dark page reads as olive or khaki, an amber as warm light.
    static let lights: [String: (hue: Double, saturation: Double, brightness: Double)] = [
        "coral": (8, 0.62, 1), "cedar": (32, 0.9, 1), "shimmer": (50, 0.86, 1), "sage": (108, 0.42, 0.86),
        "alloy": (172, 0.55, 0.86), "marin": (198, 0.78, 1), "echo": (226, 0.66, 1), "ash": (252, 0.34, 0.92),
        "verse": (282, 0.56, 1), "ballad": (328, 0.5, 1),
        "gleam": (170, 0.6, 1), "meridian": (210, 0.62, 1), "halo": (40, 0.85, 1), "vesper": (268, 0.55, 0.95),
        "pearl": (330, 0.28, 1), "ripple": (188, 0.66, 0.95), "quartz": (300, 0.35, 0.98), "stone": (220, 0.3, 0.85),
        "beacon": (22, 0.75, 1), "delta": (140, 0.5, 0.85), "cinder": (4, 0.75, 0.95), "bossa": (30, 0.85, 1),
        "tempo": (320, 0.6, 1), "calandria": (52, 0.8, 1), "compas": (240, 0.6, 1), "hornero": (15, 0.68, 0.9),
        "luciernaga": (80, 0.65, 1), "destello": (44, 0.88, 1), "nuri": (280, 0.5, 1), "juni": (120, 0.5, 0.92),
        "flitz": (195, 0.7, 1), "brise": (165, 0.42, 1), "sillage": (260, 0.4, 1), "nira": (340, 0.55, 1),
        "harema": (12, 0.6, 1), "shida": (130, 0.55, 0.85), "noeul": (18, 0.7, 1),
    ]

    /// The orb's turn round the colour wheel, from the user's accent to the voice's hue: the orb keeps its own depth and
    /// brightness, and only the hue is the voice's. Its deep shades sit a little further round, toward green, which takes
    /// a gold to olive: a warm voice's orb aims that much short.
    static func turn(_ name: String, from accent: UIColor) -> Double {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        accent.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        var target: CGFloat = 0
        light(name).getHue(&target, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let warm = (36.0 / 360...62.0 / 360).contains(Double(target)) ? 6.0 / 360 : 0
        return Double(target - hue) - warm
    }

    /// The light as it glows into the dark page: a yellow dimmed that far reads as olive, so the warm ones glow a little
    /// further toward amber.
    static func glow(_ name: String) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        light(name).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        guard (36.0 / 360...62.0 / 360).contains(Double(hue)) else { return light(name) }
        return UIColor(hue: hue - 8.0 / 360, saturation: max(saturation, 0.9), brightness: brightness, alpha: 1)
    }

    static func light(_ name: String) -> UIColor {
        if let light = lights[name] {
            return UIColor(hue: light.hue / 360, saturation: light.saturation, brightness: light.brightness, alpha: 1)
        }
        // A voice a later Mac adds: a hue from its name, steady from one launch to the next.
        let hue = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 360 }
        return UIColor(hue: Double(hue) / 360, saturation: 0.6, brightness: 1, alpha: 1)
    }

    static func name(_ voice: CallVoice) -> String { voice.name.capitalized }

    /// The language a voice's accent is in, the last word of how OpenAI names it ("Southern US English": English), which
    /// groups the scrubber; nil for the voices OpenAI lists with no accent.
    static func language(_ voice: CallVoice) -> String? {
        voice.accent.flatMap { $0.split(separator: " ").last.map(String.init) }
    }

    /// Where an accent OpenAI names is spoken, so it is left unsaid to someone whose own locale is that one.
    static let accentLocales: [String: (language: String, regions: Set<String>?)] = [
        "North American English": ("en", ["US", "CA"]),
        "British English": ("en", ["GB"]),
        "Australian English": ("en", ["AU"]),
        "Irish English": ("en", ["IE"]),
        "Filipino English": ("en", ["PH"]),
        "Brazilian Portuguese": ("pt", ["BR"]),
        "Argentine Spanish": ("es", ["AR"]),
        "Mexican Spanish": ("es", ["MX"]),
        "German": ("de", nil),
        "French": ("fr", nil),
        "Hindi": ("hi", nil),
        "Japanese": ("ja", nil),
        "Korean": ("ko", nil),
    ]

    /// The accent to show, or nil where it is the user's own. One this table doesn't place (a regional accent such as
    /// Southern US English, or one a later Mac sends) is always shown.
    static func accent(_ voice: CallVoice, locale: Locale = .current) -> String? {
        guard let accent = voice.accent else { return nil }
        guard let place = accentLocales[accent], let language = locale.language.languageCode?.identifier else { return accent }
        guard language == place.language else { return accent }
        guard let regions = place.regions else { return nil }
        return locale.region.map { regions.contains($0.identifier) } == true ? nil : accent
    }
}
