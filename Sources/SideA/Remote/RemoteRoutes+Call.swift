import Foundation
import SideACore
import SideAProtocol

/// Calls (capability `call`, docs/remote/call.md). Starting one spends the Mac's OpenAI credit, so it is signed with the
/// unlock key over the session and the exact offer; one that asks for the hands-free grant, with the confirm key over the
/// grant's own subject. Everything after belongs to the device that started it. None of these routes types into a session:
/// what the call proposes reaches the agent only as the phone's own signed reply.
extension RemoteRoutes {
    static let callRoutes: [Route] = [
        Route("POST", "v1/sessions/{id}/call", startCall),
        Route("GET", "v1/sessions/{id}/call", readCall),
        Route("POST", "v1/sessions/{id}/call/{call}/lease", renewCall),
        Route("DELETE", "v1/sessions/{id}/call/{call}", endCall),
        Route("POST", "v1/sessions/{id}/call/{call}/proposals/{proposal}", answerProposal),
        Route("DELETE", "v1/sessions/{id}/call/{call}/hands-free", stopHandsFree),
    ]

    @Sendable static func startCall(_ context: Context) async -> HTTPResponse {
        guard let ask = context.body(CallStart.self) else { return badJSON }
        let id = context.params["id"] ?? ""
        let handsFree = ask.handsFree == true
        let subject: String
        do { subject = try ConfirmMessage.subject(callSession: id, offer: ask.sdp, handsFree: handsFree) } catch { return noSession }
        if let refused = await refusal(context, .call, subject: subject, needs: handsFree ? .biometric : .unlock) { return refused }
        return await onMainAsync(context) { _ in
            switch await context.controller.calls.start(id, ask, device: context.device, handsFree: handsFree) {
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

    /// Turning the grant off only takes power away, so the pairing is enough, as for ending the call.
    @Sendable static func stopHandsFree(_ context: Context) async -> HTTPResponse {
        let id = context.params["id"] ?? "", call = context.params["call"] ?? ""
        return await onMain(context) { _ in answered(context.controller.calls.stopHandsFree(id, call, device: context.device)) }
    }

    /// A reply that names a call proposal (`RemoteReply.call`) proves with the unlock key what would otherwise take Face ID
    /// only while the call's broker holds that very proposal as one its grant covers, and only for what the grant lifts.
    /// Whether the call's grant stands in for the Face ID this reply needs. A reply naming a call is a reading of the
    /// session's mode for that call's grant, even where it needs no Face ID, so a mode that no longer runs without asking
    /// ends the grant here too.
    static func grantCovers(_ context: Context, _ reply: RemoteReply, session: String, mode: PermissionMode?, needs: ConfirmProof, key: String?) async -> Bool {
        guard reply.call != nil else { return false }
        let covered = await MainActor.run { () -> Bool in
            guard let store = context.controller.store else { return false }
            let planner = delivering(session, store: store)
            return context.controller.calls.grantCovers(reply, session: session, device: context.device, key: key, working: planner.working, agent: planner.agent)
        }
        return covered && needs == .biometric && ConfirmPolicy.reply(reply, sessionMode: mode, granted: true) == .unlock
    }

    /// The session as the reply's planner reads it (`SessionCommands.Target`): in a turn or not, and its agent. One it can't
    /// find counts as in a turn.
    @MainActor static func delivering(_ id: String, store: AccountStore) -> (working: Bool, agent: AgentProvider?) {
        let target = SessionCommands.Target(id, store: store)
        return (target.map { $0.state(store.island) == .working } ?? true, target?.live?.provider)
    }

    static let gateChanged = SessionCommands.Failure(status: 409, code: .gateChanged, message: "This session needs more now than when you sent this. Send it again.")

    /// A plan that delivers when it runs, not one already settled: refused, or queued for the turn's end.
    static func sends(_ plan: SessionCommands.Plan) -> Bool {
        switch plan {
        case .failed, .done: false
        default: true
        }
    }

    private static func answered<T: Encodable>(_ result: Result<T, CallFailure>) -> HTTPResponse {
        switch result {
        case .success(let value): json(200, value)
        case .failure(let failure): failure.response
        }
    }
}
