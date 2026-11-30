import Foundation
import SideACore
import SideAProtocol

/// Calls (capability `call`, docs/remote/call.md). Starting one spends the Mac's OpenAI credit, so it is signed with the
/// unlock key over the session and the exact offer; everything after belongs to the device that started it. None of these
/// routes types into a session: what the call proposes reaches the agent only as the phone's own signed reply.
extension RemoteRoutes {
    static let callRoutes: [Route] = [
        Route("POST", "v1/sessions/{id}/call", startCall),
        Route("GET", "v1/sessions/{id}/call", readCall),
        Route("POST", "v1/sessions/{id}/call/{call}/lease", renewCall),
        Route("DELETE", "v1/sessions/{id}/call/{call}", endCall),
        Route("POST", "v1/sessions/{id}/call/{call}/proposals/{proposal}", answerProposal),
    ]

    @Sendable static func startCall(_ context: Context) async -> HTTPResponse {
        guard let ask = context.body(CallStart.self) else { return badJSON }
        let id = context.params["id"] ?? ""
        let subject: String
        do { subject = try ConfirmMessage.subject(callSession: id, offer: ask.sdp) } catch { return noSession }
        if let refused = await refusal(context, .call, subject: subject, needs: .unlock) { return refused }
        return await onMainAsync(context) { _ in
            switch await context.controller.calls.start(id, ask, device: context.device) {
            case .success(let call): json(201, call)
            case .failure(let failure): failure.response
            }
        }
    }

    @Sendable static func readCall(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? ""
        return await onMain(context) { _ in answered(context.controller.calls.readBack(id, device: context.device)) }
    }

    @Sendable static func renewCall(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? "", call = context.params["call"] ?? ""
        return await onMain(context) { _ in answered(context.controller.calls.renew(id, call, device: context.device)) }
    }

    @Sendable static func endCall(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? "", call = context.params["call"] ?? ""
        return await onMain(context) { _ in
            switch context.controller.calls.hangUp(id, call, device: context.device) {
            case .success: HTTPResponse(status: 204)
            case .failure(let failure): failure.response
            }
        }
    }

    @Sendable static func answerProposal(_ context: Context) async -> HTTPResponse {
        guard let ack = context.body(CallProposalAck.self) else { return badJSON }
        let id = context.params["id"] ?? "", call = context.params["call"] ?? "", proposal = context.params["proposal"] ?? ""
        return await onMain(context) { _ in answered(context.controller.calls.acknowledge(id, call, proposal, ack, device: context.device)) }
    }

    private static func answered<T: Encodable>(_ result: Result<T, CallFailure>) -> HTTPResponse {
        switch result {
        case .success(let value): json(200, value)
        case .failure(let failure): failure.response
        }
    }
}
