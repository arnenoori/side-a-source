import SideAProtocol
import SideASessionKit
import SideARemoteShared
import SwiftUI

struct TurnFoldRow<Step: View>: View {
    let fold: TurnFold
    var answer: TranscriptItem?
    var end: TranscriptItem?
    let expanded: Bool
    var live: LiveTurnContext?
    var ranUntil: Date?
    let toggle: (_ above: Bool) -> Void
    @ViewBuilder var step: (TranscriptItem) -> Step
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ranHere = false
    @State private var joined = JoinedRows(atEnd: false)
    @State private var lastWords: String?
    @State private var lineBack = false
    @State private var lastLive: LiveLine?
    @State private var lastFrame: CGRect?
    @State private var lastOpens = false
    @State private var wordsTop: (live: CGFloat, now: CGFloat)?
    // Keep replaced words until their replacements have been built, which can lag the state update.
    @State private var wordsIn: String?
    // Keep the previous height while replacement words unfold to avoid a transient scroll jump.
    @State private var handing: (id: String, room: CGFloat)?
    @State private var heights = RowHeights()

    private var answerMoves: Bool { !fold.live && answer != nil && answer?.id == lastWords }

    private var fading: [FadingLine] {
        guard answerMoves, !reduceMotion, let lastLive, let lastFrame, let lastWords else { return [] }
        let settled = wordsTop.map { $0.now - $0.live } ?? 0
        return [FadingLine(id: "\(fold.id) \(lastWords)", line: lastLive, frame: lastFrame.offsetBy(dx: 0, dy: settled),
                           started: fold.started, opens: lastOpens)]
    }

    private func liveLine(_ context: LiveTurnContext?) -> LiveLine? {
        guard fold.live else { return nil }
        let context = context ?? LiveTurnContext(agent: .claude)
        return LiveLine(fold: fold, hold: context.hold, asked: context.asked, plan: context.plan, step: context.step, agent: context.agent,
                        expanded: expanded)
    }

    private var frozenAt: Date? { model.mac.shown == .live ? nil : model.mac.lastSeen }

    var body: some View {
        let above = fold.live || ranHere
        let rows = above ? RunningRow.of(fold, expanded: expanded) : []
        let plan = fold.live ? live?.plan.flatMap { $0.steps.isEmpty ? nil : $0 } : nil
        let reply = fold.live ? nil : answer.map { RunningRow(row: .item($0), keeps: false, shown: true, gap: true) }
        let entries = FoldEntry.of(rows: rows, plan: plan, finished: !above && expanded, answer: reply)
        let joining = joined.joining(entries.map(\.id))
        let newest = fold.live ? fold.latestWords.map { "m-\($0.seq)" } : nil
        let leaving = !expanded && newest != nil && newest != wordsIn ? wordsIn : nil
        let room = leaving.flatMap { heights.of[$0] } ?? 0
        let now = liveLine(live)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
                switch entry {
                case .row(let shown):
                    let arrives = joining.contains(shown.id)
                    let takes = shown.id == newest && arrives ? room : 0
                    running(shown, arrives: arrives, stays: shown.id == leaving,
                            room: handing?.id == shown.id ? handing?.room ?? 0 : takes) {
                        guard shown.id == newest else { return }
                        wordsIn = shown.id
                        if arrives, takes > 0 { handing = (shown.id, takes) }
                    } settled: {
                        guard handing?.id == shown.id else { return }
                        withAnimation(Motion.smooth(reduceMotion)) { handing = nil }
                    }
                case .plan(let plan):
                    PlanList(plan: plan)
                        .padding(.leading, 22 + Space.s)
                        .padding(.vertical, Space.s)
                        .unfolded(expanded, from: .bottom)
                        .transition(.unfold(from: .bottom))
                case .room:
                    Color.clear
                        .frame(height: Space.xs)
                        .unfolded(rows.contains(where: \.shown) || expanded && plan != nil, from: .bottom)
                case .line:
                    line(now, canExpand: !fold.live || plan != nil || rows.contains { !$0.keeps }, hidden: answerMoves && !lineBack)
                case .finished:
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(FoldRow.of(fold.items, live: false)) { row($0, gap: true) }
                    }
                    .transition(.unfold(from: .top))
                }
            }
        }
        .animation(Motion.smooth(reduceMotion), value: rows.count)
        .onChange(of: fold.live, initial: true) { _, live in if live { ranHere = true } }
        .onChange(of: now, initial: true) { _, now in if let now { lastLive = now } }
        .preference(key: FadingLines.self, value: fading)
        .onChange(of: fold.latestWords?.seq, initial: true) { _, seq in if fold.live { lastWords = seq.map { "m-\($0)" } } }
        .onChange(of: entries.map(\.id), initial: true) { _, ids in joined.saw(ids) }
        .onChange(of: answerMoves) { _, moves in
            guard moves else { return }
            withAnimation(Motion.smooth(reduceMotion).delay(reduceMotion ? 0 : 0.2)) { lineBack = true }
        }
    }

    private func running(_ shown: RunningRow, arrives: Bool, stays: Bool, room: CGFloat, came: @escaping () -> Void,
                         settled: @escaping () -> Void) -> some View {
        RoomLayout(room: room) { row(shown.row, gap: shown.gap) }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [heights] in heights.of[shown.id] = $0 }
            .unfolded(shown.shown || stays, from: fold.live ? .bottom : .top)
            .modifier(Arriving(arrives: arrives, edge: .top, came: came, settled: settled))
            .transition(.asymmetric(insertion: .identity, removal: .unfold(from: .bottom)))
    }

    private func tap() {
        let above = fold.live || ranHere && expanded
        if !above { ranHere = false }
        toggle(above)
    }

    @ViewBuilder private func line(_ now: LiveLine?, canExpand: Bool, hidden: Bool) -> some View {
        if let now {
            LiveLineView(line: now, started: fold.started, frozenAt: frozenAt, expanded: expanded, canExpand: canExpand, toggle: tap)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TranscriptHold.page)) } action: { lastFrame = $0 }
                .onChange(of: canExpand, initial: true) { _, opens in lastOpens = opens }
                // Keep this transition last; the branch otherwise inherits SwiftUI's default fade.
                .transition(.identity)
        } else if fold.items.isEmpty {
            title.frame(minHeight: 44)
                .opacity(hidden ? 0 : 1)
                .transaction(value: hidden) { $0.animation = hidden ? nil : $0.animation }
                .transition(.identity)
        } else {
            Button(action: tap) {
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
            .accessibilityHint(expanded ? "Hides steps" : "Shows steps")
            .opacity(hidden ? 0 : 1)
            .transaction(value: hidden) { $0.animation = hidden ? nil : $0.animation }
            .transition(.identity)
        }
    }

    @ViewBuilder private func row(_ row: FoldRow, gap: Bool) -> some View {
        switch row {
        case .item(let item):
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: item.gapInFold).unfolded(gap, from: .top)
                step(item)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(TranscriptHold.page)).minY } action: { top in
                        guard item.id == lastWords else { return }
                        wordsTop = (fold.live ? top : wordsTop?.live ?? top, top)
                    }
                if !fold.live, item.id == answer?.id, let end { step(end).padding(.top, Space.xxs) }
            }
        case .more(let count):
            Text("\(count) more")
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .frame(minHeight: 32)
                .padding(.leading, 22 + Space.s)
        }
    }

    private var title: some View {
        Text(fold.summary(ranUntil: ranUntil))
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

enum FoldRow: Identifiable, Equatable {
    case item(TranscriptItem)
    case more(Int)

    var id: String {
        switch self {
        case .item(let item): item.id
        case .more: "more"
        }
    }

    static func of(_ items: [TranscriptItem], live: Bool) -> [FoldRow] {
        let runs = items.indices.filter { if case .group = items[$0] { true } else { false } }
        guard runs.count == 1, let index = runs.first, case .group(let run) = items[index] else { return items.map(FoldRow.item) }
        let shown = live ? Array(run.tools.suffix(3)) : run.tools
        let more = run.tools.count > shown.count ? [FoldRow.more(run.tools.count - shown.count)] : []
        let rows = shown.map { FoldRow.item($0.name == "Thinking" ? .thinking($0) : .tool($0)) }
        return items[..<index].map(FoldRow.item) + more + rows + items[(index + 1)...].map(FoldRow.item)
    }
}

struct RunningRow: Identifiable, Equatable {
    let row: FoldRow
    let keeps: Bool
    let shown: Bool
    let gap: Bool

    var id: String { row.id }

    static func of(_ fold: TurnFold, expanded: Bool) -> [RunningRow] {
        let words = fold.latestWords.map { "m-\($0.seq)" }
        return FoldRow.of(fold.items, live: true).enumerated().map { index, row in
            let keeps = row.id == words
            return RunningRow(row: row, keeps: keeps, shown: expanded || keeps && fold.live, gap: expanded && index > 0)
        }
    }
}

// Keep rows in one list so the answer retains view identity when it moves below the line.
enum FoldEntry: Identifiable {
    case row(RunningRow)
    case plan(TurnPlan)
    case room
    case line
    case finished

    var id: String {
        switch self {
        case .row(let row): row.id
        case .plan: "plan"
        case .room: "room"
        case .line: "line"
        case .finished: "finished"
        }
    }

    static func of(rows: [RunningRow], plan: TurnPlan?, finished: Bool, answer: RunningRow?) -> [FoldEntry] {
        rows.map(FoldEntry.row) + (plan.map { [.plan($0)] } ?? []) + [.room, .line] + (finished ? [.finished] : [])
            + (answer.map { [.row($0)] } ?? [])
    }
}

// Lazy-stack rows can appear after the insertion transaction; animate from onAppear instead.
struct Arriving: ViewModifier {
    let arrives: Bool
    let edge: VerticalEdge
    var came: () -> Void = {}
    var settled: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrived = false

    func body(content: Content) -> some View {
        content
            .unfolded(arrived || !arrives, from: edge)
            .onAppear {
                guard arrives, !arrived else { return came() }
                withAnimation(Motion.smooth(reduceMotion)) {
                    arrived = true
                    came()
                } completion: {
                    settled()
                }
            }
    }
}

private struct RoomLayout: Layout {
    var room: CGFloat

    var animatableData: CGFloat {
        get { room }
        set { room = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: max(size.height, room))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let size = content.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        content.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }
}

@MainActor final class RowHeights {
    nonisolated deinit {}

    var of: [String: CGFloat] = [:]
}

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

extension [TranscriptItem] {
    var answers: [String: TranscriptItem] {
        var answers: [String: TranscriptItem] = [:]
        for (index, item) in enumerated() {
            guard case .turn(let fold) = item, !fold.live, index + 1 < count, case .assistant = self[index + 1] else { continue }
            answers[fold.id] = self[index + 1]
        }
        return answers
    }

    var ends: [String: TranscriptItem] {
        var ends: [String: TranscriptItem] = [:]
        for (index, item) in enumerated() {
            guard case .turn(let fold) = item, !fold.live, index + 2 < count, case .assistant = self[index + 1], case .turnEnd = self[index + 2] else {
                continue
            }
            ends[fold.id] = self[index + 2]
        }
        return ends
    }
}

// Draw over the page: the row clips the line before the answer's buttons have expanded its bounds.
struct FadingLine: Equatable, Identifiable {
    let id: String
    let line: LiveLine
    let frame: CGRect
    let started: Date?
    let opens: Bool
}

struct FadingLines: PreferenceKey {
    static let defaultValue: [FadingLine] = []
    static func reduce(value: inout [FadingLine], nextValue: () -> [FadingLine]) { value += nextValue() }
}

struct FadingOut: View {
    let fading: FadingLine
    let done: () -> Void
    @State private var gone = false
    @State private var ended = Date.now

    var body: some View {
        LiveLineView(line: fading.line, started: fading.started, frozenAt: ended, expanded: false, canExpand: fading.opens) {}
            .environment(\.liveLineHandOver, nil)
            .frame(width: fading.frame.width, height: fading.frame.height, alignment: .leading)
            .opacity(gone ? 0 : 1)
            .offset(x: fading.frame.minX, y: fading.frame.minY)
            .animation(Motion.smooth(false), value: fading.frame)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // Begin fading after the first frame; changing on insertion starts the view already faded.
            .task { withAnimation(AgentMark.swapAnimation(false)) { gone = true } completion: { done() } }
    }
}
