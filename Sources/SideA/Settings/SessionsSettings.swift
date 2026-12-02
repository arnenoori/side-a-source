import SwiftUI

struct SessionsSettings: View {
    @Bindable var store: AccountStore
    @State private var indexBytes: Int64 = 0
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
                    Text("Host terminal sessions")
                    Text(needsTmux ? "Needs tmux 3.4 or later: brew install tmux, then reopen Side A." : "Adds a line to ~/.zshrc.")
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
                            Task { await store.sessions.rebuildIndex(); indexBytes = store.sessions.indexBytes; rebuilding = false }
                        }
                    }
                } label: {
                    Text("Search index")
                    Text(rebuilding ? "Reading your conversations again…" : "\(indexBytes.formatted(.byteCount(style: .file))) on this Mac")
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
        .onAppear { indexBytes = store.sessions.indexBytes }
        .sheet(isPresented: $cleaning, onDismiss: { Task { await store.sessions.refresh() } }) { CleanupView(sessions: store.sessions) }
    }
}
