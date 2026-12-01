import Foundation
import SideAProtocol

extension AppModel {
    /// A note joined to one still waiting replaces it on the Mac (one mail slot per session), so the waiting note's photos go
    /// again with it, ahead of what the composer's tray adds. A call's words bring no tray.
    func joinedPhotos(_ waiting: TranscriptStore.Outgoing, in session: SessionKey, from source: ReplySource) -> ReplyFlights.Photos {
        guard source == .composer else { return .taken(waiting.photos) }
        return .taken(tools.attachments.take(session, joining: waiting.id, earlier: waiting.photos))
    }
}
