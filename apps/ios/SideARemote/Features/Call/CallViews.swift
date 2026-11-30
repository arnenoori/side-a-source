import SideAProtocol
import SideARemoteShared
import SwiftUI

/// Swells with the voice and rings with you. Under Reduce Motion it holds still, with bars that say how loud.
struct CallOrb: View {
    let levels: CallLevels
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .strokeBorder(Color.white.opacity(0.5), lineWidth: 2)
                    .scaleEffect(0.86 + CGFloat(levels.you) * 0.2)
                    .opacity(Double(levels.you))
            }
            Circle()
                .fill(EllipticalGradient(colors: [Color.accentColor.mix(with: .white, by: 0.55), Color.accentColor, Color.accentColor.mix(with: .black, by: 0.45)],
                                         center: UnitPoint(x: 0.42, y: 0.36), startRadiusFraction: 0, endRadiusFraction: 0.9))
                .shadow(color: Color.accentColor.opacity(0.25 + Double(levels.voice) * 0.4), radius: 36)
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
                    .fill(index < lit ? AnyShapeStyle(levels.speaker == .you ? Color.white : Color.accentColor) : AnyShapeStyle(Color.white.opacity(0.18)))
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

/// Allow and Deny for what the session waits on, by the same rules as its card in the transcript: Review when the
/// request doesn't show whole here, and Face ID when its gate asks for it.
struct CallRequestCard: View {
    let request: RemoteRequest
    let review: () -> Void
    @Environment(AppModel.self) private var model
    @State private var whole = true
    @State private var asking = false
    @State private var failures = 0
    @ScaledMetric(relativeTo: .callout) private var limit: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                Text(RequestText.visible(request.cardHeadline))
                    .font(.headline)
                    .foregroundStyle(Color.amberText)
                Spacer(minLength: 0)
                if request.risk == .destructive { RiskLabel(reason: request.riskReason) }
            }
            if request.plan == nil { payload }
            buttons
                .needsMac()
        }
        .padding(Space.m)
        .background(Color.amber.opacity(0.16), in: .rect(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .contain)
        .sensoryFeedback(.error, trigger: failures)
    }

    @ViewBuilder private var payload: some View {
        let limit = limit
        if case .command(let command) = request.action {
            Text(RequestText.visible(command))
                .font(.callout.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: Bool.self) { $0.size.height <= limit } action: { whole = $0 }
                .frame(maxHeight: whole ? nil : limit, alignment: .top)
                .clipped()
                .privacySensitive()
        } else {
            RequestPayload(request: request)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: Bool.self) { $0.size.height <= limit } action: { whole = $0 }
                .frame(maxHeight: whole ? nil : limit, alignment: .top)
                .clipped()
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: Space.s) {
            if request.plan != nil {
                CallCardButton(title: "Review Plan", prominent: true, action: review)
            } else {
                if request.answers.contains(.deny) {
                    CallCardButton(title: "Deny", prominent: false) { model.requests.answer(request.id, .deny(message: nil)) }
                }
                if !request.allowsOnCard(whole: whole) {
                    CallCardButton(title: "Review", prominent: true, action: review)
                        .accessibilityHint("Shows all of it, with Allow")
                } else if request.allowGate == .biometric {
                    CallCardButton(title: "Allow…", prominent: true) { allowWithFaceID() }
                        .disabled(asking)
                        .accessibilityHint("Asks for \(Biometry.current.phrase)")
                } else {
                    CallCardButton(title: "Allow", prominent: true) { model.requests.answer(request.id, .allow(confirmDestructive: false)) }
                }
            }
        }
    }

    private func allowWithFaceID() {
        asking = true
        Task {
            defer { asking = false }
            if await !FaceIDAllow.allow(request, on: model) { failures += 1 }
        }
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
        .background(Color.white.opacity(0.08), in: .rect(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .contain)
        .sensoryFeedback(.error, trigger: call.takeBackFailures)
    }

    @ViewBuilder private var buttons: some View {
        switch state {
        case .proposed where handoff.asks && call.state.isLive:
            HStack(spacing: Space.s) {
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

struct CallCardButton: View {
    let title: String
    var symbol: String?
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
            .font(.body.weight(prominent ? .semibold : .regular))
            .foregroundStyle(prominent ? Color.black : Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(prominent ? Color.white : Color.white.opacity(0.14), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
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
