import Foundation
import SideACore
import SideAProtocol

extension SessionCommands {
    func turnDiff(_ id: String, turn: String) async throws(Failure) -> TurnDiff {
        guard let target = Target(id, store: store), let live = target.live else { throw .noSession }
        switch live.provider {
        case .claude: return try await claudeTurnDiff(live, key: target.key, turn: turn)
        case .codex:
            guard let diff = store.remote.codex.diff(live, turn: turn) else {
                throw Failure(status: 404, code: .turnNotFound, message: "Side A has no changes for that turn.")
            }
            return TurnDiff(sessionID: target.key, turnID: turn, files: diff.files, running: diff.running)
        case .antigravity, .custom, .unknown: throw Self.cannot("Open this session’s changes in its project folder.")
        }
    }

    func compact(_ id: String) async throws(Failure) {
        guard let live = Target(id, store: store)?.live else { throw .noSession }
        switch live.provider {
        case .claude: try await claudeCompact(live)
        case .codex:
            do throws(CodexTerminals.Failure) { try await store.remote.codex.compact(live) } catch { throw .codex(error) }
        case .antigravity, .custom, .unknown: throw Self.cannot("Compact this session from its agent’s CLI.")
        }
    }

    func review(_ id: String, _ request: ReviewRequest) async throws(Failure) {
        guard request.target == .uncommittedChanges else {
            throw Failure(status: 422, code: .invalidReview, message: "Side A reviews uncommitted changes only.")
        }
        guard let live = Target(id, store: store)?.live else { throw .noSession }
        switch live.provider {
        case .claude: try await claudeReview(live)
        case .codex:
            do throws(CodexTerminals.Failure) { try await store.remote.codex.review(live) } catch { throw .codex(error) }
        case .antigravity, .custom, .unknown: throw Self.cannot("Ask this agent to review changes in its own session.")
        }
    }

    nonisolated static func cannot(_ message: String) -> Failure {
        Failure(status: 409, code: .cannotDeliver, message: message, details: ["hint": "unsupported"])
    }
}

extension SessionCommands {
    nonisolated static func providerReplyRefusal(_ agent: AgentProvider, message: Message, state: RemoteDelivery.State) -> Failure? {
        switch agent {
        case .antigravity:
            if !message.images.isEmpty { return cannot("Send this reply without image attachments.") }
            if state == .working, message.mode == .followUp || message.submit == .queue {
                return cannot("Send the follow-up once Antigravity finishes its turn.")
            }
            return nil
        case .custom, .unknown:
            return cannot("Reply from the agent’s own session.")
        case .claude, .codex:
            return nil
        }
    }
}
