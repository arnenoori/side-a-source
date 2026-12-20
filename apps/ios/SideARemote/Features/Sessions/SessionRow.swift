import SideAProtocol
import SideASessionKit
import SideARemoteKit
import SideARemoteShared
import SwiftUI

struct SessionRow: View {
    @Environment(AppModel.self) private var model
    @Environment(ApprovalPresenter.self) private var approvals
    @Environment(SessionActions.self) private var actions
    @Environment(AppRoot.self) private var root
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.rowContext) private var context
    /// The Mac stopped answering a while ago (`ListFade`): the row is what it said last, and looks it.
    @Environment(\.rowsFaded) private var faded
    let session: RemoteSession
    /// What the subheader over the row names already.
    var under: GroupBy = .none
    /// The hold as the list passed it in: once the hold ends and the row leaves, it leaves showing this, not the session's
    /// new state.
    var frozen: AnswerHold?

    private var phase: SessionPhase { SessionPhase(session) }
    private var snooze: SessionSnooze? { model.tools.snooze(of: session) }
    private var snoozable: Bool { model.tools.can(.snooze) && phase != .needsYou && session.snoozable }
    private var extras: SessionExtras? { model.sessions.extras[session.id] }
    /// Answered from this row a moment ago: the row keeps the request it answered and shows what was sent.
    private var hold: AnswerHold? { frozen ?? model.sessions.held[session.id] }
    /// The answer has been on its way past `AnswerHold.quiet`: say so. Sooner, the buttons stay put (and untouchable) so
    /// a quick answer goes straight to its result with no spinner flashing between.
    @State private var slow = false
    private var showsAnswer: Bool { hold.map { model.shown($0) != .sending || slow } ?? false }
    private var request: RemoteRequest? { hold?.request ?? session.openRequests.first.flatMap(model.requests.request) }
    private var attention: HostedAttention? { model.tools.attention(for: session) }
    private var title: String { model.tools.title(for: session) }
    /// Once the Mac has the answer, the glyph says what the session does with it, as the words in the buttons' room do: the
    /// agent goes on either way, told yes or told no. Kept as the request, it changed only as the row left, a moment later.
    private var glyph: RowGlyph {
        if showsAnswer, let hold, [.allowed, .denied].contains(model.shown(hold)) { return .working }
        return RowGlyph(session, request: request, attention: attention != nil)
    }
    private var live: Bool { model.mac.shown == .live }
    private var handoff: AgentProvider? { model.handoffs.link(for: session)?.agent }

    private var fact: RowFact? {
        RowFact.of(session, request: request, attention: attention, moving: model.tools.moves.waiting(for: session).map(MoveText.status),
                   snooze: snooze, lastReply: extras?.lastReply)
    }

    private var marks: Marks {
        Marks(metadata: context.metadata(session, title: title, under: under), agent: context.agents,
              handoff: RowMarks.handoff(handoff), ports: RowMarks.ports(session), pull: session.pullRequest, meter: RowContextMeter(session))
    }

    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            StatusGlyph(glyph, moving: !faded)
                .faded(faded)
            VStack(alignment: .leading, spacing: 3) {
                titleLine.faded(faded)
                detailLine.faded(faded)
                if let request, !request.isQuestion {
                    // Not faded with the row: while the Mac reconnects they still answer (the answer waits in the outbox,
                    // and the row says it's on its way until the Mac has it), so they look live. Once it reads as out of
                    // reach they're off, and `needsMac` fades them.
                    answers(request)
                }
            }
        }
        .animation(Motion.smooth(reduceMotion), value: fact)
        .animation(Motion.smooth(reduceMotion), value: glyph)
        .animation(Motion.smooth(reduceMotion), value: faded)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityActions {
            if let request, !request.isQuestion, live, hold == nil { answerButtons(request) }
            if let hold, model.shown(hold) == .notSent, model.canRetry(hold) {
                Button("Retry") { model.retryHeld(session.id) }
            }
            if let waiting = model.tools.moves.waiting(for: session) { CancelMoveButton(record: waiting) }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: phase != .needsYou) { leadingActions }
        .swipeActions(edge: .trailing, allowsFullSwipe: phase == .ready || phase == .idle) { trailingActions }
        .contextMenu {
            contextActions
        } preview: {
            SessionPreview(session: session, text: extras?.lastReply)
        }
        .modifier(QuitConfirmation(actions: actions, model: model, row: session.id))
        // A row that goes while its Quit asks takes the question with it, so it doesn't come back with the row.
        .onDisappear { if QuitConfirmation.shows(actions.quitting, row: session.id) { actions.quitting = nil } }
    }

    private var titleLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            if session.unread == true {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.body.weight(.semibold))
                .lineLimit(2)
            if session.muted == true {
                Image(systemName: "bell.slash")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Muted")
            }
            Spacer(minLength: Space.xs)
            trailing
        }
    }

    /// The end of the title's line: a destructive request's risk in red, then the time. A request without one needs no tag:
    /// its glyph and amber fact say what it is.
    @ViewBuilder private var trailing: some View {
        if let request, request.riskText != nil { RequestTag(request: request) }
        time.layoutPriority(1)
    }

    @ViewBuilder private var time: some View {
        if let statusAt = session.statusAt {
            RowTimeText(glyph: glyph, since: Date(timeIntervalSince1970: statusAt), live: !faded)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    /// The fact on the left and the marks on the right when both fit on one line; otherwise the fact takes the line's whole
    /// width and the marks go under it. No line at all when neither has anything to say.
    @ViewBuilder private var detailLine: some View {
        let fact = fact
        let marks = marks
        if fact != nil || !marks.isEmpty {
            ViewThatFits(in: .horizontal) {
                sharedLine(fact, marks, wordy: true)
                sharedLine(fact, marks, wordy: false)
                VStack(alignment: .leading, spacing: 3) {
                    // ViewThatFits measures its last choice against a single line's height; a fact that may wrap asks
                    // for its own.
                    if let fact { RowFactText(fact: fact).fixedSize(horizontal: false, vertical: true) }
                    if !marks.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            accessories(marks, wordy: true)
                            accessories(marks, wordy: false)
                        }
                    }
                }
            }
            .font(.subheadline)
        }
    }

    private func sharedLine(_ fact: RowFact?, _ marks: Marks, wordy: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            if let fact { RowFactText(fact: fact).fixedSize() }
            Spacer(minLength: Space.s)
            accessories(marks, wordy: wordy)
        }
    }

    private func accessories(_ marks: Marks, wordy: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.xxs) {
                // The publisher's mark in its own colour, sized to the words and on their baseline, as the symbol was.
                if marks.agent { AgentMark(session.agent).font(.footnote).imageScale(.small) }
                if let text = marksText(marks) { text.lineLimit(1) }
            }
            badges(marks, wordy: wordy)
        }
    }

    /// The marks that are words, as one text so it truncates rather than wrapping in pieces: "side-a · Work", a handoff, a
    /// port. The agent's mark, where agents differ, goes before it.
    private func marksText(_ marks: Marks) -> Text? {
        var parts: [Text] = []
        if !marks.metadata.isEmpty { parts.append(Text(marks.metadata)) }
        if let handoff = marks.handoff { parts.append(Text("\(Image(systemName: "arrow.turn.up.right")) \(handoff)")) }
        if let ports = marks.ports { parts.append(Text(ports).monospacedDigit()) }
        let text: Text? = parts.first.map { first in parts.dropFirst().reduce(first) { Text("\($0) · \($1)") } }
        return text?.font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private func badges(_ marks: Marks, wordy: Bool) -> some View {
        if let subagents = session.subagents, !subagents.isEmpty { SubagentsBadge(subagents: subagents) }
        if let cache = session.cache { CacheTimerBadge(cache: cache, compact: !wordy) }
        if let pull = marks.pull { PullRequestBadge(pull: pull, compact: !wordy).foregroundStyle(.secondary) }
        if let meter = marks.meter { ContextMeterView(meter: meter) }
    }

    /// The buttons, or once answered here what was sent, in the buttons' own room so the row keeps its height.
    private func answers(_ request: RemoteRequest) -> some View {
        RequestRowButtons(request: request)
            .opacity(showsAnswer ? 0 : 1)
            .allowsHitTesting(hold == nil)
            .accessibilityHidden(hold != nil)
            // Swapped, not crossfaded: the result never sits over the buttons' words.
            .overlay {
                if showsAnswer, let hold {
                    AnswerPill(hold: hold).transition(.identity)
                }
            }
            .transaction(value: showsAnswer) { $0.animation = nil }
            .padding(.top, Space.xxs)
            // From the first tap only: a retry's spinner shows at once, with no buttons flashing back in between.
            .task(id: hold != nil) {
                slow = false
                guard let since = hold?.since else { return }
                let wait = since.addingTimeInterval(AnswerHold.quiet).timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                if !Task.isCancelled { slow = true }
            }
    }

    @ViewBuilder private func answerButtons(_ request: RemoteRequest) -> some View {
        RequestRowButtons.actions(for: request, model: model, root: root, approvals: approvals)
    }

    private var accessibilityText: String {
        var parts = [title, glyph.title + (faded ? ", last known" : "")]
        if let hold { parts.append(model.shown(hold).title) }
        if let fact { parts.append(fact.text) }
        if let risk = request?.riskText { parts.append("Risk: \(risk)") }
        if let snooze, fact?.symbol != "moon.zzz" { parts.append("Snoozed, \(snooze.untilText)") }
        if let handoff { parts.append("Handed off from \(handoff.title)") }
        if let pull = session.pullRequest { parts.append("Pull request \(pull.summary)") }
        if let meter = RowContextMeter(session) { parts.append(meter.spoken) }
        if let ports = session.ports, !ports.isEmpty { parts.append((ports.count == 1 ? "Port " : "Ports ") + ports.map { String($0.port) }.formatted()) }
        parts += [session.project == title ? nil : session.project, session.accountName, session.agent.title,
                  session.hosted.map { _ in "in a terminal" }].compactMap { $0 }
        if let statusAt = session.statusAt { parts.append(Formatting.elapsed(since: Date(timeIntervalSince1970: statusAt))) }
        return parts.joined(separator: ", ")
    }

    private var steers: [Steer] { Steer.available(for: session) }

    @ViewBuilder private var leadingActions: some View {
        if phase == .needsYou {
            if let request, request.allowsFromRow, hold == nil {
                Button("Allow", systemImage: "checkmark") {
                    let allow = RemoteAnswer.allow(confirmDestructive: false)
                    if model.answerFromRow(request, allow, movedAt: root.rowsMovedAt) { DecisionHaptics.answered(allow) }
                }
                    .needsMac()
                    .tint(.amber)
            }
        } else if snoozable {
            if snooze != nil {
                Button("Wake", systemImage: "sun.max") { actions.on(model).snooze(session, nil) }.tint(.indigo).needsMac()
            } else if let choice = SessionSnooze.Choice.offered.first {
                Button("Snooze", systemImage: "moon.zzz") { actions.on(model).snooze(session, choice) }.tint(.indigo).needsMac()
            }
        }
    }

    @ViewBuilder private var trailingActions: some View {
        QuitButton(session: session, title: "Quit", swipe: true, inRow: true)
        if phase == .working {
            if session.mail != nil {
                Button("Take Back", systemImage: "arrow.uturn.backward") { model.takeBack(session.id) }.tint(.gray).needsMac()
            } else if steers.contains(.stopBeforeNextStep) {
                Button("Stop", systemImage: "pause.circle") { model.interrupt(session.id, when: .nextStep) }.tint(.orange).needsMac()
            }
        }
    }

    @ViewBuilder private var contextActions: some View {
        switch phase {
        case .needsYou:
            if let request, hold == nil {
                Button("Answer…", systemImage: "hand.raised") { approvals.request = request }
            }
            TerminalButton(session: session, title: "Open Terminal")
            MoveButton(session: session)
        case .working:
            Section {
                if steers.contains(.note) {
                    Button(Steer.note.title, systemImage: Steer.note.symbol) { approvals.note = NoteTarget(session: session.id) }
                }
                if steers.contains(.stopBeforeNextStep) {
                    Button("Stop Before Next Step", systemImage: "pause.circle") { model.interrupt(session.id, when: .nextStep) }
                }
                if steers.contains(.interruptNow) {
                    Button("Interrupt Now", systemImage: "stop.fill", role: .destructive) { model.interrupt(session.id) }
                }
                if session.mail != nil { Button("Take Back", systemImage: "arrow.uturn.backward") { model.takeBack(session.id) } }
            }
            if session.ports?.isEmpty == false {
                Section { PortButtons(session: session) }
            }
            Section {
                ForkButton(session: session)
                MoveButton(session: session)
                RestartButton(session: session)
            }
        case .ready:
            ReplyButton(session: session)
            ForkButton(session: session)
            Section {
                MoveButton(session: session)
                RestartButton(session: session)
            }
        case .idle:
            ContinueButton(session: session)
            MoveButton(session: session)
            ForkButton(session: session)
            RestartButton(session: session)
            RenameButton(session: session)
        }
        if let failure = session.failure {
            Section(failure.message) { FailureFixButton(session: session, failure: failure) }
        }
        if let pull = session.pullRequest {
            Section { PullRequestMenu(pull: pull) }
        }
        Section {
            PinButton(session: session)
            SnoozeMenu(session: session)
            if phase == .idle, session.conversationID != nil, model.tools.can(.history) {
                Button("Archive", systemImage: "archivebox") { actions.on(model).archive(session) }
            }
            if phase != .needsYou { TerminalButton(session: session, title: "Open Terminal") }
            Button("Copy Session ID", systemImage: "doc.on.doc") { UIPasteboard.general.string = session.conversationID ?? session.id }
        }
        // Last and apart, as in the title's menu.
        if phase != .needsYou {
            Section { QuitButton(session: session, inRow: true) }
        }
    }
}

/// What a row shows beside its fact.
private struct Marks {
    var metadata: String
    var agent: Bool
    var handoff: String?
    var ports: String?
    var pull: PullRequest?
    var meter: RowContextMeter?

    var isEmpty: Bool { metadata.isEmpty && !agent && handoff == nil && ports == nil && pull == nil && meter == nil }
}

extension View {
    /// The Mac isn't answering: every line fades by the same step, so the row keeps its order of importance. Accounts
    /// fades its rows by the same step.
    func faded(_ on: Bool) -> some View { saturation(on ? 0 : 1).opacity(on ? 0.45 : 1) }
}

struct ElapsedText: View {
    let since: Date
    var live = true

    var body: some View {
        TimelineView(.periodic(from: since, by: live ? 15 : 60)) { context in
            Text(Formatting.elapsed(since: since, now: max(context.date, since)))
        }
    }
}

private struct SessionPreview: View {
    let session: RemoteSession
    let text: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(session.title).font(.headline)
            Text([session.project, session.accountName, session.model.map(ModelName.brief)].compactMap { $0 }.joined(separator: " · "))
                .font(.footnote).foregroundStyle(.secondary)
            // The preview is sized to its views' ideal height, a single line for a Text: without asking for its wrapped height
            // the reply was cut after a few words, often mid-path.
            Text(text ?? session.step ?? "No replies yet")
                .font(.body)
                .lineLimit(5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Space.xxs)
        }
        .padding(Space.m)
        .frame(width: 320, alignment: .leading)
    }
}
