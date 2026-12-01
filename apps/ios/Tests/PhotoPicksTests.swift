import Photos
import PhotosUI
import SwiftUI
import XCTest
@testable import SideARemote

@MainActor
final class PhotoPicksTests: XCTestCase {
    private let session = "picks-test"

    /// Holds each photo's bytes back until the test lets them go, the way a slow library or iCloud would.
    @MainActor private final class Library {
        var thumbnails: [String: UIImage] = [:]
        var asked: [String] = []
        private var waiting: [String: CheckedContinuation<Data?, Never>] = [:]
        private var ready: [String: Data?] = [:]

        var loader: PhotoLoader {
            PhotoLoader(thumbnail: { [self] id in thumbnails[id] }, data: { [self] item in
                let id = item.itemIdentifier ?? ""
                asked.append(id)
                if let data = ready.removeValue(forKey: id) { return data }
                return await withCheckedContinuation { waiting[id] = $0 }
            })
        }

        func deliver(_ id: String, _ data: Data?) {
            if let continuation = waiting.removeValue(forKey: id) { continuation.resume(returning: data) } else { ready[id] = data }
        }
    }

    private func png(_ color: UIColor = .orange) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }
    }

    private func picture() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).image { UIColor.blue.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 12, height: 12)) }
    }

    private func make(room: Int = ComposerAttachments.limit) -> (PhotoPicks, Library, ComposerAttachments) {
        let library = Library()
        let picks = PhotoPicks()
        picks.loader = library.loader
        let attachments = ComposerAttachments()
        picks.begin(into: attachments, session: session, room: room)
        return (picks, library, attachments)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never: \(what)")
    }

    func testATappedPhotoIsATileAtOnceThenItsPictureThenItsBytes() async throws {
        let (picks, library, attachments) = make()
        library.thumbnails["a"] = picture()
        picks.picked([PhotosPickerItem(itemIdentifier: "a")])
        XCTAssertEqual(attachments.items(session).count, 1, "the tile is there before anything has loaded")
        XCTAssertTrue(attachments.isUploading(session), "and holds the reply until its bytes are in")
        try await eventually("the library's small picture") { attachments.items(session).first?.preview.size == CGSize(width: 12, height: 12) }
        library.deliver("a", png())
        try await eventually("prepared and ready") { !attachments.isUploading(session) }
        XCTAssertEqual(attachments.items(session).first?.preview.size, CGSize(width: 40, height: 30), "then the picture that is sent")
        XCTAssertEqual(attachments.ready(session).count, 1)
    }

    func testWithoutLibraryAccessTheTileWaitsOnTheBytesAlone() async throws {
        let (picks, library, attachments) = make()
        picks.picked([PhotosPickerItem(itemIdentifier: "a")])
        XCTAssertEqual(attachments.items(session).first?.preview.size, .zero)
        library.deliver("a", png())
        try await eventually("ready") { !attachments.isUploading(session) }
        XCTAssertEqual(attachments.items(session).first?.preview.size, CGSize(width: 40, height: 30))
    }

    func testALateSmallPictureNeverReplacesThePreparedOne() async throws {
        let (_, _, attachments) = make()
        let id = try XCTUnwrap(attachments.reserve(preview: UIImage(), in: session))
        attachments.supply(id, png(), in: session)
        try await eventually("prepared") { !attachments.isUploading(session) }
        attachments.show(picture(), for: id, in: session)
        XCTAssertEqual(attachments.items(session).first?.preview.size, CGSize(width: 40, height: 30))
    }

    func testPicksKeepTheirOrderAndUnpickingTakesTheTileAway() async throws {
        let (picks, library, attachments) = make()
        let a = PhotosPickerItem(itemIdentifier: "a"), b = PhotosPickerItem(itemIdentifier: "b")
        picks.picked([a])
        picks.picked([a, b])
        XCTAssertEqual(attachments.items(session).count, 2)
        try await eventually("each photo fetched once, as it is picked") { library.asked == ["a", "b"] }
        let second = try XCTUnwrap(attachments.items(session).last?.id)
        picks.picked([b])
        XCTAssertEqual(attachments.items(session).map(\.id), [second])
        library.deliver("a", png(.red))
        library.deliver("b", png())
        try await eventually("the one left is ready") { !attachments.isUploading(session) }
        XCTAssertEqual(attachments.items(session).count, 1, "the unpicked photo's bytes don't bring its tile back")
    }

    func testPicksPastTheRoomInTheTrayAreLeftOut() {
        let (picks, _, attachments) = make(room: 1)
        for _ in 0..<(ComposerAttachments.limit - 1) { _ = attachments.reserve(preview: UIImage(), in: session) }
        picks.picked([PhotosPickerItem(itemIdentifier: "a"), PhotosPickerItem(itemIdentifier: "b")])
        XCTAssertEqual(attachments.items(session).count, ComposerAttachments.limit)
        XCTAssertEqual(picks.selection.map(\.itemIdentifier), ["a"], "the picker shows only what made it in")
        XCTAssertEqual(picks.limit, 1)
    }

    func testClosingTheSheetKeepsTheTilesAndLetsTheirBytesFinish() async throws {
        let (picks, library, attachments) = make()
        picks.picked([PhotosPickerItem(itemIdentifier: "a")])
        picks.end()
        XCTAssertTrue(picks.selection.isEmpty, "the next opening starts with nothing picked")
        XCTAssertEqual(attachments.items(session).count, 1)
        library.deliver("a", png())
        try await eventually("ready after the sheet went") { !attachments.isUploading(session) }
        picks.picked([PhotosPickerItem(itemIdentifier: "b")])
        XCTAssertEqual(attachments.items(session).count, 1, "a closed sheet adds nothing")
    }

    func testRecentPhotosAreListedOffTheMainThread() async {
        let photos = RecentPhotos(limit: 12)
        let seen = Seen()
        photos.lister = { limit in
            seen.record(main: Thread.isMainThread, limit: limit)
            return RecentPhotos.Listed(result: nil, assets: [])
        }
        await photos.reload()
        XCTAssertEqual(seen.main, [false])
        XCTAssertEqual(seen.limit, [12], "only as many as the strip shows")
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []
        private var limits: [Int] = []
        func record(main: Bool, limit: Int) { lock.lock(); onMain.append(main); limits.append(limit); lock.unlock() }
        var main: [Bool] { lock.lock(); defer { lock.unlock() }; return onMain }
        var limit: [Int] { lock.lock(); defer { lock.unlock() }; return limits }
    }

    func testThePhotosLeaveTheKeyboardAsTheyFoundIt() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene, "the test host has a window scene")
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let field = UITextView(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
        window.rootViewController?.view.addSubview(field)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let surface = AttachSurface(), library = Library()
        surface.field.view = field
        surface.picks.loader = library.loader
        (surface.target.session, surface.target.attachments, surface.target.canUpload) = (session, ComposerAttachments(), true)

        surface.pressed()
        surface.showsPicker = true
        surface.picks.picked([PhotosPickerItem(itemIdentifier: "a")])
        XCTAssertEqual(surface.target.attachments?.items(session).count, 1)
        surface.showsPicker = false
        surface.photosLeaving()
        surface.photosClosed()
        XCTAssertFalse(field.isFirstResponder, "down when the + was pressed, down after, though a photo went in")

        XCTAssertTrue(field.becomeFirstResponder())
        surface.pressed()
        // The menu, then the sheet, take it down.
        field.resignFirstResponder()
        surface.showsPicker = true
        surface.showsPicker = false
        surface.photosLeaving()
        XCTAssertTrue(field.isFirstResponder, "up when the + was pressed: back up as the sheet starts down, not after it has gone")
        surface.photosStayed()
        XCTAssertFalse(field.isFirstResponder, "a swipe down let go of: the sheet stays, so the keyboard waits")
        surface.photosLeaving()
        surface.photosClosed()
        XCTAssertTrue(field.isFirstResponder)

        field.resignFirstResponder()
        surface.pressed()
        surface.photosLeaving()
        surface.photosClosed()
        XCTAssertFalse(field.isFirstResponder, "each time as it was then")
    }
}
