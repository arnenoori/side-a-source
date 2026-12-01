import SideAProtocol
import XCTest
@testable import SideARemote

/// Words taken back from the Mac with nowhere else to go (a note taken back to edit, an Interrupt and Send whose stop didn't
/// take) come back to the field even when it holds something already: ahead of it, never instead of it.
@MainActor
final class TakenBackWordsTests: XCTestCase {
    private func note(_ store: TranscriptStore, _ text: String = "Skip the docs") -> TranscriptStore.Outgoing {
        let turn = store.send(text, to: "s")
        store.mark(turn.id, in: "s", .note)
        return turn
    }

    func testANoteTakenBackJoinsWhatTheFieldHolds() {
        let store = TranscriptStore([:])
        let turn = note(store)
        store.drafts["s"] = "and run the tests"
        store.withdraw(turn.id, in: "s")
        XCTAssertEqual(store.drafts["s"], "Skip the docs\n\nand run the tests")
    }

    func testAMessageWhoseStopDidNotTakeComesBackAheadOfWhatWasTypedSince() {
        let store = TranscriptStore([:])
        let turn = store.send("Start over with the parser", to: "s")
        store.drafts["s"] = "typed while it stopped"
        store.withdraw(turn.id, in: "s")
        XCTAssertEqual(store.drafts["s"], "Start over with the parser\n\ntyped while it stopped")
    }

    func testAnEditThatCameTooLatePutsTheWordsInTheFieldAsItSays() {
        let store = TranscriptStore([:])
        let turn = note(store)
        store.drafts["s"] = "half a thought"
        store.editTooLate(turn.id, in: "s")
        XCTAssertEqual(store.drafts["s"], "Skip the docs\n\nhalf a thought")
        XCTAssertEqual(store.notices["s"], "Already sent. Your text is in the field as a new message.")
    }

    func testWordsTheFieldAlreadyHoldsAreNotAddedTwice() {
        let store = TranscriptStore([:])
        let turn = note(store)
        store.drafts["s"] = "Skip the docs"
        store.withdraw(turn.id, in: "s")
        XCTAssertEqual(store.drafts["s"], "Skip the docs")
        let again = note(store, "Skip the docs")
        store.drafts["s"] = "Skip the docs\n\nand more"
        store.withdraw(again.id, in: "s")
        XCTAssertEqual(store.drafts["s"], "Skip the docs\n\nand more")
    }

    func testAnEmptyFieldTakesTheWordsAsTheyWere() {
        let store = TranscriptStore([:])
        let turn = note(store)
        store.drafts["s"] = "  "
        store.withdraw(turn.id, in: "s")
        XCTAssertEqual(store.drafts["s"], "Skip the docs")
    }

    func testDeleteStillLeavesTheFieldAlone() {
        let store = TranscriptStore([:])
        let turn = note(store)
        store.drafts["s"] = "typed"
        store.withdraw(turn.id, in: "s", restoring: false)
        XCTAssertEqual(store.drafts["s"], "typed")
    }
}
