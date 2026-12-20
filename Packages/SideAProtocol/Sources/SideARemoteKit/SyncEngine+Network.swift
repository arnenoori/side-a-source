import Foundation
import SideAProtocol

extension SyncEngine {
    /// The network is back: the attempt it starts says Connecting, not the No Network the last one ended on, which would
    /// otherwise stay up until that attempt ends (a hello can take its whole timeout). Never restarts a terminal state.
    func networkReturned() {
        guard isRunningLifecycle else { return }
        if case .offline(_, _, .noNetwork) = stored.connection { set(.connecting) }
        Task { await self.reconnectNow(fromTerminal: false) }
    }
}
