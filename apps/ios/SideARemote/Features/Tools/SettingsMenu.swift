import SideAProtocol
import SideARemoteKit
import SwiftUI

struct LiveModelSheet: View {
    let session: RemoteSession
    let models: [ModelOption]
    @State private var modelID: String?
    @State private var effort: Effort?
    @State private var otherModelID: String?
    @State private var otherEffort: Effort?
    @State private var otherAccountID: String?
    private let was: (model: String?, effort: Effort?)
    private let wasDraft: HandoffDraft?
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    init(session: RemoteSession, models: [ModelOption], settings: SessionSettings, draft: HandoffDraft? = nil) {
        self.session = session
        self.models = models
        let id = models.first { $0.id == settings.model || $0.title == settings.model }?.id ?? settings.model
        was = (id, settings.effort)
        wasDraft = draft
        _modelID = State(initialValue: id)
        _effort = State(initialValue: settings.effort)
        _otherModelID = State(initialValue: draft?.modelID)
        _otherEffort = State(initialValue: draft?.effort)
        _otherAccountID = State(initialValue: draft?.accountID)
    }

    private var other: ModelEffortSheet.OtherAgent? {
        guard let options = model.tools.otherAgent(for: session) else { return nil }
        return .init(agent: options.agent, models: options.models,
                     accounts: model.accounts.accounts.filter { $0.provider == options.agent },
                     modelID: $otherModelID, effort: $otherEffort, accountID: $otherAccountID)
    }

    var body: some View {
        // No note why a setting is dimmed: it would only explain. Continue on iPhone, which makes it changeable, is in the
        // title's menu.
        ModelEffortSheet(models: models, modelID: $modelID, effort: $effort,
                         canChangeModel: session.abilities.contains(.settingsModel),
                         canChangeEffort: { session.abilities.contains(.settingsEffort) && $0.canChangeEffortMidSession != false },
                         other: other, mode: mode, fast: fast, edited: edited, apply: apply)
    }

    private var edited: Bool {
        modelID != was.model || effort != was.effort || otherModelID != wasDraft?.modelID || otherEffort != wasDraft?.effort
            || otherAccountID != wasDraft?.accountID
    }

    private var live: SessionSettings { model.tools.settings(of: model.sessions.session(session.id) ?? session) }

    /// Every mode the agent takes: one that lifts its checks asks for Face ID when Done sends it. A mode the host can't
    /// change now still shows, dimmed.
    private var mode: ModelEffortSheet.ModeRow? {
        let canChange = session.abilities.contains(.settingsMode)
        guard canChange || live.mode != nil else { return nil }
        let current = live.mode ?? .default
        return .init(offered: PermissionMode.offered(session.agent, current: current), current: current,
                     busy: actions.isBusy("settings-\(session.id)"), canChange: canChange)
    }

    /// Claude Code saves a fast toggle as the user's default, so the host offers it rarely; like the Mac's chip, it shows only
    /// when it does.
    private var fast: ModelEffortSheet.FastRow? {
        guard session.abilities.contains(.settingsFast) else { return nil }
        return .init(isOn: live.fast ?? false, busy: actions.isBusy("settings-\(session.id)"))
    }

    private func apply(_ picks: ModelEffortSheet.Picks) {
        let handsOff = other?.agent != nil && otherModelID != nil
        if let agent = other?.agent, let otherModelID {
            model.handoffs.move(session.id, .picked(HandoffDraft(agent: agent, modelID: otherModelID, effort: otherEffort, accountID: otherAccountID)))
        } else {
            model.handoffs.move(session.id, .dropped)
        }
        guard let change = Self.change(from: was, to: handsOff ? was : (modelID, effort), picks: picks) else { return }
        let picked = change.model != nil || change.effort != nil ? ModelOption.chipText(models.first { $0.id == modelID }, effort: effort) : nil
        actions.on(model).change(session, change, title: Self.title(change, model: picked))
    }

    /// Everything Done took, as one change: sent apart, the second would find the first still running and be dropped.
    /// Nil when nothing changed.
    static func change(from was: (model: String?, effort: Effort?), to now: (model: String?, effort: Effort?),
                       picks: ModelEffortSheet.Picks) -> SettingsChange? {
        let change = SettingsChange(model: now.model == was.model ? nil : now.model, effort: now.effort == was.effort ? nil : now.effort,
                                    mode: picks.mode, fast: picks.fast)
        return change == SettingsChange() ? nil : change
    }

    /// What Face ID's reason and a next-turn notice call the change: "Opus 5.5 · High, Plan".
    static func title(_ change: SettingsChange, model picked: String?) -> String {
        [picked, change.mode?.title, change.fast.map { $0 ? "fast mode" : "standard speed" }].compactMap { $0 }.joined(separator: ", ")
    }
}

private struct LiveModelSheetPresenter: ViewModifier {
    @Binding var isPresented: Bool
    let session: RemoteSession?
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            if let session {
                LiveModelSheet(session: session, models: model.tools.models(for: session), settings: model.tools.settings(of: session),
                               draft: model.handoffs[session.id])
            }
        }
    }
}

extension View {
    func liveModelSheet(isPresented: Binding<Bool>, session: RemoteSession?) -> some View {
        modifier(LiveModelSheetPresenter(isPresented: isPresented, session: session))
    }
}

extension PermissionMode {
    /// The one name the phone gives a mode wherever it shows or offers one: the model chip's long press, the model sheet,
    /// a session page's subtitle. The Mac's mode chip says the same words.
    var name: String {
        switch self {
        case .default: "Ask"
        case .bypassPermissions: "Bypass"
        default: title
        }
    }

    static func offered(_ agent: AgentProvider, current: PermissionMode?) -> [PermissionMode] {
        // An agent this build doesn't know is offered no mode: what each would let it do is unknown.
        let modes: [PermissionMode] = switch agent {
        case .claude: [.default, .acceptEdits, .plan, .auto, .bypassPermissions]
        case .codex: [.default, .plan]
        case .unknown: []
        }
        guard let current, !modes.contains(current) else { return modes }
        return modes + [current]
    }
}

extension SessionSettings {
    func merging(_ other: SessionSettings) -> SessionSettings {
        SessionSettings(model: other.model ?? model, effort: other.effort ?? effort, mode: other.mode ?? mode, fast: other.fast ?? fast)
    }

    func pending(over row: SessionSettings?) -> SessionSettings? {
        let left = SessionSettings(model: model == row?.model ? nil : model, effort: effort == row?.effort ? nil : effort,
                                   mode: mode == row?.mode ? nil : mode, fast: fast == row?.fast ? nil : fast)
        return left == SessionSettings() ? nil : left
    }
}

extension MacTools {
    /// The folders used last, newest first; one that was never used sorts after those that were.
    var recentProjects: [RemoteProject] { Array(projects.sorted { ($0.lastUsedAt ?? 0) > ($1.lastUsedAt ?? 0) }.prefix(5)) }

    func modelTitle(of session: RemoteSession) -> String {
        guard let id = settings(of: session).model else { return "Default" }
        return models(for: session).first { $0.id == id || $0.title == id }?.title ?? ModelName.short(id)
    }
}

enum ModelName {
    static func brief(_ name: String) -> String {
        let plain = name.split(whereSeparator: { "[(".contains($0) }).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? name
        let named = plain.contains("-") && plain == plain.lowercased() ? short(plain) : plain
        let title = named.hasPrefix("Claude ") ? String(named.dropFirst(7)) : named
        return title.hasPrefix("GPT") ? title : String(title.split(separator: " ").first ?? Substring(title))
    }

    static func short(_ id: String) -> String {
        if id.hasPrefix("gpt-") {
            let parts = id.dropFirst(4).split(separator: "-").map(String.init)
            return "GPT-" + (parts.first ?? "") + parts.dropFirst().map { " " + $0.capitalized }.joined()
        }
        let parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init).filter { $0.count < 8 }
        guard let name = parts.first else { return id }
        let version = parts.dropFirst().joined(separator: ".")
        return name.capitalized + (version.isEmpty ? "" : " " + version)
    }
}
