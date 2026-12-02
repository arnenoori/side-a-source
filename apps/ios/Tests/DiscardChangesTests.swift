import SwiftUI
import UIKit
import XCTest
@testable import SideARemote

@MainActor
final class DiscardChangesTests: XCTestCase {
    @MainActor @Observable fileprivate final class Probe {
        nonisolated deinit {}
        var presented = true
        var edited = true
        var asking = false
    }

    fileprivate struct Host: View {
        let probe: Probe

        var body: some View {
            Color.clear.sheet(isPresented: Bindable(probe).presented) {
                Text("Changes").holdsChanges(probe.edited, asking: Bindable(probe).asking)
            }
        }
    }

    @MainActor fileprivate final class SheetDelegate: NSObject, UIAdaptivePresentationControllerDelegate {
        nonisolated deinit {}
        var attempts = 0
        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { false }
        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) { attempts += 1 }
    }

    /// The relay is the presentation's delegate while the sheet has changes: SwiftUI's own still gets every call.
    func testTheRelayPassesTheSheetsOwnDelegateEverything() {
        let own = SheetDelegate(), relay = DismissAttemptRelay()
        var attempted = 0
        relay.inner = own
        relay.attempted = { attempted += 1 }
        let presentation = UIPresentationController(presentedViewController: UIViewController(), presenting: nil)
        let delegate: any UIAdaptivePresentationControllerDelegate = relay
        XCTAssertEqual(delegate.presentationControllerShouldDismiss?(presentation), false, "asked of the sheet's own delegate")
        XCTAssertFalse(relay.responds(to: #selector(UIAdaptivePresentationControllerDelegate.presentationControllerDidDismiss(_:))),
                       "nothing the sheet's own delegate leaves out")
        relay.presentationControllerDidAttemptToDismiss(presentation)
        XCTAssertEqual(own.attempts, 1)
        XCTAssertEqual(attempted, 1)
    }

    /// A swipe down on a sheet with changes asks, as Cancel does, instead of only bouncing; one without hands SwiftUI its
    /// delegate back.
    func testASwipeDownOnASheetWithChangesAsks() async throws {
        let probe = Probe()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene, "the test host has a window scene")
        let window = UIWindow(windowScene: scene)
        let root = UIHostingController(rootView: Host(probe: probe))
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }

        try await eventually("the sheet is up, held") { root.presentedViewController?.presentationController?.delegate is DismissAttemptRelay }
        let presentation = try XCTUnwrap(root.presentedViewController?.presentationController)
        presentation.delegate?.presentationControllerDidAttemptToDismiss?(presentation)
        XCTAssertTrue(probe.asking)

        probe.asking = false
        probe.edited = false
        try await eventually("its own delegate back") { !(presentation.delegate is DismissAttemptRelay) }
        XCTAssertNotNil(presentation.delegate, "SwiftUI still hears of a swipe that closes it")
        presentation.delegate?.presentationControllerDidAttemptToDismiss?(presentation)
        XCTAssertFalse(probe.asking)

        probe.presented = false
        try await eventually("the sheet is down") { root.presentedViewController == nil }
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never: \(what)")
    }
}
