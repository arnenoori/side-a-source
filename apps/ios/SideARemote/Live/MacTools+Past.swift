import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

extension MacTools {
    /// A pull to refresh: reads pins again on a connection that never dropped.
    func loadPast() async {
        guard !isDemo, can(.history), past.begin(again: true) else { return }
        await readPast()
    }

    /// A pin or a rename made on the Mac changes no row the phone already has, so each connection reads them once.
    func notePast(_ state: RemoteState) {
        guard state.epoch != nil else { return }
        past.note(state.sessions.values, live: state.connection.isLive)
        guard !isDemo, can(.history), past.begin(again: false) else { return }
        Task { await readPast() }
    }

    private func readPast() async {
        do {
            past.finish(try await history(archived: false, cursor: nil))
        } catch {
            past.finish(nil)
            RemoteLog.log(.sync, "history not read: \(MacTools.message(error))")
        }
    }
}
