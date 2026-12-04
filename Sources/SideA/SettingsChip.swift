import SideASessionKit
import SideACore
import SideAProtocol
import SwiftUI

/// A running session's model, effort and mode, each changed as it is picked, and how full its context is. The chips are
/// separate views, so the header's row can wrap between them. A chip that can't change now says why on hover; a session
/// whose settings Side A can't reach where it runs shows them as one fact, beside Continue in Side A where that helps.
struct SettingsChip: View {
    let model: SessionStore
    let live: LiveSession
    @State private var models: [ModelOption] = []
    @State private var continuing = false

    var body: some View {
        let row = WireBuilders.session(live, store: model.store, finished: [])
        let face = Self.face(live, row: row, reach: model.store.remote.typer.reach(live), hostable: model.store.hosted.available)
        Group {
            if face == .choices {
                choices(row)
            } else if let summary = Self.settings(row) {
                // No symbol, as the model chip has none: the facts read as the chips they stand for.
                LockedChip(name: "Settings", text: summary, reason: unreachable(row))
            }
            if face == .fact(continues: true) {
                continueChip
            }
            if let usage = Self.usage(row) {
                ChipLabel(symbol: "chart.pie", text: usage).accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private func choices(_ row: RemoteSession) -> some View {
        let key = WireBuilders.key(live)
        let changes = model.desk.settings
        let pending = changes.pending[key]
        let later = changes.waiting(key, turn: row.turnID)
        let settings = row.settings
        let modelID = pending?.model ?? settings?.model ?? row.model
        let effort = pending?.effort ?? settings?.effort ?? row.effort.map(Effort.init(rawValue:))
        let mode = pending?.mode ?? settings?.mode
        let listed = SessionOptions.models(models, current: settings?.model ?? row.model, agent: live.provider)
        let efforts = SessionOptions.efforts(live.provider, models: listed, model: modelID)
        if modelID != nil || row.abilities.contains(.settingsModel) {
            ModelMenu(models: listed, selection: modelID ?? "", standard: nil,
                      state: ChipState(note: later?.model.map { _ in Self.nextTurn }, locked: locked(row, .settingsModel),
                                       waiting: pending != nil, busy: pending?.model != nil)) { id in
                guard let option = listed.first(where: { $0.id == id }) else { return }
                send(SettingsChange(model: id, effort: SessionOptions.clamp(effort, to: option, agent: live.provider)), row)
            }
            // On one chip only: a modifier on the group would load once for each.
            .task(id: Self.changeable(row) ? key : nil) { await load(row) }
        }
        if effort != nil || (row.abilities.contains(.settingsEffort) && !efforts.isEmpty) {
            // Codex's levels come with its model list; until that's read there are none to offer.
            EffortMenu(efforts: efforts, selection: effort,
                       state: ChipState(note: later?.effort.map { _ in Self.nextTurn },
                                        locked: locked(row, .settingsEffort) ?? (efforts.isEmpty && !models.isEmpty ? Self.noEffort : nil),
                                        waiting: pending != nil || efforts.isEmpty, busy: pending?.effort != nil && pending?.model == nil)) { level in
                if let level { send(SettingsChange(effort: level), row) }
            }
        }
        if mode != nil || row.abilities.contains(.settingsMode) {
            ModeMenu(modes: SessionOptions.modes(live.provider, current: settings?.mode), selection: mode, agent: live.provider,
                     state: ChipState(note: later?.mode.map { _ in Self.nextTurn }, locked: locked(row, .settingsMode),
                                      waiting: pending != nil, busy: pending?.mode != nil)) { send(SettingsChange(mode: $0), row) }
        }
    }

    /// The move that lets a Claude session's settings change: out of the terminal it runs in, into Side A's.
    private var continueChip: some View {
        let refusal = HostedSessions.continueRefusal(live)
        let moving = model.desk.settings.continuing.contains(WireBuilders.key(live))
        let host = model.hostName(live) ?? "its terminal"
        return Group {
            if let refusal, !moving {
                LockedChip(name: "Continue in Side A", symbol: "arrow.right.circle", text: "Continue in Side A", reason: refusal)
            } else {
                Button { continuing = true } label: {
                    OptionChip(symbol: "arrow.right.circle", text: "Continue in Side A", menu: false, busy: moving)
                }
                .buttonStyle(.plain)
                .disabled(moving)
                .help("Quit it in \(host) and go on in Side A, where its model, effort and mode can change")
                .accessibilityHint("Quits it in \(host) and resumes it in Side A, where its settings can change.")
                .confirmationDialog("Continue in Side A?", isPresented: $continuing) {
                    Button("Continue") { model.continueInSideA(live) }
                } message: {
                    Text("It quits in \(host) and goes on in a new \(model.resumeTerminal.title) tab, from where it left off.")
                }
            }
        }
    }

    static let nextTurn = "from its next turn"
    static let noEffort = "This model takes no effort setting."

    /// "Opus 5.5 · High · Accept edits · 42% context · 2 running", the phone's words, leaving out what wasn't read.
    static func summary(_ row: RemoteSession) -> String? {
        let text = [settings(row), usage(row)].compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    /// "Opus 5.5 · High · Accept edits": what it runs with, as one fact where it can't be changed from here.
    static func settings(_ row: RemoteSession) -> String? {
        let settings = row.settings
        let parts: [String?] = [
            (settings?.model ?? row.model).map(ModelName.short),
            (settings?.effort ?? row.effort.map(Effort.init(rawValue:))).flatMap { $0 == .auto ? nil : $0.title },
            settings?.mode.flatMap { $0 == .default ? nil : $0.title },
        ]
        let text = parts.compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    /// "42% context · 2 running": what the chips beside it don't show, and nothing to change.
    static func usage(_ row: RemoteSession) -> String? {
        let parts = [row.contextPercent.map { "\(Int($0.rounded()))% context" }, row.backgroundTasks.flatMap { $0 > 0 ? "\($0) running" : nil }]
        let text = parts.compactMap { $0 }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    static func changeable(_ row: RemoteSession) -> Bool {
        !row.abilities.isDisjoint(with: [.settingsModel, .settingsEffort, .settingsMode, .settingsFast])
    }

    enum Face: Equatable {
        /// A chip for each setting, each changed as it is picked, or saying why not now (it's working, it's asking).
        case choices
        /// What it runs with as one fact, as nothing here can change it; beside Continue in Side A where that could.
        case fact(continues: Bool)
    }

    /// Choices where something can change its settings, now or once it's idle: Side A's terminal or the user's tmux
    /// for Claude, Codex's app server for Codex. Otherwise three chips would only ever be off.
    static func face(_ live: LiveSession, row: RemoteSession, reach: TerminalTyping.Reach?, hostable: Bool) -> Face {
        switch live.provider {
        case .claude:
            if live.hosted != nil || reach == .tmux { return .choices }
            return .fact(continues: hostable && (live.kind ?? "interactive") == "interactive")
        default:
            return changeable(row) ? .choices : .fact(continues: false)
        }
    }

    private func unreachable(_ row: RemoteSession) -> String {
        row.reason(.settingsModel) ?? SessionCommands.settingsRefusal(live, reach: model.store.remote.typer.reach(live))
    }

    /// Why the session can't take this change now; nil when it can.
    private func locked(_ row: RemoteSession, _ ability: SessionAbility) -> String? {
        guard !row.abilities.contains(ability) else { return nil }
        return row.reason(ability) ?? SessionCommands.settingsRefusal(live, reach: model.store.remote.typer.reach(live))
    }

    private func send(_ change: SettingsChange, _ row: RemoteSession) {
        model.changeSettings(live, change, turn: row.turnID)
    }

    /// The models to pick from: Codex's for the session's own home, from its app server; otherwise what New Session lists.
    private func load(_ row: RemoteSession) async {
        guard models.isEmpty, row.abilities.contains(.settingsModel) || row.abilities.contains(.settingsEffort) else { return }
        let commands = SessionCommands(store: model.store)
        if let list = try? await commands.models(live.provider, session: WireBuilders.key(live)) {
            models = list.models
        } else {
            models = await RemoteOptions.agents(model.store.remote)?.first { $0.agent == live.provider }?.models ?? []
        }
    }
}

/// A chip that shows, or opens a sheet, rather than choosing: the option chips' face, quieter.
struct ChipLabel: View {
    let symbol: String
    let text: String

    var body: some View {
        OptionChip(symbol: symbol, text: text, menu: false, quiet: true)
    }
}
