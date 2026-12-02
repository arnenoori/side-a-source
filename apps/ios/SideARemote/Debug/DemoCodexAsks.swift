#if DEBUG
import Foundation
import SideAProtocol

/// `--demo-codex-asks`: the demo's waiting sessions are Codex's and so are their approval and question, to look at both
/// cards and rows with the Blossom rather than the spark.
enum DemoCodexAsks {
    static func apply(to model: AppModel) {
        let asking = Set(model.requests.requests.values.compactMap(\.sessionID))
        model.sessions.replace(model.sessions.sessions.map { session in
            var session = session
            if asking.contains(session.id) {
                session.agent = .codex
                // Its own model too, so nothing on the page names Claude's.
                session.model = "gpt-5-codex"
                session.settings = SessionSettings(model: "gpt-6-sol", effort: .medium, mode: session.settings?.mode)
            }
            return session
        }, finished: [:])
        model.requests.replace(model.requests.requests.mapValues(codex))
    }

    private static func codex(_ request: RemoteRequest) -> RemoteRequest {
        RemoteRequest(id: request.id, sessionID: request.sessionID, agent: .codex, tool: request.tool, action: request.action,
                      headline: request.headline, detail: request.detail, reason: request.reason, risk: request.risk,
                      riskReason: request.riskReason, suggestions: request.suggestions, answers: request.answers, title: request.title,
                      project: request.project, accountName: request.accountName, headless: request.headless, arrivedAt: request.arrivedAt,
                      handBackAt: request.handBackAt, truncated: request.truncated, gate: request.gate, modes: request.modes)
    }
}
#endif
