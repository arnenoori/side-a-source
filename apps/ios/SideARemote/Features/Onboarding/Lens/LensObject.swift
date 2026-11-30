import SideAProtocol
import SwiftUI

extension LensMotion {
    /// Onto the code: quick, with a little overshoot, like corners catching.
    static let snap = Animation.spring(duration: 0.3, bounce: 0.3)
    /// From one shape to the next. A spring, so a change mid-morph carries on from the current shape.
    static let morph = Animation.smooth(duration: 0.34)
    static let close = Animation.easeOut(duration: 0.52)
    static let fade = Animation.easeOut(duration: 0.2)
}

/// The one object: corners while aiming, then a tile whose border is the progress ring, the code's tile, the accent
/// disc with its check, or the warning. Its size and place come from the column; this draws it.
struct LensObject: View {
    let stage: LensStage
    /// Over the camera's frozen frame, which is always dark; from a link it's on the grouped background.
    let camera: Bool
    let window: ConfirmWindow?
    let host: HostOS
    let accent: Color
    let digit: CGFloat
    let locks: Int
    let failures: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let radius = LensGeometry.radius(stage)
        ZStack {
            tile(radius)
            ring(radius)
            corners(radius)
            glyph
                .id(glyphKey)
                .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
        }
        .keyframeAnimator(initialValue: 0.0, trigger: failures) { content, x in
            content.offset(x: x)
        } keyframes: { _ in
            LinearKeyframe(0, duration: LensMotion.shakeDelay)
            CubicKeyframe(-7, duration: 0.076)
            CubicKeyframe(6, duration: 0.095)
            CubicKeyframe(-3, duration: 0.095)
            CubicKeyframe(1, duration: 0.076)
            CubicKeyframe(0, duration: 0.038)
        }
    }

    private var tiled: Bool { !stage.aims }

    private func tile(_ radius: CGFloat) -> some View {
        ZStack {
            LensOutline(radius: radius)
                .fill(camera ? AnyShapeStyle(Color.white.opacity(0.1)) : AnyShapeStyle(Color(.secondarySystemGroupedBackground)))
            LensOutline(radius: radius)
                .stroke(camera ? AnyShapeStyle(LinearGradient(colors: [.white.opacity(0.3), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom))
                               : AnyShapeStyle(Color(.separator).opacity(0.5)), lineWidth: 0.5)
            LensOutline(radius: radius)
                .fill(accent)
                .opacity(stage == .paired ? 1 : 0)
        }
        .opacity(tiled ? 1 : 0)
    }

    private func ring(_ radius: CGFloat) -> some View {
        let comparing = stage.kind == .comparing
        let moving = stage.kind == .reaching
        return TimelineView(.animation(minimumInterval: comparing ? 1 : nil, paused: !(moving || comparing))) { context in
            let length = ringLength(at: context.date)
            let seconds = context.date.timeIntervalSinceReferenceDate
            LensRing(radius: radius, length: length,
                     start: moving && !reduceMotion ? (seconds / LensMotion.orbit).truncatingRemainder(dividingBy: 1) : 0)
                .stroke(ringColor(at: context.date), style: StrokeStyle(lineWidth: comparing ? 2.5 : 3, lineCap: .round))
                .opacity(moving && reduceMotion ? 0.65 + 0.35 * cos(2 * .pi * seconds / 1.4) : 1)
                // This curve drives the ring's frame too, so only the close in place gets its own; when the tile
                // changes shape the ring follows the morph, or it trails behind as an outline of the old shape.
                .animation(comparing ? .linear(duration: 1) : stage == .sending ? LensMotion.close : LensMotion.morph, value: length)
        }
        .opacity(tiled && stage != .paired ? 1 : 0)
    }

    private func ringLength(at date: Date) -> Double {
        switch stage {
        case .reaching: reduceMotion ? 1 : LensMotion.arc
        // Where the border will be a second on, reached linearly over that second: it drains without steps.
        case .comparing: window.map { $0.fraction(at: date.addingTimeInterval(1)) } ?? 1
        case .sending, .failed, .paired: 1
        case .scanning, .locked: LensMotion.arc
        }
    }

    private func ringColor(at date: Date) -> Color {
        switch stage {
        case .failed: .amber
        case .comparing: window?.low(at: date) == true ? .amber : accent
        default: accent
        }
    }

    private func corners(_ radius: CGFloat) -> some View {
        let style = StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round)
        return ZStack {
            LensCorners(radius: radius, arm: LensGeometry.corner).stroke(.white, style: style)
            LensCorners(radius: radius, arm: LensGeometry.corner).stroke(accent, style: style)
                .opacity(stage == .locked ? 1 : 0)
        }
        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
        .opacity(stage.aims ? 1 : 0)
        .keyframeAnimator(initialValue: 1.0, trigger: locks) { content, scale in
            content.scaleEffect(scale)
        } keyframes: { _ in
            LinearKeyframe(1, duration: 0.26)
            CubicKeyframe(1.045, duration: 0.13)
            CubicKeyframe(1, duration: 0.13)
        }
        .accessibilityHidden(true)
    }

    private var glyphKey: String {
        switch stage {
        case .scanning, .locked: "none"
        case .reaching, .sending: "host"
        case .comparing(let code, _): "code \(code)"
        case .paired: "check"
        case .failed(let failure): "failed \(failure.kind.symbol)"
        }
    }

    @ViewBuilder
    private var glyph: some View {
        switch stage {
        case .scanning, .locked:
            Color.clear.frame(width: 1, height: 1)
        case .reaching, .sending:
            Image(systemName: host.isMac ? "laptopcomputer" : "desktopcomputer")
                .font(.system(size: 50, weight: .light))
                .foregroundStyle(.primary)
                .accessibilityHidden(true)
        case .comparing(let code, _):
            LensDigits(code: code, size: digit)
        case .paired:
            LensCheckMark()
        case .failed(let failure):
            Image(systemName: failure.kind.symbol)
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(Color.amber)
                .accessibilityHidden(true)
        }
    }
}

/// The six digits to compare, in two groups of three, each settling in just after the one before.
struct LensDigits: View {
    let code: String
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        let groups = code.split(separator: " ").map { Array($0) }
        HStack(spacing: size * 0.44) {
            ForEach(groups.indices, id: \.self) { group in
                HStack(spacing: 2) {
                    ForEach(groups[group].indices, id: \.self) { index in
                        Text(String(groups[group][index]))
                            .frame(width: size * 0.62)
                            .opacity(shown ? 1 : 0)
                            .offset(y: shown || reduceMotion ? 0 : 6)
                            .animation(.easeOut(duration: reduceMotion ? 0.2 : 0.3).delay(Double(group * 3 + index) * 0.025 + Double(group) * 0.01),
                                       value: shown)
                    }
                }
            }
        }
        .font(.system(size: size, weight: .semibold, design: .rounded).monospacedDigit())
        .lineLimit(1)
        .foregroundStyle(.primary)
        .onAppear { shown = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(LensCopy.spelled(code))
    }
}

/// The check on the accent disc, drawn on as pairing finishes.
struct LensCheckMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    var body: some View {
        LensCheck()
            .trim(from: 0, to: drawn || reduceMotion ? 1 : 0)
            .stroke(.white, style: StrokeStyle(lineWidth: 6.5, lineCap: .round, lineJoin: .round))
            .frame(width: 64, height: 64)
            .onAppear {
                withAnimation(.easeOut(duration: 0.34).delay(LensMotion.checkDelay)) { drawn = true }
            }
            .accessibilityHidden(true)
    }
}
