import Foundation
import SideAProtocol

extension RemoteClient {
    /// One line in the Mac's log for a call this phone couldn't start (capability `call.report`): 204, nothing else changes.
    public func reportCallFailure(_ session: SessionKey, _ failure: CallStartFailure,
                                  idempotencyKey: String = UUID().uuidString.lowercased()) async throws {
        var request = try await request("POST", CallRoute.failed(session), body: try Self.encoder.encode(failure), idempotencyKey: idempotencyKey)
        // Said on the way out of a call that failed, often because the Mac is out of reach: it gives up quickly.
        request.timeoutInterval = 10
        _ = try await send(request)
    }
}
