import XCTest
@testable import SideARemote

/// The session composer's trailing edge: the mic wherever a dictation can start, beside the round button, in one place
/// whatever the field holds.
@MainActor
final class ComposerTrailingTests: XCTestCase {
    private func edge(text: Bool, editing: Bool = false, running: Bool = false, disabled: Bool = false) -> ComposerTrailing {
        ComposerTrailing.of(hasText: text, editing: editing, canInterrupt: running, disabled: disabled)
    }

    func testAPhotoThatDidNotUploadHoldsSendUntilRetriedOrRemoved() throws {
        let attachments = ComposerAttachments()
        XCTAssertFalse(ComposerTrailing.holds(attachments.gate("s")))
        let id = try XCTUnwrap(attachments.reserve(preview: UIImage(), in: "s"))
        XCTAssertTrue(ComposerTrailing.holds(attachments.gate("s")), "one on its way")
        attachments.fail(id, "The photo couldn't be loaded.", in: "s")
        XCTAssertTrue(ComposerTrailing.holds(attachments.gate("s")), "one that didn't upload, until its tile says")
        attachments.remove(id, from: "s")
        XCTAssertFalse(ComposerTrailing.holds(attachments.gate("s")))
    }

    func testTheMicIsThereWhateverTheFieldHolds() {
        for running in [false, true] {
            for editing in [false, true] {
                for text in [false, true] {
                    let edge = edge(text: text, editing: editing, running: running)
                    XCTAssertTrue(edge.offersMic, "text \(text), editing \(editing), running \(running)")
                    XCTAssertTrue(edge.micBeside, "beside the round button, text \(text), editing \(editing), running \(running)")
                }
            }
        }
    }

    /// Mic beside Send, as Messages has it, between turns and during one, where Send waits for the turn to end. With
    /// nothing to send, the mic alone, or beside the agent's Stop while a turn runs.
    func testWithWordsInTheFieldTheMicSitsBesideSend() {
        XCTAssertEqual(edge(text: false), ComposerTrailing(round: nil, micBeside: true, disabled: false), "no greyed Send")
        XCTAssertEqual(edge(text: true), ComposerTrailing(round: .send, micBeside: true, disabled: false))
        XCTAssertEqual(edge(text: true, running: true), ComposerTrailing(round: .send, micBeside: true, disabled: false))
        XCTAssertEqual(edge(text: false, running: true), ComposerTrailing(round: .stop, micBeside: true, disabled: false))
    }

    /// The first letter, typed or dictated, moves nothing: the mic is beside Send's place, kept empty until there is
    /// something to send.
    func testTheFirstLetterMovesNothing() {
        let empty = edge(text: false), typed = edge(text: true)
        XCTAssertNil(empty.round)
        XCTAssertEqual(typed.round, .send)
        XCTAssertEqual(empty.micBeside, typed.micBeside)
    }

    func testAComposerThatIsOffOffersNothing() {
        XCTAssertFalse(edge(text: false, disabled: true).offersMic)
        XCTAssertFalse(edge(text: false, running: true, disabled: true).offersMic)
    }
}
