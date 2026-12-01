import SideAProtocol
import SideARemoteShared
import SwiftUI
import UIKit

/// The call: the session's name and what it's doing on top, the orb in a place of its own that nothing moves, the captions
/// and any card under it, and the controls in one capsule at the bottom. Swipe down, or the chevron, to put it behind the
/// pill; the call goes on.
struct CallScreen: View {
    let call: CallModel
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @State private var calls = Calls.shared
    @State private var reviewing: RemoteRequest?
    /// How far the screen has been pulled down toward the pill.
    @State private var pull: CGFloat = 0
    /// A line of the voice's captions.
    @ScaledMetric(relativeTo: .title3) private var captionLine: CGFloat = 25
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue

    private var request: RemoteRequest? { call.request }
    private var handoff: (CallHandoff, CallHandoff.State)? {
        guard let handoff = call.handoff, let state = call.handoffState, state != .discarded else { return nil }
        return (handoff, state)
    }
    /// Over, with something to say; a plain hang-up just closes.
    private var shownEnd: CallEnd? {
        guard call.state.isOver, let end = call.state.end, end != .hungUp, end != .left else { return nil }
        return end
    }

    var body: some View {
        GeometryReader { proxy in
            CallColumn(preferred: orbRoom(proxy.size.height), least: Self.leastRoom, lap: lap, gap: Space.s, spacing: Space.s,
                       captions: captionsRoom) {
                // The top half takes the pull down; below it the captions and cards keep their own scrolling.
                header
                    .contentShape(.rect)
                    .gesture(minimize)
                    .layoutValue(key: CallPart.self, value: .header)
                orb
                    .contentShape(.rect)
                    .gesture(minimize)
                    .zIndex(-1)
                    .layoutValue(key: CallPart.self, value: .orb)
                stage
                    .layoutValue(key: CallPart.self, value: .stage)
                cards
                    .layoutValue(key: CallPart.self, value: .cards)
                bottom
                    .layoutValue(key: CallPart.self, value: .bottom)
            }
            .frame(maxWidth: 620)
            .padding(.horizontal, Space.l)
            .padding(.bottom, Space.s)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { backdrop }
        .scaleEffect(reduceMotion ? 1 : 1 - min(pull, 600) / 6000, anchor: .top)
        .offset(y: pull)
        // A card coming, going or changing size moves the captions above it in the same stroke.
        .animation(Motion.smooth(reduceMotion), value: cardShape)
        .animation(Motion.smooth(reduceMotion), value: call.state)
        .animation(Motion.smooth(reduceMotion), value: away)
        .animation(Motion.smooth(reduceMotion), value: underOrbShown)
        .preferredColorScheme(.dark)
        .sheet(item: $reviewing) { request in
            ApprovalSheet(request: request)
                .environment(model)
        }
        // Pulled down to the pill, it comes back up flat and whole.
        .onDisappear { pull = 0 }
        .sensoryFeedback(.start, trigger: call.state.isLive) { _, live in live }
        .sensoryFeedback(.stop, trigger: call.state.isOver) { _, over in over }
        .accessibilityAction(.escape) { calls.showing = false }
    }

    // MARK: Top

    /// The chevron in a row of its own, so the title has the screen's width at any text size.
    private var header: some View {
        VStack(spacing: Space.xxs) {
            HStack {
                // Nothing to put away once the call is over; the row stays, so nothing under it moves.
                if !call.state.isOver {
                    Button("Minimize", systemImage: "chevron.down") { calls.showing = false }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.large)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityHint("The call goes on")
                        .transition(.opacity)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            VStack(spacing: 3) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                when
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(away ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
                if let status {
                    Group {
                        // Large text gets a second line, unless a request needs the room for what it asks: then the
                        // state alone, whole, rather than a step cut off mid-word.
                        if typeSize.isAccessibilitySize && request != nil {
                            ViewThatFits(in: .horizontal) {
                                Text(status.text)
                                Text(status.state)
                            }
                        } else {
                            Text(status.text)
                                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        }
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(status.needsYou ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
                    // One state for the next at once: cross-faded, the two sit on top of each other.
                    .contentTransition(.identity)
                    .padding(.top, 1)
                }
            }
            // A status line that wraps stays centred under the title.
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Space.s)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            // Said from the first ring, so a card waiting for Send is no surprise, and hands-free said for as long as it
            // holds. Its own element, since hands-free it is a button. Its line stays while it's hidden, so the orb under
            // it never moves.
            if call.notice != .none {
                CallSendsNotice(call: call, carded: handoff != nil)
            }
        }
        // Its own height, always: the stage under it is what gives way.
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The clock, or why there isn't one, each in place of the last at once: cross-faded, "Connecting…" and the clock
    /// sit on top of each other.
    private var when: some View {
        Group {
            switch call.state {
            case .idle, .connecting: Text("Connecting…")
            case .live where away: Text("Reconnecting…")
            case .live: CallClock(call: call)
            case .ending: Text("Ending…")
            // How long it lasted; one that never connected says why under the orb instead.
            case .ended: if call.connectedAt != nil { CallClock(call: call) }
            }
        }
        .transition(.identity)
        .contentTransition(.identity)
    }

    /// What the orb leaves the captions when it can: the newest turn on three lines, four at the largest sizes, with its
    /// bands.
    private var captionsRoom: CGFloat {
        captionLine * (typeSize.isAccessibilitySize ? 4 : 3) + CallCaptions.fade(typeSize) + CallCaptions.foot
    }

    private var title: String {
        call.session.map { model.tools.title(for: $0) } ?? "Session"
    }

    private var status: (text: String, state: String, needsYou: Bool)? {
        guard let session = call.session else { return nil }
        let phase = SessionPhase(session)
        let text = [phase.title, session.step].compactMap { $0 }.joined(separator: " · ")
        return (text, phase.title, phase == .needsYou)
    }

    // MARK: Orb

    /// The orb's room: a share of the screen, fixed for the call, so captions and the end never move it. On a small
    /// phone it gives up some of that share, so a card and a line or two said still fit under it; a card that still
    /// doesn't fit takes more of it, down to `leastRoom`.
    private func orbRoom(_ height: CGFloat) -> CGFloat {
        let share = height * (typeSize.isAccessibilitySize ? 0.18 : 0.38)
        return min(380, max(120, min(share, height - 500)))
    }

    /// The share of the orb's room, at its foot, that the captions and cards may reach into: the dark under the orb, which
    /// its light fades into. Less while the Muted chip or the level meter sits there.
    private var lap: CGFloat { underOrbShown ? 0.06 : 0.2 }

    private var underOrbShown: Bool { (call.muted && !call.state.isOver) || (reduceMotion && call.state.isLive) }

    /// The least room the orb gives a card that needs it: small, but still the call's light.
    private static let leastRoom: CGFloat = 64

    private var orb: some View {
        CallOrbStage(call: call, signals: signals)
            .overlay {
                // Just under the orb's light, and clear of the stage that reaches into the room's foot.
                GeometryReader { proxy in
                    let side = min(proxy.size.width, proxy.size.height)
                    let under = min(proxy.size.height / 2 + side * 0.3 + 21, proxy.size.height * (1 - lap) - 16)
                    underOrb
                        .position(x: proxy.size.width / 2, y: under)
                }
            }
            .animation(Motion.smooth(reduceMotion), value: call.muted)
    }

    @ViewBuilder private var underOrb: some View {
        if call.muted, !call.state.isOver {
            Button { call.toggleMute() } label: {
                Label("Muted", systemImage: "mic.slash.fill")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, Space.s)
                    .frame(minHeight: 30)
                    .background(.white.opacity(0.14), in: .capsule)
                    .contentShape(.capsule)
                    .hitArea(vertical: 7)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .accessibilityLabel("Unmute")
            .transition(.opacity)
        } else if reduceMotion, call.state.isLive {
            // Without motion, the bars are how it shows it hears you.
            CallLevelBars(level: call.levels.you)
        }
    }

    private var signals: CallSignals { CallSignals(call) }
    private var away: Bool { signals.away }

    // MARK: Middle

    @ViewBuilder private var stage: some View {
        if let end = shownEnd {
            ended(end)
                .transition(.opacity)
        } else {
            CallCaptions(lines: call.captions)
                .transition(.opacity)
        }
    }

    /// Under the captions, which give way to them, at the stage's foot. A card is whole down to its answers; in less
    /// room its words scroll and its answers stay in view. The captions move up to make its room as it comes in.
    private var cards: some View {
        cardStack
            .frame(maxWidth: .infinity)
    }

    /// A card comes in whole where it will rest, fading up from a touch smaller, rather than rising from under an edge
    /// that would cut through its words on the way. It waits for the captions to be most of the way up out of its room,
    /// so it never shows over them; going, it's gone before they come down into its room.
    private var arrival: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)).animation(.smooth(duration: 0.3).delay(0.2)),
                           removal: .opacity.animation(.easeOut(duration: 0.12)))
    }

    /// What decides the cards' height: when it changes, they and the captions move as one.
    private struct CardShape: Equatable {
        var request: RequestID?
        var question: RequestID?
        var handoff: CallHandoff.State?
        var takeBack: Bool
        var retry: Bool
    }

    private var cardShape: CardShape {
        CardShape(request: request?.id, question: question?.id, handoff: handoff?.1, takeBack: call.canTakeBack, retry: call.canRetry)
    }

    /// The agent's question, answered in the session rather than on the call.
    private var question: RemoteRequest? {
        guard request == nil, call.state.isLive, let session = call.session else { return nil }
        return session.openRequests.compactMap(model.requests.request).first { $0.isQuestion }
    }

    private var cardStack: some View {
        VStack(spacing: Space.s) {
            if shownEnd != nil {
                EmptyView()
            } else if let request {
                CallRequestCard(request: request) { reviewing = request }
                    .id(request.id)
                    .transition(arrival)
            } else if let question, case .question(let asked) = question.action, let first = asked.first {
                CallQuestionCard(question: first.question, agent: question.agent) { calls.showing = false }
                    .id(question.id)
                    .transition(arrival)
            }
            if shownEnd == nil, let shown = handoff {
                CallHandoffCard(call: call, handoff: shown.0, state: shown.1, agent: call.session?.agent ?? .claude)
                    .id(shown.0.proposal.id)
                    .transition(arrival)
            }
        }
    }

    /// Why it ended, and under it the last words said, which stay to be read.
    private func ended(_ end: CallEnd) -> some View {
        let shown = Self.describe(end, host: model.mac.kind)
        return VStack(spacing: Space.l) {
            VStack(spacing: Space.xs) {
                Text(shown.title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if let detail = shown.detail {
                    Text(detail)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.top, Space.m)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            CallCaptions(lines: call.captions)
                .opacity(0.6)
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: Bottom

    @ViewBuilder private var bottom: some View {
        if let end = shownEnd {
            endActions(end)
                .transition(.opacity)
        } else {
            CallControlBar(call: call)
                .transition(.opacity)
        }
    }

    /// Side by side, or the way forward on top of Close once large text leaves no room for both in a row.
    private func endActions(_ end: CallEnd) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.s) {
                close
                onward(end)
            }
            VStack(spacing: Space.s) {
                onward(end)
                close
            }
        }
        .font(.headline)
        .lineLimit(1)
        .controlSize(.large)
        .tint(accent.color)
        .frame(maxWidth: 420)
        .padding(.vertical, Space.xs)
    }

    private var close: some View {
        Button { calls.close() } label: {
            Text("Close").frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.glass)
    }

    @ViewBuilder private func onward(_ end: CallEnd) -> some View {
        if end == .microphone {
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                Text("Open Settings").frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.glassProminent)
        } else if Self.describe(end, host: model.mac.kind).again, let session = call.session {
            Button { calls.start(session.id, on: model) } label: {
                Label("Call Again", systemImage: "phone.fill").frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.glassProminent)
        }
    }

    static func describe(_ end: CallEnd, host: HostOS = .macos) -> (title: String, symbol: String, detail: String?, again: Bool) {
        switch end {
        case .microphone: ("Microphone Is Off", "mic.slash.fill", "Turn on Microphone for Side A Remote in Settings.", false)
        case .dropped: ("Call Dropped", "phone.down.fill", "The call's audio connection was lost.", true)
        case .failed(let why): ("Call Failed", "phone.down.fill", why, true)
        case .trouble(let trouble): Self.describe(trouble, host: host)
        case .hungUp, .left: ("Call Ended", "phone.down.fill", nil, false)
        // Only a lost line is worth calling again at once; the rest end for a reason calling again meets too.
        case .closed(let reason): ("Call Ended", "phone.down.fill", reason.words(host), [.leaseLapsed, .lostMac, .provider].contains(reason))
        }
    }

    private static func describe(_ trouble: CallTrouble, host: HostOS) -> (title: String, symbol: String, detail: String?, again: Bool) {
        let shown = trouble.shown(host)
        let symbol = [.microphoneBusy, .microphoneFailed, .microphoneStopped].contains(trouble.kind) ? "mic.slash.fill" : "phone.down.fill"
        return (shown.title, symbol, shown.detail, shown.again)
    }

    // MARK: Around

    /// Black to the screen's edges, and past the top while it comes up, so the page doesn't show above it at the end of
    /// the slide; pulled down, its corners round like a card's going back.
    private var backdrop: some View {
        RoundedRectangle(cornerRadius: pull > 0 ? min(44, 12 + pull / 6) : 0, style: .continuous)
            .fill(.black)
            .padding(.top, pull > 0 ? 0 : -80)
            .ignoresSafeArea()
    }

    /// Down to the pill, as a player's sheet goes: the screen follows the finger and goes once it's pulled far or fast
    /// enough. Sideways drags and drags up are left to whatever is under them.
    private var minimize: some Gesture {
        DragGesture(minimumDistance: 16, coordinateSpace: .global)
            .onChanged { drag in
                let down = drag.translation.height
                guard down > 0, pull > 0 || down > abs(drag.translation.width) * 1.4 else { return }
                pull = down
            }
            .onEnded { drag in
                guard pull > 0 else { return }
                if pull > 140 || drag.predictedEndTranslation.height > 420 {
                    calls.showing = false
                } else {
                    withAnimation(Motion.settle(reduceMotion)) { pull = 0 }
                }
            }
    }
}

/// The orb for the call as it is now. Its own view, so the levels that move it a dozen times a second redraw only it.
private struct CallOrbStage: View {
    let call: CallModel
    let signals: CallSignals
    /// Who spoke last, kept through the short gaps between words so the orb doesn't flicker between them.
    @State private var speaker: CallSpeaker?

    var body: some View {
        let now = call.levels.speaker
        let mood = CallMood(phase: call.state, speaker: now ?? speaker, lastSpeaker: call.captions.last?.speaker, working: signals.working,
                            waiting: signals.waiting, away: signals.away)
        CallOrb(look: CallOrbLook(mood, muted: call.muted, waiting: signals.waiting), levels: call.levels)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement()
            .accessibilityLabel(call.muted && mood == .listening ? "Muted" : mood.spoken)
            .accessibilityAddTraits(.updatesFrequently)
            .task(id: now) {
                if let now { return speaker = now }
                try? await Task.sleep(for: .milliseconds(450))
                if !Task.isCancelled { speaker = nil }
            }
    }
}

/// The call's parts, as its column lays them out.
private nonisolated enum CallPart: LayoutValueKey {
    case header, orb, stage, cards, bottom

    static let defaultValue = CallPart.stage
}

/// The call from top to bottom: the header, the orb's room, the stage reaching a little way into the room's foot with any
/// cards at its bottom and the captions over them, and the controls. Cards get their whole height first. The orb keeps
/// its room unless that leaves too little under it, which only large text on a small phone does: then it gives way, so
/// the captions' room, and any card, fit under it, down to a size that still reads well; past that, only as far as a card
/// alone needs, down to `least`. Captions get what's left. What it gives way to is fixed for a card and a text size, so
/// it doesn't change as words come.
private struct CallColumn: Layout {
    var preferred: CGFloat
    var least: CGFloat
    /// The share of the orb's room, at its foot, that the stage reaches into.
    var lap: CGFloat
    /// Between the stage and the controls.
    var gap: CGFloat
    /// Between the captions and the cards.
    var spacing: CGFloat
    /// What the orb should leave the captions, when it can give it.
    var captions: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        func part(_ part: CallPart) -> LayoutSubview? { subviews.first { $0[CallPart.self] == part } }
        let width = bounds.width
        let unbounded = ProposedViewSize(width: width, height: nil)
        let top = part(.header)?.sizeThatFits(unbounded).height ?? 0
        let foot = part(.bottom)?.sizeThatFits(unbounded).height ?? 0
        let needed = part(.cards)?.sizeThatFits(unbounded).height ?? 0
        let room = room(free: bounds.height - top - foot - gap, cards: needed)
        let stageBottom = bounds.maxY - foot - gap
        // On a tall screen the stage has far more height than captions use, and they sit at its foot under a band of
        // nothing: the orb comes down toward them, by more of what's spare the more there is, so a phone's barely moves
        // and an iPad's comes to the middle; only as far as a card still fits under it, so one arriving doesn't move it.
        let open = stageBottom - (bounds.minY + top + room * (1 - lap))
        let spare = max(0, open - captions * 3)
        let drop = min(spare * min(1, 0.6 + spare / 500), max(0, open - (needed > 0 ? needed + spacing : 0) - captions))
        let stageTop = bounds.minY + top + drop + room * (1 - lap)
        let stage = max(0, stageBottom - stageTop)
        let cards = min(needed, stage)
        let captions = max(0, stage - cards - (cards > 0 ? spacing : 0))
        func place(_ which: CallPart, at y: CGFloat, height: CGFloat) {
            part(which)?.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: width, height: height))
        }
        place(.header, at: bounds.minY, height: top)
        place(.orb, at: bounds.minY + top + drop, height: room)
        place(.stage, at: stageTop, height: captions)
        place(.cards, at: stageBottom - cards, height: cards)
        place(.bottom, at: bounds.maxY - foot, height: foot)
    }

    /// `free`: the height between the header and the controls.
    private func room(free: CGFloat, cards: CGFloat) -> CGFloat {
        let share = 1 - lap
        let above = cards > 0 ? cards + spacing : 0
        let withCaptions = (free - above - captions) / share
        if withCaptions >= min(preferred, 110) { return min(preferred, withCaptions) }
        guard cards > 0 else { return max(least, min(preferred, withCaptions)) }
        return max(least, min(preferred, (free - above) / share))
    }
}
