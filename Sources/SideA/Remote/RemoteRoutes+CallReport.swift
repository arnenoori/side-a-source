import Foundation
import SideACore
import SideAProtocol

/// A call the phone couldn't start never reaches the start route; this is how the Mac's log hears of it (capability
/// `call.report`). The pairing is enough: it writes one line and changes nothing.
extension RemoteRoutes {
    static let callReportRoutes: [Route] = [
        Route("POST", "v1/sessions/{id}/call/failed", callFailedOnPhone),
    ]

    @Sendable static func callFailedOnPhone(_ context: Context) async -> HTTPResponse {
        guard let failure = context.body(CallStartFailure.self) else { return badJSON }
        let id = context.params["id"] ?? ""
        return await onMain(context) { _ in
            context.controller.calls.noteFailedStart(id, failure, device: context.device)
            return HTTPResponse(status: 204)
        }
    }
}
