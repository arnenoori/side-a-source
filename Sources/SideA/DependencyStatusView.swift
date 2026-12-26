import SwiftUI
import SideACore

struct DependencyStatusView: View {
    @Bindable var store: AccountStore
    let provider: AgentProvider
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if compact && store.dependencies.ready(for: provider) && !store.checkingDependencies {
                Label("\(provider.cliName) is ready", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                row(store.dependencies.python, url: URL(string: "https://www.python.org/downloads/macos/")!)
                if let url = provider.setupURL { row(store.dependencies.agent(provider), url: url) }
                if !compact && store.dependencies.tmux.state == .ready { tmuxRow(store.dependencies.tmux) }
                if !store.dependencies.ready(for: provider) {
                    Button(store.checkingDependencies ? "Checking…" : "Check again") { Task { await store.refreshDependencies() } }
                        .disabled(store.checkingDependencies).font(.system(size: 12))
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.refreshDependencies() }
        }
    }
    private func row(_ dependency: Dependency, url: URL) -> some View {
        HStack(spacing: 8) {
            Image(systemName: dependency.state == .ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(dependency.state == .ready ? .secondary : Color.deckOrange)
            Text(dependency.name)
            Spacer()
            if store.checkingDependencies { ProgressView().controlSize(.mini) }
            else if dependency.state == .ready { Text(dependency.version ?? "Ready").foregroundStyle(.secondary) }
            else if dependency.name == store.dependencies.python.name {
                Button("Install Command Line Tools") { DependencyCheck.installCommandLineTools() }
                    .help("Opens Apple's installer. Python 3.9 or later comes with it.")
                Link("python.org ↗", destination: url)
            }
            else { Link(dependency.state == .incompatible ? "Update ↗" : "Install ↗", destination: url) }
        }.font(.system(size: 12))
    }
    private func tmuxRow(_ tmux: Dependency) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
            Text("tmux")
            Spacer()
            Text(tmux.path == DependencyCheck.bundledTmux ? "Included" : tmux.version ?? "Ready").foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
        .help("Keeps hosted sessions running after their tab closes.")
    }
}

extension AccountStore {
    /// No Python answers, which takes everything with it: no account is found, no limit read. False until the first look.
    var needsPython: Bool { [.missing, .incompatible].contains(dependencies.python.state) }
}

/// The menu's line while there is no Python. It looks again every few seconds while it shows, so the accounts are there soon
/// after Apple's installer is done.
struct CommandLineToolsRow: View {
    @Bindable var store: AccountStore
    @State private var installing = false
    /// Apple's installer refuses when its tools are there already, whatever the age of the Python in them.
    private var tooOld: Bool { store.dependencies.python.state == .incompatible }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(tooOld ? "Side A needs Python 3.9 or later." : installing ? "Follow Apple's installer. Your accounts appear when it's done."
                : "Side A needs Apple's Command Line Tools.")
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if tooOld {
                if let url = URL(string: "https://www.python.org/downloads/macos/") { Link("Get Python", destination: url).buttonStyle(.bordered).controlSize(.small) }
            } else {
                Button(installing ? "Open Again" : "Install") {
                    installing = true
                    if !store.isDemo { DependencyCheck.installCommandLineTools() }
                }
                .controlSize(.small)
            }
        }
        .task {
            while !Task.isCancelled, store.needsPython, !store.isDemo {
                await store.refreshDependencies()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

struct UsagePreference: View {
    @Bindable var analytics: AppAnalytics
    var body: some View {
        Toggle(isOn: Binding(get: { analytics.enabled }, set: { analytics.setEnabled($0) })) {
            Text("Share anonymous usage")
            Text("Counts only. No accounts or code.")
        }
    }
}
