import SideAProtocol
import SwiftUI

/// A session's state at the head of its row. Work in progress is the loudest thing on the list and finished work the
/// quietest; each state has its own shape, so none of them needs colour to read.
struct StatusGlyph: View {
    let glyph: RowGlyph
    /// Off while the Mac isn't connected: the row is the last state it reported, and a sweep would say work goes on.
    var moving = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 22

    init(_ glyph: RowGlyph, moving: Bool = true) {
        self.glyph = glyph
        self.moving = moving
    }

    init(phase: SessionPhase, spins: Bool = true) {
        self.init(RowGlyph(phase), moving: spins)
    }

    private var line: CGFloat { max(1.5, (size * 0.095).rounded(.toNearestOrEven)) }
    private var ring: CGFloat { size * 0.8 }

    var body: some View {
        state
            .frame(width: size, height: size)
            .swaps(on: glyph)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var state: some View {
        switch glyph {
        case .working:
            ZStack {
                Circle().stroke(.tint.opacity(0.22), lineWidth: line)
                Sweep(lineWidth: line, turning: moving && !reduceMotion)
                    .foregroundStyle(.tint)
            }
            .frame(width: ring - line, height: ring - line)
        case .stalled:
            ZStack {
                Circle().stroke(Color.limited, lineWidth: line)
                Image(systemName: "hourglass")
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundStyle(Color.limited)
            }
            .frame(width: ring - line, height: ring - line)
        case .question: disc("questionmark")
        case .approval: disc("hand.raised.fill")
        case .attention: disc("exclamationmark")
        case .ready: symbol("checkmark.circle", AnyShapeStyle(.secondary))
        case .idle: symbol("checkmark.circle", AnyShapeStyle(.tertiary))
        case .stopped: symbol("circle.dashed", AnyShapeStyle(.tertiary))
        case .failed: symbol("exclamationmark.circle", AnyShapeStyle(Color.destructive))
        }
    }

    /// Needs you: the one filled shape on the list, with what it waits for inside.
    private func disc(_ name: String) -> some View {
        ZStack {
            Circle().fill(Color.amber)
            Image(systemName: name)
                .font(.system(size: size * 0.42, weight: .bold))
                .foregroundStyle(Color(.systemBackground))
        }
        .frame(width: ring, height: ring)
    }

    private func symbol(_ name: String, _ style: AnyShapeStyle) -> some View {
        Image(systemName: name)
            .font(.system(size: ring * 0.97, weight: .regular))
            .foregroundStyle(style)
    }

    /// For a menu row, which draws its icons as templates: the row's colours are baked into the image.
    static func menuImage(_ phase: SessionPhase) -> UIImage {
        let colors = Self.colors(phase)
        let palette = UIImage.SymbolConfiguration(paletteColors: [UIColor(colors.primary), UIColor(colors.secondary)])
        return UIImage(systemName: symbol(phase), withConfiguration: palette)?.withRenderingMode(.alwaysOriginal) ?? UIImage()
    }

    static func symbol(_ phase: SessionPhase) -> String {
        switch phase {
        case .needsYou: "circle.circle.fill"
        case .working: "circle.dotted"
        case .ready: "checkmark.circle"
        case .idle: "circle"
        }
    }

    static func colors(_ phase: SessionPhase) -> (primary: Color, secondary: Color) {
        switch phase {
        case .needsYou: (.amber, .amber.opacity(0.3))
        case .working: (Color(.secondaryLabel), Color(.secondaryLabel))
        case .ready: (Color(.secondaryLabel), Color(.secondaryLabel))
        case .idle: (Color(.tertiaryLabel), Color(.tertiaryLabel))
        }
    }
}

/// A quarter of the ring that turns. Started on appear and stopped on disappear, so a row scrolled away and back
/// turns again, and a row whose Mac drops stops where it is.
private struct Sweep: View {
    let lineWidth: CGFloat
    let turning: Bool
    @State private var shown = false

    private var spinning: Bool { shown && turning }

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .rotationEffect(.degrees(spinning ? 270 : -90))
            .animation(spinning ? .linear(duration: 1.1).repeatForever(autoreverses: false) : nil, value: spinning)
            .onAppear { shown = true }
            .onDisappear { shown = false }
    }
}

struct DiscGlyph: View {
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            Circle().fill(.secondary.opacity(0.35))
            Circle().strokeBorder(.secondary.opacity(0.6), lineWidth: size * 0.06)
            Circle().fill(.secondary).frame(width: size * 0.3)
            Circle().fill(Color(.systemBackground)).frame(width: size * 0.1)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
