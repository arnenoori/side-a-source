import Foundation
import SideAProtocol

/// Calls (capability `call`, docs/remote/call.md). Every route but the start answers 403 `call_not_owner` to a device
/// other than the one that started the call.
extension RemoteClient {
    /// The Mac creates the Live session and attaches to its control socket before it answers: a round trip or two to OpenAI.
    public static let callWaits: TimeInterval = 45

    /// The phone's WebRTC offer, for OpenAI's answer. `confirm` signs `ConfirmPurpose.call` with the unlock key over
    /// `ConfirmMessage.subject(callSession:offer:)`, so the signature starts this offer and no other. 409 `call_busy`,
    /// 429 `call_limited`, 502 `call_key_refused` or `call_failed`, 503 `call_off`, 504 `call_unreachable`.
    public func startCall(_ session: SessionKey, _ start: CallStart, confirm: String?,
                          idempotencyKey: String = UUID().uuidString.lowercased()) async throws -> CallStarted {
        var request = try await request("POST", CallRoute.call(session), body: try Self.encoder.encode(start), idempotencyKey: idempotencyKey)
        if let confirm { request.setValue(confirm, forHTTPHeaderField: ConfirmSignature.header) }
        request.timeoutInterval = Self.callWaits
        return try JSONDecoder().decode(CallStarted.self, from: try await send(request).0)
    }

    /// The call on the session, or the last one that ended there: what a `call.update` lost while the events socket was
    /// down said. 404 `call_not_found`.
    public func call(_ session: SessionKey) async throws -> CallUpdate { try await get(CallRoute.call(session)) }

    /// A call whose lease isn't renewed in time ends (`leaseLapsed`).
    public func renewCall(_ session: SessionKey, _ callID: String) async throws -> CallLease {
        let request = try await request("POST", CallRoute.lease(session, callID), idempotencyKey: UUID().uuidString.lowercased())
        return try JSONDecoder().decode(CallLease.self, from: try await send(request).0)
    }

    /// Hangs up (204). The phone closes its own peer connection too; it never sends `session.close` itself.
    public func endCall(_ session: SessionKey, _ callID: String, idempotencyKey: String = UUID().uuidString.lowercased()) async throws {
        _ = try await send(try await request("DELETE", CallRoute.end(session, callID), idempotencyKey: idempotencyKey))
    }

    /// Ends the call's hands-free grant (capability `call.handsFree`): from now on each instruction waits for Face ID.
    public func stopHandsFree(_ session: SessionKey, _ callID: String, idempotencyKey: String = UUID().uuidString.lowercased()) async throws -> CallUpdate {
        let request = try await request("DELETE", CallRoute.handsFree(session, callID), idempotencyKey: idempotencyKey)
        return try JSONDecoder().decode(CallUpdate.self, from: try await send(request).0)
    }

    /// What this phone did with a proposal: sent, with the reply's key and delivery; discarded; or failed, with the reply
    /// route's error code. 409 `call_proposal_gone` when it isn't the one waiting any more: read the call back.
    public func answerProposal(_ session: SessionKey, _ callID: String, _ proposalID: String, _ ack: CallProposalAck,
                               idempotencyKey: String = UUID().uuidString.lowercased()) async throws -> CallUpdate {
        try await post(CallRoute.proposal(session, callID, proposalID), json: ack, idempotencyKey: idempotencyKey)
    }
}
