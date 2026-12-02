import SideAProtocol
import SwiftUI

/// Restart Fresh: the phone's handoff draft to edit, then a new hosted session with it as the first prompt. The old
/// session ends only once the new one is up.
struct RestartSheet: View {
    let model: SessionStore
    let session: LiveSession
    @Environment(\.dismiss) private var dismiss
    @State private var handoff: Handoff?
    @State private var failure: String?
    @State private var starting = false
    @State private var options: [AgentOptions] = []
    @State private var agent: AgentProvider?
    @State private var modelID = ""
    /// Nil for the level it runs at now (`carried`), or the default where there is none to carry.
    @State private var effort: Effort?
    /// Opens on this handoff instead of drafting one: a render of the sheet has no conversation to draft from.
    var draft: Handoff?

    private var chosen: AgentProvider { agent ?? session.provider }
    /// The other agent can take over when it is installed and signed in on this Mac.
    private var others: [AgentProvider] { options.filter { $0.agent != session.provider && $0.installed && $0.signedIn != false }.map(\.agent) }
    private var models: [ModelOption] { options.first { $0.agent == chosen }?.models ?? [] }
    /// The levels of the model it will run: the one picked, else the session's own when it carries on with the same agent.
    private var efforts: [Effort] {
        let id = modelID.isEmpty && chosen == session.provider ? handoff?.model ?? session.model : modelID
        if let listed = models.first(where: { $0.id == id })?.efforts, !listed.isEmpty { return listed }
        guard chosen == .claude else { return [] }
        return id.map(RemoteOptions.claudeEfforts) ?? RemoteOptions.claudeBase
    }
    /// The session's own level, which carries over to the same agent as its model does, where the model it will run
    /// takes it. Without it the new session would start at the agent's default.
    private var carried: Effort? {
        guard chosen == session.provider else { return nil }
        let row = WireBuilders.session(session, store: model.store, finished: [])
        guard let level = row.settings?.effort ?? row.effort.map(Effort.init(rawValue:)), level != .auto, efforts.contains(level) else { return nil }
        return level
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restart Fresh").font(.system(size: 15, weight: .semibold))
            if let binding = Binding($handoff) {
                field("Goal", text: binding.goal, lines: 3)
                field("What failed", text: binding.failed, lines: 2)
                field("Next steps", text: binding.next, lines: 2)
                DisclosureGroup("Last messages") {
                    ScrollView {
                        Text(binding.wrappedValue.lastMessages).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                    .frame(maxHeight: 120)
                }
                .font(.system(size: 12))
            } else if let failure {
                Label(failure, systemImage: "exclamationmark.circle").font(.system(size: 12.5)).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 120)
            }
            if handoff != nil, let failure {
                Label(failure, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(.red)
            }
            HStack {
                if handoff != nil, !options.isEmpty {
                    if !others.isEmpty {
                        Menu {
                            ChoiceItems(choices: [session.provider] + others, selected: chosen, title: NewSessionSheet.name) { picked in
                                agent = picked == session.provider ? nil : picked
                                modelID = ""
                                effort = nil
                            }
                        } label: { OptionChip(symbol: nil, text: NewSessionSheet.name(chosen), agents: [chosen]) }
                            .chipMenu("Continue with", value: NewSessionSheet.name(chosen), help: "Hand the work to the other agent")
                    }
                    ModelMenu(models: models, selection: modelID,
                              standard: chosen == session.provider ? ("Same model", "Same model") : ("Default", "Default model")) { modelID = $0 }
                    if !efforts.isEmpty {
                        EffortMenu(efforts: efforts, selection: effort ?? (carried == nil ? .auto : nil),
                                   standard: carried.map { _ in ("Same effort", "Same effort") }, standardLevel: carried) { effort = $0 }
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(starting ? "Starting…" : chosen == session.provider ? "Restart" : "Hand Off to \(NewSessionSheet.name(chosen))") { restart() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(handoff == nil || starting)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { await load() }
        .onChange(of: efforts) { if let effort, !efforts.contains(effort) { self.effort = nil } }
    }

    private func field(_ title: String, text: Binding<String>, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
            TextField(title, text: text, axis: .vertical).lineLimit(lines...max(lines, 6)).textFieldStyle(.roundedBorder)
        }
    }

    private func load() async {
        if let draft {
            handoff = draft
        } else {
            do throws(SessionCommands.Failure) {
                handoff = try await SessionCommands(store: model.store).handoff(WireBuilders.key(session))
            } catch { failure = error.macMessage }
        }
        options = await RemoteOptions.agents(model.store.remote) ?? []
    }

    private func restart() {
        guard let handoff else { return }
        starting = true
        failure = nil
        let app = model.resumeTerminal
        let level = effort ?? carried
        let request = RestartRequest(handoff: handoff, model: modelID.isEmpty ? nil : modelID, agent: agent,
                                     effort: level == nil || level == .auto ? nil : level?.rawValue)
        Task {
            do throws(SessionCommands.Failure) {
                let name = try await SessionCommands(store: model.store).restart(WireBuilders.key(session), request, origin: "mac")
                model.attach(name, cwd: handoff.cwd, in: app)
                dismiss()
            } catch {
                failure = error.macMessage
                starting = false
            }
        }
    }
}
