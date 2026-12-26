import SideAProtocol
import SideARemoteShared
import SwiftUI

/// The session's call: one tap starts it, or, on a Mac not set up for calls yet, sets them up first. Its screen is the
/// app's (`CallCover`), so the call can be returned to from any page.
struct CallButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @State private var calls = Calls.shared
    @State private var microphone = Microphone.shared
    @State private var replacing: CallModel?
    @State private var setup: CallSetupPurpose?

    var body: some View {
        if let session, model.tools.callEntry.shown {
            Button("Call", systemImage: "phone") { tap(session) }
                .accessibilityLabel(model.tools.callEntry == .setUp ? "Set Up Calls" : "Call")
                .disabled(microphone.current == .dictation)
                .confirmationDialog(replacingTitle, isPresented: Binding { replacing != nil } set: { if !$0 { replacing = nil } },
                                    titleVisibility: .visible) {
                    Button("End and Call") { calls.start(session.id, on: model) }
                    Button("Cancel", role: .cancel) {}
                }
                .callSetup($setup, model: model) { _ in call(session) }
                #if DEBUG
                .task {
                    guard model.isDemo, let purpose = DemoCallSetup.opens else { return }
                    try? await Task.sleep(for: .milliseconds(500))
                    if case .call = purpose { setup = .call(session.id) }
                }
                #endif
                #if DEBUG
                .task {
                    guard model.isDemo, calls.current == nil else { return }
                    if let moment = CallStage.requested {
                        calls.connect = CallStage.connect(moment)
                    } else if !ProcessInfo.processInfo.arguments.contains("--demo-call") {
                        return
                    }
                    calls.start(session.id, on: model)
                }
                #endif
        }
    }

    private func tap(_ session: RemoteSession) {
        switch model.tools.callEntry {
        case .call: call(session)
        case .setUp: setup = .call(session.id)
        case .hidden: break
        }
    }

    private func call(_ session: RemoteSession) {
        if let other = calls.current, calls.onCall, calls.call(on: session.id, mac: model.macID) == nil {
            replacing = other
        } else {
            calls.start(session.id, on: model)
        }
    }

    private var replacingTitle: String {
        guard let replacing, let other = replacing.session else { return "End your call?" }
        return "End your call about \u{201C}\(model.tools.title(for: other))\u{201D}?"
    }

}

extension View {
    /// The call's screen over the whole app, wherever its call was started from or is returned to.
    func callCover(_ root: AppRoot) -> some View { modifier(CallCover(root: root)) }

    /// The call's pill under this screen's navigation bar, on every page while a call runs, as the Phone app's green
    /// bar sits over other apps. An inset over the tab view would sit in the navigation bar's row instead, and a bar
    /// here would blur a large title with its scroll edge.
    func callBar() -> some View { safeAreaInset(edge: .top, spacing: 0) { CallPill() } }
}

private struct CallCover: ViewModifier {
    let root: AppRoot
    @State private var calls = Calls.shared

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding { calls.showing && calls.current != nil } set: { if !$0 { calls.close() } }) {
            if let call = calls.current, let model = root.model(for: call.macID) {
                CallScreen(call: call)
                    .environment(model)
                    // Clear, so pulling the call down shows the page it goes back to.
                    .presentationBackground(.clear)
            } else {
                // Its Mac is gone: a screen with nothing on it couldn't be closed.
                Color.clear.onAppear { calls.showing = false }
            }
        }
    }
}

/// Over every page while a call goes on with its screen down: how it stands, the time, and a tap back in. Green as a
/// call is, amber while something on the call waits for you, grey while its host is out of reach.
struct CallPill: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var calls = Calls.shared

    var body: some View {
        ZStack {
            if let call = calls.current, !call.state.isOver, !calls.showing {
                pill(call)
                    .padding(.bottom, Space.xs)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .animation(Motion.snappy(reduceMotion), value: calls.showing)
        .animation(Motion.snappy(reduceMotion), value: calls.current?.id)
    }

    private func title(_ call: CallModel) -> String? {
        call.session.flatMap { session in call.model?.tools.title(for: session) }
    }

    private func pill(_ call: CallModel) -> some View {
        let state = CallPillState(phase: call.state, muted: call.muted, signals: CallSignals(call))
        let foreground: Color = state == .needsYou ? .black : .white
        let spokenValue = [title(call), state.spoken, CallClock.spoken(call)].compactMap { $0 }.joined(separator: ", ")
        return Button { calls.showing = true } label: {
            pillContent(call, state: state)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(foreground)
                .padding(.horizontal, Space.m)
                .frame(minHeight: 36)
                .background(Self.fill(state), in: .capsule)
                .contentShape(.capsule)
                .hitArea(vertical: 4)
                .animation(Motion.snappy(reduceMotion), value: state)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Return to Call")
        .accessibilityValue(spokenValue)
        .accessibilityHint("Opens the call")
        .accessibilityAction(named: "End Call") { call.end() }
    }

    private func pillContent(_ call: CallModel, state: CallPillState) -> some View {
        let breathing = state == .live && !reduceMotion
        return HStack(spacing: 6) {
            Image(systemName: state.symbol)
                .contentTransition(.symbolEffect(.replace))
                // All of it white, as the words beside it: dimmed layers read as pale green on the green.
                .symbolEffect(.breathe.plain.byLayer, options: .repeating, isActive: breathing)
            if let word = state.word {
                Text(word)
                Text("·").opacity(0.6)
            }
            CallClock(call: call)
        }
    }

    /// Deep enough under white words to read on a light page and a dark one alike.
    private static func fill(_ state: CallPillState) -> Color {
        switch state {
        case .connecting, .live, .muted: Color(.sRGB, red: 0.1, green: 0.5, blue: 0.22)
        case .needsYou: .amberFill
        case .reconnecting: Color(white: 0.36)
        }
    }
}

/// "0:42" from the moment it connects, as the Phone app counts.
struct CallClock: View {
    let call: CallModel

    var body: some View {
        if call.connectedAt == nil, !call.state.isOver {
            Text("Connecting…")
        } else {
            TimelineView(.periodic(from: call.connectedAt ?? .now, by: 1)) { context in
                Text(Formatting.clock(call.elapsed(at: context.date) ?? 0))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
        }
    }

    static func spoken(_ call: CallModel) -> String {
        guard let elapsed = call.elapsed(at: .now) else { return "Connecting" }
        return Formatting.spokenClock(elapsed)
    }
}
