import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// A call's routes (capability `call`). Only the start is signed: it spends the Mac's OpenAI credit, so the unlock key
/// signs the session and this very offer. Face ID asks only for the hands-free grant, which the start can carry.
extension MacTools {
    /// `handsFree`: the Face ID reason for the call's hands-free grant, when asking for one helps. Face ID declined, or a
    /// Mac without `call.handsFree`, starts it the plain way, where each instruction waits for Face ID.
    func startCall(_ session: SessionKey, offer: String, key: String, handsFree reason: String? = nil) async throws -> CallStarted {
        let live = try connection()
        guard !needsKeys else { throw ToolError.pairAgain }
        var ask = CallStart(sdp: offer)
        var confirm: String?
        if let reason, can(.callHandsFree) {
            confirm = await live.signAfresh(.call, try ConfirmMessage.subject(callSession: session, offer: offer, handsFree: true), reason)
            if confirm != nil { ask.handsFree = true }
        }
        if confirm == nil {
            let subject = try ConfirmMessage.subject(callSession: session, offer: offer)
            guard let unlocked = await live.sign(.unlock, .call, subject, "Start a call") else { throw ToolError.locked }
            confirm = unlocked
        }
        return try await signed { [ask, confirm] in
            let client = try await client()
            return try await client.reaching { try await client.startCall(session, ask, confirm: confirm, idempotencyKey: key) }
        }
    }

    func readCall(_ session: SessionKey) async throws -> CallUpdate {
        let client = try await client()
        return try await client.reaching { try await client.call(session) }
    }

    func renewCall(_ session: SessionKey, _ callID: String) async throws -> CallLease {
        try await client().renewCall(session, callID)
    }

    func endCall(_ session: SessionKey, _ callID: String, key: String) async throws {
        let client = try await client()
        try await client.reaching { try await client.endCall(session, callID, idempotencyKey: key) }
    }

    func answerProposal(_ session: SessionKey, _ callID: String, _ proposalID: String, _ ack: CallProposalAck, key: String) async throws -> CallUpdate {
        let client = try await client()
        return try await client.reaching { try await client.answerProposal(session, callID, proposalID, ack, idempotencyKey: key) }
    }

    func stopHandsFree(_ session: SessionKey, _ callID: String, key: String) async throws -> CallUpdate {
        let client = try await client()
        return try await client.reaching { try await client.stopHandsFree(session, callID, idempotencyKey: key) }
    }
}
