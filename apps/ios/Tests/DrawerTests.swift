import Photos
import SwiftUI
import UIKit
import XCTest
@testable import SideARemote
import SideAProtocol

@MainActor
final class DrawerLogicTests: XCTestCase {
    func testAnImageOnlyClipboardAttachesAndTextStaysText() {
        XCTAssertEqual(PasteDecision.decide(hasText: false, hasImage: true, room: 3), .image)
        XCTAssertEqual(PasteDecision.decide(hasText: true, hasImage: false, room: 3), .text)
        XCTAssertEqual(PasteDecision.decide(hasText: false, hasImage: false, room: 3), .text)
    }

    func testAMixedClipboardPastesAsText() {
        XCTAssertEqual(PasteDecision.decide(hasText: true, hasImage: true, room: 3), .text)
    }

    func testAFullTrayLeavesThePasteToTheField() {
        XCTAssertEqual(PasteDecision.decide(hasText: false, hasImage: true, room: 0), .text)
    }

    func testAnItemIsJudgedByTheTypesItIsOfferedAs() {
        XCTAssertEqual(PasteDecision.decide(types: ["public.png", "public.tiff"], room: 2), .image)
        XCTAssertEqual(PasteDecision.decide(types: ["public.utf8-plain-text", "public.png"], room: 2), .text)
        XCTAssertEqual(PasteDecision.decide(types: ["public.url", "public.jpeg"], room: 2), .text)
        XCTAssertEqual(PasteDecision.decide(types: ["not.a.type"], room: 2), .text)
    }

    func testOnlyAWholeLibraryListsRecentsAndALimitedOneLeavesThemToTheSystemsPicker() {
        XCTAssertTrue(PhotoAccess.full.canListRecents)
        XCTAssertFalse(PhotoAccess.limited.canListRecents)
        XCTAssertFalse(PhotoAccess.notDetermined.canListRecents)
        XCTAssertFalse(PhotoAccess.denied.canListRecents)
    }

    func testTheSystemAlertIsAskedForOnlyOnceAndOnlyWhenOpened() {
        XCTAssertTrue(PhotoAccess.notDetermined.asksOnOpen)
        for state in [PhotoAccess.full, .limited, .denied] { XCTAssertFalse(state.asksOnOpen) }
    }

    func testTheMenuOffersWhatCanBeAttachedAndAlwaysTheOptions() {
        let all = AttachRows.make(canUpload: true, room: 4, hasCamera: true, clipboardHasImage: true)
        XCTAssertEqual(all, AttachRows(camera: true, photos: true, files: true, paste: true))
        XCTAssertEqual(all.count, 4)
        let none = AttachRows.make(canUpload: false, room: 4, hasCamera: true, clipboardHasImage: true)
        XCTAssertFalse(none.attaches)
        XCTAssertEqual(none.count, 0)
        XCTAssertFalse(AttachRows.make(canUpload: true, room: 0, hasCamera: true, clipboardHasImage: false).attaches)
        XCTAssertFalse(AttachRows.make(canUpload: true, room: 2, hasCamera: false, clipboardHasImage: false).camera)
    }
}

@MainActor
final class CameraLogicTests: XCTestCase {
    func testTheCameraTileDoesWhatThePermissionAllows() {
        let notYet = CameraAccess(.notDetermined, hasCamera: true)
        XCTAssertTrue(notYet.asksOnTap)
        XCTAssertFalse(notYet.showsPreview)
        let allowed = CameraAccess(.authorized, hasCamera: true)
        XCTAssertTrue(allowed.showsPreview)
        XCTAssertTrue(allowed.opensCamera)
        let refused = CameraAccess(.denied, hasCamera: true)
        XCTAssertFalse(refused.showsPreview)
        XCTAssertTrue(refused.opensCamera, "the full camera path says what to do about a refusal")
        XCTAssertEqual(CameraAccess(.restricted, hasCamera: true), .denied)
        let none = CameraAccess(.authorized, hasCamera: false)
        XCTAssertEqual(none, .unavailable)
        XCTAssertFalse(none.showsPreview)
        XCTAssertFalse(none.opensCamera)
    }

    func testThePreviewIsUprightForHowTheInterfaceIsHeld() {
        XCTAssertEqual(CameraAccess.previewAngle(for: .portrait), 90)
        XCTAssertEqual(CameraAccess.previewAngle(for: .landscapeRight), 0)
        XCTAssertEqual(CameraAccess.previewAngle(for: .landscapeLeft), 180)
        XCTAssertEqual(CameraAccess.previewAngle(for: .portraitUpsideDown), 270)
    }
}

@MainActor
final class DrawerAttachmentTests: XCTestCase {
    private func image() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { UIColor.red.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
    }

    func testAReservedPhotoShowsAtOnceAndHoldsTheReplyUntilItsBytesArrive() async throws {
        let attachments = ComposerAttachments()
        let id = try XCTUnwrap(attachments.reserve(preview: image(), in: "s1"))
        XCTAssertEqual(attachments.items("s1").count, 1)
        XCTAssertTrue(attachments.isUploading("s1"))
        attachments.supply(id, try XCTUnwrap(image().pngData()), in: "s1")
        for _ in 0..<100 {
            if case .ready = attachments.items("s1").first?.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .ready = attachments.items("s1").first?.state else { return XCTFail("never became ready") }
        XCTAssertEqual(attachments.take("s1").count, 1)
    }

    func testAPhotoThatCouldntBeLoadedFailsInsteadOfWaitingForever() {
        let attachments = ComposerAttachments()
        let id = attachments.reserve(preview: image(), in: "s1")!
        attachments.supply(id, nil, in: "s1")
        guard case .failed = attachments.items("s1").first?.state else { return XCTFail("expected a failure") }
        XCTAssertFalse(attachments.isUploading("s1"))
        attachments.retry(id, in: "s1")
        XCTAssertTrue(attachments.items("s1").isEmpty)
    }

    func testRetryOnAPhotoThatNeverLoadedFetchesItAgain() async throws {
        let attachments = ComposerAttachments()
        let bytes = try XCTUnwrap(image().pngData())
        var fetched = 0
        let id = try XCTUnwrap(attachments.reserve(preview: image(), in: "s1", refetch: { fetched += 1; return bytes }))
        attachments.supply(id, nil, in: "s1")
        guard case .failed = attachments.items("s1").first?.state else { return XCTFail("expected a failure") }
        attachments.retry(id, in: "s1")
        for _ in 0..<100 {
            if case .ready = attachments.items("s1").first?.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(fetched, 1)
        guard case .ready = attachments.items("s1").first?.state else { return XCTFail("never became ready") }
    }

    func testTheTrayStopsTakingReservationsAtTheLimit() {
        let attachments = ComposerAttachments()
        for _ in 0..<ComposerAttachments.limit { XCTAssertNotNil(attachments.reserve(preview: image(), in: "s1")) }
        XCTAssertNil(attachments.reserve(preview: image(), in: "s1"))
        XCTAssertEqual(attachments.room("s1"), 0)
    }

    func testRemovingAReservedPhotoBeforeItsBytesArriveLeavesNothingBehind() async throws {
        let attachments = ComposerAttachments()
        let id = attachments.reserve(preview: image(), in: "s1")!
        attachments.remove(id, from: "s1")
        attachments.supply(id, try XCTUnwrap(image().pngData()), in: "s1")
        // swiftlint:disable:next sleep_literal_in_tests -- proving a removed reservation stays gone when its bytes arrive: there is no event for "nothing happened"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(attachments.items("s1").isEmpty)
    }
}

@MainActor
final class ComposerFieldTests: XCTestCase {
    func testEditingTurnedOffWithTheKeyboardUpWaitsForTheUpdateToEnd() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.isHidden = false
        defer { window.isHidden = true }
        let view = ComposerTextView()
        window.addSubview(view)
        view.frame = CGRect(x: 0, y: 400, width: 402, height: 44)
        try XCTSkipUnless(view.becomeFirstResponder(), "no keyboard to hold in this window")
        let coordinator = ComposerField.Coordinator(ComposerField(text: .constant(""), selection: .constant(NSRange()), isFocused: .constant(true),
                                                                  placeholder: ""))

        coordinator.syncEditable(false, of: view)
        XCTAssertTrue(view.isFirstResponder, "not resigned inside the update that asked")
        XCTAssertTrue(view.isEditable)
        try await eventually("resigned, then not editable") { !view.isFirstResponder && !view.isEditable }

        coordinator.syncEditable(true, of: view)
        XCTAssertTrue(view.isEditable, "on is at once")
    }

    func testEditingTurnedBackOnBeforeTheUpdateEndsKeepsTheKeyboard() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.isHidden = false
        defer { window.isHidden = true }
        let view = ComposerTextView()
        window.addSubview(view)
        try XCTSkipUnless(view.becomeFirstResponder(), "no keyboard to hold in this window")
        let coordinator = ComposerField.Coordinator(ComposerField(text: .constant(""), selection: .constant(NSRange()), isFocused: .constant(true),
                                                                  placeholder: ""))

        coordinator.syncEditable(false, of: view)
        coordinator.syncEditable(true, of: view)
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(view.isFirstResponder)
        XCTAssertTrue(view.isEditable)
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    /// Never the general pasteboard: on a simulator it syncs to the Mac's clipboard.
    private func field(board: UIPasteboard, room: Int) -> (ComposerTextView, () -> Int) {
        let view = ComposerTextView()
        view.pasteboard = board
        view.pasteRoom = { room }
        var pasted = 0
        view.onPasteImage = { _ in pasted += 1 }
        return (view, { pasted })
    }

    private func board() throws -> UIPasteboard {
        let board = try XCTUnwrap(UIPasteboard(name: UIPasteboard.Name("sidea-field-\(UUID().uuidString)"), create: true))
        board.items = []
        return board
    }

    private func picture() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { UIColor.blue.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
    }

    func testPastingAPictureAttachesItAndTextStaysText() throws {
        let clipboard = try board()
        let (view, pasted) = field(board: clipboard, room: 2)
        clipboard.image = picture()
        XCTAssertTrue(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        view.paste(nil)
        XCTAssertEqual(pasted(), 1)

        clipboard.string = "hello"
        view.paste(nil)
        XCTAssertEqual(pasted(), 1, "text is the field's own paste")
    }

    func testAFullTrayLeavesThePasteToTheField() throws {
        let clipboard = try board()
        let (view, pasted) = field(board: clipboard, room: 0)
        clipboard.image = picture()
        view.paste(nil)
        XCTAssertEqual(pasted(), 0)
    }

    func testTintingACommandChangesOnlyItsColourAndLeavesTheCaretAndWhatIsTypedNextPlain() {
        let view = ComposerTextView()
        view.text = "/review now"
        view.selectedRange = NSRange(location: 4, length: 0)
        view.restyle([NSRange(location: 0, length: 7)], tint: .red)
        XCTAssertEqual(view.text, "/review now", "the text is the plain text that is sent")
        XCTAssertEqual(view.selectedRange, NSRange(location: 4, length: 0))
        let tinted = view.textStorage.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? UIColor
        let plain = view.textStorage.attribute(.foregroundColor, at: 9, effectiveRange: nil) as? UIColor
        XCTAssertEqual(tinted, .red)
        XCTAssertEqual(plain, .label)
        XCTAssertEqual(view.typingAttributes[.foregroundColor] as? UIColor, .label)
        let tintedFont = view.textStorage.attribute(.font, at: 2, effectiveRange: nil) as? UIFont
        let plainFont = view.textStorage.attribute(.font, at: 9, effectiveRange: nil) as? UIFont
        XCTAssertEqual(tintedFont, plainFont)
        view.text = "review now"
        view.restyle([], tint: .red)
        XCTAssertEqual(view.textStorage.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? UIColor, .label)
    }

    func testThePlaceholderShowsOnlyWhileTheFieldIsEmpty() {
        let view = ComposerTextView()
        view.updatePlaceholder()
        XCTAssertFalse(view.placeholderLabel.isHidden)
        view.text = "x"
        view.updatePlaceholder()
        XCTAssertTrue(view.placeholderLabel.isHidden)
    }
}

/// The Commands sheet puts its command at the front of the field, keeps what was typed, and leaves the caret after it.
@MainActor
extension ComposerFieldTests {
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

/// The session composer's trailing edge: the mic wherever a dictation can start, beside the round button, in one place
/// whatever the field holds.
@MainActor
extension ComposerFieldTests {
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

/// Retry on the Not-sent line sends without waiting on the tray: a photo still uploading, or one that failed, stays in the
/// tray for the next message instead of vanishing with it.
@MainActor
extension DrawerAttachmentTests {
    func testOnlyReadyPhotosGoAndTheRestStay() throws {
        let tray = ComposerAttachments()
        tray.giveBack(["p1"], of: "picked", to: "s")
        let uploading = try XCTUnwrap(tray.reserve(preview: UIImage(), in: "s"))
        let failed = try XCTUnwrap(tray.reserve(preview: UIImage(), in: "s"))
        tray.fail(failed, "The photo couldn't be read.", in: "s")
        XCTAssertEqual(tray.take("s", for: "t"), ["p1"])
        XCTAssertEqual(tray.items("s").map(\.id), [uploading, failed])
        XCTAssertEqual(tray.take("s"), [], "nothing ready is left")
        XCTAssertEqual(tray.items("s").count, 2)
    }

    func testAllReadyEmptiesTheTray() {
        let tray = ComposerAttachments()
        tray.giveBack(["p1", "p2"], of: "picked", to: "s")
        XCTAssertEqual(tray.take("s"), ["p1", "p2"])
        XCTAssertTrue(tray.items("s").isEmpty)
    }
}
