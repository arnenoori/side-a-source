import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

/// A call's routes (capability `call`). Only the start is signed: it spends the Mac's OpenAI credit, so the unlock key
/// signs the session and this very offer. Face ID never asks, since starting a call sends nothing to the session.
extension MacTools {
    func startCall(_ session: SessionKey, offer: String, key: String) async throws -> CallStarted {
        let live = try connection()
        guard !needsKeys else { throw ToolError.pairAgain }
        let subject = try ConfirmMessage.subject(callSession: session, offer: offer)
        guard let confirm = await live.sign(.unlock, .call, subject, "Start a call") else { throw ToolError.locked }
        return try await signed {
            let client = try await client()
            return try await client.reaching { try await client.startCall(session, CallStart(sdp: offer), confirm: confirm, idempotencyKey: key) }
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
}
