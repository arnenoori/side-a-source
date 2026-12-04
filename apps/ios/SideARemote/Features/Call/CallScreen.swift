import SideAProtocol
import SideARemoteShared
import SwiftUI
import UIKit

struct CallScreen: View {
    let call: CallModel
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @State private var calls = Calls.shared
    @State private var reviewing: RemoteRequest?
    @State private var pull: CGFloat = 0
    @ScaledMetric(relativeTo: .title3) private var captionLine: CGFloat = 25
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue

    private var request: RemoteRequest? { call.request }
    private var handoff: (CallHandoff, CallHandoff.State)? {
        guard let handoff = call.handoff, let state = call.handoffState, state != .discarded else { return nil }
        return (handoff, state)
    }
    private var shownEnd: CallEnd? {
        guard call.state.isOver, let end = call.state.end, end != .hungUp, end != .left else { return nil }
        return end
    }

    var body: some View {
        GeometryReader { proxy in
            CallColumn(preferred: orbRoom(proxy.size.height), least: Self.leastRoom, lap: lap, gap: Space.s, spacing: Space.s,
                       captions: captionsRoom) {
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
        .animation(Motion.smooth(reduceMotion), value: cardShape)
        .animation(Motion.smooth(reduceMotion), value: call.state)
        .animation(Motion.smooth(reduceMotion), value: away)
        .animation(Motion.smooth(reduceMotion), value: underOrbShown)
        .preferredColorScheme(.dark)
        .sheet(item: $reviewing) { request in
            ApprovalSheet(request: request)
                .environment(model)
        }
        .onDisappear { pull = 0 }
        .sensoryFeedback(.start, trigger: call.state.isLive) { _, live in live }
        .sensoryFeedback(.stop, trigger: call.state.isOver) { _, over in over }
        .accessibilityAction(.escape) { calls.showing = false }
    }

    private var header: some View {
        VStack(spacing: Space.xxs) {
            HStack {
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
                    .contentTransition(.identity)
                    .padding(.top, 1)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Space.s)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if call.notice != .none {
                CallSendsNotice(call: call, carded: handoff != nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var when: some View {
        Group {
            switch call.state {
            case .idle, .connecting: Text("Connecting…")
            case .live where away: Text("Reconnecting…")
            case .live: CallClock(call: call)
            case .ending: Text("Ending…")
            case .ended: if call.connectedAt != nil { CallClock(call: call) }
            }
        }
        .transition(.identity)
        .contentTransition(.identity)
    }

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

    private func orbRoom(_ height: CGFloat) -> CGFloat {
        let share = height * (typeSize.isAccessibilitySize ? 0.18 : 0.38)
        return min(380, max(120, min(share, height - 500)))
    }

    private var lap: CGFloat { underOrbShown ? 0.06 : 0.2 }

    private var underOrbShown: Bool { (call.muted && !call.state.isOver) || (reduceMotion && call.state.isLive) }

    private static let leastRoom: CGFloat = 64

    private var orb: some View {
        CallOrbStage(call: call, signals: signals)
            .overlay {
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
            CallLevelBars(level: call.levels.you)
        }
    }

    private var signals: CallSignals { CallSignals(call) }
    private var away: Bool { signals.away }

    @ViewBuilder private var stage: some View {
        if let end = shownEnd {
            ended(end)
                .transition(.opacity)
        } else {
            CallCaptions(lines: call.captions)
                .transition(.opacity)
        }
    }

    private var cards: some View {
        cardStack
            .frame(maxWidth: .infinity)
    }

    private var arrival: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)).animation(.smooth(duration: 0.3).delay(0.2)),
                           removal: .opacity.animation(.easeOut(duration: 0.12)))
    }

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

    @ViewBuilder private var bottom: some View {
        if let end = shownEnd {
            endActions(end)
                .transition(.opacity)
        } else {
            CallControlBar(call: call)
                .transition(.opacity)
        }
    }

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
        case .closed(let reason): ("Call Ended", "phone.down.fill", reason.words(host), [.leaseLapsed, .lostMac, .provider].contains(reason))
        }
    }

    private static func describe(_ trouble: CallTrouble, host: HostOS) -> (title: String, symbol: String, detail: String?, again: Bool) {
        let shown = trouble.shown(host)
        let symbol = [.microphoneBusy, .microphoneFailed, .microphoneStopped].contains(trouble.kind) ? "mic.slash.fill" : "phone.down.fill"
        return (shown.title, symbol, shown.detail, shown.again)
    }

    private var backdrop: some View {
        RoundedRectangle(cornerRadius: pull > 0 ? min(44, 12 + pull / 6) : 0, style: .continuous)
            .fill(.black)
            .padding(.top, pull > 0 ? 0 : -80)
            .ignoresSafeArea()
    }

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

// Keep level-driven redraws isolated from the rest of the call screen.
private struct CallOrbStage: View {
    let call: CallModel
    let signals: CallSignals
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

private nonisolated enum CallPart: LayoutValueKey {
    case header, orb, stage, cards, bottom

    static let defaultValue = CallPart.stage
}

private struct CallColumn: Layout {
    var preferred: CGFloat
    var least: CGFloat
    var lap: CGFloat
    var gap: CGFloat
    var spacing: CGFloat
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

    private func room(free: CGFloat, cards: CGFloat) -> CGFloat {
        let share = 1 - lap
        let above = cards > 0 ? cards + spacing : 0
        let withCaptions = (free - above - captions) / share
        if withCaptions >= min(preferred, 110) { return min(preferred, withCaptions) }
        guard cards > 0 else { return max(least, min(preferred, withCaptions)) }
        return max(least, min(preferred, (free - above) / share))
    }
}
