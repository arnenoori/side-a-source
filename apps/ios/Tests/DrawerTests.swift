import Photos
import SwiftUI
import UIKit
import XCTest
@testable import SideARemote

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
