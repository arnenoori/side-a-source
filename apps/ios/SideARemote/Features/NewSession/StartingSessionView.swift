import SideAProtocol
import SwiftUI

struct StartingSessionView: View {
    let started: HostedSession
    var giveBackTo: SessionKey? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var width
    @State private var stuck = false
    /// This page showed the session starting, and the transcript's line has taken over from that line since.
    @State private var showedStarting = false
    @State private var handedOver = false

    static let stuckAfter = Duration.seconds(30)

    private var name: String { started.name }
    private var hosted: HostedSession? { model.tools.hosted[name] ?? started }
    private var session: RemoteSession? {
        model.sessions.sessions.first { $0.hosted == name } ?? hosted?.sessionID.flatMap(model.sessions.session)
    }

    var body: some View {
        Group {
            // Only once the prompt is in that transcript: a first frame without it drew the turn's line where the bubble
            // goes, then moved it down as the bubble came in.
            if let session, carried(session) {
                // The two pages are the same but for the turn's line: the transcript's takes over from this one's and gives
                // way to the first step as its steps give way to each other, rather than cut to it.
                TranscriptView(sessionID: session.id)
                    .environment(\.liveLineHandOver, !showedStarting || handedOver ? nil : LiveLineHandOver(line: LiveLine(startingWith: started.agent)) {
                        handedOver = true
                    })
            } else {
                starting
            }
        }
        .onChange(of: session?.id, initial: true) { _, id in arrived(id) }
        .onChange(of: session?.hosted) { _, _ in arrived(session?.id) }
        .onChange(of: tookFirstTurn, initial: true) { _, took in
            guard took else { return }
            if let giveBackTo { model.handoffs.move(giveBackTo, .arrived(name: name)) }
            markTaken()
        }
        .onChange(of: ended) { _, ended in
            if ended { model.startEnded(name, giveBackTo: giveBackTo) }
        }
    }

    private func carried(_ session: RemoteSession) -> Bool {
        model.transcripts.firstPrompts[name] == nil || model.transcripts.carried[name] == session.id
    }

    private var tookFirstTurn: Bool {
        guard let session else { return false }
        if [.working, .waiting, .finished].contains(session.status) { return true }
        let since = (model.handoffs.started[name]?.at ?? .infinity) - 30
        return model.transcripts.messages[session.id]?.contains { $0.role == .user && ($0.at ?? 0) >= since } == true
    }

    private var ended: Bool {
        session == nil && (hosted?.alive == false || model.tools.dropped.contains(name))
    }

    private func arrived(_ id: SessionKey?) {
        guard let id, let session else { return }
        model.transcripts.carryFirstPrompt(name, to: id)
        if session.hosted == name, let text = model.transcripts.takeWaitingReply(name) { model.reply(text, to: id) }
        if tookFirstTurn { markTaken() }
    }

    /// The prompt a session is started with is its first turn, not a reply waiting for a step to end: once the session
    /// works on it, its bubble says it was read.
    private func markTaken() {
        guard let session, let first = model.transcripts.firstPrompts[name] else { return }
        model.transcripts.mark(first.id, in: session.id, .read)
    }

    private var prompt: TranscriptStore.Outgoing? { model.transcripts.firstPrompts[name] ?? model.transcripts.waitingReplies[name] }

    private var title: String { NewSessionStart.title(prompt: prompt?.text ?? "", folder: started.cwd) }

    /// The session's page as it will be once the computer lists it, with nothing in it yet but what was asked: the same
    /// title, buttons, bubble and composer New Session shows from the moment Start is tapped, so neither hand-over moves
    /// anything.
    @ViewBuilder private var starting: some View {
        if ended {
            ContentUnavailableView("Process Exited", systemImage: "xmark.octagon",
                                   description: Text(hosted?.exitStatus.map { "It ended with status \($0)." } ?? "It ended before it started."))
                .navigationTitle(hosted?.project ?? "New Session")
                .navigationBarTitleDisplayMode(.inline)
                .hidesTabBar()
        } else {
            StartingTranscript(sessionID: name, prompt: prompt, agent: started.agent,
                               since: prompt?.at ?? Date(timeIntervalSince1970: started.createdAt)) {
                // Half a minute in, what it is doing is in its terminal.
                if stuck, model.tools.can(.terminal) { OpenTerminalButton(name: name) }
            }
            .safeAreaBar(edge: .bottom) {
                VStack(spacing: Space.xs) {
                    if let attention = model.tools.attention[name] {
                        TranscriptDock(item: .attention(attention), typed: .constant(""), room: 600) {}
                            .padding(.horizontal, Space.m)
                            .transition(.opacity)
                    }
                    StartingComposer(chip: NewSessionStart.chips[name], agent: started.agent)
                }
                .readableWidth()
            }
            .task {
                try? await Task.sleep(for: Self.stuckAfter)
                stuck = true
            }
            .onAppear { showedStarting = true }
            .navigationTitle(title)
            .navigationSubtitle(started.project)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarTitleMenu { StartingTitleMenu(name: name, model: model) }
            .toolbar { SessionPageToolbar(name: name, compact: width == .compact, tools: model.tools) }
            .hidesTabBar()
            .sessionActions()
        }
    }
}

/// The session page's buttons before the session is listed, in the places its page will have them: Call and Screen where
/// the computer offers them, Terminal beside them or in More, and More with what can be done with a session that is
/// still starting. `name` is nil until the computer has said which session it starts.
struct SessionPageToolbar: ToolbarContent {
    let name: String?
    let compact: Bool
    let tools: MacTools
    /// New Session keeps its own ⋯ in place and gives it `SessionMoreMenu`, so the button doesn't change as it starts.
    var includesMore = true

    private var terminalInMore: Bool { SessionMoreMenu.terminalInMore(compact: compact, tools: tools) }

    var body: some ToolbarContent {
        if tools.callEntry.shown {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Call", systemImage: "phone") {}
                    .disabled(true)
            }
        }
        if tools.can(.terminal), !terminalInMore {
            ToolbarItem(placement: .topBarTrailing) {
                if let name { OpenTerminalButton(name: name, inMenu: true) } else { Button("Terminal", systemImage: "terminal") {}.disabled(true) }
            }
        }
        if tools.can(.screen) {
            ToolbarItem(placement: .topBarTrailing) { ScreenButton(hosted: name) }
        }
        if includesMore {
            ToolbarItem(placement: .topBarTrailing) { SessionMoreMenu(name: name, compact: compact, tools: tools) }
        }
    }
}

/// The session page's ⋯ while the session starts: Terminal when the bar has no room for it. Its turn has nothing to act
/// on yet, so otherwise the ⋯ is dimmed in its place, as the session's page dims it.
struct SessionMoreMenu: View {
    let name: String?
    let compact: Bool
    let tools: MacTools

    /// As the session's page: a phone's bar has room for Call or Terminal, not both.
    static func terminalInMore(compact: Bool, tools: MacTools) -> Bool { compact && tools.callEntry.shown }

    private var holdsTerminal: Bool { tools.can(.terminal) && Self.terminalInMore(compact: compact, tools: tools) }

    var body: some View {
        Menu("More", systemImage: "ellipsis") {
            if holdsTerminal {
                if let name { OpenTerminalButton(name: name, inMenu: true) } else { Button("Terminal", systemImage: "terminal") {}.disabled(true) }
            }
        }
        .disabled(!holdsTerminal)
    }
}

/// The title's menu as the session's page has it, for the same chevron beside the same title; there is nothing to rename
/// or look up until the computer lists the session, but it can be opened on the computer once it has a name.
struct StartingTitleMenu: View {
    var name: String?
    /// The computer it starts on, which New Session can choose apart from the one shown.
    let model: AppModel

    var body: some View {
        Button("Session Info", systemImage: "info.circle") {}
            .disabled(true)
        Section {
            if let name {
                ShowOnMacButton(name: name)
            } else if model.tools.can(.hostedShow) {
                Button("Open on \(model.mac.name)", systemImage: "macwindow") {}.disabled(true)
            }
        }
    }
}

/// A session's page before the computer lists the session: the prompt as the first bubble, and under it the line a running
/// turn keeps, saying it starts. `extra` goes under the line: what helps a start that takes too long. Given `rising`, the
/// bubble comes up from there, the composer the prompt was written in (`NewSessionSheet`), in the window's coordinates;
/// given `settling`, it goes back down there, a start that didn't happen.
struct StartingTranscript<Extra: View>: View {
    let sessionID: SessionKey
    let prompt: TranscriptStore.Outgoing?
    let agent: AgentProvider
    let since: Date
    var rising: CGRect?
    var settling: CGRect?
    @ViewBuilder var extra: Extra
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var landed = false
    /// How far the bubble is from its place: 1 at the composer, 0 landed.
    private var rise: Double { settling != nil ? 1 : rising == nil || landed ? 0 : 1 }

    /// Out of reach, nothing says it still starts, so its clock stops at the last word from the computer.
    private var frozenAt: Date? { model.mac.shown == .live ? nil : max(model.mac.lastSeen, since) }

    var body: some View {
        ScrollView {
            // The transcript's own spacing: the prompt a row's gap below the bar, the turn's line a step under it.
            VStack(alignment: .leading, spacing: 0) {
                if let prompt {
                    bubble(prompt)
                        .padding(.top, Space.xl)
                }
                LiveLineView(line: LiveLine(startingWith: agent), started: since, frozenAt: frozenAt, expanded: false, canExpand: false) {}
                    .padding(.top, Space.s)
                    // Rising, the line comes in once the bubble is nearly in place, not before anything has moved.
                    .opacity(rise == 0 && settling == nil ? 1 : 0)
                    .animation(Motion.smooth(reduceMotion).delay(0.25), value: rise)
                extra
            }
            .padding(.horizontal, Space.m)
            .padding(.top, Space.s)
            .padding(.bottom, Space.xl)
            .readableWidth()
        }
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
    }

    /// Laid out where it lands and drawn from where the composer held it, its foot on the composer's foot, so the photos come
    /// up from the tray and the words from the field. An offset from its own frame: matched geometry with the composer
    /// didn't move it.
    private func bubble(_ prompt: TranscriptStore.Outgoing) -> some View {
        let rise = rise, from = settling ?? rising
        return OutgoingBubble(sessionID: sessionID, turn: prompt)
            .visualEffect { content, proxy in
                let frame = proxy.frame(in: .global)
                return content.offset(from.map { CGSize(width: ($0.midX - frame.midX) * rise, height: ($0.maxY - frame.maxY) * rise) } ?? .zero)
            }
            .onAppear {
                guard rising != nil else { return }
                withAnimation(Motion.move(reduceMotion)) { landed = true }
            }
    }
}

extension StartingTranscript where Extra == EmptyView {
    init(sessionID: SessionKey, prompt: TranscriptStore.Outgoing?, agent: AgentProvider, since: Date, rising: CGRect? = nil,
         settling: CGRect? = nil) {
        self.init(sessionID: sessionID, prompt: prompt, agent: agent, since: since, rising: rising, settling: settling) { EmptyView() }
    }
}

/// The session's composer as it is while the session isn't listed yet: there to be seen where it will be, not yet to type
/// in, since what is typed goes to a session the computer hasn't named.
struct StartingComposer: View {
    let chip: NewSessionStart.Chip?
    let agent: AgentProvider

    var body: some View {
        StartingComposerContent(chip: chip, agent: agent)
            .composerCard()
            .padding(.horizontal, Space.m)
            .padding(.bottom, Space.xs)
    }
}

/// What the session's composer holds once its turn runs, row for row: the field with what a reply would do, + and the
/// model on the leading edge, the mic and Stop on the trailing one. Stop is faint, as the composer draws it while it can't
/// stop anything yet; the rest look as they will, so nothing changes when the session arrives but that.
struct StartingComposerContent: View {
    let chip: NewSessionStart.Chip?
    let agent: AgentProvider

    /// The field's height with nothing in it: where the card's top is, from the bar, the moment Start swaps it in.
    static var fieldHeight: CGFloat { ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight) + 14 }

    var body: some View {
        VStack(spacing: 0) {
            ComposerField(text: .constant(""), selection: .constant(NSRange(location: 0, length: 0)), isFocused: .constant(false),
                          placeholder: Delivery.afterTurn.placeholder, insets: UIEdgeInsets(top: 12, left: Space.m, bottom: 2, right: Space.m))
            ComposerBar {
                Image(systemName: "plus")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 44, height: 44)
                ModelChipLabel(title: chip?.title ?? agent.title, effort: chip?.effort)
            } trailing: {
                Image(systemName: "mic")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                // Its place kept, empty: nothing stops a start that hasn't been listed, and a Stop that does nothing is
                // where people look to cancel.
                ComposerRound(symbol: "stop.fill", size: 13, foreground: AnyShapeStyle(Color.white), fill: Color.destructive)
                    .hidden()
                    .padding(.trailing, 8)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Message")
        .accessibilityValue("Available once it has started")
    }
}

struct OpenTerminalButton: View {
    let name: String
    var inMenu = false
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    var body: some View {
        let open = Button("Terminal", systemImage: "terminal") { actions.on(model).openTerminal(name) }
        if inMenu {
            open
        } else {
            // Under the line's words, where the step it can't name yet would be.
            Button("Open Terminal", systemImage: "terminal") { actions.on(model).openTerminal(name) }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.glass)
                .padding(.top, Space.xs)
                .padding(.leading, 22 + Space.s)
                .transition(.opacity)
        }
    }
}

/// The line a session's page showed before the computer listed the session, which the transcript's line starts from once
/// it is listed. `taken` says it has, so a later turn's line starts from its own.
struct LiveLineHandOver: Equatable {
    let line: LiveLine
    let taken: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.line == rhs.line }
}

extension EnvironmentValues {
    @Entry var liveLineHandOver: LiveLineHandOver?
}

extension LiveLine {
    /// The key of the line of a session asked to start that the computer hasn't listed yet.
    static let starting = "starting"

    init(startingWith agent: AgentProvider) {
        verb = "Starting…"
        icon = .agent(agent)
        tone = .working
        key = Self.starting
        steps = 0
    }
}
