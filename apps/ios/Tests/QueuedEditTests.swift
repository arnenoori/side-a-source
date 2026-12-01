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
}
