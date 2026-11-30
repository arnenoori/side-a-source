import Foundation
import SideAProtocol

extension SyncEngine {
    /// A page for a transcript feed. A Mac without `transcript.context` gets the plain newest page for an opening one, and the
    /// feed pages back for the prompts itself.
    func feedPage(_ session: SessionKey, _ page: RemoteClient.Page) async throws -> TranscriptPage {
        if case .opening = page, !state.macCan(.transcriptContext) { return try await client.transcript(session, .latest) }
        return try await client.transcript(session, page)
    }
}
