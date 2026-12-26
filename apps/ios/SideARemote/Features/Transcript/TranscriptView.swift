import SideAProtocol
import SideASessionKit
import SideARemoteShared
import SwiftUI

struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var width
    @Environment(ApprovalPresenter.self) private var presenter
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.waitingElsewhere) private var waitingElsewhere
    let sessionID: SessionKey
    var past: PastSession?
    var subagent: SubagentRef?
    var match: String?
    @State private var flashed: String?
    @State private var lastTitle: String?
    @State private var lastSession: RemoteSession?
    @State private var replaced: HostedSession?

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var atBottom = true
    @State private var hold = TranscriptHold()
    @State private var endInView = true
    @State private var following = false
    @State private var dragging = false
    /// Nothing scrolls the page, the reader or an animated scroll to a row or the end.
    @State private var scrollIdle = true
    @State private var showsInfo = false
    @State private var showsPR = false
    @State private var showsQuickCommands = false
    @State private var showsFiles = false
    @State private var browsedFilePath: String?
    @State private var showsFind = false
    @State private var findQuery = ""
    @State private var findIndex = 0
    @State private var choosingModel = false
    @State private var reviewingHandoff = false
    @State private var seenCount = 0
    @State private var landed = false
    @State private var loadAttempt = 0
    @State private var scrolled = false
    @State private var scrolledAt = Date.distantPast
    @State private var openedAt = Date.now
    @State private var composerFocused = false
    @State private var unfolded: Set<String> = []
    @State private var page: CGFloat = 600
    @State private var watching = false
    @State private var finishes = 0
    /// Turns that ran on screen: their answer shows inside their row, under their line, where their newest words go as they end.
    @State private var ranHere: Set<String> = []
    /// Turns whose live line has faded where it was as they ended.
    @State private var linesFaded: Set<String> = []
    /// When this phone saw each turn that ran here end: its live line's clock ran until then (`TurnFold.worked`).
    @State private var ranUntil: [String: Date] = [:]
    /// Replies that streamed in on screen.
    @State private var streamed: Set<Int> = []
    @State private var joined = JoinedRows(atEnd: true)

    private var session: RemoteSession? { model.sessions.session(sessionID) }
    private var openRequests: [RemoteRequest] { session?.openRequests.compactMap(model.requests.request) ?? [] }
    private var answered: [TranscriptStore.AnsweredRequest] { model.transcripts.answered[sessionID] ?? [] }
    private var draftBinding: Binding<String> {
        Binding { model.transcripts.drafts[sessionID] ?? "" } set: { model.transcripts.drafts[sessionID] = $0 }
    }

    private var echoes: Echoes { model.transcripts.echoes(in: sessionID) }

    /// What it asks waits over the composer (`DockItem`), so the transcript ends on the conversation and the running turn's line.
    private func layout() -> [TranscriptItem] {
        let working = session.map { SessionPhase($0) == .working || SessionPhase($0) == .needsYou } ?? false
        let items = TranscriptLayout.items(messages: model.transcripts.messages[sessionID] ?? [], earlier: model.transcripts.earlier[sessionID] ?? 0,
                                           answered: answered, working: working,
                                           outgoing: model.transcripts.outgoing[sessionID] ?? [], mail: session?.mail)
        return LiveTurn.gathered(TranscriptLayout.folded(items, working: working, since: session?.statusAt.map { Date(timeIntervalSince1970: $0) },
                                                         echoes: echoes))
    }

    var body: some View {
        Group {
            if let replaced {
                StartingSessionView(started: replaced, giveBackTo: sessionID)
            } else {
                transcript
            }
        }
        .onChange(of: model.handoffs[sessionID] != nil) { _, back in if back, replaced != nil { replaced = nil } }
        // The page's own height, which the keyboard shortens and the dock doesn't: measured under the dock, it fed back.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { page = $0 }
        .background { BackBadge(count: waitingElsewhere.count { $0.sessionID != sessionID }) }
    }

    @ViewBuilder private var transcript: some View {
        let echoes = self.echoes
        let items = layout()
        let ended = items.endedTurns
        let answers = items.answers.filter { ranHere.contains($0.key) }
        let ends = items.ends.filter { answers[$0.key] != nil }
        let carried = Set((Array(answers.values) + Array(ends.values)).map { echoes.id(of: $0) })
        let rows = TranscriptLayout.rows(items, echoes: echoes)
        let joining = joined.joining(rows.map(\.id))
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let session, let link = model.handoffs.link(for: session), link.resumed != true, (model.transcripts.earlier[sessionID] ?? 0) == 0,
                   model.transcripts.messages[sessionID] != nil {
                    HandoffHeader(session: session, link: link)
                        .padding(.bottom, Space.s)
                }
                ForEach(rows) { lazyRow in
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(lazyRow.items.map { Shown(id: echoes.id(of: $0), item: $0) }.filter { !carried.contains($0.id) }) { shown in
                            row(shown.item, ended: ended, answers: answers, ends: ends)
                                // A sent message's bubble becomes the session's copy of it under the same id. The two look
                                // alike, so an animation going on at the time would only cross-fade them.
                                .transaction(value: shown.item.isSessionCopy) { $0.animation = nil }
                                .background { flash(shown.id) }
                                .padding(.top, spacing(before: shown.item))
                                .id(shown.id)
                                .transition(.opacity)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(TranscriptHold.page)).minY } action: { [id = lazyRow.id] top in
                        // Only under a still page: a scroll under way is going somewhere, and would stop where it was.
                        guard let y = hold.row(id, at: top), scrollIdle else { return }
                        withTransaction(\.disablesAnimations, true) { position.scrollTo(y: y) }
                    }
                    .onDisappear { [id = lazyRow.id] in _ = hold.row(id, at: nil) }
                    // A new row comes in by its height, which the page follows frame by frame: put in whole, a turn's answer
                    // moved the page by its height at once and the rows under it slid back down after.
                    .modifier(Arriving(arrives: joining.contains(lazyRow.id), edge: .top))
                    .transition(.asymmetric(insertion: .identity, removal: .unfold(from: .top)))
                }
                if let flag = session?.flag, flag.kind != .bloated, flag.kind != .unsent {
                    HealthCard(flag: flag, session: session)
                        .padding(.top, Space.m)
                        .transition(.unfold(from: .top))
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.top, Space.s)
            // The slot over the composer brings its own margin.
            .padding(.bottom, dock == nil ? Space.xl : Space.s)
            .readableWidth()
            // As a turn ending moves its own rows, so that the turn ending and its answer coming in under it are one motion.
            .animation(Motion.smooth(reduceMotion), value: items.last.map { echoes.id(of: $0) })
            .allowsHitTesting(!following)
            .coordinateSpace(.named(TranscriptHold.page))
            .overlayPreferenceValue(FadingLines.self, alignment: .topLeading) { lines in
                // One per turn: a row the stack is building again reports it twice.
                let fading = Dictionary(lines.map { ($0.id, $0) }) { first, _ in first }.values.filter { !linesFaded.contains($0.id) }
                ForEach(fading) { line in
                    // In whole with the end, which is animated: faded in by it, it never showed while it faded out.
                    FadingOut(fading: line) { linesFaded.insert(line.id) }.transition(.identity)
                }
            }
            .onChange(of: rows.map(\.id), initial: true) { _, ids in joined.saw(ids) }
        }
        .overlay {
            if model.link != nil, subagent == nil, items.isEmpty, model.transcripts.messages[sessionID] == nil {
                if model.transcripts.loadFailures.contains(sessionID) {
                    ContentUnavailableView {
                        Label("Can't Load Messages", systemImage: "exclamationmark.triangle")
                    } actions: {
                        Button("Try Again") { loadAttempt += 1 }.buttonStyle(.glass)
                    }
                } else {
                    DelayedProgress()
                }
            }
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        // The bar under the title has its own material; the edge fade would dim the row below it as well.
        .scrollEdgeEffectHidden(usage != nil, for: .top)
        // Under the composer down to the screen's edge, rows read sharp between the card and the edge.
        .scrollEdgeEffectStyle(.hard, for: .bottom)
        .scrollDismissesKeyboard(.interactively)
        .simultaneousGesture(TapGesture().onEnded { SelectableText.clearSelection() })
        .onScrollPhaseChange { _, phase in
            if phase == .interacting {
                scrolled = true
                scrolledAt = .now
                hold.readerScrolled()
            }
            dragging = phase == .interacting || phase == .decelerating
            scrollIdle = phase == .idle
        }
        .onScrollGeometryChange(for: Bool.self, of: TranscriptHold.endInView) { _, inView in endInView = inView }
        .onScrollGeometryChange(for: TranscriptHold.End.self, of: TranscriptHold.End.init) { old, new in
            hold.latest = new
            // Asked during a drag as well: a scroll is how the hold learns whether the reader left the end.
            guard let y = hold.target(from: old, to: new), !dragging else { return }
            // In step with the rows, frame by frame: animated, the scroll would run behind them.
            withTransaction(\.disablesAnimations, true) { position.scrollTo(y: y) }
        }
        .onScrollGeometryChange(for: Bool.self, of: TranscriptHold.atEnd) { _, isAtBottom in
            atBottom = isAtBottom
            if isAtBottom { seenCount = items.count }
        }
        // Until the reader scrolls, the end stays in view while the page settles. Pushed over another session's page (a
        // banner's request), the request over the composer and the last rows measured in after the landing, and the page
        // stopped short of them with the follow button up.
        .onScrollGeometryChange(for: [CGFloat].self, of: { [$0.contentSize.height, $0.contentInsets.bottom] }) { _, _ in
            guard !scrolled, match == nil, !hold.keepsLine else { return }
            withTransaction(\.disablesAnimations, true) { position.scrollTo(edge: .bottom) }
        }
        // Rows that arrive with the end in view are read as they come: the follow button counts only what came after.
        .onChange(of: items.count) { _, count in if atBottom { seenCount = count } }
        .onChange(of: streamingSeq, initial: true) { _, seq in if let seq { streamed.insert(seq) } }
        .onChange(of: LiveTurn.liveID(items), initial: true) { was, live in
            if let live { ranHere.insert(live) }
            if let was, was != live { ranUntil[was] = .now }
            guard watching, scenePhase == .active, LiveTurn.finished(was: was, in: layout()) else { return }
            finishes += 1
        }
        .sensoryFeedback(.impact(weight: .light), trigger: finishes)
        .onAppear {
            watching = true
            model.tools.acknowledgeRead(sessionID)
        }
        .onDisappear { watching = false }
        // Rows that join above the ones shown (the open reaching back, or the earlier-messages pill) are nothing new below. Until
        // the reader scrolls, the end stays in view: a first page shorter than the screen sits at the top, and the bottom anchor
        // left it there as the rows above pushed the end off screen.
        .onChange(of: model.transcripts.earlier[sessionID] ?? 0) { old, new in
            guard new < old else { return }
            seenCount = layout().count
            guard !scrolled else { return }
            Task { @MainActor in
                await Task.yield()
                position.scrollTo(edge: .bottom)
            }
        }
        .safeAreaBar(edge: .top) { topMetaBar }
        .safeAreaBar(edge: .bottom) { bottomBar(count: items.count).readableWidth() }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarTitleMenu {
            if subagent != nil {
                EmptyView()
            } else if let past {
                Button("Copy Session ID", systemImage: "doc.on.doc") { UIPasteboard.general.string = past.id }
            } else {
                TranscriptTitleMenu(sessionID: sessionID, session: session, showsInfo: $showsInfo) {
                    withAnimation(Motion.smooth(reduceMotion)) { showsFind = true }
                }
            }
        }
        .toolbar { if past == nil, subagent == nil { toolbarContent } }
        .hidesTabBar()
        .fileLinks(sessionID)
        .sheet(isPresented: $showsInfo) {
            if let session { SessionInfoSheet(session: session) }
        }
        .modifier(TranscriptUpgradeSheets(
            sessionID: sessionID,
            session: session,
            watching: watching,
            showsPR: $showsPR,
            showsQuickCommands: $showsQuickCommands,
            showsFiles: $showsFiles,
            browsedFilePath: $browsedFilePath,
            onInsert: { text, inline in insertIntoDraft(text, inline: inline) }
        ))
        .sensoryFeedback(.error, trigger: model.transcripts.notices[sessionID]) { _, new in new != nil }
        .sensoryFeedback(trigger: answered.count) { old, new in
            guard new > old, let last = answered.last, ApprovalSheet.felt.remove(last.id) == nil else { return nil }
            switch last.outcome {
            case .denied: return .impact(flexibility: .rigid)
            case .elsewhere: return nil
            default: return .success
            }
        }
        .task {
            // Lazy rows estimate their heights; land on the real end once they're measured. Only on
            // the first appearance: coming back from a pushed page keeps the reader's place.
            guard !landed else { return }
            landed = true
            seenCount = items.count
            await Task.yield()
            position.scrollTo(edge: .bottom)
        }
        .task(id: "\(sessionID)#\(loadAttempt)") {
            if let subagent { return await model.tools.follow(subagent, into: model.transcripts) }
            await model.link?.follow(sessionID)
        }
        .task(id: session.map { $0.id + ":" + $0.agent.rawValue }) {
            guard let session else { return }
            async let options: Void = model.tools.loadOptions()
            async let models: Void = model.tools.loadModels(for: session)
            _ = await (options, models)
        }
        .task(id: match) { await reveal() }
        .task(id: model.transcripts.sought[sessionID]) { await revealAsked() }
        #if DEBUG
        // `--unfold`: every turn's steps open, to look at them without tapping.
        .task(id: items.count) { if ProcessInfo.processInfo.arguments.contains("--unfold") { for case .turn(let fold) in items { unfolded.insert(fold.id) } } }
        .modifier(TerminalAtLaunch(name: session?.hosted))
        #endif
        .onChange(of: session?.title, initial: true) { _, title in if let title { lastTitle = title } }
        .onChange(of: session, initial: true) { _, session in if let session { lastSession = session } }
        .liveModelSheet(isPresented: $choosingModel, session: session)
        .sheet(isPresented: $reviewingHandoff) {
            if let session, let draft = model.handoffs[session.id] {
                RestartSheet(session: session, review: draft, message: model.transcripts.drafts[sessionID] ?? "") { _ in }
            }
        }
        .sessionActions()
    }

    private var dock: DockItem? {
        DockItem.pick(openRequests, attention: session.flatMap(model.tools.attention(for:)))
    }

    private var title: String {
        if let subagent { return subagent.title }
        if let session { return model.tools.title(for: session) }
        return past?.title ?? lastTitle ?? "Session"
    }

    @ViewBuilder private func bottomBar(count: Int) -> some View {
        if let subagent {
            SubagentBar(ref: subagent)
        } else if let past {
            ResumeBar(past: past)
        } else {
            VStack(spacing: Space.xs) {
                if let dock {
                    TranscriptDock(item: dock, typed: draftBinding, room: page) { composerFocused = true }
                        .padding(.horizontal, Space.m)
                        .id(dock.id)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
                if let moved = MoveStatusLine.record(for: (session ?? lastSession)?.conversationID, in: model) {
                    MoveStatusLine(record: moved, sessionID: sessionID).transition(.opacity)
                } else {
                    composer(count: count)
                }
                if let session, let waiting = model.tools.moves.waiting(for: session) {
                    MoveWaitingLine(record: waiting).transition(.opacity)
                }
                if let session, let draft = model.handoffs[session.id] {
                    HandoffPendingLine(session: session, draft: draft) { reviewingHandoff = true }
                        .transition(.opacity)
                }
            }
            .animation(Motion.smooth(reduceMotion), value: model.handoffs[sessionID])
            .animation(Motion.smooth(reduceMotion), value: dock?.id)
            .animation(Motion.smooth(reduceMotion), value: MoveStatusLine.record(for: (session ?? lastSession)?.conversationID, in: model)?.state)
            .animation(Motion.smooth(reduceMotion), value: session.flatMap(model.tools.moves.waiting(for:))?.id)
            .followsWaitingMove((session ?? lastSession)?.conversationID, from: sessionID)
            .followsNewKey(sessionID, hosted: (session ?? lastSession)?.hosted)
        }
    }

    private func composer(count: Int) -> some View {
        SessionComposer(sessionID: sessionID, focused: $composerFocused, showsFollow: !endInView && !hold.quiet && !following, follow: followBadge(count: count),
                        onFollow: { scrollToBottom(count: count) }, lastTitle: lastTitle, lastSession: lastSession, replaced: $replaced,
                        onNote: { presenter.note = NoteTarget(session: sessionID) }, choosingModel: $choosingModel,
                        onQuickCommands: model.tools.can(.quickCommands) ? { showsQuickCommands = true } : nil) {
            Task { @MainActor in
                await Task.yield()
                scrollToBottom(count: layout().count)
            }
        }
    }

    static func markdown(_ messages: [TranscriptMessage], agent: AgentProvider?) -> String {
        messages.compactMap { message -> String? in
            guard let text = message.shownText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            switch message.role {
            case .user: return "**You:** \(text)"
            case .assistant: return "**\(agent?.title ?? "Claude"):** \(text)"
            default: return nil
            }
        }
        .joined(separator: "\n\n")
    }

    private func reveal() async {
        guard let match else { return }
        var earlierAsked = 0
        for _ in 0..<60 {
            if let message = model.transcripts.messages[sessionID]?.first(where: { $0.uuid == match }) {
                for case .turn(let fold) in layout() where fold.holds(message: message.seq) { unfolded.insert(fold.id) }
                return await land(on: message.role == .user ? echoes.id(of: TranscriptItem.user(message)) : "m-\(message.seq)")
            }
            let earlier = model.transcripts.earlier[sessionID] ?? 0
            if earlier > 0, model.transcripts.messages[sessionID] != nil, earlierAsked < 10 {
                earlierAsked += 1
                model.transcripts.loadEarlier(sessionID)
            }
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
        }
    }

    @ViewBuilder private func flash(_ id: String) -> some View {
        if flashed == id {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.tertiarySystemFill))
                .padding(-Space.xs)
        }
    }

    private func land(on id: String) async {
        try? await Task.sleep(for: .milliseconds(150))
        withAnimation(Motion.smooth(reduceMotion)) { position.scrollTo(id: id, anchor: .center) }
        withAnimation(.easeOut(duration: 0.15)) { flashed = id }
        try? await Task.sleep(for: .seconds(1.2))
        withAnimation(.easeOut(duration: 0.6)) { flashed = nil }
    }

    /// To what a notification asked, answered by the time it was opened. Never found, the page stays at its end.
    private func revealAsked() async {
        guard let asked = model.transcripts.sought[sessionID] else { return }
        defer { if model.transcripts.sought[sessionID] == asked { model.transcripts.sought[sessionID] = nil } }
        // Its computer can take minutes to answer. Whoever scrolled or typed here meanwhile stays where they are.
        guard scrolledAt < asked.opened, !composerFocused else { return }
        scrolled = false
        var pages = 0
        for _ in 0..<60 where !scrolled {
            switch asked.place(in: layout(), of: model.transcripts.messages[sessionID] ?? [], earlier: model.transcripts.earlier[sessionID] ?? 0) {
            case .row(let id, let fold):
                if let fold { unfolded.insert(fold) }
                // The reader's place is there now: what comes in at the end no longer moves the page.
                scrolled = true
                await land(on: id)
            case .earlier where pages < 10:
                pages += 1
                model.transcripts.loadEarlier(sessionID)
            case .leftOut(let seq): model.transcripts.loadSteps(sessionID, through: seq)
            case .earlier, nil: break
            }
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
        }
    }

    private var latestReply: TranscriptMessage? {
        model.transcripts.messages[sessionID]?.last(where: { $0.role == .assistant })
    }

    @ViewBuilder private func row(_ item: TranscriptItem, ended: Set<Int>, answers: [String: TranscriptItem], ends: [String: TranscriptItem]) -> some View {
        if case .turn(let fold) = item {
            let asked = dock?.asks == true
            let live = fold.live ? LiveTurnContext(hold: LiveLine.Hold.of(session, requests: openRequests, docked: asked), asked: asked,
                                                   plan: session?.plan, step: session?.step, agent: session?.agent ?? .claude) : nil
            TurnFoldRow(fold: fold, answer: answers[fold.id], end: ends[fold.id], expanded: unfolded.contains(fold.id), live: live,
                        ranUntil: ranUntil[fold.id]) { above in
                withAnimation(Motion.smooth(reduceMotion)) { hold.toggle(fold.id, in: &unfolded, above: above, endInView: endInView) }
            } step: { step in
                // Its words so far are no reply yet: copying and forking wait for the turn's end.
                self.step(step, ended: fold.live ? ended.union(fold.latestWords.map { [$0.seq] } ?? []) : ended)
                    .background { flash(step.id) }
            }
            // A turn ending is one motion with its answer coming in, whatever else changed with it.
            .transaction(value: fold.live) { $0.animation = Motion.smooth(reduceMotion) }
        } else {
            step(item, ended: ended)
        }
    }

    @ViewBuilder private func step(_ item: TranscriptItem, ended: Set<Int>) -> some View {
        switch item {
        case .turn:
            EmptyView()
        case .earlier(let count):
            Button {
                // The reader asked for these rows: they stay in view rather than the end.
                scrolled = true
                model.transcripts.loadEarlier(sessionID)
            } label: {
                Text("\(count) earlier messages")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, 6)
                    .background(Color(.tertiarySystemFill), in: .capsule)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            // Scrolled up to it: the earlier page loads without the tap. Never while the transcript is still landing at
            // its end, where a page arriving mid-layout leaves the lazy rows unplaced.
            .onAppear { if scrolled && !atBottom { model.transcripts.loadEarlier(sessionID) } }
        case .separator(let date):
            Text(Formatting.separator(date))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
        case .user(let message):
            if let session, let link = model.handoffs.link(for: session), HandoffMessage.isHandoff(message.shownText) {
                VStack(alignment: .leading, spacing: Space.m) {
                    if link.resumed == true,
                       model.transcripts.messages[sessionID]?.last(where: { $0.role == .user && HandoffMessage.isHandoff($0.shownText) })?.seq == message.seq {
                        HandoffHeader(session: session, link: link)
                    }
                    if let personal = HandoffMessage.personal(message.shownText) { HandoffFirstTurn(message: personal) }
                }
            } else {
                UserBubble(sessionID: sessionID, message: message)
            }
        case .assistant(let message):
            let streaming = message.seq == streamingSeq
            VStack(alignment: .leading, spacing: Space.xs) {
                // Words that streamed in on screen keep the view they streamed in. Changed for another as newer words came or
                // the turn ended, they were drawn over each other, or laid out again from one line and grown back.
                if streaming || streamed.contains(message.seq) {
                    StreamingMarkdown(model.transcripts.text(message, in: sessionID) ?? "", sourceID: "m\(message.seq)",
                                      startEmpty: streaming && (message.at ?? 0) > openedAt.timeIntervalSince1970)
                } else {
                    MarkdownView(model.transcripts.text(message, in: sessionID) ?? "", sourceID: "m\(message.seq)")
                }
                CutMessageFooter(sessionID: sessionID, message: message)
                if latestReply?.seq == message.seq, !ended.contains(message.seq) {
                    MessageActions(sessionID: sessionID, message: message)
                }
            }
        case .tool(let tool):
            ToolRow(sessionID: sessionID, tool: tool)
        case .subagent(let tool):
            SubagentCard(sessionID: sessionID, tool: tool)
        case .thinking(let tool):
            ThinkingRow(tool: tool)
        case .group(let group):
            StepGroupRow(sessionID: sessionID, group: group)
        case .diff(let tool, let diff):
            DiffCard(tool: tool, diff: diff, sessionID: sessionID)
        case .file(let tool, let path, let bytes):
            FileChip(sessionID: sessionID, tool: tool, path: path, bytes: bytes)
        case .images(let tool):
            ImageTiles(sessionID: sessionID, images: tool.images)
        case .notice(let message):
            Text(message.text ?? "")
                .font(.footnote)
                .foregroundStyle(message.role == .error ? AnyShapeStyle(Color.destructive) : AnyShapeStyle(.secondary))
                .frame(maxWidth: .infinity)
        case .turnEnd(let end):
            TurnEndRow(end: end, text: model.transcripts.text(end, in: sessionID)) {
                if let reply = latestReply, reply.seq == end.seq {
                    ForkFromHereButton(sessionID: sessionID, message: reply)
                }
            }
        case .answered(let answered):
            AnsweredLine(answered: answered)
        case .request, .question:
            // What it asks waits over the composer, in the dock.
            EmptyView()
        case .outgoing(let turn):
            OutgoingBubble(sessionID: sessionID, turn: turn)
        case .mail(let mail):
            MailLine(sessionID: sessionID, mail: mail)
                .frame(maxWidth: .infinity)
        case .unloaded(let seqs):
            UnloadedSteps(sessionID: sessionID, seqs: seqs)
        }
    }

    private var streamingSeq: Int? {
        guard let session, SessionPhase(session) == .working, let messages = model.transcripts.messages[sessionID],
              let reply = messages.last(where: { $0.role == .assistant }) else { return nil }
        // A reply from before the message that started this turn is finished: streamed again, it would replay.
        if let asked = messages.last(where: { $0.role == .user }), asked.seq > reply.seq { return nil }
        if let sent = model.transcripts.outgoing[sessionID]?.last(where: { !$0.waits }), (reply.at ?? 0) < sent.at.timeIntervalSince1970 { return nil }
        return reply.seq
    }

    private func spacing(before item: TranscriptItem) -> CGFloat {
        switch item {
        case .earlier: 0
        case .separator: Space.xl
        case .user, .outgoing: Space.xl
        case .tool, .thinking, .group, .answered: 0
        case .turnEnd: Space.xxs
        default: Space.s
        }
    }

    private func followBadge(count: Int) -> FollowBadge {
        let fresh = count - seenCount
        if fresh > 0 { return .newMessages(fresh) }
        return session.map { SessionPhase($0) == .working } == true ? .working : .none
    }

    private var subtitle: String {
        if let subagent { return "Subagent · " + (model.sessions.session(subagent.parent).map { model.tools.title(for: $0) } ?? "Session") }
        if let past { return [past.project, past.branch].compactMap { $0 }.joined(separator: " · ") }
        guard let session else { return "" }
        if let parent = session.hosted.flatMap({ model.tools.forkedFrom[$0] }) { return "Forked from \(parent)" }
        let mode = model.tools.settings(of: session).mode.flatMap { $0 == .default ? nil : $0.name }
        let project = Optional(session.project).flatMap { $0 == model.tools.title(for: session) ? nil : $0 }
        return [project, mode].compactMap { $0 }.joined(separator: " · ")
    }

    private var usage: String? {
        guard past == nil, let session else { return nil }
        return session.backgroundTasks.flatMap { $0 > 0 ? "\($0) background task\($0 == 1 ? "" : "s")" : nil }
    }

    private var findMatchMessages: [TranscriptMessage] {
        let needle = findQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard showsFind, !needle.isEmpty else { return [] }
        let messages = model.transcripts.messages[sessionID] ?? []
        return messages.filter { message in
            guard let text = message.shownText?.lowercased() else { return false }
            return text.contains(needle)
        }
    }

    private func jumpToFindMatch(delta: Int) {
        let matches = findMatchMessages
        guard !matches.isEmpty else { return }
        findIndex = (findIndex + delta + matches.count) % matches.count
        let message = matches[findIndex]
        let target = message.role == .user ? echoes.id(of: TranscriptItem.user(message)) : "m-\(message.seq)"
        for case .turn(let fold) in layout() where fold.holds(message: message.seq) {
            unfolded.insert(fold.id)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            withAnimation(Motion.smooth(reduceMotion)) {
                position.scrollTo(id: target, anchor: .center)
            }
            withAnimation(.easeOut(duration: 0.15)) { flashed = target }
            try? await Task.sleep(for: .seconds(1.2))
            if flashed == target {
                withAnimation(.easeOut(duration: 0.5)) { flashed = nil }
            }
        }
    }

    @ViewBuilder private var topMetaBar: some View {
        let hasBar = usage != nil || session?.pullRequest != nil || session?.cache != nil
        VStack(spacing: 0) {
            if hasBar {
                HStack(spacing: Space.s) {
                    if let pull = session?.pullRequest {
                        if model.tools.can(.pullRequestDetails) {
                            Button { showsPR = true } label: {
                                PullRequestBadge(pull: pull, compact: false)
                            }
                            .buttonStyle(.plain)
                        } else {
                            PullRequestBadge(pull: pull, compact: false)
                        }
                    }
                    if let usage {
                        Text(usage)
                            .contentTransition(.numericText())
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if let cache = session?.cache {
                        CacheTimerBadge(cache: cache, compact: true)
                    }
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.xxs)
                .background(Rectangle().fill(.bar).ignoresSafeArea(edges: .top))
                .transition(.opacity)
            }
            if showsFind {
                let matches = findMatchMessages
                HStack(spacing: Space.xs) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find in conversation", text: $findQuery)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { jumpToFindMatch(delta: 0) }
                        .onChange(of: findQuery) { _, _ in
                            findIndex = 0
                            if !findMatchMessages.isEmpty { jumpToFindMatch(delta: 0) }
                        }
                    if !findQuery.isEmpty {
                        Text(matches.isEmpty ? "0" : "\(min(findIndex + 1, matches.count))/\(matches.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button { jumpToFindMatch(delta: -1) } label: { Image(systemName: "chevron.up") }
                            .disabled(matches.isEmpty)
                        Button { jumpToFindMatch(delta: 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(matches.isEmpty)
                    }
                    Button("Done") {
                        withAnimation(Motion.smooth(reduceMotion)) {
                            showsFind = false
                            findQuery = ""
                            flashed = nil
                        }
                    }
                    .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.xs)
                .background(Rectangle().fill(.bar))
                .transition(.opacity)
            }
        }
        .animation(Motion.smooth(reduceMotion), value: hasBar)
        .animation(Motion.smooth(reduceMotion), value: showsFind)
    }

    private func insertIntoDraft(_ text: String, inline: Bool = false) {
        let existing = model.transcripts.drafts[sessionID] ?? ""
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            model.transcripts.drafts[sessionID] = text
        } else {
            model.transcripts.drafts[sessionID] = existing + (inline ? " " : "\n\n") + text
        }
        composerFocused = true
    }

    private func scrollToBottom(count: Int) {
        // Until the page is there, a second tap where the button was lands on nothing, not on a row the scroll brought under it.
        following = true
        withAnimation(Motion.smooth(reduceMotion)) { position.scrollTo(edge: .bottom) } completion: { following = false }
        seenCount = count
    }

    /// A phone's bar has room for Call or Terminal beside Screen and More, not both: Call keeps its place.
    private var terminalInMore: Bool { width == .compact && session != nil && model.tools.callEntry.shown }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        if model.tools.callEntry.shown {
            ToolbarItem(placement: .topBarTrailing) { CallButton(session: session) }
        }
        if session?.hosted != nil, model.tools.can(.terminal), !terminalInMore {
            ToolbarItem(placement: .topBarTrailing) {
                TerminalButton(session: session)
            }
        }
        if model.tools.can(.screen) {
            ToolbarItem(placement: .topBarTrailing) { ScreenButton(hosted: session?.hosted) }
        }
        ToolbarItem(placement: .topBarTrailing) {
            TranscriptMoreMenu(
                sessionID: sessionID,
                session: session,
                terminalInMore: terminalInMore,
                onQuickCommands: { showsQuickCommands = true },
                onBrowseFiles: { showsFiles = true },
                onPullRequest: { showsPR = true }
            )
        }
    }
}

private struct TranscriptUpgradeSheets: ViewModifier {
    let sessionID: SessionKey
    let session: RemoteSession?
    let watching: Bool
    @Binding var showsPR: Bool
    @Binding var showsQuickCommands: Bool
    @Binding var showsFiles: Bool
    @Binding var browsedFilePath: String?
    let onInsert: (String, Bool) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: session?.lastReplyAt) { _, _ in
                if watching, scenePhase == .active { model.tools.acknowledgeRead(sessionID) }
            }
            .sheet(isPresented: $showsPR) {
                if let pull = session?.pullRequest {
                    PullRequestSheet(sessionID: sessionID, pull: pull) { onInsert($0, false) }
                }
            }
            .sheet(isPresented: $showsQuickCommands) {
                QuickCommandsSheet(sessionID: sessionID, project: session?.project, agent: session?.agent) { onInsert($0.text, false) }
            }
            .sheet(isPresented: $showsFiles) {
                FileExplorerSheet(sessionID: sessionID, onMention: { onInsert($0, true) }, onOpenFile: { browsedFilePath = $0 })
            }
            .navigationDestination(item: $browsedFilePath) { path in
                FilePage(sessionID: sessionID, tool: nil, path: path)
            }
    }
}

/// An item under the id it shows with: a user turn that was this phone's sent message keeps its bubble's.
private struct Shown: Identifiable {
    let id: String
    let item: TranscriptItem
}

private extension TranscriptItem {
    var isSessionCopy: Bool { if case .user = self { true } else { false } }
}

struct HealthCard: View {
    let flag: SessionFlag
    var session: RemoteSession?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Label(flag.text, systemImage: flag.kind == .failing ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(flag.kind == .failing ? AnyShapeStyle(Color.destructive) : AnyShapeStyle(.primary))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.xs) { buttons }
                VStack(alignment: .leading, spacing: Space.xs) { buttons }
            }
            .buttonStyle(.glass)
            .controlSize(.regular)
            .needsMac()
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: Radius.inlineCard, style: .continuous))
    }

    /// See what it hangs on before deciding to restart it.
    @ViewBuilder private var buttons: some View {
        TerminalButton(session: session, title: "Open Terminal").labelStyle(.titleOnly)
        RestartButton(session: session, title: "Restart Fresh…", symbol: nil)
    }
}

struct SessionInfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: RemoteSession

    var body: some View {
        NavigationStack {
            Form {
                if let failure = session.failure { FailureSection(session: session, failure: failure) }
                if let flag = session.flag {
                    Section { Label(flag.text, systemImage: "exclamationmark.triangle") }
                }
                if let pull = session.pullRequest {
                    Section("Pull Request") {
                        PullRequestChip(pull: pull)
                        if let title = pull.title { Text(title).font(.subheadline).foregroundStyle(.secondary) }
                    }
                }
                Section {
                    LabeledContent("Status", value: SessionPhase(session).title)
                    LabeledContent("Agent", value: session.agent.title)
                    if let account = session.accountName { LabeledContent("Account", value: account) }
                    if let model = session.model { LabeledContent("Model", value: [model, session.effort].compactMap { $0 }.joined(separator: " · ")) }
                    if let context = session.context { LabeledContent("Context", value: "\(Formatting.tokens(context)) tokens") }
                }
                Section {
                    LabeledContent("Project", value: session.project)
                    if let branch = session.branch { LabeledContent("Branch") { Text(branch).font(.body.monospaced()) } }
                    if session.worktree { LabeledContent("Worktree", value: "Yes") }
                    if let hosted = session.hosted {
                        LabeledContent("Terminal Name") {
                            HStack(spacing: Space.xxs) {
                                Text(hosted).font(.body.monospaced())
                                CopyButton(text: hosted, label: "Copy Terminal Name")
                            }
                        }
                    }
                }
                Section("Session ID") {
                    Text(session.conversationID ?? session.id)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Session Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct MessageActions: View {
    let sessionID: SessionKey
    let message: TranscriptMessage
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Space.xxs) {
            let text = model.transcripts.text(message, in: sessionID) ?? ""
            CopyButton(text: text)
            ShareLink(item: text) {
                Image(systemName: "square.and.arrow.up").frame(width: 32, height: 32).hitArea(horizontal: 2, vertical: 6)
            }
            .accessibilityLabel("Share")
            ForkFromHereButton(sessionID: sessionID, message: message)
                .labelStyle(IconTarget(size: CGSize(width: 32, height: 32), horizontal: 2, vertical: 6))
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .buttonStyle(.borderless)
    }
}

struct DelayedProgress: View {
    @State private var shown = false

    var body: some View {
        ProgressView()
            .controlSize(.large)
            .opacity(shown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(400))
                shown = true
            }
    }
}
