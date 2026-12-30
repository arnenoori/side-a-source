import SwiftUI

struct SessionsSettings: View {
    @Bindable var store: AccountStore
    @Environment(\.settingsPaneActive) private var paneActive
    @State private var indexBytes: Int64?
    @State private var rebuilding = false
    @State private var cleaning = false

    /// From the scan Terminal's Tools show, so the two never disagree; one that hosting already runs is enough.
    private var needsTmux: Bool {
        guard !store.hosted.available, !store.hostTerminal else { return false }
        let tmux = store.dependencies.tmux
        return tmux.state == .missing || tmux.state == .incompatible || tmux.tooOldToHost
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { store.hostTerminal }, set: { value in Task { await store.setHostTerminal(value) } })) {
                    Text("Keep Terminal sessions running when their window closes")
                    if needsTmux { Text("Needs tmux 3.4 or later: brew install tmux, then reopen Side A.") }
                }
                .disabled(needsTmux)
                .settingsRow(.hostTerminal)
            }
            Section("MCP Access") {
                MCPAccessPicker(name: "This Mac", key: MCPAccess.localKey)
                    .settingsRow(.mcpAccess)
                ForEach(store.remote.computers.all) { link in
                    MCPAccessPicker(name: link.name, key: MCPAccess.key(link))
                        .id(MCPAccess.key(link))
                }
            }
            .disabled(store.isDemo)
            Section("Session Search") {
                LabeledContent {
                    if rebuilding { ProgressView().controlSize(.small) }
                    else {
                        Button("Rebuild") {
                            rebuilding = true
                            Task { await store.sessions.rebuildIndex(); await refreshIndexBytes(); rebuilding = false }
                        }
                    }
                } label: {
                    Text("Search index")
                    if rebuilding { Text("Rebuilding…") }
                    else if let indexBytes { Text(indexBytes.formatted(.byteCount(style: .file))) }
                }
                .settingsRow(.searchIndex)
            }
            Section("Storage") {
                LabeledContent("Old conversations and worktrees") {
                    Button("Clean Up…") { cleaning = true }
                }
                .settingsRow(.storage)
            }
        }
        .formStyle(.grouped)
        .task(id: paneActive) { if paneActive { await refreshIndexBytes() } }
        .sheet(isPresented: $cleaning, onDismiss: { Task { await store.sessions.refresh() } }) { CleanupView(sessions: store.sessions) }
    }

    private func refreshIndexBytes() async {
        let root = store.root
        let bytes = await Task.detached(priority: .utility) {
            ["sessions.db", "sessions.db-wal", "sessions.db-shm", "sessions-snapshot.json"].reduce(Int64(0)) { total, name in
                let url = root.appendingPathComponent("runtime/" + name)
                return total + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0)
            }
        }.value
        if !Task.isCancelled { indexBytes = bytes }
    }
}

private struct MCPAccessPicker: View {
    let name: String
    @AppStorage private var access: MCPAccess
    @State private var confirming = false

    init(name: String, key: String) {
        self.name = name
        _access = AppStorage(wrappedValue: .off, key)
    }

    var body: some View {
        Picker(name, selection: Binding(get: { access }, set: { choice in
            if choice == .control { confirming = true } else { access = choice }
        })) {
            Text("Off").tag(MCPAccess.off)
            Text("Read Only").tag(MCPAccess.read)
            Text("Start and Message").tag(MCPAccess.control)
        }
        .alert("Let local apps start and message agents on \(name)?", isPresented: $confirming) {
            Button("Allow") { access = .control }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Any app running as you can give agents work in recent projects. They can spend your usage and change files. Codex starts with that computer’s configured permissions.")
        }
    }
}
