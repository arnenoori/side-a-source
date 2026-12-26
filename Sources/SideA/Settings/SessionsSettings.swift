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
