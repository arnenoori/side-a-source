import Foundation
import SideAProtocol

/// An events socket on its way up, with its own hello behind it.
struct Dialed {
    let socket: any SocketConnection
    let hello: Task<Void, Error>
}

extension SyncEngine {
    /// The events socket, opened beside `GET /v1/hello` instead of after it: a round trip less on every open and reconnect.
    /// The hello over HTTP still decides, and nothing is read from the socket before it has. Not while the last answer was
    /// that there is nothing to connect to, or that the Mac is stuck: those ask again every few seconds.
    func dialEarly() async -> Dialed? {
        guard !stored.connection.isTerminal, stored.stall == nil else { return nil }
        return try? await dial()
    }

    func dial() async throws -> Dialed {
        let socket = try await client.socket("/v1/ws/events")
        let hello = SocketMessage.text(Self.text(.hello(epoch: stored.epoch, lastSeq: stored.epoch == nil ? nil : stored.seq,
                                                        capabilities: info.capabilities)))
        return Dialed(socket: socket, hello: Task { try await socket.send(hello) })
    }

    /// A page for a transcript feed. A Mac without `transcript.context` gets the plain newest page for an opening one, and the
    /// feed pages back for the prompts itself.
    func feedPage(_ session: SessionKey, _ page: RemoteClient.Page) async throws -> TranscriptPage {
        if case .opening = page, !state.macCan(.transcriptContext) { return try await client.transcript(session, .latest) }
        return try await client.transcript(session, page)
    }
}
