import SideAProtocol
import SideARemoteShared
import SwiftUI
import UIKit

struct CallScreen: View {
    let call: CallModel
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var calls = Calls.shared
    @State private var reviewing: RemoteRequest?
    @State private var middleHeight: CGFloat = 0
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
        VStack(spacing: 0) {
            topBar
            header
            if let end = shownEnd { ended(end) } else { middle }
            if shownEnd == nil { controls }
        }
        .padding(.horizontal, Space.l)
        .padding(.bottom, Space.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { backdrop }
        .animation(Motion.smooth(reduceMotion), value: request?.id)
        .animation(Motion.smooth(reduceMotion), value: call.handoffState)
        .animation(Motion.smooth(reduceMotion), value: call.state)
        .preferredColorScheme(.dark)
        .sheet(item: $reviewing) { request in
            ApprovalSheet(request: request)
                .environment(model)
        }
        .sensoryFeedback(.start, trigger: call.state.isLive) { _, live in live }
        .sensoryFeedback(.stop, trigger: call.state.isOver) { _, over in over }
        .accessibilityAction(.escape) { calls.showing = false }
    }

    private var topBar: some View {
        HStack {
            Button("Minimize", systemImage: "chevron.down") { calls.showing = false }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("The call goes on")
            Spacer(minLength: 0)
        }
        .padding(.top, Space.xs)
    }

    private var header: some View {
        VStack(spacing: Space.xxs) {
            Text(title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Group {
                switch call.state {
                case .idle, .connecting, .live: CallClock(call: call)
                case .ending: Text("Ending…")
                case .ended: Text("Call Ended")
                }
            }
            .font(.body)
            .foregroundStyle(.secondary)
            if let status {
                Text(status.text)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(status.needsYou ? AnyShapeStyle(Color.amberText) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .padding(.top, Space.xxs)
            }
            // Said from the first ring, so a card waiting for Send is no surprise; once one is up, the card says it.
            if call.confirmsEach, handoff == nil, !call.state.isOver {
                Label("Confirm each instruction", systemImage: Biometry.current.symbol)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, Space.xxs)
                    .accessibilityLabel("Confirm each instruction with \(Biometry.current.name)")
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var title: String {
        call.session.map { model.tools.title(for: $0) } ?? "Session"
    }

    private var status: (text: String, needsYou: Bool)? {
        guard let session = call.session else { return nil }
        let phase = SessionPhase(session)
        return ([phase.title, session.step].compactMap { $0 }.joined(separator: " · "), phase == .needsYou)
    }

    /// Scrolls only when the cards and captions outgrow the screen, held at the bottom so the cards stay above the
    /// controls; the header and controls never move.
    private var middle: some View {
        let cards = (request != nil ? 1 : 0) + (handoff != nil ? 1 : 0)
        return ScrollView {
            VStack(spacing: Space.m) {
                Spacer(minLength: Space.s)
                // Two cards leave no room for it on a phone; the captions still say who speaks.
                if cards < 2 {
                    CallOrb(levels: call.levels, active: call.state.isLive)
                        .frame(maxWidth: cards == 0 ? 200 : 120, maxHeight: cards == 0 ? 200 : 120)
                        .transition(.opacity)
                    Spacer(minLength: Space.s)
                }
                CallCaptions(lines: Array(call.captions.suffix([CallModel.captionsKept, 2, 1][cards])))
                if let request {
                    CallRequestCard(request: request) { reviewing = request }
                        .id(request.id)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
                if let shown = handoff {
                    CallHandoffCard(call: call, handoff: shown.0, state: shown.1, agent: call.session?.agent ?? .claude)
                        .id(shown.0.proposal.id)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .padding(.bottom, Space.l)
            .frame(minHeight: middleHeight)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { middleHeight = $0 }
    }

    private var controls: some View {
        HStack(alignment: .top) {
            CallControl(title: "Mute", symbol: "mic.slash.fill", role: .toggle(isOn: call.muted)) { call.toggleMute() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            Spacer(minLength: Space.s)
            CallControl(title: "Speaker", symbol: "speaker.wave.3.fill", role: .toggle(isOn: call.speaker)) { call.toggleSpeaker() }
            Spacer(minLength: Space.s)
            CallControl(title: "End", symbol: "phone.down.fill", role: .end) { call.end() }
                .disabled(call.state.isEnding)
        }
        .padding(.horizontal, Space.s)
        .disabled(call.state.isOver)
    }

    @ViewBuilder private func ended(_ end: CallEnd) -> some View {
        let shown = Self.describe(end, host: model.mac.kind)
        VStack(spacing: Space.m) {
            Spacer()
            ContentUnavailableView {
                Label(shown.title, systemImage: shown.symbol)
            } description: {
                if let detail = shown.detail { Text(detail) }
            } actions: {
                if end == .microphone {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(.glassProminent)
                } else if shown.again, let session = call.session {
                    Button("Call Again") { calls.start(session.id, on: model) }
                        .buttonStyle(.glassProminent)
                }
            }
            Spacer()
            Button("Close") { calls.close() }
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(.white.opacity(0.14), in: .capsule)
                .contentShape(.capsule)
                .buttonStyle(.plain)
        }
    }

    static func describe(_ end: CallEnd, host: HostOS = .macos) -> (title: String, symbol: String, detail: String?, again: Bool) {
        switch end {
        case .microphone: ("Microphone Is Off", "mic.slash", nil, false)
        case .dropped: ("Call Dropped", "phone.down", nil, true)
        case .failed(let why): ("Call Failed", "phone.down", why, true)
        case .hungUp, .left: ("Call Ended", "phone.down", nil, false)
        // Only a lost line is worth calling again at once; the rest end for a reason calling again meets too.
        case .closed(let reason): ("Call Ended", "phone.down", reason.words(host), [.leaseLapsed, .lostMac, .provider].contains(reason))
        }
    }

    private var backdrop: some View {
        ZStack {
            Color.black
            RadialGradient(colors: [accent.color.opacity(call.state.isLive ? 0.26 : 0.14), .clear], center: UnitPoint(x: 0.5, y: 0.36),
                           startRadius: 0, endRadius: 380)
        }
        .ignoresSafeArea()
    }
}
