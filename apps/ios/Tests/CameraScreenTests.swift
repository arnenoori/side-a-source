import UIKit
import XCTest
@testable import SideARemote

@MainActor
final class CameraScreenTests: XCTestCase {
    private let session = "camera-test"

    private func make(room: Int = 4) -> (AttachSurface, FakeCapture, ComposerAttachments) {
        let source = FakeCapture()
        let surface = AttachSurface()
        surface.makeCamera = { CameraModel(source: source) }
        let attachments = ComposerAttachments()
        for _ in 0..<(ComposerAttachments.limit - room) { _ = attachments.reserve(preview: UIImage(), in: session) }
        surface.target.session = session
        surface.target.attachments = attachments
        surface.target.canUpload = true
        return (surface, source, attachments)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never: \(what)")
    }

    func testNoCaptureSessionExistsUntilTheCameraIsShowingAndNoneAfter() async {
        let (surface, source, _) = make()
        var made = 0
        surface.makeCamera = { made += 1; return CameraModel(source: source) }
        XCTAssertNil(surface.camera)
        XCTAssertEqual(made, 0, "the composer doesn't make a camera it may never open")
        surface.showsCamera = true
        XCTAssertEqual(made, 0, "asking for the screen starts nothing: the screen is up before the session")
        await surface.cameraAppeared()
        XCTAssertEqual(made, 1)
        XCTAssertEqual(source.started, 1)
        XCTAssertTrue(surface.camera?.isLive == true)
        surface.cameraGone()
        XCTAssertNil(surface.camera)
        XCTAssertEqual(source.stopped, 1, "the session stops as the screen goes")
    }

    func testTheShutterPutsAPhotoInTheTrayAndClosesTheCamera() async throws {
        let (surface, _, attachments) = make(room: ComposerAttachments.limit)
        surface.showsCamera = true
        await surface.cameraAppeared()
        surface.shutter()
        try await eventually("a photo in the tray") { attachments.items(session).count == 1 && !surface.showsCamera }
        let tile = try XCTUnwrap(attachments.items(session).first)
        XCTAssertLessThanOrEqual(max(tile.preview.size.width, tile.preview.size.height) * tile.preview.scale, 410, "the tile is a thumbnail")
        try await eventually("prepared") { !attachments.isUploading(session) }
    }

    func testAFullTrayKeepsTheShutterFromTakingAnything() async throws {
        let (surface, _, attachments) = make(room: 0)
        surface.showsCamera = true
        await surface.cameraAppeared()
        surface.shutter()
        XCTAssertEqual(attachments.items(session).count, ComposerAttachments.limit)
        XCTAssertTrue(surface.showsCamera)
        XCTAssertFalse(surface.camera?.capturing == true)
    }

    func testACameraTakenAwayShowsAGlyphNotAFrozenFrame() async {
        let (surface, source, _) = make()
        await surface.cameraAppeared()
        source.onInterruption?(true)
        XCTAssertEqual(surface.camera?.interrupted, true)
        XCTAssertEqual(surface.camera?.isLive, false)
        source.onInterruption?(false)
        XCTAssertEqual(surface.camera?.isLive, true, "back when the camera is")
    }

    func testFlipAndFlash() async throws {
        let (surface, _, _) = make()
        await surface.cameraAppeared()
        let camera = try XCTUnwrap(surface.camera)
        XCTAssertFalse(camera.front)
        XCTAssertTrue(camera.hasFlash)
        XCTAssertEqual(camera.flash, .auto)
        camera.cycleFlash()
        XCTAssertEqual(camera.flash, .on)
        camera.cycleFlash()
        camera.cycleFlash()
        XCTAssertEqual(camera.flash, .auto)
        camera.flip()
        XCTAssertTrue(camera.front)
        XCTAssertFalse(camera.hasFlash, "the flash control is hidden where the camera has none")
        camera.flip()
        XCTAssertFalse(camera.front)
    }

    func testZoomStaysWithinWhatIsSensible() async throws {
        let (surface, source, _) = make()
        await surface.cameraAppeared()
        let camera = try XCTUnwrap(surface.camera)
        camera.setZoom(0.2)
        XCTAssertEqual(camera.zoom, 1)
        camera.setZoom(40)
        XCTAssertEqual(camera.zoom, 6)
        XCTAssertEqual(source.zoom, 6)
    }

    func testNoCameraMeansNothingToStart() {
        let camera = CameraModel(source: nil)
        XCTAssertEqual(camera.access, .unavailable)
        XCTAssertFalse(camera.isLive)
        camera.start()
        XCTAssertFalse(camera.isLive)
    }

    func testAPhotosTrayTileIsAThumbnailNotTheFullPicture() throws {
        let big = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000)).image { UIColor.green.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000)) }
        let thumbnail = ComposerAttachments.thumbnail(of: try XCTUnwrap(big.jpegData(compressionQuality: 0.5)))
        XCTAssertLessThanOrEqual(max(thumbnail.size.width, thumbnail.size.height) * thumbnail.scale, 410)
        XCTAssertEqual(ComposerAttachments.thumbnail(of: Data("not a picture".utf8)).size, .zero)
    }

    func testTheFlashCyclesAutoOnOff() {
        XCTAssertEqual(CaptureFlash.auto.next, .on)
        XCTAssertEqual(CaptureFlash.on.next, .off)
        XCTAssertEqual(CaptureFlash.off.next, .auto)
    }
}
