import SwiftUI
import UIKit

extension View {
    /// A sheet holding changes stays up on a swipe down, and the swipe asks what Cancel asks instead of only bouncing back:
    /// `asking` is the flag the sheet's Cancel sets, so both reach one dialog. While `busy` (a send on its way) the swipe
    /// only bounces: there is nothing to discard yet.
    func holdsChanges(_ edited: Bool, busy: Bool = false, asking: Binding<Bool>) -> some View {
        interactiveDismissDisabled(edited || busy)
            .background { DismissAttempts(active: edited && !busy) { asking.wrappedValue = true } }
    }

    /// The system's ask before a sheet's changes go: from Cancel, and from a swipe down through `holdsChanges`.
    func discardChangesDialog(isPresented: Binding<Bool>, discard: @escaping () -> Void) -> some View {
        confirmationDialog("Discard Changes?", isPresented: isPresented) {
            Button("Discard Changes", role: .destructive, action: discard)
            Button("Keep Editing", role: .cancel) {}
        }
    }
}

/// UIKit tells a presentation's delegate when it held a sheet against a swipe, and SwiftUI, that delegate, lets it pass.
/// While `active`, a relay stands in front of SwiftUI's delegate; otherwise SwiftUI's is left alone.
private struct DismissAttempts: UIViewControllerRepresentable {
    let active: Bool
    let attempted: () -> Void

    func makeUIViewController(context: Context) -> Watcher { Watcher() }

    func updateUIViewController(_ watcher: Watcher, context: Context) {
        watcher.relay.attempted = attempted
        watcher.active = active
    }

    final class Watcher: UIViewController {
        let relay = DismissAttemptRelay()
        var active = false {
            didSet {
                guard active != oldValue else { return }
                if active { hook() } else { unhook() }
            }
        }
        private weak var hooked: UIPresentationController?
        nonisolated deinit {}

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if active { hook() }
        }

        // The sheet starting to go hands SwiftUI its delegate back, so a dismissal reaches it as if the relay was never there.
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            unhook()
        }

        /// The sheet this sits in: the first controller up the chain that was presented rather than contained.
        private var sheet: UIViewController? {
            var responder = viewIfLoaded?.next
            while let current = responder {
                if let controller = current as? UIViewController, controller !== self, controller.parent == nil {
                    return controller.presentingViewController == nil ? nil : controller
                }
                responder = current.next
            }
            return nil
        }

        private func hook() {
            guard let presentation = sheet?.presentationController, presentation.delegate !== relay else { return }
            relay.inner = presentation.delegate
            presentation.delegate = relay
            hooked = presentation
        }

        private func unhook() {
            if let hooked, hooked.delegate === relay { hooked.delegate = relay.inner }
            hooked = nil
        }
    }
}

/// Stands in front of a presentation's own delegate and hands it every call, adding the attempt it would let pass.
final class DismissAttemptRelay: NSObject, UIAdaptivePresentationControllerDelegate {
    // Read by the runtime's forwarding, which is nonisolated; UIKit sets and calls it only on the main thread.
    nonisolated(unsafe) weak var inner: (any UIAdaptivePresentationControllerDelegate)?
    var attempted: () -> Void = {}
    nonisolated deinit {}

    nonisolated override func responds(to selector: Selector?) -> Bool {
        super.responds(to: selector) || inner?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector?) -> Any? {
        inner?.responds(to: selector) == true ? inner : nil
    }

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        inner?.presentationControllerDidAttemptToDismiss?(presentationController)
        attempted()
    }
}
