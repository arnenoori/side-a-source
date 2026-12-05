import SideACore
import SwiftUI

struct AddProviderSheet: View {
    enum Tab: Hashable { case registry, custom }

    let model: ProvidersController
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.custom
    @State private var draft = ProviderEditorDraft.new()
    @State private var tested: ProviderEditorDraft?
    @State private var status: ProvidersController.ProbeState?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            Picker("Provider source", selection: $tab) {
                Text("ACP Registry").tag(Tab.registry)
                Text("Custom ACP / CLI").tag(Tab.custom)
            }
            .labelsHidden()
            .accessibilityLabel("Provider source")
            .pickerStyle(.segmented)
            .padding(16)
            Divider()
            if tab == .registry {
                ProviderRegistryPicker(model: model) { dismiss() }
            } else {
                Form {
                    ProviderEditorFields(draft: $draft, builtIn: false)
                    if let error { Text(error).foregroundStyle(.red) }
                }
                .formStyle(.grouped)
            }
            Divider()
            HStack {
                if tab == .custom {
                    Button("Test Connection") { tested = draft; status = .running }
                        .disabled(status == .running || (draft.instance.command ?? "").isEmpty)
                    ProviderProbeStatus(state: status)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if tab == .custom {
                    Button("Add") { add() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.instance.displayName.isEmpty || (draft.instance.command ?? "").isEmpty)
                }
            }
            .padding(16)
        }
        .frame(width: 530, height: 540)
        .onChange(of: draft) { tested = nil; status = nil; error = nil }
        .onChange(of: tab) { tested = nil; status = nil }
        .task(id: tested) {
            guard let tested else { return }
            do {
                let fields = try tested.configured()
                let result = await model.probe(fields.provider, draftSecrets: fields.secrets)
                if !Task.isCancelled { status = result.state }
            } catch { status = .failure(ProviderEditorDraft.message(error)) }
        }
    }

    private func add() {
        do {
            let fields = try draft.configured()
            try model.save(fields.provider, secretValues: fields.secrets)
            dismiss()
        } catch { self.error = ProviderEditorDraft.message(error) }
    }
}

private struct ProviderRegistryPicker: View {
    let model: ProvidersController
    let added: () -> Void
    @State private var catalog: ACPRegistryIndex?
    @State private var query = ""
    @State private var attempt = 0
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search ACP Registry", text: $query, prompt: Text("Search ACP Registry"))
                    .labelsHidden().accessibilityLabel("Search ACP Registry")
                Button { attempt += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh ACP Registry")
            }
            .padding(12)
            if let error { Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 12) }
            if let catalog {
                let matches = catalog.search(query)
                if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    List(matches) { row($0) }.listStyle(.inset)
                }
            } else if error == nil {
                ProgressView("Loading ACP Registry…").frame(maxHeight: .infinity)
            } else {
                Spacer()
            }
        }
        .task(id: attempt) {
            error = nil
            do {
                let result = try await model.catalog(forceRefresh: attempt > 0)
                if !Task.isCancelled { catalog = result }
            } catch {
                if !Task.isCancelled { self.error = "ACP Registry couldn’t be loaded. Refresh to try again." }
            }
        }
    }

    private func row(_ agent: ACPRegistryAgent) -> some View {
        let methods = methods(for: agent)
        let installed = methods.filter {
            model.isDemo || (try? agent.resolve($0, environment: ProvidersController.environment)) != nil
        }
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(agent.name).fontWeight(.medium)
                    ForEach(methods, id: \.self) { ProviderBadge(text: $0.rawValue) }
                }
                if let description = agent.description { Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                if installed.isEmpty { Text(installationHint(methods)).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if let method = installed.first {
                Button("Add") { add(agent, method) }.accessibilityLabel("Add \(agent.name) using \(method.rawValue)")
            }
        }
        .padding(.vertical, 3)
    }

    private func installationHint(_ methods: [ACPRegistryAgent.Installation]) -> String {
        let tools = methods.filter { $0 != .binary }.map(\.rawValue)
        return tools.isEmpty ? "Requires a locally installed binary" : "Install \(tools.joined(separator: " or ")) to add"
    }

    private func methods(for agent: ACPRegistryAgent) -> [ACPRegistryAgent.Installation] {
        var result: [ACPRegistryAgent.Installation] = []
        if agent.distribution.npx != nil { result.append(.npx) }
        if agent.distribution.uvx != nil { result.append(.uvx) }
        if agent.distribution.binary?.isEmpty == false { result.append(.binary) }
        return result
    }

    private func add(_ agent: ACPRegistryAgent, _ method: ACPRegistryAgent.Installation) {
        do { try model.add(agent, using: method); added() }
        catch { self.error = ProviderEditorDraft.message(error) }
    }
}
