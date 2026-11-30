import SideAProtocol
import SideASessionKit
import SideARemoteShared
import SwiftUI

struct TurnFoldRow<Step: View>: View {
    let fold: TurnFold
    let expanded: Bool
    var live: LiveTurnContext?
    let toggle: () -> Void
    @ViewBuilder var step: (TranscriptItem) -> Step
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Out of reach, the host can't say the turn still runs, so its clock stops at the last word from it.
    private var frozenAt: Date? { model.mac.shown == .live ? nil : model.mac.lastSeen }

    /// Running, the prompt's answer so far, then one line for the work; opened, the steps join above the line, around the
    /// words, which keep their place so a reply being written isn't built again. Finished, the same line says what the turn
    /// took, and opens onto its steps below. The line keeps its place in both, so a turn ending changes it where it stands.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if fold.live { running }
            line
            if !fold.live, expanded {
                steps(fold.items).transition(.opacity)
            }
        }
    }

    private var parts: (words: TranscriptMessage?, before: [TranscriptItem], after: [TranscriptItem]) {
        let words = fold.latestWords
        let split = words.flatMap { words in fold.items.lastIndex { $0.id == "m-\(words.seq)" } }
        let before = split.map { Array(fold.items[..<$0]) } ?? fold.items
        let after = split.map { Array(fold.items[($0 + 1)...]) } ?? []
        return (words, before, after)
    }

    @ViewBuilder private var running: some View {
        let parts = parts
        if expanded {
            steps(parts.before).transition(.opacity)
        }
        if let words = parts.words {
            step(.assistant(words))
                .padding(.top, expanded && !parts.before.isEmpty ? Space.s : 0)
                .padding(.bottom, Space.xs)
        }
        if expanded {
            steps(parts.after).transition(.opacity)
            if let plan = live?.plan, !plan.steps.isEmpty {
                PlanList(plan: plan)
                    .padding(.leading, 22 + Space.s)
                    .padding(.vertical, Space.s)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder private var line: some View {
        if fold.live {
            let context = live ?? LiveTurnContext(agent: .claude)
            let parts = parts
            LiveLineView(line: LiveLine(fold: fold, hold: context.hold, asked: context.asked, plan: context.plan, step: context.step,
                                        agent: context.agent, expanded: expanded),
                         started: fold.started, frozenAt: frozenAt, expanded: expanded,
                         canExpand: !parts.before.isEmpty || !parts.after.isEmpty || context.plan?.steps.isEmpty == false) {
                withAnimation(Motion.smooth(reduceMotion)) { toggle() }
            }
        } else if fold.items.isEmpty {
            title.frame(minHeight: 44)
        } else {
            Button {
                withAnimation(Motion.smooth(reduceMotion)) { toggle() }
            } label: {
                HStack(spacing: Space.xxs) {
                    title
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "expanded" : "collapsed")
            .accessibilityHint(expanded ? "Hides the steps" : "Shows the steps")
        }
    }

    private func steps(_ items: [TranscriptItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                step(item).padding(.top, item.gapInFold)
            }
        }
    }

    private var title: some View {
        Text(fold.summary)
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

/// What the line of a running turn reads besides the fold: the session's hold, plan and own step line, and whether the slot
/// over the composer shows what it asks.
struct LiveTurnContext {
    var hold: LiveLine.Hold?
    var asked = false
    var plan: TurnPlan?
    var step: String?
    var agent: AgentProvider
}

extension TranscriptItem {
    var gapInFold: CGFloat {
        switch self {
        case .tool, .thinking, .group: 0
        default: Space.s
        }
    }
}
