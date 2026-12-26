import Foundation
import os
import SideACore
import SideAProtocol

/// Comments made on a session's changes and not yet added to a message, kept across a quit as its draft is. One private
/// file under Side A's own folder, written as each comment is made or goes.
@MainActor
final class ReviewComments {
    static let file = "runtime/session-comments.json"

    struct Saved: Codable, Equatable {
        var comments: [DiffComment]
        var at: Double
    }

    private let url: URL
    private var saved: [SessionKey: Saved] = [:]

    init(root: URL) { url = root.appendingPathComponent(Self.file) }

    /// The comments worth bringing back, by session. One left as long as a draft may be is of changes long gone.
    func load(now: Double = Date().timeIntervalSince1970) -> [SessionKey: [DiffComment]] {
        saved = ((try? PrivateFile.read([SessionKey: Saved].self, from: url)) ?? [:]).filter { now - $0.value.at < SessionDrafts.kept }
        return saved.mapValues(\.comments)
    }

    func write(_ comments: [SessionKey: [DiffComment]], now: Double = Date().timeIntervalSince1970) {
        let kept = comments.filter { !$0.value.isEmpty }
        // One session's new comment must not make another's old ones young again.
        saved = kept.reduce(into: [:]) { result, item in
            let before = saved[item.key]
            result[item.key] = Saved(comments: item.value, at: before?.comments == item.value ? before?.at ?? now : now)
        }
        guard !saved.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        do { try PrivateFile.write(saved, to: url) } catch {
            Self.log.error("comments not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static let log = Logger(subsystem: Perf.subsystem, category: "sessions")
}

extension SessionStore {
    /// Why comments can't go into a session's message now. The message field makes way for a request, here or in its
    /// terminal, and isn't there for a session Side A can't reach: added then, they would be gone from the changes and
    /// nowhere to be seen.
    func commentsWait(_ id: String) -> String? {
        let target = ComposerTarget(id, store: store)
        if target.waitingRequest || target.live.flatMap(connection) != nil { return "Answer its request first" }
        return target.canReply ? nil : "Side A can’t send to this session"
    }

    /// The comments on a session's changes join whatever is typed to it, ready to send, and the cursor goes there.
    func addComments(toMessageOf id: SessionKey) {
        guard let comments = desk.comments[id], !comments.isEmpty, commentsWait(id) == nil else { return }
        let draft = drafts[id] ?? ""
        drafts[id] = (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : draft + "\n\n") + DiffReview.message(comments)
        desk.comments[id] = nil
        desk.composerFocus += 1
    }
}
