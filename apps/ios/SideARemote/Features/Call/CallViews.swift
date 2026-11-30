import SideAProtocol
import SideARemoteShared
import SwiftUI

/// Swells with the voice and rings with you. Under Reduce Motion it holds still, with bars that say how loud.
struct CallOrb: View {
    let levels: CallLevels
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// `Color.accentColor` mixed into a gradient resolves to the asset's blue, not the tint the user picked.
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .strokeBorder(Color.white.opacity(0.5), lineWidth: 2)
                    .scaleEffect(0.86 + CGFloat(levels.you) * 0.2)
                    .opacity(Double(levels.you))
            }
            Circle()
                .fill(EllipticalGradient(colors: [accent.color.mix(with: .white, by: 0.55), accent.color, accent.color.mix(with: .black, by: 0.45)],
                                         center: UnitPoint(x: 0.42, y: 0.36), startRadiusFraction: 0, endRadiusFraction: 0.9))
                .shadow(color: accent.color.opacity(0.25 + Double(levels.voice) * 0.4), radius: 36)
                .padding(18)
                .scaleEffect(reduceMotion ? 0.9 : 0.86 + CGFloat(levels.voice) * 0.14)
                .opacity(active ? 1 : 0.45)
        }
        .aspectRatio(1, contentMode: .fit)
        .overlay(alignment: .bottom) {
            if reduceMotion { CallLevelBars(levels: levels).offset(y: Space.l) }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: levels)
        .animation(Motion.smooth(reduceMotion), value: active)
        .accessibilityHidden(true)
    }
}

/// Five bars lit for how loud whoever speaks is, changing in place.
struct CallLevelBars: View {
    let levels: CallLevels

    var body: some View {
        let lit = Int((levels.loudest * 5).rounded(.up))
        HStack(spacing: 4) {
            ForEach(0..<5, id: \.self) { index in
                Capsule()
                    .fill(index < lit ? (levels.speaker == .you ? AnyShapeStyle(Color.white) : AnyShapeStyle(.tint)) : AnyShapeStyle(Color.white.opacity(0.18)))
                    .frame(width: 6, height: 10 + CGFloat(index) * 4)
            }
        }
        .frame(height: 26, alignment: .bottom)
        .transaction { $0.animation = nil }
    }
}

/// The last lines said, newest brightest. One size for every line: a line shrinking as it ages would cross-fade two
/// layouts of its words over the next.
struct CallCaptions: View {
    let lines: [CallCaption]

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            ForEach(lines) { line in
                let latest = line.id == lines.last?.id
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.speaker == .you ? "You" : "Side A")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(line.text)
                        .font(.title3.weight(.medium))
                        .foregroundStyle(latest ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                        .lineLimit(latest ? 4 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What the session waits on, as the transcript draws it: the same card and answers, on the call's dark screen.
struct CallRequestCard: View {
    let request: RemoteRequest
    let review: () -> Void

    var body: some View {
        ApprovalCard(request: request, style: .call, review: review)
    }
}

/// What the voice handed to the agent, in the exact words that went, and what became of them. Sent hands-free; one the
/// reply route wants Face ID for waits here for Send.
struct CallHandoffCard: View {
    let call: CallModel
    let handoff: CallHandoff
    let state: CallHandoff.State
    let agent: AgentProvider

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            VStack(alignment: .leading, spacing: Space.s) {
                Label(line.text, systemImage: line.symbol)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(line.failed ? AnyShapeStyle(Color.destructive) : AnyShapeStyle(.secondary))
                    .contentTransition(.opacity)
                Text(handoff.proposal.text)
                    .font(.body)
                    .foregroundStyle(state == .takenBack ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .fixedSize(horizontal: false, vertical: true)
                    .privacySensitive()
            }
            .accessibilityElement(children: .combine)
            buttons
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: ApprovalCard.radius, style: .continuous))
        .accessibilityElement(children: .contain)
        .sensoryFeedback(.error, trigger: call.takeBackFailures)
    }

    @ViewBuilder private var buttons: some View {
        switch state {
        case .proposed where handoff.asks && call.state.isLive:
            HStack(spacing: DecisionSize.regular.gap) {
                CallCardButton(title: "Discard", prominent: false) { call.discard() }
                CallCardButton(title: "Send", symbol: Biometry.current.symbol, prominent: true) { call.send() }
                    .accessibilityHint("Asks for \(Biometry.current.phrase), then sends these words to \(agent.title)")
            }
        case .queued where call.canTakeBack:
            CallCardButton(title: "Take Back", prominent: false) { call.takeBack() }
                .accessibilityHint("\(agent.title) won't get it")
        case .failed where call.canRetry:
            CallCardButton(title: "Retry", prominent: false) { call.retry() }
                .accessibilityHint("Sends these words to \(agent.title) again")
        default:
            EmptyView()
        }
    }

    private var line: (text: String, symbol: String, failed: Bool) {
        switch state {
        case .proposed:
            let when = CallHandoff.when(call.sends)
            return ("For \(agent.title) · \(when.title)", when.symbol, false)
        case .sending: return ("Sending…", "arrow.up", false)
        case .queued: return ("Queued for \(agent.title)", "text.append", false)
        case .sent: return ("Sent", "paperplane", false)
        case .read: return ("Read by \(agent.title)", "checkmark", false)
        case .takingBack: return ("Taking back…", "arrow.uturn.backward", false)
        case .takenBack: return ("Taken back", "arrow.uturn.backward", false)
        case .discarded: return ("Discarded", "xmark", false)
        case .failed(let reason): return (reason.isEmpty ? "Not sent" : "Not sent · \(reason)", "exclamationmark.circle.fill", true)
        }
    }
}

/// A decision's button on a call, as every approval draws it: quiet grey, or amber with a dark label.
struct CallCardButton: View {
    let title: String
    var symbol: String?
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
        }
        if prominent {
            button.buttonStyle(AmberDecisionStyle())
        } else {
            button.buttonStyle(QuietDecisionStyle())
        }
    }
}

/// The Phone app's round controls: a label under each, white when on.
struct CallControl: View {
    enum Role: Equatable {
        case toggle(isOn: Bool)
        case end
    }

    let title: String
    let symbol: String
    let role: Role
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 72

    private var isOn: Bool { role == .toggle(isOn: true) }

    var body: some View {
        Button(action: action) {
            VStack(spacing: Space.xs) {
                Image(systemName: symbol)
                    .font(.title2.weight(.medium))
                    .foregroundStyle(isOn ? Color.black : Color.white)
                    .frame(width: min(size, 88), height: min(size, 88))
                    .background(role == .end ? Color.destructive : isOn ? Color.white : Color.white.opacity(0.16), in: .circle)
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white)
            }
            .contentShape(.rect)
        }
        .buttonStyle(CallControlStyle())
        .accessibilityLabel(role == .end ? "End Call" : title)
        .accessibilityValue(role == .end ? "" : isOn ? "On" : "Off")
        .accessibilityAddTraits(role == .end ? [] : .isToggle)
    }
}

private struct CallControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(Motion.press, value: configuration.isPressed)
    }
}
