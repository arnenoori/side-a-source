import SideAProtocol
import XCTest
@testable import SideARemote

/// Editing a queued message puts its words in the field; the draft that was there waits for the edit to end, whichever
/// way the composer goes: leaving the session, or the app being killed.
@MainActor
final class QueuedEditTests: XCTestCase {
    func testEditingAQueuedMessageKeepsTheDraftThroughLeavingAndAKill() {
        let model = AppModel.demo()
        let session = DemoData.ID.ship
        model.transcripts.drafts[session] = "and then the docs"
        let queued = QueuedReply(id: "q1", text: "Run the full check")
        model.transcripts.edit(queued, in: session)
        XCTAssertEqual(model.transcripts.drafts[session], "Run the full check", "the field holds the queued words")

        // Leaving the session: a composer opened on it again is still editing, with the draft set aside.
        XCTAssertEqual(model.transcripts.editing[session]?.reply, queued)

        // Killed while editing: what's kept for next time is the draft, never the queued words to send twice.
        let cache = model.cache(finished: [:])
        XCTAssertEqual(cache.drafts?[session], "and then the docs")
        let relaunched = AppModel.demo()
        relaunched.transcripts.drafts[session] = nil
        relaunched.restore(cache)
        XCTAssertEqual(relaunched.transcripts.drafts[session], "and then the docs")
        XCTAssertNil(relaunched.transcripts.editing[session])

        // Editing another while one is open keeps the first draft; Cancel puts it back.
        model.transcripts.edit(QueuedReply(id: "q2", text: "Then open a pull request"), in: session)
        model.transcripts.stopEditing(session)
        XCTAssertEqual(model.transcripts.drafts[session], "and then the docs")
        XCTAssertNil(model.transcripts.editing[session])
    }

    /// A change the Mac refused opens the edit again on the new words while the message is still queued. If the turn took
    /// the message first, the new words come back as a new message: an edit of one that has gone could only fail again.
    func testAChangeTheMacRefusedOpensAgainOnlyWhileTheMessageIsQueued() {
        let model = AppModel.demo()
        let session = DemoData.ID.ship
        let queued = QueuedReply(id: "q1", text: "Run the full check")
        model.sessions.setQueued([queued], for: session)
        model.transcripts.drafts[session] = "and then the docs"
        // Saved: the edit closes and the draft comes back while the change goes to the Mac.
        model.transcripts.edit(queued, in: session)
        model.transcripts.stopEditing(session)
        XCTAssertTrue(model.rewordRefused(queued, to: "Run the full check twice", in: session))
        XCTAssertEqual(model.transcripts.editing[session], TranscriptStore.Editing(reply: queued, draft: "and then the docs"))
        XCTAssertEqual(model.transcripts.drafts[session], "Run the full check twice")

        model.transcripts.stopEditing(session)
        model.sessions.setQueued([], for: session)
        XCTAssertFalse(model.rewordRefused(queued, to: "Run the full check twice", in: session))
        XCTAssertNil(model.transcripts.editing[session], "no edit of a message that has left the queue")
        XCTAssertEqual(model.transcripts.drafts[session], "Run the full check twice\n\nand then the docs")
    }
}
