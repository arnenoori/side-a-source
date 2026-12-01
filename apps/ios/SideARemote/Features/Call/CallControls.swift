import SideARemoteShared
import SwiftUI

/// Where the call's sound goes, as the route menu offers it once a headset or the like is connected.
enum CallRouteChoice: Hashable {
    /// This device's own earpiece and microphone.
    case builtIn
    case speaker
    case device(CallAudioRoute.Device)
}

/// What each control does: the call's own Mute, Speaker and End, unchanged. Picking a route in the menu is Speaker on or
/// off, as it chooses, plus which microphone the call listens with.
enum CallControlAction: Hashable {
    case mute
    case speaker
    case end
    case route(CallRouteChoice)

    func perform(on call: CallModel, route: CallAudioRoute) {
        switch self {
        case .mute: call.toggleMute()
        case .speaker: call.toggleSpeaker()
        case .end: call.end()
        case .route(.speaker):
            if !call.speaker { call.toggleSpeaker() }
        case .route(.builtIn):
            if call.speaker { call.toggleSpeaker() }
            route.prefer(nil)
        case .route(.device(let device)):
            if call.speaker { call.toggleSpeaker() }
            route.prefer(device)
        }
    }

    /// The route the menu ticks.
    static func chosen(speaker: Bool, using device: CallAudioRoute.Device?) -> CallRouteChoice {
        if speaker { return .speaker }
        return device.map(CallRouteChoice.device) ?? .builtIn
    }
}

/// Mute, Speaker and End in one glass capsule, as FaceTime groups its controls. With a headset connected, Speaker becomes
/// the route menu: the headset, this device or the speaker.
struct CallControlBar: View {
    let call: CallModel
    @State private var route = CallAudioRoute.shared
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
            speaker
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
        .sensoryFeedback(.selection, trigger: call.speaker)
        .sensoryFeedback(.impact(weight: .heavy), trigger: call.state.isEnding) { _, ending in ending }
        .task { await route.follow() }
    }

    @ViewBuilder private var speaker: some View {
        if route.devices.isEmpty {
            Button { perform(.speaker) } label: {
                CallControlFace(symbol: "speaker.wave.2.fill", style: call.speaker ? .on : .off, side: side)
            }
            .accessibilityLabel("Speaker")
            .accessibilityValue(call.speaker ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
        } else {
            let chosen = CallControlAction.chosen(speaker: call.speaker, using: route.using)
            Menu {
                Picker("Audio", selection: Binding { chosen } set: { perform(.route($0)) }) {
                    ForEach(route.devices) { device in
                        Label(device.name, systemImage: device.symbol).tag(CallRouteChoice.device(device))
                    }
                    Label(ThisDevice.kind, systemImage: ThisDevice.symbol).tag(CallRouteChoice.builtIn)
                    Label("Speaker", systemImage: "speaker.wave.2.fill").tag(CallRouteChoice.speaker)
                }
            } label: {
                CallControlFace(symbol: Self.symbol(chosen), style: chosen == .builtIn ? .off : .on, side: side)
            }
            .accessibilityLabel("Audio")
            .accessibilityValue(Self.name(chosen))
        }
    }

    private func perform(_ action: CallControlAction) { action.perform(on: call, route: route) }

    private static func symbol(_ choice: CallRouteChoice) -> String {
        switch choice {
        case .builtIn: ThisDevice.symbol
        case .speaker: "speaker.wave.2.fill"
        case .device(let device): device.symbol
        }
    }

    private static func name(_ choice: CallRouteChoice) -> String {
        switch choice {
        case .builtIn: ThisDevice.kind
        case .speaker: "Speaker"
        case .device(let device): device.name
        }
    }
}

/// One round control: quiet glass when off, white when on, red to end.
struct CallControlFace: View {
    enum Style { case off, on, end }

    let symbol: String
    let style: Style
    let side: CGFloat

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.36, weight: .semibold))
            .foregroundStyle(style == .on ? Color.black : Color.white)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: side, height: side)
            .background(fill, in: .circle)
            .contentShape(.circle)
            .animation(.easeOut(duration: 0.15), value: style)
    }

    private var fill: Color {
        switch style {
        case .off: .white.opacity(0.14)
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
