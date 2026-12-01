import SideAProtocol
import SwiftUI

/// The modes on the model chip's long press, each sent as soon as it's picked: for someone who moves between Plan and
/// Auto all day. A mode that lifts the agent's checks asks for Face ID as the sheet's Done does.
struct ModeQuickMenu: View {
    let session: RemoteSession
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions

    static func offers(_ session: RemoteSession) -> Bool {
        session.abilities.contains(.settingsMode) && !PermissionMode.offered(session.agent, current: nil).isEmpty
    }

    var body: some View {
        let current = model.tools.settings(of: session).mode ?? .default
        let offered = PermissionMode.offered(session.agent, current: current)
        // One change at a time: a second sent while the first runs would be dropped, so none can be picked until it lands.
        let busy = actions.isBusy("settings-\(session.id)")
        Picker("Mode", selection: Binding(get: { current }, set: { send($0, from: current) })) {
            ForEach(offered.filter { $0 != .bypassPermissions }, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        .disabled(busy)
        if offered.contains(.bypassPermissions) {
            Section {
                let bypassing = current == .bypassPermissions
                // Red and apart, with no symbol unless it's the one set: one pushed the title onto two lines.
                Button(role: .destructive) { send(.bypassPermissions, from: current) } label: {
                    if bypassing { Label(PermissionMode.bypassPermissions.title, systemImage: "checkmark") } else { Text(PermissionMode.bypassPermissions.title) }
                }
                .disabled(busy || bypassing)
            }
        }
    }

    private func send(_ mode: PermissionMode, from current: PermissionMode) {
        guard let change = LiveModelSheet.change(mode, from: current) else { return }
        actions.on(model).change(session, change, title: LiveModelSheet.title(change, model: nil))
    }
}

extension LiveModelSheet {
    /// A mode on its own, through the same single change as the sheet's Done. Nil when it's the one already set.
    static func change(_ mode: PermissionMode, from current: PermissionMode) -> SettingsChange? {
        change(from: (nil, nil), to: (nil, nil), picks: .init(mode: mode == current ? nil : mode))
    }
}
