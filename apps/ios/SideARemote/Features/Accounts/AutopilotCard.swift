import SideAProtocol
import SideARemoteShared
import SwiftUI

/// The top of Accounts: what Autopilot holds, who is waiting, where it moves next, and Move Now when it is holding a move.
/// Its settings and history are a tap away on their own page.
struct AutopilotCard: View {
    let now: Date
    /// Some provider has another account to move to; without one, Autopilot has nothing to do and only waits are shown.
    var canMove = true
    @Environment(AppModel.self) private var model
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @State private var confirming = false
    @State private var moving = false
    @State private var turningOn = false
    @State private var error: String?
    @State private var taps = 0
    @State private var moved = 0
    @State private var failed = 0

    var body: some View {
        let sessions = model.sessions.sessions
        let waiting = sessions.count { $0.waitingOnLimit(at: now) }
        if (model.tools.can(.autopilot) || model.isDemo) && (canMove || waiting > 0) {
            Section {
                if canMove { NavigationLink(value: Route.autopilot(mac: model.macID)) { header } }
                if let state = model.tools.autopilot {
                    let summary = AutopilotSummary(canMove ? state : AutopilotState(enabled: false), waiting: waiting,
                                                   soonest: AutopilotSummary.soonest(sessions, accounts: model.accounts.accounts, now: now), now: now)
                    ForEach(summary.lines) { line in
                        if line.kind == .waiting {
                            NavigationLink(value: Route.waiting(mac: model.macID)) { label(line) }
                        } else if line.kind == .held, let pending = summary.pending {
                            held(line, pending: pending)
                        } else {
                            label(line)
                        }
                    }
                    if canMove, !summary.enabled { off }
                    if let error, !model.mac.isOffline { failure(error) }
                } else if let error {
                    failure(error)
                }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: taps)
            .sensoryFeedback(.success, trigger: moved)
            .sensoryFeedback(.error, trigger: failed)
            .task { if model.tools.autopilot == nil { await load() } }
        }
    }

    private var header: some View {
        HStack {
            Label {
                Text("Autopilot").font(.headline)
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(model.tools.autopilot?.enabled == false ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    .accessibilityHidden(true)
            }
            Spacer(minLength: Space.xs)
            if let state = model.tools.autopilot {
                Text(state.enabled ? "On" : "Off").foregroundStyle(.secondary)
            }
        }
    }

    private func label(_ line: AutopilotSummary.Line) -> some View {
        Label {
            text(line)
        } icon: {
            Image(systemName: line.symbol).foregroundStyle(tint(line.kind)).accessibilityHidden(true)
        }
    }

    private func text(_ line: AutopilotSummary.Line) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(line.title).font(.subheadline.weight(.semibold))
            if let detail = line.detail {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Move Now beside the route, so the card stays short enough for a small phone to show usage below it; under the
    /// route when beside it would cut the words, as at large text on a small phone.
    private func held(_ line: AutopilotSummary.Line, pending: AutopilotDecision) -> some View {
        Label {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.s) {
                    text(line).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: Space.xs)
                    moveNowButton
                }
                VStack(alignment: .leading, spacing: Space.xs) {
                    text(line)
                    moveNowButton
                }
            }
        } icon: {
            Image(systemName: line.symbol).foregroundStyle(tint(line.kind)).accessibilityHidden(true)
        }
        .confirmationDialog(pending.title, isPresented: $confirming, titleVisibility: .visible) {
            Button("Move Now") { moveNow() }
        } message: {
            Text(AutopilotSummary.moveMessage(pending))
        }
    }

    private var moveNowButton: some View {
        Button {
            taps += 1
            confirming = true
        } label: {
            HStack(spacing: Space.xs) {
                if moving { ProgressView().controlSize(.small) }
                Text("Move Now").fontWeight(.semibold)
            }
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        // A fill white reads on, which the plain system green isn't.
        .tint(Color(uiColor: accent.uiColor.underWhiteText))
        .fixedSize()
        .disabled(moving)
        .needsLiveMac()
    }

    @ViewBuilder private var off: some View {
        if model.tools.can(.autopilotToggle) {
            Button {
                turnOn()
            } label: {
                HStack {
                    Label("Turn On Autopilot", systemImage: "power")
                    Spacer()
                    if turningOn { ProgressView() }
                }
            }
            .disabled(turningOn)
            .needsLiveMac()
        } else {
            Label("Turn on in Side A on \(model.mac.name)", systemImage: "desktopcomputer").foregroundStyle(.secondary)
        }
    }

    private func failure(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
    }

    private func tint(_ kind: AutopilotSummary.Line.Kind) -> AnyShapeStyle {
        switch kind {
        case .held, .waiting: AnyShapeStyle(Color.amber)
        case .stuck: AnyShapeStyle(Color.red)
        case .next: AnyShapeStyle(.tint)
        }
    }

    private func load() async {
        guard !model.isDemo else { return }
        do {
            try await model.tools.loadAutopilot()
            error = nil
        } catch {
            self.error = MacTools.message(error)
        }
    }

    private func moveNow() {
        guard !model.isDemo else {
            error = MacTools.message(ToolError.demo)
            failed += 1
            return
        }
        moving = true
        Task {
            defer { moving = false }
            do {
                try await model.tools.moveNow()
                error = nil
                moved += 1
            } catch ToolError.cancelled {
            } catch {
                self.error = MacTools.message(error)
                failed += 1
            }
        }
    }

    private func turnOn() {
        turningOn = true
        Task {
            defer { turningOn = false }
            do {
                try await model.tools.setAutopilot(true)
                error = nil
                moved += 1
            } catch ToolError.cancelled {
            } catch {
                self.error = MacTools.message(error)
                failed += 1
            }
        }
    }
}
