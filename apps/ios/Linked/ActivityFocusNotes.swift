import CryptoKit
import Foundation
import SideAProtocol
import SideARemoteShared

/// A finished turn's words for the Live Activity, which a push names only by its tag. The Service Extension keeps them under
/// the tag this phone's push key makes of the session, so the card that changes as the notification lands can say which
/// session finished and what it did. Only for a Mac whose Live Activity is on: the app keeps that Mac's folder only then.
enum ActivityFocusNotes {
    static func note(_ payload: PushPayload, keychain: SharedKeychain = .shared, root: URL? = ActivityFocusCache.root()) {
        guard payload.kind == .finished, let session = payload.sid, let title = payload.title,
              let stored = keychain.data("pushKey.\(payload.mac)"), stored.count == 4 + 32 else { return }
        let key = PushKey(key: SymmetricKey(data: stored.dropFirst(4)), keyID: Data(stored.prefix(4)))
        let done = ActivityFocusCache.Done(mac: payload.mac, session: session, title: RequestText.visible(title),
                                           summary: payload.summary.map(RequestText.visible), finishedAt: Date(timeIntervalSince1970: payload.sent))
        ActivityFocusCache.write(done, tag: ActivityFocusTag.make(session: session, key: key), in: root)
        // The app prunes too, but may not be opened for days: a day unwritten is a day, either way.
        ActivityFocusCache.prune(now: .now, in: root)
    }
}
