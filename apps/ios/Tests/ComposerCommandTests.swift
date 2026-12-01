import XCTest
@testable import SideARemote

/// The Commands sheet puts its command at the front of the field, keeps what was typed, and leaves the caret after it.
@MainActor
final class ComposerCommandTests: XCTestCase {
    func testACommandInAnEmptyFieldLeavesTheCaretReadyForItsArguments() {
        let picked = ComposerCommand.put("/compact", before: "")
        XCTAssertEqual(picked.text, "/compact ")
        XCTAssertEqual(picked.caret, 9)
    }

    func testWhatWasTypedIsKeptAfterTheCommand() {
        let picked = ComposerCommand.put("/compact", before: "keep the test plan  ")
        XCTAssertEqual(picked.text, "/compact keep the test plan")
        XCTAssertEqual(picked.caret, 9, "after the command, not somewhere inside it")
    }

    func testACommandAlreadyLeadingTheFieldGivesWay() {
        XCTAssertEqual(ComposerCommand.put("/model", before: "/mo").text, "/model ")
        XCTAssertEqual(ComposerCommand.put("/effort", before: "/model high").text, "/effort high")
    }
}
