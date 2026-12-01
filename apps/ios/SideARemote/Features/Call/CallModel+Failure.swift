import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

extension CallModel {
    /// A call that ended for a reason of its own leaves a line in this phone's log (Share Logs), and one that never
    /// connected a line in the host's too, when it can be reached: where it stopped and a short code, nothing said.
    func noteEnd() {
        guard let end = state.end, let failure = end.failure(connected: connectedAt != nil) else { return }
        let what = connectedAt == nil ? "call couldn't start" : "call broke"
        RemoteLog.error(.app, "\(what) on \(sessionID.prefix(8)) at \(failure.stage.rawValue): \(failure.code ?? "unknown")")
        guard connectedAt == nil, let tools = model?.tools else { return }
        Task { [sessionID] in await tools.reportFailedCall(sessionID, failure) }
    }
}

extension MacTools {
    /// Best effort and once: the host may be the very thing out of reach.
    func reportFailedCall(_ session: SessionKey, _ failure: CallStartFailure) async {
        guard isLive, can(.callReport) else { return }
        do { try await client().reportCallFailure(session, failure) } catch {
            RemoteLog.log(.sync, "call failure not reported: \(KitLog.describe(error))")
        }
    }
}
