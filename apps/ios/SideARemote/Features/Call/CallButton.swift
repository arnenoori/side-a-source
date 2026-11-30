import SideAProtocol
import SideARemoteShared
import SwiftUI

/// The session's call: one tap starts it. Its screen is the app's (`CallCover`), so the call can be returned to from any page.
struct CallButton: View {
    let session: RemoteSession?
    @Environment(AppModel.self) private var model
    @State private var calls = Calls.shared
    @State private var microphone = Microphone.shared
    @State private var replacing: CallModel?

    var body: some View {
        if let session, model.tools.can(.call) {
            Button("Call", systemImage: "phone") { call(session) }
                .disabled(microphone.current == .dictation)
                .confirmationDialog(replacingTitle, isPresented: Binding { replacing != nil } set: { if !$0 { replacing = nil } },
                                    titleVisibility: .visible) {
                    Button("End and Call") { calls.start(session.id, on: model) }
                    Button("Cancel", role: .cancel) {}
                }
                #if DEBUG
                .task {
                    guard ProcessInfo.processInfo.arguments.contains("--demo-call"), model.isDemo, calls.current == nil else { return }
                    calls.start(session.id, on: model)
                }
                #endif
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
            }
        }
    }
}

/// Over every page while a call goes on with its screen down: the time, and a tap back in.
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
        Button { calls.showing = true } label: {
            HStack(spacing: Space.xs) {
                Image(systemName: call.muted ? "mic.slash.fill" : "phone.fill")
                    .contentTransition(.symbolEffect(.replace))
                CallClock(call: call)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, Space.m)
            .frame(minHeight: 36)
            .background(Color.green, in: .capsule)
            .contentShape(.capsule)
            .hitArea(vertical: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Return to Call")
        .accessibilityValue([title(call), call.muted ? "Muted" : nil, CallClock.spoken(call)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Opens the call")
        .accessibilityAction(named: "End Call") { call.end() }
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
