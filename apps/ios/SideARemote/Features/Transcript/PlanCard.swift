import SideAProtocol
import SwiftUI

/// A turn's whole plan, from the live line's progress.
struct PlanList: View {
    let plan: TurnPlan

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let explanation = plan.explanation, !explanation.isEmpty {
                Text(explanation).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(plan.steps.enumerated()), id: \.offset) { _, step in
                PlanStep(step: step)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PlanStep: View {
    let step: TranscriptTodo

    var body: some View {
        Label {
            Text(step.text)
                .strikethrough(step.status == .completed)
                .foregroundStyle(step.status == .completed ? .secondary : .primary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(step.status == .inProgress ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        }
        .font(.subheadline)
        .accessibilityLabel("\(step.text), \(state)")
    }

    private var symbol: String {
        switch step.status {
        case .completed: "checkmark.circle.fill"
        case .inProgress: "circle.dotted.circle"
        default: "circle"
        }
    }

    private var state: String {
        switch step.status {
        case .completed: "done"
        case .inProgress: "in progress"
        default: "to do"
        }
    }
}
