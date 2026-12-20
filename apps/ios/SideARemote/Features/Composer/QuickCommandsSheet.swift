import SideAProtocol
import SwiftUI

/// Synced Quick Commands & Project Actions sheet (#6) accessible directly from the iOS composer.
struct QuickCommandsSheet: View {
    let sessionID: SessionKey
    let project: String?
    let agent: AgentProvider?
    let onPick: (QuickCommand) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var commands: [QuickCommand] = []
    @State private var projectActions: [QuickCommand] = []
    @State private var query = ""
    @State private var loading = true
    @State private var failure: String?
    @State private var adding = false
    @State private var newLabel = ""
    @State private var newText = ""
    @State private var newScope: QuickCommand.Scope = .global

    private var filteredCommands: [QuickCommand] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return commands.filter { cmd in
            let scopeOK = cmd.scope == .global || project.flatMap { p in cmd.project.map { $0.caseInsensitiveCompare(p) == .orderedSame } } == true
            let agentOK = cmd.agent == nil || agent == nil || cmd.agent == agent
            let queryOK = q.isEmpty || cmd.label.lowercased().contains(q) || cmd.text.lowercased().contains(q)
            return scopeOK && agentOK && queryOK
        }
    }

    private var filteredActions: [QuickCommand] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return projectActions.filter { q.isEmpty || $0.label.lowercased().contains(q) || $0.text.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                if loading && commands.isEmpty && projectActions.isEmpty {
                    ProgressView("Loading quick commands…")
                } else if let failure, commands.isEmpty && projectActions.isEmpty {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else {
                    if !filteredActions.isEmpty {
                        Section("Project Actions") {
                            ForEach(filteredActions) { action in
                                row(action, badge: "Run")
                            }
                        }
                    }
                    Section("Saved Quick Commands") {
                        if filteredCommands.isEmpty {
                            Text("No saved commands yet. Tap + to create one synced with your Mac.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(filteredCommands) { cmd in
                                row(cmd, badge: cmd.scope == .project ? (cmd.project ?? "Repo") : "Global")
                            }
                            .onDelete(perform: delete)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Filter commands")
            .navigationTitle("Quick Commands")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Add", systemImage: "plus") { adding = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $adding) { addSheet }
            .task { await load() }
        }
    }

    private func row(_ cmd: QuickCommand, badge: String) -> some View {
        Button {
            onPick(cmd)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(cmd.label).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Spacer()
                    Text(badge)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(.tertiarySystemFill), in: .capsule)
                        .foregroundStyle(.secondary)
                }
                Text(cmd.text)
                    .font(cmd.kind == .shell ? .caption.monospaced() : .caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    TextField("Title (e.g. Run full check gate)", text: $newLabel)
                    Picker("Scope", selection: $newScope) {
                        Text("Global").tag(QuickCommand.Scope.global)
                        if let project { Text(project).tag(QuickCommand.Scope.project) }
                    }
                }
                Section("Prompt or Command") {
                    TextEditor(text: $newText)
                        .frame(minHeight: 110)
                }
            }
            .navigationTitle("New Quick Command")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { adding = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { Task { await saveNew() } }
                        .disabled(newLabel.trimmingCharacters(in: .whitespaces).isEmpty || newText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func load() async {
        loading = true
        do {
            let list = try await model.tools.quickCommands(session: sessionID)
            commands = list.commands
            projectActions = list.projectActions ?? []
            failure = nil
        } catch {
            failure = MacTools.message(error)
        }
        loading = false
    }

    private func saveNew() async {
        let item = QuickCommand(
            id: UUID().uuidString.lowercased(),
            label: newLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            text: newText.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: .prompt,
            scope: newScope,
            project: newScope == .project ? project : nil
        )
        let next = commands + [item]
        do {
            let saved = try await model.tools.saveQuickCommands(next)
            commands = saved.commands
            failure = nil
            newLabel = ""
            newText = ""
            adding = false
        } catch {
            failure = MacTools.message(error)
        }
    }

    private func delete(at offsets: IndexSet) {
        let ids = Set(offsets.map { filteredCommands[$0].id })
        let previous = commands
        let next = commands.filter { !ids.contains($0.id) }
        commands = next
        Task {
            do {
                let saved = try await model.tools.saveQuickCommands(next)
                commands = saved.commands
                failure = nil
            } catch {
                commands = previous
                failure = MacTools.message(error)
            }
        }
    }
}
