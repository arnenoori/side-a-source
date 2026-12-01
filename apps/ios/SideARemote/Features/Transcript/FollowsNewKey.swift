import SideAProtocol
import SwiftUI

extension SessionsStore {
    /// The live row a session went on as once its key changed (`/clear`, a resume, a Codex thread starting): as the Mac named
    /// it, or for a hosted session, the row under its hosted name, since a snapshot after a reconnect names nothing.
    func successor(of id: SessionKey, hosted: String?) -> SessionKey? {
        guard session(id) == nil else { return nil }
        if let next = replaced[id], session(next) != nil { return next }
        guard let hosted else { return nil }
        return sessions.first { $0.hosted == hosted && $0.id != id }?.id
    }
}

extension AppModel {
    /// What was typed, the Not-sent line and the tray's photos go with a session to its new key.
    func carryOver(_ old: SessionKey, to new: SessionKey) {
        guard old != new else { return }
        handDraft(of: old, to: self, as: new)
        if let unsent = transcripts.unsent.removeValue(forKey: old), transcripts.unsent[new] == nil { transcripts.unsent[new] = unsent }
        tools.attachments.move(old, to: new)
    }
}

/// A page open on a session whose key changed follows the session to its new key, rather than showing it ended and
/// offering to resume a conversation that is still running, and takes what was typed there along.
struct FollowsNewKey: ViewModifier {
    let sessionID: SessionKey
    let hosted: String?
    @Environment(AppModel.self) private var model
    @Environment(\.openSession) private var openSession

    func body(content: Content) -> some View {
        content.onChange(of: model.sessions.successor(of: sessionID, hosted: hosted), initial: true) { _, next in
            guard let next, let openSession else { return }
            model.carryOver(sessionID, to: next)
            openSession(.session(next, mac: model.macID))
        }
    }
}

extension View {
    func followsNewKey(_ sessionID: SessionKey, hosted: String?) -> some View {
        modifier(FollowsNewKey(sessionID: sessionID, hosted: hosted))
    }
}
