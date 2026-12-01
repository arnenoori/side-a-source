import Foundation
import SideACore
import SideAProtocol

extension RemoteEvents {
    /// The Live Activity's focus from the rows just built and the island's finished turns. A snoozed session never takes
    /// it, and a finished turn only while its session is still listed, since Reply opens that session.
    func activityFocus(_ sessions: [RemoteSession], store: AccountStore, now: Date = Date()) -> ActivityFocusPicker.Focus? {
        let snoozes = store.remote.snoozes
        let listed = Set(sessions.map(\.id))
        let working = sessions.filter { $0.status == .working && !snoozes.quiets($0.id, now: now) }
            .map { ActivityFocusPicker.Working(id: $0.id, since: $0.statusAt) }
        let finished = store.island.ready.compactMap { row in row.finish.sessionID.map { ActivityFocusPicker.Finished(id: $0, at: row.at.timeIntervalSince1970) } }
            .filter { listed.contains($0.id) && !snoozes.quiets($0.id, now: now) }
        return focusPicker.pick(working: working, finished: finished, now: now.timeIntervalSince1970)
    }
}
