import SideACore
import SideAProtocol
import SwiftUI

/// Starts a session on a linked computer, in one of its folders: New Session's prompt and chips, for the other computer.
struct StartThereSheet: View {
    let model: SessionStore
    let computerID: String
    /// What the computer offers, when it is already known: a render of the sheet has no computer to ask.
    var offered: (projects: [RemoteProject], options: [AgentOptions])?
    @Environment(\.dismiss) private var dismiss
    @State private var agent: AgentProvider = .claude
    @State private var projects: [RemoteProject]?
    @State private var options: [AgentOptions] = []
    @State private var unreachable: String?
    @State private var cwd = ""
    @State private var modelID = ""
    @State private var effort = Effort.auto.rawValue
    @State private var worktree = false
    @State private var prompt = ""
    @State private var failure: String?
    @State private var starting = false

    private var store: AccountStore { model.store }
    private var computers: [LinkedComputer] { store.remote.computers.all }
    /// Nil for this Mac.
    private var computer: LinkedComputer? { computers.first { $0.id == computerID } }
    private var mine: AgentOptions? { options.first { $0.agent == agent } }
    private var chosen: ModelOption? { mine?.models.first { $0.id == modelID } }
    private var project: RemoteProject? { projects?.first { $0.path == cwd } }
    private var offersWorktree: Bool { project?.gitRoot != nil && computer?.hostsTerminals == true }
    private var efforts: [Effort] { chosen?.efforts ?? (modelID.isEmpty && agent == .claude ? RemoteOptions.claudeBase : []) }
    private var installed: [AgentProvider] { options.filter(\.installed).map(\.agent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Session on \(computer?.name ?? "Another Computer")").font(.system(size: 15, weight: .semibold)).lineLimit(1)
            TextField("", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(3...8)
                // Drawn here in New Session's placeholder colour: a plain field draws its own prompt nearly as dark as
                // text, whatever style the prompt is given.
                .overlay(alignment: .topLeading) {
                    if prompt.isEmpty {
                        Text("Describe the task, or leave it empty").font(.system(size: 13))
                            .foregroundStyle(Color(nsColor: .placeholderTextColor)).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("First prompt")
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Ink.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            chips
            if let unreachable { Label(unreachable, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(.secondary) }
            if let failure { Label(failure, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(starting ? "Starting…" : "Start") { start() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(cwd.isEmpty || starting)
            }
        }
        .padding(20)
        .frame(width: 600)
        .task(id: computerID) { await load() }
        .onChange(of: agent) {
            modelID = ""
            effort = Effort.auto.rawValue
        }
        .onChange(of: modelID) { if !efforts.map(\.rawValue).contains(effort) { effort = Effort.auto.rawValue } }
    }

    private var chips: some View {
        ChipFlow {
            Menu {
                ChoiceItems(choices: (projects ?? []).map(\.path), selected: cwd, title: { path in projects?.first { $0.path == path }.map(Self.folder) ?? path },
                            pick: { cwd = $0 })
            } label: {
                OptionChip(symbol: "folder", text: project.map(Self.folder) ?? (projects == nil && unreachable == nil ? "Loading…" : "Folder"))
            }
            .chipMenu("Folder", value: project.map(Self.folder) ?? "None", help: unreachable ?? "Folder", disabled: unreachable != nil || (projects ?? []).isEmpty)
            if !installed.isEmpty {
                Menu {
                    ChoiceItems(choices: installed, selected: agent, title: NewSessionSheet.name) { agent = $0 }
                } label: { OptionChip(symbol: nil, text: NewSessionSheet.name(agent), agents: [agent]) }
                    .chipMenu("Agent", value: NewSessionSheet.name(agent), help: "Agent", disabled: installed.count < 2)
                ModelMenu(models: mine?.models ?? [], selection: modelID) { modelID = $0 }
                if !efforts.isEmpty {
                    EffortMenu(efforts: efforts, selection: Effort(rawValue: effort)) { effort = ($0 ?? .auto).rawValue }
                }
            }
            if offersWorktree {
                ToggleChip(text: "Worktree", isOn: $worktree, help: "In a new worktree")
            }
        }
    }

    /// "app · main", as the folder lists show it.
    static func folder(_ project: RemoteProject) -> String { project.branch.map { "\(project.name) · \($0)" } ?? project.name }

    /// The folders and agents of the computer chosen: this Mac's own, or what the other one answers.
    private func load() async {
        unreachable = nil
        failure = nil
        projects = nil
        cwd = ""
        if let offered {
            (projects, options) = offered
        } else if let computer {
            guard let peer = store.remote.computers.peer(computer.id, me: store.remote.mac) else {
                unreachable = "\(computer.name) isn’t linked any more."
                return
            }
            do {
                async let found = peer.projects()
                async let agents = peer.options()
                let (folders, offered) = try await (found, agents)
                guard !Task.isCancelled else { return }
                (projects, options) = (folders, offered)
            } catch {
                if !Task.isCancelled { unreachable = peer.sentence(error) }
                return
            }
        }
        if cwd.isEmpty { cwd = projects?.first?.path ?? "" }
        if !(options.first { $0.agent == agent }?.installed ?? false), let first = options.first(where: \.installed) { agent = first.agent }
        if !modelID.isEmpty, chosen == nil { modelID = "" }
    }

    private func start() {
        starting = true
        failure = nil
        let start = StartHosted(cwd: cwd, agent: agent, model: modelID.isEmpty ? nil : modelID,
                                effort: effort == Effort.auto.rawValue ? nil : effort, worktree: offersWorktree && worktree,
                                prompt: prompt.isEmpty ? nil : prompt)
        guard let computer else { return dismiss() }
        guard let peer = store.remote.computers.peer(computer.id, me: store.remote.mac) else {
            starting = false
            failure = "\(computer.name) isn’t linked any more."
            return
        }
        Task {
            do {
                let hosted = try await peer.startHosted(start)
                Sounds.play(.spinUp)
                // As a start here does: a tab attached to it.
                if computer.hostsTerminals { model.attachRemote(hosted.name, on: computer) }
                AccessibilityNotification.Announcement("Started on \(computer.name)").post()
                dismiss()
            } catch {
                failure = peer.sentence(error)
            }
            starting = false
        }
    }
}
