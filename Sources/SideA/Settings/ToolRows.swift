import AppKit
import SideACore
import SwiftUI

/// One row per tool Side A runs, all one height: the tool, its version, and where it is.
struct ToolRows: View {
    @Bindable var store: AccountStore
    /// What the bridge found, which is the install Side A runs. The demo's is made up, so it isn't compared.
    let overview: SetupOverview?

    @Environment(\.settingsPaneActive) private var paneActive

    var body: some View {
        let dependencies = store.dependencies
        let used = Set(store.config.accounts.map(\.provider))
        Group {
            row("Python", dependencies.python, path: dependencies.python.path.map(Self.short)) { pythonInstall }
            row("Claude Code", dependencies.claude, path: path(dependencies.claude, "claude"), counts: used.contains(.claude)) { install(.claude) }
            row("Codex CLI", dependencies.codex, path: path(dependencies.codex, "codex"), counts: used.contains(.codex)) { install(.codex) }
            row("tmux", dependencies.tmux, path: dependencies.tmux.path == DependencyCheck.bundledTmux ? "Included with Side A" : dependencies.tmux.path.map(Self.short),
                counts: false) {
                EmptyView()
            }
            if !store.checkingDependencies, [dependencies.python, dependencies.claude, dependencies.codex].contains(where: { $0.state != .ready }) {
                HStack {
                    Spacer()
                    Button("Check Again") { Task { await store.refreshDependencies() } }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard paneActive, [dependencies.python, dependencies.claude, dependencies.codex, dependencies.tmux].contains(where: { $0.state != .ready }) else { return }
            Task { await store.refreshDependencies() }
        }
    }

    /// `counts`: a tool missing here is one the sidebar's Terminal badge counts, so its row is marked.
    private func row(_ title: String, _ tool: Dependency, path: String?, counts: Bool = true, @ViewBuilder missing: () -> some View) -> some View {
        LabeledContent {
            if store.checkingDependencies {
                ProgressView().controlSize(.small)
            } else if tool.tooOldToHost {
                Label("\(tool.version ?? "") · needs 3.4", systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
            } else if tool.state == .ready {
                Text(tool.version ?? "Ready").monospacedDigit().foregroundStyle(.secondary)
            } else {
                missing()
            }
        } label: {
            Text(title)
            if counts && !store.checkingDependencies && (tool.state == .missing || tool.state == .incompatible) {
                Text("\(Text(Image(systemName: "exclamationmark.triangle.fill")).foregroundStyle(.yellow)) \(detail(tool, path: path))")
            } else {
                Text(detail(tool, path: path)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func detail(_ tool: Dependency, path: String?) -> String {
        switch tool.state {
        case .ready: path ?? "Installed"
        case .incompatible: tool.name == store.dependencies.python.name ? "Needs 3.9 or later" : path ?? "Needs an update"
        case .missing: "Not installed"
        case .checking: path ?? "Checking…"
        }
    }

    /// Where Claude Code or Codex is: the install the bridge runs, and the other one too when the app found a second.
    private func path(_ tool: Dependency, _ name: String) -> String? {
        let mine = tool.path.map(Self.short)
        guard !store.isDemo, let used = overview?.tools.first(where: { $0.name == name })?.path.map(Self.short) else { return mine }
        guard let mine, mine != used else { return used }
        return "\(used), used by Side A; also \(mine)"
    }

    private static func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    @ViewBuilder private func install(_ provider: AgentProvider) -> some View {
        if let url = provider.setupURL {
            Link(store.dependencies.agent(provider).state == .incompatible ? "Update ↗" : "Install ↗", destination: url)
        }
    }

    @ViewBuilder private var pythonInstall: some View {
        Button("Install Command Line Tools") { DependencyCheck.installCommandLineTools() }
        if let url = URL(string: "https://www.python.org/downloads/macos/") { Link("python.org ↗", destination: url) }
    }
}

extension Dependency {
    /// tmux older than 3.4, which hosting can't run on.
    var tooOldToHost: Bool {
        name == "tmux" && state == .ready && (version.map { $0.compare("3.4", options: .numeric) == .orderedAscending } ?? false)
    }
}
