import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

/// A handoff whose new session ends before it starts gives its message back to the session it left, and loses neither
/// that message nor what was typed there since.
@MainActor
final class StartEndedTests: XCTestCase {
    private func handedOff(_ model: AppModel, _ message: String) {
        model.handoffs.move("a", .picked(HandoffDraft(agent: .codex)))
        model.handoffs.move("a", .send(message: message))
        model.handoffs.move("a", .started(name: "sa-new"))
    }

    func testTheMessageComesBackAheadOfWhatWasTypedSince() {
        let model = AppModel.unpaired()
        handedOff(model, "carry on with the migration")
        model.transcripts.drafts["a"] = "and check the logs"
        model.startEnded("sa-new", giveBackTo: "a")
        XCTAssertEqual(model.transcripts.drafts["a"], "carry on with the migration\n\nand check the logs")
        XCTAssertEqual(model.transcripts.notices["a"], "It ended before it took this.")
    }

    func testAnEmptyFieldTakesTheMessageAsItWas() {
        let model = AppModel.unpaired()
        handedOff(model, "carry on with the migration")
        model.startEnded("sa-new", giveBackTo: "a")
        XCTAssertEqual(model.transcripts.drafts["a"], "carry on with the migration")
    }

    func testAFieldThatStillHoldsTheMessageIsLeftAsItIs() {
        let model = AppModel.unpaired()
        handedOff(model, "carry on with the migration")
        model.transcripts.drafts["a"] = "carry on with the migration"
        model.startEnded("sa-new", giveBackTo: "a")
        XCTAssertEqual(model.transcripts.drafts["a"], "carry on with the migration")
    }

    /// Resume's first prompt comes back on the Not-sent line, whose Retry sends it, and leaves what is typed alone.
    func testAResumedPromptKeepsItsNotSentLineAndTheTypedWords() {
        let model = AppModel.unpaired()
        model.transcripts.started("sa-new", prompt: "pick up where we left off", at: .now)
        model.transcripts.drafts["a"] = "something else"
        model.startEnded("sa-new", giveBackTo: "a")
        XCTAssertEqual(model.transcripts.unsent["a"]?.text, "pick up where we left off")
        XCTAssertEqual(model.transcripts.drafts["a"], "something else")
    }
}
