import SideAProtocol
import SideASessionKit
import SideARemoteShared
import SwiftUI

struct TurnFoldRow<Step: View>: View {
    let fold: TurnFold
    /// Its answer, which it shows under its line once it has ended: given for a turn that ran on screen, whose answer may
    /// have been its newest words over the line and goes under it as one view.
    var answer: TranscriptItem?
    let expanded: Bool
    var live: LiveTurnContext?
    /// Whether the steps open or close above the line, which then stays under the finger.
    let toggle: (_ above: Bool) -> Void
    @ViewBuilder var step: (TranscriptItem) -> Step
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The turn ran on screen. Its steps stay above its line once it ends, until the reader next opens it, so the end swaps
    /// the line for what the turn took where it is. Moved under a new header, the steps and the page jumped as it ended.
    @State private var ranHere = false
    @State private var joined = JoinedRows(atEnd: false)
    /// Its newest words while it ran: if it ends with them as its answer, they go under the line.
    @State private var lastWords: String?
    /// The line is back over the answer that moved under it.
    @State private var lineBack = false
    /// The newest words that have come in. With the turn closed, words that newer ones replace stay until those begin to
    /// come in, and fold as they do: folded with the change, they went a frame or two before the new ones were built.
    @State private var wordsIn: String?
    /// New words coming in over a closed turn keep the room the words they replace had until they have come in. They stream
    /// in from one line, so the old words went faster than the new ones came and the page dipped before it rose.
    @State private var handing: (id: String, room: CGFloat)?
    @State private var heights = RowHeights()

    /// It ended with its newest words as its answer, which go under the line.
    private var answerMoves: Bool { !fold.live && answer != nil && answer?.id == lastWords }

    /// Out of reach, the host can't say the turn still runs, so its clock stops at the last word from it.
    private var frozenAt: Date? { model.mac.shown == .live ? nil : model.mac.lastSeen }

    /// Running, the turn so far in the order it came, then one line for the work; finished, the line says what the turn took
    /// and opens onto the steps under it. Closed while it runs, only the newest words show over the line; opened, the rest
    /// unfolds above them and between them and the line, which stays last and, at the page's end or not, under the finger that
    /// opened it. One stack either way, and one motion as the turn ends: the line becomes what the turn took, and its answer
    /// comes in under it or, already there as its newest words, moves under it.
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
                    // The room over the line goes and comes with what is over it: dropped at once as the turn ended, it moved
                    // the page a few points the wrong way before the rest of the change.
                    Color.clear
                        .frame(height: Space.xs)
                        .unfolded(rows.contains(where: \.shown) || expanded && plan != nil, from: .bottom)
                case .line:
                    // Ended with its newest words as its answer, the line goes from under them at once and comes back over them
                    // once they have moved down: moved up past them, the two were drawn through each other.
                    line(canExpand: !fold.live || plan != nil || rows.contains { !$0.keeps })
                        .opacity(answerMoves && !lineBack ? 0 : 1)
                        .transaction(value: answerMoves) { $0.animation = nil }
                case .finished:
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(FoldRow.of(fold.items, live: false)) { row($0, gap: true) }
                    }
                    .transition(.unfold(from: .top))
                }
            }
        }
        // A step that takes the oldest one's place changes in place: the two animated, the turn outgrew its row for a moment
        // and drew over the card under it.
        .animation(Motion.smooth(reduceMotion), value: rows.count)
        .onChange(of: fold.live, initial: true) { _, live in if live { ranHere = true } }
        .onChange(of: fold.latestWords?.seq, initial: true) { _, seq in if fold.live { lastWords = seq.map { "m-\($0)" } } }
        .onChange(of: entries.map(\.id), initial: true) { _, ids in joined.saw(ids) }
        .onChange(of: answerMoves) { _, moves in
            guard moves else { return }
            withAnimation(Motion.smooth(reduceMotion).delay(reduceMotion ? 0 : 0.2)) { lineBack = true }
        }
    }

    /// One of the turn's own rows. What arrives, words or a step, opens into place as a tap opens the steps, so the page
    /// follows it smoothly at its end and keeps what is read still elsewhere.
    private func running(_ shown: RunningRow, arrives: Bool, stays: Bool, room: CGFloat, came: @escaping () -> Void,
                         settled: @escaping () -> Void) -> some View {
        RoomLayout(room: room) { row(shown.row, gap: shown.gap) }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [heights] in heights.of[shown.id] = $0 }
            // Once it has ended, its words fold away where they stand: held to the line, they slid up as they went, doubled
            // over themselves.
            .unfolded(shown.shown || stays, from: fold.live ? .bottom : .top)
            .modifier(Arriving(arrives: arrives, edge: .top, came: came, settled: settled))
            .transition(.asymmetric(insertion: .identity, removal: .unfold(from: .bottom)))
    }

    private func tap() {
        let above = fold.live || ranHere && expanded
        // Opened again after it ended, a turn's steps open under its line, as every finished turn's do.
        if !above { ranHere = false }
        toggle(above)
    }

    @ViewBuilder private func line(canExpand: Bool) -> some View {
        if fold.live {
            let context = live ?? LiveTurnContext(agent: .claude)
            LiveLineView(line: LiveLine(fold: fold, hold: context.hold, asked: context.asked, plan: context.plan, step: context.step,
                                        agent: context.agent, expanded: expanded),
                         started: fold.started, frozenAt: frozenAt, expanded: expanded, canExpand: canExpand, toggle: tap)
            // The turn ending changes the line in place: cross-faded, its words and what the turn took sat on each other.
            .transition(.identity)
        } else if fold.items.isEmpty {
            title.frame(minHeight: 44).transition(.identity)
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
            .transition(.identity)
        }
    }

    @ViewBuilder private func row(_ row: FoldRow, gap: Bool) -> some View {
        switch row {
        case .item(let item):
            // The room over it comes and goes by its height too: put in at once as the turn ended, it moved the page in a frame.
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: item.gapInFold).unfolded(gap, from: .top)
                step(item)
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
        Text(fold.summary)
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

/// The line already says how many steps and how long: the one run of steps a turn has shows as rows where it is, not under a
/// second header with a count and a time of its own. While the turn runs it keeps to its newest few, even between steps, so
/// the list doesn't swell each time nothing is running. Runs split by words keep their headers, each a part of what the line
/// counts.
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

/// A running turn's rows in the order they came, its line after them. Closed, only its newest words show, and once it has
/// ended none do; whatever comes after keeps its place, so words arriving while it is open go under the ones before them.
struct RunningRow: Identifiable, Equatable {
    let row: FoldRow
    /// The newest words, which show with the turn closed while it runs.
    let keeps: Bool
    let shown: Bool
    /// The room over a row; the first leaves it to the row before the turn.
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

/// What a turn's row stacks, in one list so that a row keeps its view wherever it goes: its answer, its newest words while it
/// ran, goes from over the line to under it as itself.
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

/// Comes in by its height once it is on screen. Put in with the change that brought it, a row inside the lazy stack's row was
/// built after that change's animation had gone, and came in whole.
struct Arriving: ViewModifier {
    let arrives: Bool
    let edge: VerticalEdge
    /// It is on screen, coming in or there already: what goes as it comes goes in the same motion.
    var came: () -> Void = {}
    /// It has come in.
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

/// At least `room` tall, its content at the top. It moves frame by frame, so the page follows the room as it goes.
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

/// How tall each of a turn's rows last laid out, kept out of the view's state: read as one row hands its room to the next,
/// never drawn from.
@MainActor final class RowHeights {
    nonisolated deinit {}

    var of: [String: CGFloat] = [:]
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

extension [TranscriptItem] {
    /// Each ended turn's answer, the reply right under its fold, by the fold's id.
    var answers: [String: TranscriptItem] {
        var answers: [String: TranscriptItem] = [:]
        for (index, item) in enumerated() {
            guard case .turn(let fold) = item, !fold.live, index + 1 < count, case .assistant = self[index + 1] else { continue }
            answers[fold.id] = self[index + 1]
        }
        return answers
    }
}
