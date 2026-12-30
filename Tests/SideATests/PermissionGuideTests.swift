import AppKit
@testable import SideA
import Testing

struct PermissionGuideTests {
    private let start = Date(timeIntervalSince1970: 1_000)
    private let window = CGRect(x: 300, y: 200, width: 720, height: 640)
    private let screen = CGRect(x: 0, y: 0, width: 1_512, height: 950)

    private func next(_ watch: inout PermissionWatch, granted: Bool = false, open: Bool = true, inFront: Bool = true, after seconds: TimeInterval) -> PermissionWatch.Move {
        watch.next(granted: granted, window: open ? window : nil, inFront: inFront, screen: screen, now: start + seconds)
    }

    @Test func theBarShowsOnlyOverSystemSettings() {
        var watch = PermissionWatch(now: start)
        #expect(next(&watch, open: false, after: 1) == .hide)
        #expect(next(&watch, after: 2) == .show(PermissionWatch.place(in: window, screen: screen)))
        #expect(next(&watch, inFront: false, after: 3) == .hide)
        #expect(next(&watch, after: 4) == .show(PermissionWatch.place(in: window, screen: screen)))
    }

    @Test func itGivesUpOnceSystemSettingsStaysClosed() {
        var watch = PermissionWatch(now: start)
        #expect(next(&watch, open: false, after: 29) == .hide)
        // Behind another app it is still open, however long that takes.
        #expect(next(&watch, inFront: false, after: 600) == .hide)
        #expect(next(&watch, open: false, after: 629) == .hide)
        #expect(next(&watch, open: false, after: 630) == .end)
    }

    @Test func aGrantIsSaidThenTheBarGoes() {
        var watch = PermissionWatch(now: start)
        _ = next(&watch, after: 1)
        #expect(next(&watch, granted: true, after: 2) == .allowed)
        #expect(next(&watch, granted: true, open: false, after: 3) == .allowed)
        #expect(next(&watch, granted: true, after: 3.5) == .end)
    }

    @Test func theBarSitsUnderTheListAndStaysOnTheScreen() {
        let bar = PermissionWatch.place(in: window, screen: screen)
        #expect(bar.minX >= window.minX + 215 && bar.maxX <= window.maxX && bar.minY == window.minY + 18)
        let low = PermissionWatch.place(in: window.offsetBy(dx: 1_100, dy: -400), screen: screen)
        #expect(screen.contains(low))
        #expect(PermissionWatch.flipped(CGRect(x: 10, y: 30, width: 100, height: 200), firstScreenHeight: 950) == CGRect(x: 10, y: 720, width: 100, height: 200))
    }

    @Test @MainActor func onlyATakenDropCounts() {
        let model = PermissionBarModel()
        var drops = 0
        model.dropped = { drops += 1 }
        let view = AppDragView(model: model)
        let session = NSDraggingSession()
        for operation in [NSDragOperation(), .copy] {
            model.dragging = true
            view.draggingSession(session, endedAt: .zero, operation: operation)
            #expect(!model.dragging)
        }
        #expect(drops == 1)
    }
}
