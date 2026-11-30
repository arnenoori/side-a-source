import SwiftUI
import WidgetKit

/// Concentric rings, outermost first, each as full as what is left of its limit: whole when untouched, a dot at the top
/// when out. The Accounts tab and the Accounts widget both draw these, so a ring reads the same in either.
public struct LimitRings: View {
    public struct Ring: Hashable, Sendable, Identifiable {
        public var id: String
        /// 0–100; nil when the limit wasn't read, which leaves only the track.
        public var left: Double?
        public var level: LimitLevel

        public init(id: String, left: Double?, level: LimitLevel) {
            self.id = id; self.left = left.map { min(max($0, 0), 100) }; self.level = level
        }

        /// From a used percentage, as the wire and the widget snapshot carry it.
        public init(id: String, used: Double?) {
            let left = used.map { Remaining.left(used: $0) }
            self.init(id: id, left: left.map(Double.init), level: LimitLevel(left: left))
        }
    }

    /// The user's accent for room; amber when close and red when out stay fixed, so they mean the same on every screen.
    public struct Palette: Sendable {
        public var normal: Color
        public var near: Color
        public var out: Color
        private let normalText: Color
        private let nearText: Color
        private let outText: Color

        public init(normal: UIColor, near: UIColor, out: UIColor = .systemRed) {
            self.normal = Color(uiColor: normal); self.near = Color(uiColor: near); self.out = Color(uiColor: out)
            normalText = Color(uiColor: normal.readable); nearText = Color(uiColor: near.readable); outText = Color(uiColor: out.readable)
        }

        /// Amber from the target's own "Amber" colour, which the app and the widgets both carry.
        public init(accent: Accent) {
            self.init(normal: accent.uiColor, near: UIColor(named: "Amber") ?? .systemOrange)
        }

        public func color(_ level: LimitLevel) -> Color {
            switch level {
            case .normal: normal
            case .near: near
            case .out: out
            case .unknown: .secondary
            }
        }

        /// The ring's colour, darkened or lightened until it reads as text, so a figure and its arc look alike.
        public func text(_ level: LimitLevel) -> Color {
            switch level {
            case .normal: normalText
            case .near: nearText
            case .out: outText
            case .unknown: .secondary
            }
        }
    }

    private let rings: [Ring]
    private let palette: Palette
    private let thickness: CGFloat?
    private let reveal: Double
    private let dimmed: Bool

    /// `thickness` is each ring's width as a share of the diameter; `reveal` scales every fill, for the sweep on appear;
    /// `dimmed` marks a reading that is no longer current.
    public init(_ rings: [Ring], palette: Palette, thickness: CGFloat? = nil, reveal: Double = 1, dimmed: Bool = false) {
        self.rings = rings; self.palette = palette; self.thickness = thickness; self.reveal = reveal; self.dimmed = dimmed
    }

    public var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let width = side * (thickness ?? Self.thickness(for: rings.count))
            // Wide enough that two rings of the same colour still read as two.
            let gap = side * Self.gap(for: rings.count)
            ZStack {
                ForEach(Array(rings.enumerated()), id: \.element.id) { index, ring in
                    ZStack {
                        // A neutral track, so only the arc says how much is left and an empty ring reads as empty.
                        Circle().stroke(Color(.tertiarySystemFill), lineWidth: width)
                        if let left = ring.left {
                            // Never less than a dot, so out looks the same at every size.
                            Circle()
                                .trim(from: 0, to: max(left / 100 * min(max(reveal, 0), 1), 0.0005))
                                .stroke(palette.color(ring.level).opacity(dimmed ? 0.4 : 1), style: StrokeStyle(lineWidth: width, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .widgetAccentable()
                        }
                    }
                    .padding(CGFloat(index) * (width + gap) + width / 2)
                }
            }
            .frame(width: side, height: side)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    public static func thickness(for count: Int) -> CGFloat { count >= 3 ? 0.095 : count == 2 ? 0.12 : 0.16 }
    static func gap(for count: Int) -> CGFloat { count >= 3 ? 0.04 : 0.05 }
}

/// Which ring a legend line names: the rings in outline with that one drawn in its colour.
public struct RingKey: View {
    private let position: Int
    private let count: Int
    private let color: Color
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 17

    public init(position: Int, of count: Int, color: Color) {
        self.position = position; self.count = max(count, 1); self.color = color
    }

    public var body: some View {
        // The same spacing as the rings it stands for, so the key looks like a small copy of them.
        let (width, gap) = (LimitRings.thickness(for: count), LimitRings.gap(for: count))
        ZStack {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .stroke(index == position ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary), lineWidth: index == position ? 2.75 : 1)
                    .padding(side * (width / 2 + CGFloat(index) * (width + gap)))
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

extension UIColor {
    /// The same hue, darker in light mode and lighter in dark, until it reads as text on a grouped cell (WCAG 4.5:1).
    public var readable: UIColor {
        UIColor { traits in
            let base = self.resolvedColor(with: traits)
            let dark = traits.userInterfaceStyle == .dark
            let background = UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
            guard base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else { return base }
            var color = base
            for _ in 0..<24 where color.contrast(with: background) < 4.5 {
                if dark {
                    if brightness < 1 { brightness = min(1, brightness + 0.05) } else { saturation = max(0, saturation - 0.05) }
                } else {
                    brightness = max(0, brightness - 0.04)
                }
                color = UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
            }
            return color
        }
    }

    /// The same hue dark enough for white text on it (4.5:1) in either appearance, for a filled button.
    public var underWhiteText: UIColor {
        UIColor { traits in
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
            let base = self.resolvedColor(with: traits)
            guard base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else { return base }
            var color = base
            for _ in 0..<24 where color.contrast(with: .white) < 4.5 {
                brightness = max(0, brightness - 0.04)
                color = UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1)
            }
            return color
        }
    }

    public func contrast(with other: UIColor) -> CGFloat {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private var luminance: CGFloat {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return 0 }
        func linear(_ value: CGFloat) -> CGFloat { value <= 0.039_28 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}
