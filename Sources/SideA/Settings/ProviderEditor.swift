import SideACore
import SwiftUI

struct ProviderEditorDraft: Equatable {
    struct Variable: Identifiable, Equatable {
        let id = UUID()
        var name = ""
        var value = ""
        var secret = false
        var savedRef: String?
    }

    var instance: ProviderInstance
    var arguments: String
    var variables: [Variable]
    var usageCommand: String
    var usageArguments: String

    init(_ instance: ProviderInstance) {
        self.instance = instance
        arguments = instance.args.joined(separator: "\n")
        variables = instance.environment.map { Variable(name: $0.name, value: $0.value, secret: $0.secretRef != nil, savedRef: $0.secretRef) }
        usageCommand = instance.usageProbe?.command ?? ""
        usageArguments = instance.usageProbe?.args.joined(separator: "\n") ?? ""
    }

    static func new() -> Self {
        Self(ProviderInstance(id: "acp-\(UUID().uuidString.lowercased())", driver: .acp, displayName: ""))
    }

    @MainActor func configured() throws -> (provider: ProviderInstance, secrets: [String: String]) {
        var provider = instance
        provider.displayName = instance.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        provider.command = nonempty(instance.command ?? "")
        provider.profileDirectory = nonempty(instance.profileDirectory ?? "")
        if arguments != instance.args.joined(separator: "\n") { provider.args = lines(arguments) }
        if provider.displayName.isEmpty { throw ProviderIssue("Enter a display name.") }
        if provider.command == nil, ProvidersController.agent(for: provider.id) == nil { throw ProviderIssue("Enter a command.") }
        let usageArgs = usageArguments == instance.usageProbe?.args.joined(separator: "\n") ? instance.usageProbe?.args ?? [] : lines(usageArguments)
        provider.usageProbe = nonempty(usageCommand).map { ProviderUsageProbe(kind: instance.usageProbe?.kind ?? "generic-json", command: $0, args: usageArgs) }
        var secrets: [String: String] = [:]
        provider.environment = try variables.map { variable in
            let name = variable.name.trimmingCharacters(in: .whitespaces)
            guard variable.secret else { return ProviderEnvVar(name: name, value: variable.value) }
            let ref = ProvidersController.secretRef(provider.id, name)
            if !variable.value.isEmpty { secrets[ref] = variable.value }
            else if variable.savedRef != ref { throw ProviderIssue("Enter a Keychain value for \(name).") }
            return ProviderEnvVar(name: name, secretRef: ref, sensitive: true)
        }
        try ProvidersController.validate([provider])
        return (provider, secrets)
    }

    private func lines(_ value: String) -> [String] { value.split(separator: "\n").map(String.init) }
    private func nonempty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func message(_ error: Error) -> String {
        if let issue = error as? ProviderIssue { return issue.message }
        switch error {
        case ProviderRegistryError.invalidEnvironmentName: return "Use letters, numbers, and underscores in variable names. Start with a letter or underscore."
        case ProviderRegistryError.invalidEnvironmentValue: return "An environment variable contains an invalid character."
        case ACPRegistryError.executableUnavailable(let name): return "Install \(name) and try again."
        case ACPRegistryError.localBinaryRequired: return "Install the agent separately, then add its command under Custom ACP / CLI."
        default: return (error as? LocalizedError)?.errorDescription ?? "Side A couldn’t save the provider. Check its configuration and try again."
        }
    }
}

struct ProviderEditorFields: View {
    @Binding var draft: ProviderEditorDraft
    let builtIn: Bool

    var body: some View {
        Section {
            if !builtIn { TextField("Display name", text: $draft.instance.displayName, prompt: Text("Name")) }
            TextField(builtIn ? "Binary path" : "Command", text: optional($draft.instance.command), prompt: Text(builtIn ? "Default" : "Executable name or path"))
            TextField("Arguments", text: $draft.arguments, prompt: Text("One argument per line"), axis: .vertical)
                .lineLimit(1...4)
            TextField("Profile directory", text: optional($draft.instance.profileDirectory), prompt: Text("Default"))
            if !builtIn {
                ColorPicker("Accent color", selection: Binding(
                    get: { ProviderAccent.color(draft.instance.accentHex) }, set: { draft.instance.accentHex = ProviderAccent.hex($0) }
                ), supportsOpacity: false)
            }
        }
        Section("Environment Variables") {
            ForEach($draft.variables) { $variable in
                variableRow($variable)
            }
            Button("Add Variable", systemImage: "plus") { draft.variables.append(.init()) }
        }
        if !builtIn {
            Section("Usage Probe") {
                TextField("Command", text: $draft.usageCommand, prompt: Text("Optional"))
                if !draft.usageCommand.isEmpty {
                    TextField("Arguments", text: $draft.usageArguments, prompt: Text("One argument per line"), axis: .vertical).lineLimit(1...3)
                }
            }
        }
    }

    private func variableRow(_ variable: Binding<ProviderEditorDraft.Variable>) -> some View {
        HStack {
            TextField("Name", text: variable.name, prompt: Text("VARIABLE_NAME")).labelsHidden()
                .accessibilityLabel("Variable name")
            if variable.wrappedValue.secret {
                SecureField("Value", text: variable.value, prompt: Text(variable.wrappedValue.savedRef == nil ? "Value" : "Saved in Keychain"))
                    .labelsHidden().accessibilityLabel("Keychain value")
            } else {
                TextField("Value", text: variable.value).labelsHidden().accessibilityLabel("Variable value")
            }
            Toggle("Keychain", isOn: variable.secret).accessibilityLabel("Save variable in Keychain")
            Button {
                draft.variables.removeAll { $0.id == variable.wrappedValue.id }
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove variable \(variable.wrappedValue.name)")
        }
    }

    private func optional(_ binding: Binding<String?>) -> Binding<String> {
        Binding(get: { binding.wrappedValue ?? "" }, set: { binding.wrappedValue = $0 })
    }
}

struct ProviderEditorSheet: View {
    let store: AccountStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProviderEditorDraft
    @State private var status: ProvidersController.ProbeState?
    @State private var tested: ProviderEditorDraft?
    @State private var error: String?
    /// Nil until someone presses the switch.
    @State private var answers: Bool?
    @State private var problem: ConnectionProblem?
    @State private var saving = false

    init(store: AccountStore, provider: ProviderInstance) {
        self.store = store
        _draft = State(initialValue: ProviderEditorDraft(provider))
    }

    var body: some View {
        let builtIn = ProvidersController.agent(for: draft.instance.id) != nil
        VStack(spacing: 0) {
            Form {
                Section {
                    Text(draft.instance.displayName).font(.headline)
                    if let agent = IslandAgent(rawValue: draft.instance.id), store.offersAnswers(agent) {
                        AnswerSwitch(store: store, agent: agent, on: Binding(
                            get: { answers ?? (store.island.installed[agent] == true) }, set: { answers = $0; problem = nil }
                        ), problem: problem)
                        .settingsRow(.answers(agent))
                    }
                }
                ProviderEditorFields(draft: $draft, builtIn: builtIn)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if [.acp, .acpRegistry, .antigravity].contains(draft.instance.driver) {
                    Button("Test Connection") { tested = draft; status = .running }
                        .disabled(status == .running)
                    ProviderProbeStatus(state: status)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(saving)
            }
            .padding(16)
        }
        .frame(width: 510, height: 460)
        .onChange(of: draft) { tested = nil; status = nil; error = nil }
        .task(id: tested) {
            guard let tested else { return }
            do {
                let fields = try tested.configured()
                let result = await store.providers.probe(fields.provider, draftSecrets: fields.secrets)
                if !Task.isCancelled { status = result.state }
            } catch { status = .failure(ProviderEditorDraft.message(error)) }
        }
    }

    private func save() {
        saving = true
        Task {
            do {
                problem = try await store.save(draft, answers: answers)
                if problem == nil { dismiss() }
            } catch { self.error = ProviderEditorDraft.message(error) }
            saving = false
        }
    }
}
