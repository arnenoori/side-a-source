import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// A Ghostty tab's prompt can't be read, so a reply typed there goes in after whatever it holds, and the agent gets both as
/// one prompt. The Mac still knows the reply it typed, so it names that prompt's row for it and the phone shows one row.
@MainActor @Test func aReplyTypedIntoAGhosttyTabAfterADraftIsNamedOnTheRowTheAgentGot() async throws {
    let store = AccountStore(demo: true, root: FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))"))
    let id = "s-ghostty-\(UUID().uuidString.prefix(8))"
    let object: [String: Any] = ["pid": 951, "id": id, "status": "idle", "agent": "claude", "cwd": "/tmp/app", "started": 1_700_000_000]
    store.sessions.live.append(try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object)))
    store.island.installed[.claude] = true
    store.remote.inbox.staged = []
    store.remote.typer.staged = [951: .ghostty]
    store.remote.confirmCheck = { _, _, _, _, _ in nil }

    let reply = "wait, just make it a script of its own and send me the link"
    let path = "v1/sessions/\(id)/reply"
    let request = HTTPRequest(method: "POST", target: "/" + path, path: path.split(separator: "/").map(String.init), query: [:],
                              headers: HTTPHeaders([("Idempotency-Key", "ghostty-1")]),
                              body: try JSONSerialization.data(withJSONObject: ["text": reply, "mode": "auto", "attachments": []]))
    let sent = await RemoteRoutes.route(request, RemoteServer.Caller(device: "d1", connection: 1), store.remote)
    let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
    #expect(sent.status == 200 && body["delivery"] as? String == "typed", "\(body)")
    #expect(store.remote.typer.typed.map(\.text) == [reply])

    let logged = TranscriptMessage(seq: 0, uuid: "u0", role: .user, at: Date().timeIntervalSince1970 + 1, text: "half a thought" + reply)
    #expect(SentReplies.shared.annotate([logged], conversation: id).first?.replyID == "ghostty-1")
}
