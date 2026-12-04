import SideAProtocol
import SideARemoteShared
import SwiftUI

/// Autopilot's own page: its settings, then what it has done, as a timeline.
struct AutopilotPage: View {
    @Environment(AppModel.self) private var model
    @State private var changing = false
    @State private var error: String?
    @State private var changed = 0
    @State private var failed = 0

    private var canToggle: Bool { model.tools.can(.autopilotToggle) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            List {
                if let state = model.tools.autopilot {
                    settings(state)
                    AutopilotTimeline(state: state, now: context.date)
                } else if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
            }
            .listStyle(.insetGrouped)
        }
        .overlay {
            if model.tools.autopilot == nil, error == nil { ProgressView() }
        }
        .navigationTitle("Autopilot")
        .sensoryFeedback(.success, trigger: changed)
        .sensoryFeedback(.error, trigger: failed)
        .task { if model.tools.autopilot == nil { await load() } }
        .refreshable { await load() }
    }

    private func settings(_ state: AutopilotState) -> some View {
        Section {
            // The same name as the card that leads here, for the same switch.
            if canToggle {
                Toggle("Autopilot", isOn: binding(state.enabled) { try await model.tools.setAutopilot($0) })
            } else {
                LabeledContent("Autopilot", value: state.enabled ? "On" : "Off")
            }
            if model.tools.can(.autopilotAnswers), let answers = state.answersRecommended {
                Toggle("Auto-answer after 1 minute", isOn: binding(answers) { try await model.tools.setAnswersRecommended($0) })
            }
            if model.tools.can(.autopilotContinues), let continues = state.continuesStopped {
                Toggle("Continue after limits reset", isOn: binding(continues) { try await model.tools.setContinuesStopped($0) })
            }
            if model.tools.can(.rotation) {
                if let swapAt = state.swapAt {
                    Picker("Move at", selection: Binding(get: { swapAt }, set: { percent in change { try await model.tools.setSwapAt(percent) } })) {
                        ForEach(SwapAtChange.choices, id: \.self) { Text(Remaining.text(Remaining.left(usedThreshold: $0))).tag($0) }
                    }
                }
                if let follow = state.followFable {
                    Toggle("Follow Fable", isOn: binding(follow) { try await model.tools.setFollowFable($0) })
                }
            }
        } footer: {
            if let error {
                Text(error)
            } else if !canToggle {
                Text("Change it on \(model.mac.name).")
            }
        }
        .disabled(changing)
    }

    private func binding(_ value: Bool, _ set: @escaping (Bool) async throws -> Void) -> Binding<Bool> {
        Binding(get: { value }, set: { enabled in change { try await set(enabled) } })
    }

    private func change(_ call: @escaping () async throws -> Void) {
        changing = true
        Task {
            defer { changing = false }
            do {
                try await call()
                error = nil
                changed += 1
            } catch ToolError.cancelled {
            } catch {
                self.error = MacTools.message(error)
                failed += 1
            }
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
}
