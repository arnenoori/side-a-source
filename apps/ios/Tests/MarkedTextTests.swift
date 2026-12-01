import SwiftUI
import UIKit
import XCTest
@testable import SideARemote

/// Text still being composed (an input method's marked text) is the typist's until it is committed, but Send empties the
/// field all the same: the sent words never come back into it when the composition next changes.
@MainActor
final class MarkedTextTests: XCTestCase {
    private final class Model {
        var text = ""
        var selection = NSRange()
    }

    private func field(_ model: Model) throws -> (ComposerTextView, ComposerField.Coordinator, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.isHidden = false
        let view = ComposerTextView()
        window.addSubview(view)
        view.frame = CGRect(x: 0, y: 400, width: 402, height: 44)
        let coordinator = ComposerField.Coordinator(ComposerField(text: Binding { model.text } set: { model.text = $0 },
                                                                  selection: Binding { model.selection } set: { model.selection = $0 },
                                                                  isFocused: .constant(true), placeholder: ""))
        view.delegate = coordinator
        try XCTSkipUnless(view.becomeFirstResponder(), "no keyboard to compose with in this window")
        return (view, coordinator, window)
    }

    func testSendWhileComposingEmptiesTheFieldForGood() throws {
        let model = Model()
        let (view, coordinator, window) = try field(model)
        defer { window.isHidden = true }
        view.insertText("send this ")
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        try XCTSkipIf(view.markedTextRange == nil, "this keyboard doesn't compose")
        XCTAssertEqual(model.text, "send this か")

        model.text = ""
        coordinator.apply(text: model.text, selection: NSRange(), to: view)
        XCTAssertEqual(view.text, "")
        XCTAssertNil(view.markedTextRange)
        view.insertText("next")
        XCTAssertEqual(model.text, "next", "the sent words stay sent")
    }

    func testAComposerCaughtUpWithTheTypingLeavesTheCompositionAlone() throws {
        let model = Model()
        let (view, coordinator, window) = try field(model)
        defer { window.isHidden = true }
        view.insertText("draft ")
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        try XCTSkipIf(view.markedTextRange == nil, "this keyboard doesn't compose")
        coordinator.apply(text: model.text, selection: model.selection, to: view)
        XCTAssertNotNil(view.markedTextRange, "still the typist's")
        XCTAssertEqual(view.text, "draft か")
    }
}
