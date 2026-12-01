import SideAProtocol
import SwiftUI

/// What a row's buttons turn into once answered there (`AnswerHold`), in the buttons' own height: a spinner while the
/// answer is on its way, then what the Mac took, or that it didn't, with Retry. A line on the row, not a button.
struct AnswerPill: View {
    let hold: AnswerHold
    @Environment(AppModel.self) private var model

    var body: some View {
        let shown = model.shown(hold)
        Group {
            if shown == .sending {
                // Where the buttons were, in the middle of their room.
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity)
            } else {
                result(shown)
            }
        }
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: DecisionSize.small.height, alignment: .leading)
        // A second tap meant for the buttons lands here, on the answer, rather than opening the session.
        .contentShape(.rect)
        .onTapGesture {}
        // One state at a time: a change swaps glyph, colour and words outright, never one fading over the other.
        .transaction(value: shown) { $0.animation = nil }
        .sensoryFeedback(trigger: shown) { _, now in now == .notSent ? .error : nil }
        .accessibilityElement(children: .combine)
        .onAppear { announce(shown) }
        .onChange(of: shown) { _, now in announce(now) }
    }

    private func result(_ shown: AnswerHold.Shown) -> some View {
        HStack(spacing: Space.xs) {
            Image(systemName: shown.symbol)
                .foregroundStyle(shown.tint)
            Text(shown.title)
                .foregroundStyle(shown == .notSent ? AnyShapeStyle(Color.riskText) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: Space.s)
            if shown == .notSent, model.canRetry(hold) {
                // A regular button, 32 pt in the 34 pt the row's buttons had, and 6 pt more each way for a 44 pt tap.
                Button("Retry") { model.retryHeld(hold.row.id) }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)
                    .tint(Color.riskText)
                    .hitArea(horizontal: Space.xs, vertical: 6)
            }
        }
    }

    private func announce(_ shown: AnswerHold.Shown) {
        AccessibilityNotification.Announcement(shown.title).post()
    }
}

extension AnswerHold.Shown {
    var title: String {
        switch self {
        case .sending: "Sending"
        case .allowed: "Allowed"
        case .denied: "Denied"
        case .notSent: "Not Sent"
        case .elsewhere(let line): line
        }
    }

    var symbol: String {
        switch self {
        case .sending: "ellipsis"
        case .allowed: "checkmark.circle.fill"
        case .denied: "xmark.circle.fill"
        case .notSent: "exclamationmark.circle.fill"
        case .elsewhere: "checkmark.circle"
        }
    }

    var tint: Color {
        switch self {
        case .allowed: .done
        case .notSent: .riskText
        case .sending, .denied, .elsewhere: .secondary
        }
    }
}
