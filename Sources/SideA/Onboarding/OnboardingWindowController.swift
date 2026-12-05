import AppKit
import SwiftUI

/// Presents the onboarding flow in a centered window on first launch, with `--onboarding`, or from the Help menu.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()

    private var window: NSWindow?
    private var model: OnboardingModel?
    private var activeObserver: NSObjectProtocol?

    func presentIfNeeded(store: AccountStore, hasConfig: Bool) {
        // swiftlint:disable:next user_defaults_standard -- onboarding completion is local to this Mac.
        let defaults = UserDefaults.standard
        guard OnboardingModel.shouldPresentAtLaunch(hasConfig: hasConfig, isDemo: store.isDemo, defaults: defaults) else { return }
        present(store: store, freshInstall: !hasConfig)
    }

    func present(store: AccountStore, freshInstall: Bool) {
        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let model = OnboardingModel(system: .live(store: store), freshInstall: freshInstall)
        self.model = model
        let hosting = NSHostingController(rootView: OnboardingView(model: model, onDone: { [weak self] in
            self?.close()
        }))
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: OnboardingView.width, height: OnboardingView.height),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "Welcome to Side A"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.contentViewController = hosting
        panel.delegate = self
        panel.center()
        window = panel
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak model] _ in
            MainActor.assumeIsolated { model?.refreshLoginStatus() }
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let model, !model.completed {
            model.dismissWithoutApplying()
        }
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
            self.activeObserver = nil
        }
        window?.delegate = nil
        window = nil
        model = nil
    }
}
