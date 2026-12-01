import SideARemoteShared
import SwiftUI

/// What the call's own controls do. Where the sound goes is the system's picker's (`CallRouteButton`), not the call's.
enum CallControlAction: Hashable {
    case mute
    case end

    func perform(on call: CallModel) {
        switch self {
        case .mute: call.toggleMute()
        case .end: call.end()
        }
    }
}

/// Mute, Audio and End in one glass capsule, as FaceTime groups its controls.
struct CallControlBar: View {
    let call: CallModel
    @ScaledMetric(relativeTo: .title2) private var size: CGFloat = 62

    private var side: CGFloat { min(size, 80) }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: Space.s)
            Button { perform(.mute) } label: {
                CallControlFace(symbol: "mic.slash.fill", style: call.muted ? .on : .off, side: side)
            }
            .accessibilityLabel("Mute")
            .accessibilityValue(call.muted ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
            .keyboardShortcut("m", modifiers: [.command, .shift])
            Spacer(minLength: Space.s)
            CallRouteButton(side: side)
            Spacer(minLength: Space.s)
            Button { perform(.end) } label: {
                CallControlFace(symbol: "phone.down.fill", style: .end, side: side)
            }
            .accessibilityLabel("End Call")
            .disabled(call.state.isEnding)
            Spacer(minLength: Space.s)
        }
        .buttonStyle(CallControlPress())
        .padding(.vertical, Space.xs + 2)
        .frame(maxWidth: 420)
        // Clear glass: on black, regular glass has nothing to show through it and reads as a grey slab.
        .glassEffect(.clear, in: .capsule)
        .disabled(call.state.isOver)
        .sensoryFeedback(.impact(weight: .light), trigger: call.muted)
        .sensoryFeedback(.impact(weight: .heavy), trigger: call.state.isEnding) { _, ending in ending }
    }

    private func perform(_ action: CallControlAction) { action.perform(on: call) }
}

/// One round control: quiet glass when off, white when on, red to end, the accent's glyph on quiet glass for Audio.
struct CallControlFace: View {
    enum Style { case off, on, end, accent }

    let symbol: String
    let style: Style
    let side: CGFloat

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.36, weight: .semibold))
            .foregroundStyle(glyph)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: side, height: side)
            .background(fill, in: .circle)
            .contentShape(.circle)
            .animation(.easeOut(duration: 0.15), value: style)
    }

    private var glyph: AnyShapeStyle {
        switch style {
        case .on: AnyShapeStyle(Color.black)
        case .accent: AnyShapeStyle(.tint)
        case .off, .end: AnyShapeStyle(Color.white)
        }
    }

    private var fill: Color {
        switch style {
        case .off, .accent: .white.opacity(0.14)
        case .on: .white
        case .end: .destructive
        }
    }
}

private struct CallControlPress: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(enabled ? configuration.isPressed ? 0.75 : 1 : 0.4)
            .animation(Motion.press, value: configuration.isPressed)
    }
}
