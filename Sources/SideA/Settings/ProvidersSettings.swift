import SideACore
import SideAProtocol
import SwiftUI

struct ProvidersSettings: View {
    let store: AccountStore
    @State private var editing: ProviderInstance?
    @State private var removing: ProviderInstance?
    @State private var adding = false
    @State private var error: String?

    private var model: ProvidersController { store.providers }

    var body: some View {
        Form {
            Section("Built-in Providers") {
                ForEach(AgentProvider.allCases) { agent in
                    if let provider = model.instance(agent.rawValue) {
                        builtIn(provider, agent: agent)
                    }
                }
            }
            Section("Custom & ACP Providers") {
                let custom = model.instances.filter { ProvidersController.agent(for: $0.id) == nil }
                if custom.isEmpty { Text("No custom providers").foregroundStyle(.secondary) }
                ForEach(custom) { customRow($0) }
                HStack {
                    Spacer()
                    Button("Add Provider…") { error = nil; adding = true }
                        .disabled(model.loadError != nil)
                }
                .settingsRow(.addProvider)
            }
            if let message = model.loadError ?? error { Text(message).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $adding) { AddProviderSheet(model: model) }
        .sheet(item: $editing) { provider in
            ProviderEditorSheet(model: model, provider: provider, saving: { await store.refreshDependencies() })
        }
        .confirmationDialog("Remove \(removing?.displayName ?? "provider")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { provider in
            Button("Remove Provider", role: .destructive) { change { try model.remove(provider) } }
        }
    }

    private func builtIn(_ provider: ProviderInstance, agent: AgentProvider) -> some View {
        let tool = store.providerDependency(agent)
        return HStack(spacing: 10) {
            AgentMark(agent, swaps: false).font(.system(size: 17)).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.displayName)
                Text(builtInStatus(agent, tool: tool))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            enabled(provider)
            Button("Configure…") { editing = provider }
                .accessibilityLabel("Configure \(provider.displayName)")
        }
        .settingsRow(agent == .antigravity ? .antigravityProvider : .builtInProviders(agent))
    }

    private func builtInStatus(_ agent: AgentProvider, tool: Dependency) -> String {
        if let version = tool.version {
            return SessionCommands.signedIn(store, agent) ? "Version \(version) · Signed in" : "Version \(version)"
        }
        switch tool.state {
        case .checking: return "Checking…"
        case .ready: return "Installed"
        case .incompatible: return "Version unavailable"
        case .missing: return "Not installed"
        }
    }

    private func customRow(_ provider: ProviderInstance) -> some View {
        let probe = model.probes[provider.id]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(ProviderAccent.color(provider.accentHex)).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(provider.displayName).lineLimit(1)
                ProviderBadge(text: provider.driver == .acpRegistry ? "Registry" : provider.driver == .acp ? "ACP" : provider.driver.rawValue)
                Spacer(minLength: 8)
                Button("Test") { Task { await model.test(provider) } }
                    .disabled(probe == .running || ![.acp, .acpRegistry].contains(provider.driver))
                    .accessibilityLabel("Test \(provider.displayName)")
                enabled(provider)
                Menu {
                    Button("Edit…") { editing = provider }
                    Button("Remove…", role: .destructive) { removing = provider }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Actions for \(provider.displayName)")
            }
            ProviderProbeStatus(state: probe)
                .padding(.leading, 16)
            if let windows = model.usage[provider.id], !windows.isEmpty {
                ForEach(windows, id: \.id) { window in
                    LabeledContent(window.label, value: window.percent.formatted(.number.precision(.fractionLength(0))) + "%")
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 16)
                }
            }
        }
    }

    private func enabled(_ provider: ProviderInstance) -> some View {
        Toggle("Enable \(provider.displayName)", isOn: Binding(
            get: { provider.enabled }, set: { enabled in change { try model.setEnabled(enabled, for: provider) } }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
        .accessibilityLabel("Enable \(provider.displayName)")
        .disabled(model.loadError != nil)
    }

    private func change(_ edit: () throws -> Void) {
        do { try edit(); error = nil }
        catch { self.error = ProviderEditorDraft.message(error) }
    }
}

struct ProviderBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.quaternary, in: .capsule)
            .accessibilityLabel(text)
    }
}

struct ProviderProbeStatus: View {
    let state: ProvidersController.ProbeState?

    var body: some View {
        switch state {
        case .none: EmptyView()
        case .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Connecting…").font(.caption).foregroundStyle(.secondary)
            }
        case .success(let version, let auth):
            let status = [version.map { "Connected · \($0)" } ?? "Connected"] + auth
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                Text(status.joined(separator: " · ")).foregroundStyle(.secondary)
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(status.joined(separator: ", "))
        case .failure(let message):
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).accessibilityHidden(true)
                Text(message).foregroundStyle(.red)
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(message)
        }
    }
}

enum ProviderAccent {
    static func color(_ hex: String?) -> Color {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let rgb = UInt32(hex.dropFirst(), radix: 16) else { return .accentColor }
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    static func hex(_ color: Color) -> String? {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return String(format: "#%02X%02X%02X", byte(rgb.redComponent), byte(rgb.greenComponent), byte(rgb.blueComponent))
    }

    private static func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
}
