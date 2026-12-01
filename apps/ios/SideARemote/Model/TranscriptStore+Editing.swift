import SideAProtocol

extension TranscriptStore {
    /// The queued message in the field, and the draft it set aside meanwhile.
    struct Editing: Hashable {
        let reply: QueuedReply
        let draft: String
    }

    /// The field takes the queued message's words; the draft waits beside it until the edit is saved or cancelled.
    func edit(_ reply: QueuedReply, in session: SessionKey) {
        let draft = editing[session]?.draft ?? drafts[session] ?? ""
        editing[session] = Editing(reply: reply, draft: draft)
        drafts[session] = reply.text
    }

    func stopEditing(_ session: SessionKey) {
        guard let edit = editing.removeValue(forKey: session) else { return }
        drafts[session] = edit.draft
    }

    /// The drafts to keep across a relaunch: a session's own words, never a queued message's being edited, which Send
    /// would otherwise queue a second time.
    var keptDrafts: [SessionKey: String] { drafts.merging(editing.mapValues(\.draft)) { _, setAside in setAside } }
}
