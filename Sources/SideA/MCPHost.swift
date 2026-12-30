import Foundation
import SideACore
import SideAProtocol
import SideARemoteKit

/// The four operations available to the MCP broker. A linked computer receives exactly the
/// same signed requests as Remote. An action needing the owner's confirmation stays with them.
@MainActor struct MCPHost {
    let projects: @MainActor () async throws -> [RemoteProject]
    let sessions: @MainActor () async throws -> SideAProtocol.SessionList
    let start: @MainActor (StartHosted, String) async throws -> String
    let send: @MainActor (SessionKey, RemoteReply, String) async throws -> ReplyResult

    static func local(_ store: AccountStore) -> MCPHost {
        MCPHost(projects: { await RemoteProjects.list(store.remote) }, sessions: {
            // The window and Remote may both be closed. A failed live read must never fall back
            // to a previous list: the next operation could be a message to one of those sessions.
            let sessions = store.sessions
            let owner = "mcp-" + UUID().uuidString
            sessions.retainLive(owner)
            defer { sessions.releaseLive(owner) }
            guard let fresh = await sessions.freshLive() else { throw ShellRefusal("Side A couldn't refresh the running sessions.") }
            sessions.applyLive(fresh)
            let rows = WireBuilders.Rows(store, finished: Set(store.island.ready.compactMap(\.finish.sessionID)))
            let live = fresh.map { WireBuilders.session($0, store: store, rows: rows) }
            let finished = store.island.ready.compactMap { WireBuilders.finished($0, island: store.island) }
            return SideAProtocol.SessionList(sessions: live, finished: finished, seq: 0)
        }, start: { start, key in
            guard !store.isDemo, ConfirmPolicy.start(start) == .unlock else { throw ShellRefusal("Start this session in Side A.") }
            return try await SessionCommands(store: store).start(start, key: "mcp-\(key)", origin: "mcp")
        }, send: { id, reply, key in
            let commands = SessionCommands(store: store)
            let matches = store.sessions.live.filter { WireBuilders.key($0) == id }
            guard !store.isDemo, matches.count == 1, let live = matches.first, live.hosted != nil,
                  let mode = commands.permissionMode(id), ConfirmPolicy.reply(reply, sessionMode: mode) == .unlock else {
                throw ShellRefusal("Check that session in Side A before sending a message.")
            }
            let message = SessionCommands.Message(text: reply.text, mode: reply.mode, turnID: reply.turnID, submit: reply.submit,
                                                  idempotencyKey: "mcp-\(key)", seen: reply.seen)
            return try await commands.reply(id, message)
        })
    }

    static func linked(_ peer: RemotePeer) -> MCPHost {
        MCPHost(projects: { try await peer.projects() }, sessions: {
            try await peer.client.sessions()
        }, start: { start, key in
            guard ConfirmPolicy.start(start) == .unlock else { throw ShellRefusal("Start this session in Side A.") }
            let signature = try peer.signature(.settings, subject: ConfirmMessage.subject(start: start), faceID: false)
            let hosted: HostedSession = try await peer.client.post("/v1/hosted", json: start, idempotencyKey: key, confirm: signature)
            return hosted.name
        }, send: { id, reply, key in
            guard IDs.safe(id) else { throw ShellRefusal("Choose a running session.") }
            let subject = try ConfirmMessage.subject(action: .reply, target: id, body: reply)
            let signature = try peer.signature(.action, subject: subject, faceID: false)
            return try await peer.client.post("/v1/sessions/\(RemoteClient.segment(id))/reply", json: reply, idempotencyKey: key, confirm: signature)
        })
    }
}
