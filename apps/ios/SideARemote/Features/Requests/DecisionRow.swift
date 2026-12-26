import SideAProtocol
import SwiftUI
import UIKit

/// The buttons' height: the cards and the sheet, or a session row.
enum DecisionSize {
    case regular, small

    var height: CGFloat { self == .regular ? 50 : 34 }
    var gap: CGFloat { self == .regular ? 10 : 8 }
    var chevron: CGFloat { self == .regular ? 46 : 36 }
    /// Above and below a row's 34 pt buttons, so each takes a 44 pt tap; the row cancels it out of its layout.
    var slop: CGFloat { self == .regular ? 0 : 5 }

    func font(prominent: Bool) -> Font {
        let base: Font = self == .regular ? .body : .subheadline
        return prominent ? base.weight(.semibold) : self == .regular ? base : base.weight(.medium)
    }
}

/// How a decision button is drawn.
enum DecisionTone {
    /// Deny, Keep Planning, Discard: grey, in the label colour.
    case quiet
    /// The way ahead: amber with a dark label, as on the Live Activity.
    case amber
    /// Deny when the way ahead is risky: the strongest button there.
    case strong
    /// The way ahead when it's risky: a red label on red, as iOS draws a destructive action.
    case destructive

    var label: Color {
        switch self {
        case .quiet: .primary
        // White on amber is about 2:1; black reads at 9:1 or more in either appearance, as on the Live Activity's Allow.
        case .amber: .black
        case .strong: .strongLabel
        case .destructive: .riskText
        }
    }

    var fill: Color {
        switch self {
        case .quiet: .quietFill
        case .amber: .amberFill
        case .strong: .strongFill
        case .destructive: Color.riskText.opacity(0.14)
        }
    }

    var prominent: Bool { self != .quiet }
}

/// One row of answers on every surface: Deny leading and quiet, the way ahead trailing in amber with a dark label, as on
/// the Live Activity, and Allow's other answers behind its chevron. A risky request turns that around: Deny is the strong
/// one, and Allow is red. Too wide for one line, the way ahead goes on top.
struct DecisionRow: View {
    let choices: RequestChoices
    var size: DecisionSize = .regular
    /// Face ID is up: the way ahead waits for it.
    var busy = false
    let act: (RequestButton) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: size.gap) {
                leading
                trailing
            }
            VStack(spacing: size.gap) {
                trailing
                leading
            }
        }
        .padding(.vertical, -size.slop)
    }

    private var leadingTone: DecisionTone { choices.risky ? .strong : .quiet }

    private var trailingTone: DecisionTone {
        guard choices.trailingEnabled else { return .quiet }
        if !choices.risky { return .amber }
        return choices.trailing.allows ? .destructive : .quiet
    }

    @ViewBuilder private var leading: some View {
        if let button = choices.leading {
            Button(button.title) { act(button) }
                .buttonStyle(DecisionStyle(tone: leadingTone, size: size))
                .accessibilityHint(button == .keepPlanning ? "Tells it what should change" : "")
        }
    }

    private var trailing: some View {
        let enabled = choices.trailingEnabled
        let button = choices.trailing
        let tone = trailingTone
        return HStack(spacing: 0) {
            Button {
                act(button)
            } label: {
                HStack(spacing: 6) {
                    if button == .allowFaceID { Image(systemName: Biometry.current.symbol).accessibilityHidden(true) }
                    Text(button.title)
                }
            }
            .buttonStyle(DecisionSegmentStyle(size: size, prominent: tone.prominent))
            .accessibilityHint(hint(button))
            if !choices.more.isEmpty {
                Menu {
                    menu
                } label: {
                    Image(systemName: "chevron.down")
                        .font(size.font(prominent: true))
                        .frame(width: size.chevron)
                        .frame(maxHeight: .infinity)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(tone.label.opacity(0.2))
                                .frame(width: 1)
                                .padding(.vertical, size == .regular ? 13 : 8)
                        }
                        .padding(.vertical, size.slop)
                        .contentShape(.rect)
                }
                .menuIndicator(.hidden)
                .accessibilityLabel(button == .approve ? "More Ways to Approve" : "More Ways to Allow")
            }
        }
        // As tall as Allow's label needs, and no taller where the row is offered more height.
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(enabled ? AnyShapeStyle(tone.label) : AnyShapeStyle(.tertiary))
        .background { Capsule().fill(enabled ? tone.fill : Color(.tertiarySystemFill)).padding(.vertical, size.slop) }
        .mask { Capsule().padding(.vertical, size.slop) }
        .contentShape(.rect)
        .opacity(busy ? 0.6 : 1)
        .disabled(!enabled || busy)
    }

    private func hint(_ button: RequestButton) -> String {
        switch button {
        case .allowFaceID: "Asks for \(Biometry.current.phrase)"
        case .review: "Shows all of it, with Allow"
        case .allow where !choices.trailingEnabled, .approve where !choices.trailingEnabled: "Waits until all of it has shown"
        default: ""
        }
    }

    /// Modes first, then the rules that stop it asking, narrowest first, each where it holds over what it covers.
    @ViewBuilder private var menu: some View {
        let rules = choices.more.filter { $0.rule != nil }
        let placed = rules.filter { $0.rule?.place != nil }.sorted { ($0.rule?.rank ?? 0) < ($1.rule?.rank ?? 0) }
        ForEach(choices.more.filter { $0.rule == nil }, id: \.self, content: item)
        if !placed.isEmpty {
            Section("Don't Ask Again") { ForEach(placed, id: \.self, content: item) }
        }
        ForEach(rules.filter { $0.rule?.place == nil }, id: \.self, content: item)
    }

    private func item(_ button: RequestButton) -> some View {
        Button {
            act(button)
        } label: {
            Text(button.title)
            if let subtitle = button.subtitle { Text(subtitle) }
        }
    }
}

/// A whole decision button outside the split one: Deny, Keep Planning, a question's Send, a call's.
struct DecisionStyle: ButtonStyle {
    let tone: DecisionTone
    var size: DecisionSize = .regular
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(size.font(prominent: tone.prominent))
            .foregroundStyle(isEnabled ? AnyShapeStyle(tone.label) : AnyShapeStyle(.tertiary))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, Space.s)
            .frame(maxWidth: .infinity, minHeight: size.height)
            .background(isEnabled ? tone.fill : Color(.tertiarySystemFill), in: .capsule)
            .overlay { Capsule().fill((tone == .strong ? Color.strongLabel : .primary).opacity(configuration.isPressed ? 0.15 : 0)) }
            .padding(.vertical, size.slop)
            .contentShape(.rect)
            .animation(configuration.isPressed ? nil : Motion.press, value: configuration.isPressed)
    }
}

/// Deny, Keep Planning, Discard: a grey capsule in the label colour.
struct QuietDecisionStyle: ButtonStyle {
    var size: DecisionSize = .regular

    func makeBody(configuration: Configuration) -> some View {
        DecisionStyle(tone: .quiet, size: size).makeBody(configuration: configuration)
    }
}

/// The way ahead on its own, outside a decision row: Send on a question, Send on a call's words.
struct AmberDecisionStyle: ButtonStyle {
    var size: DecisionSize = .regular

    func makeBody(configuration: Configuration) -> some View {
        DecisionStyle(tone: .amber, size: size).makeBody(configuration: configuration)
    }
}

/// One part of the split capsule; the capsule is drawn around the parts, so Allow and its chevron press apart.
private struct DecisionSegmentStyle: ButtonStyle {
    let size: DecisionSize
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(size.font(prominent: prominent))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, Space.s)
            .frame(maxWidth: .infinity, minHeight: size.height)
            .background(Color.black.opacity(configuration.isPressed ? 0.12 : 0))
            .padding(.vertical, size.slop)
            .contentShape(.rect)
            .animation(configuration.isPressed ? nil : Motion.press, value: configuration.isPressed)
    }
}

extension Color {
    /// Deny's grey: a step darker in light, where the card is a light grey too.
    static let quietFill = Color(UIColor { $0.userInterfaceStyle == .dark ? .tertiarySystemFill : .systemFill })

    /// The strong button: black in light, white in dark, as solid colours, since the sheet's glass would turn a
    /// hierarchical one grey.
    static let strongFill = Color(UIColor { $0.userInterfaceStyle == .dark ? .white : .black })
    static let strongLabel = Color(UIColor { $0.userInterfaceStyle == .dark ? .black : .white })

    /// The red of a request's risk: the system red in dark, a deeper one in light, where the system red is under 4:1 on
    /// the card.
    static let riskText = Color(UIColor { $0.userInterfaceStyle == .dark ? .systemRed : UIColor(red: 0.84, green: 0, blue: 0.08, alpha: 1) })
}

/// What an answer feels like, the same on every surface: success when an allow goes, a soft tap for a deny (it's a
/// choice, not a warning), and a rigid tap as Face ID is asked for.
enum DecisionHaptics {
    static func answered(_ answer: RemoteAnswer) {
        if case .deny = answer {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    static func confirming() { UIImpactFeedbackGenerator(style: .rigid).impactOccurred() }
}

/// A request's answers where it's shown in brief: a session row, the transcript's card, a call's. Review opens the sheet;
/// Allow behind Face ID asks here.
struct RequestDecision: View {
    let request: RemoteRequest
    let surface: RequestSurface
    var size: DecisionSize = .regular
    /// Sends an answer in place of the plain one; false when it didn't go.
    var send: ((RemoteAnswer, PermissionMode?) -> Bool)?
    let review: () -> Void
    @Environment(AppModel.self) private var model
    @State private var asking = false
    @State private var failures = 0

    var body: some View {
        DecisionRow(choices: request.choices(on: surface), size: size, busy: asking, act: act)
            .needsMac(fades: true)
            .sensoryFeedback(.error, trigger: failures)
    }

    private func act(_ button: RequestButton) {
        switch button {
        case .review, .reviewPlan, .keepPlanning:
            review()
        case .allowFaceID:
            DecisionHaptics.confirming()
            asking = true
            Task {
                defer { asking = false }
                if await !FaceIDAllow.allow(request, on: model) { failures += 1 }
            }
        default:
            guard let sent = button.answer else { return }
            if let send {
                if send(sent.answer, sent.mode) { DecisionHaptics.answered(sent.answer) }
                return
            }
            DecisionHaptics.answered(sent.answer)
            model.requests.answer(request.id, sent.answer, mode: sent.mode)
        }
    }
}

/// A session row's answers: the decision row at its small size, for the row to place under its text. An answer holds
/// the row in place (`AnswerHold`).
struct RequestRowButtons: View {
    let request: RemoteRequest
    @Environment(ApprovalPresenter.self) private var approvals
    @Environment(AppModel.self) private var model
    @Environment(AppRoot.self) private var root

    var body: some View {
        RequestDecision(request: request, surface: .row, size: .small, send: { answer, mode in
            model.answerFromRow(request, answer, mode: mode, movedAt: root.rowsMovedAt)
        }) { approvals.request = request }
    }

    /// The same answers as VoiceOver actions on the row, the way ahead first.
    @ViewBuilder static func actions(for request: RemoteRequest, model: AppModel, root: AppRoot, approvals: ApprovalPresenter) -> some View {
        let choices = request.choices(on: .row)
        ForEach([choices.trailing] + [choices.leading].compactMap { $0 }, id: \.self) { button in
            Button(button.title) {
                if let sent = button.answer {
                    if model.answerFromRow(request, sent.answer, mode: sent.mode, movedAt: root.rowsMovedAt) { DecisionHaptics.answered(sent.answer) }
                } else {
                    approvals.request = request
                }
            }
        }
    }
}

extension AppRoot {
    /// When the rows of any list on screen last moved: with every Mac listed, one Mac's rows move another's.
    var rowsMovedAt: Date? { macs.compactMap(\.sessions.movedAt).max() }
}

/// A session row's tag for its open request: the risk in red when it has one, so a force-push never reads as one
/// more approval; otherwise "Approval" or "Question".
struct RequestTag: View {
    let request: RemoteRequest

    var body: some View {
        if let risk = request.riskText {
            Label(risk, systemImage: "exclamationmark.triangle.fill")
                .labelStyle(.titleAndIcon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.riskText)
                .lineLimit(1)
                // The title gives way first: the risk is the one thing the row can't drop.
                .layoutPriority(1)
        } else {
            Text(request.isQuestion ? "Question" : "Approval")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.amberText)
        }
    }
}
